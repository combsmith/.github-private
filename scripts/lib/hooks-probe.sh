# shellcheck shell=bash
# scripts/lib/hooks-probe.sh — pure functions for the hooks loading probe
# (#2813, epic #2812). The probe (scripts/hooks-probe.sh) gathers evidence for
# the #2796 ADR on where CI hooks load. These functions build the hook settings,
# read the marker file the hooks write, guard the managed-settings write and
# shape the JSON report. None of them runs a CLI, touches the network or reads
# the environment (ADR-0004); tests: tests/hooks_probe.bats.
#
# Marker file: every hook the probe installs is a `command` handler that appends
# one line to a marker file:
#   <label> <the hook's stdin JSON, newlines removed>
# where <label> is "<prefix>:<event>", e.g. "settings:Stop". A label that is in
# the marker is the evidence that the hook ran. Only the event names and the
# StopFailure error type are read back out of a line; the report never carries
# the rest of the hook input (session ids, paths, the last assistant message).
#
# Answers: yes | no | unknown | skipped | mixed.
#   unknown  the run did not get far enough for a missing hook to mean "no"
#   skipped  the question could not be asked (e.g. the CLI is not installed)
#   mixed    (c) only: the hook fired for one status and not the other
#
# Usage:
#   source scripts/lib/hooks-probe.sh

HOOKS_PROBE_SCHEMA="hooks-probe/v1"
# The pilot's minimum Claude Code CLI (#2813): 2.1.337 fixed
# last_assistant_message in Stop hooks; 2.1.345 added `model` to the input of
# tool, permission and Stop hooks and stopped background hooks failing silently.
# A result taken on an older CLI is not evidence for the pilot.
# shellcheck disable=SC2034 # read by scripts/hooks-probe.sh
HOOKS_PROBE_MIN_CLAUDE_VERSION="2.1.345"

# hooks_probe_sq <string> — <string> single-quoted for sh.
hooks_probe_sq() {
  local s="$1" q="'\\''"
  printf "'%s'" "${s//\'/$q}"
}

# hooks_probe_hook_command <label> <marker> — a shell command that appends
# "<label> <stdin with newlines removed>" as one line to <marker>.
hooks_probe_hook_command() {
  local label="$1" marker="$2"
  printf "{ printf '%%s ' %s; tr -d '\\\\r\\\\n'; echo; } >> %s" \
    "$(hooks_probe_sq "$label")" "$(hooks_probe_sq "$marker")"
}

# hooks_probe_settings_json <marker> <prefix> <event>... — a settings document
# with one command hook per event, labelled "<prefix>:<event>".
hooks_probe_settings_json() {
  local marker="$1" prefix="$2"
  shift 2
  if (( $# == 0 )); then
    echo "hooks_probe_settings_json: at least one event is required" >&2
    return 1
  fi
  local ev hooks='{}'
  for ev in "$@"; do
    hooks="$(jq -c --arg e "$ev" --arg c "$(hooks_probe_hook_command "${prefix}:${ev}" "$marker")" \
      '. + {($e): [{hooks: [{type: "command", command: $c, timeout: 10}]}]}' <<<"$hooks")"
  done
  jq -n --argjson h "$hooks" '{hooks: $h}'
}

# _hooks_probe_lines <marker> <label> — the JSON part of each line for <label>.
_hooks_probe_lines() {
  local marker="$1" label="$2"
  [[ -f "$marker" ]] || return 0
  awk -v l="$label" '$1 == l { sub(/^[^ ]+ ?/, ""); print }' "$marker"
}

# hooks_probe_fired_events <marker> <prefix> — each event that fired under
# <prefix>, once, sorted.
hooks_probe_fired_events() {
  local marker="$1" prefix="$2"
  [[ -f "$marker" ]] || return 0
  awk -v p="${prefix}:" 'index($1, p) == 1 { print substr($1, length(p) + 1) }' "$marker" \
    | LC_ALL=C sort -u
}

# hooks_probe_verdict <ran> <marker> <label> — yes when <label> is in the
# marker. Otherwise no when <ran> is 1 (the run got far enough that the hook
# should have fired), unknown when it is 0.
hooks_probe_verdict() {
  local ran="$1" marker="$2" label="$3"
  if [[ -f "$marker" ]] && awk -v l="$label" '$1 == l { f = 1 } END { exit !f }' "$marker"; then
    echo yes
  elif [[ "$ran" == "1" ]]; then
    echo no
  else
    echo unknown
  fi
}

# hooks_probe_error_type <marker> <label> — the `error` a StopFailure hook was
# given (its `type` when it is an object), from the first line for <label>.
# Prints nothing when the hook never fired, "unknown" when the line holds no
# readable error.
hooks_probe_error_type() {
  local marker="$1" label="$2" line err
  line="$(_hooks_probe_lines "$marker" "$label" | head -n 1)"
  if [[ -z "$line" ]] && ! awk -v l="$label" '$1 == l { f = 1 } END { exit !f }' "$marker" 2>/dev/null; then
    return 0
  fi
  err="$(jq -r 'if (.error | type) == "object" then (.error.type // empty)
               else (.error // empty) end | tostring' <<<"$line" 2>/dev/null || true)"
  if [[ "$err" =~ ^[a-z_]+$ ]]; then echo "$err"; else echo unknown; fi
}

# hooks_probe_combine <answer>... — yes or no when every answer agrees, unknown
# when any is unknown, mixed otherwise.
hooks_probe_combine() {
  local a yes=0 no=0
  for a in "$@"; do
    case "$a" in
      yes) yes=$((yes + 1)) ;;
      no) no=$((no + 1)) ;;
      *) echo unknown; return 0 ;;
    esac
  done
  if (( no == 0 && yes > 0 )); then echo yes
  elif (( yes == 0 && no > 0 )); then echo no
  elif (( yes == 0 && no == 0 )); then echo unknown
  else echo mixed
  fi
}

# hooks_probe_host_check <GITHUB_ACTIONS> <RUNNER_ENVIRONMENT> <uname -s> —
# succeeds only on an ephemeral GitHub-hosted Linux runner, the one host where
# the probe may write the machine-wide managed-settings file. Prints the reason
# for a refusal.
hooks_probe_host_check() {
  local gha="$1" env="$2" os="$3"
  if [[ "$gha" != "true" ]]; then
    echo "not a GitHub Actions run (GITHUB_ACTIONS is not true)"
    return 1
  fi
  if [[ "$env" != "github-hosted" ]]; then
    echo "not a github-hosted runner (RUNNER_ENVIRONMENT='${env}'); never on a self-hosted runner"
    return 1
  fi
  if [[ "$os" != "Linux" ]]; then
    echo "not Linux (${os}); the probe only knows the Linux managed-settings path"
    return 1
  fi
}

# hooks_probe_cli_version <claude --version output> — the x.y.z version, or nothing.
hooks_probe_cli_version() {
  if [[ "$1" =~ ([0-9]+\.[0-9]+\.[0-9]+) ]]; then
    echo "${BASH_REMATCH[1]}"
  fi
}

# hooks_probe_version_at_least <version> <minimum> — succeeds when x.y.z
# <version> >= <minimum>, compared field by field as integers.
hooks_probe_version_at_least() {
  local v="$1" m="$2" i
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && [[ "$m" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  local -a va mv
  IFS=. read -ra va <<<"$v"
  IFS=. read -ra mv <<<"$m"
  for i in 0 1 2; do
    if (( 10#${va[i]} > 10#${mv[i]} )); then return 0; fi
    if (( 10#${va[i]} < 10#${mv[i]} )); then return 1; fi
  done
  return 0
}

# hooks_probe_result <question> <answer> <detail> [evidence-json] — one result.
hooks_probe_result() {
  local q="$1" answer="$2" detail="$3" evidence="${4:-}"
  [[ -n "$evidence" ]] || evidence='{}'
  case "$answer" in
    yes|no|unknown|skipped|mixed) ;;
    *) echo "hooks_probe_result: answer '${answer}' is not yes|no|unknown|skipped|mixed" >&2; return 1 ;;
  esac
  jq -n --arg q "$q" --arg a "$answer" --arg d "$detail" --argjson e "$evidence" \
    '{question: $q, answer: $a, detail: $d, evidence: $e}'
}

# hooks_probe_report <claude-version> <minimum> <result-json>... — the report.
hooks_probe_report() {
  local version="$1" min="$2" meets=false
  shift 2
  hooks_probe_version_at_least "$version" "$min" && meets=true
  printf '%s\n' "$@" | jq -s --arg s "$HOOKS_PROBE_SCHEMA" --arg v "${version:-unknown}" \
    --arg m "$min" --argjson ok "$meets" \
    '{schema: $s, claude_version: $v, min_claude_version: $m,
      version_meets_minimum: $ok, results: .}'
}
