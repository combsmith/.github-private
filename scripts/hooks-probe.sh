#!/usr/bin/env bash
set -euo pipefail
# scripts/hooks-probe.sh — the hooks loading probe (#2813, epic #2812).
#
# Answers four questions for the #2796 ADR (where CI hooks load) with evidence
# from a real run, not from docs. It changes no engine behaviour.
#
#   settings-file  (a) With --setting-sources user, does a hook defined in a file
#                      passed with --settings <file> run under `claude --print`?
#   managed        (b) Is a managed-settings file at the Linux system path
#                      (/etc/claude-code/managed-settings.json) read in -p mode,
#                      and do its hooks run? Writes that file ONLY on an
#                      ephemeral GitHub-hosted runner and refuses anywhere else.
#   stop-failure   (c) Does StopFailure fire when the API answers 429, and 529?
#                      Records the `error` type each reports. Both statuses come
#                      from a loopback stub (scripts/hooks-probe-stub.py) reached
#                      through ANTHROPIC_BASE_URL with a dummy key, never the real
#                      API and never a real credential.
#   copilot        (d) Does `copilot -p` run a hook from a repo
#                      .claude/settings.json? "skipped: copilot not installed"
#                      when there is no Copilot CLI.
#   all --out <file>   Runs (a), (c), (d) then (b), and writes one JSON report
#                      with the Claude Code CLI version it ran on.
#
# Each question prints one result object (scripts/lib/hooks-probe.sh,
# hooks_probe_result). Every hook is a trivial `command` handler that appends a
# labelled line to a marker file in a temp dir; the marker is the evidence.
#
# Every claude hop uses the engine's flags (scripts/engine.sh,
# _claude_chain_invoke): `claude --print --setting-sources user --add-dir "$PWD"`,
# so the answers hold for the real engine.
#
# Exit: 0 a result was produced (whatever the answer); 2 usage; 3 (b) refused
# (the result is still printed).
#
# Env:
#   HOOKS_PROBE_MODEL      model family for the live hops (default: haiku)
#   HOOKS_PROBE_TIMEOUT    seconds per hop (default: 300)
#   HOOKS_PROBE_COPILOT    the Copilot CLI command (default: copilot)
#   CLAUDE_CODE_OAUTH_TOKEN / ANTHROPIC_API_KEY  credential for (a) and (b);
#                          removed from the environment for (c)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/hooks-probe.sh
source "${SCRIPT_DIR}/lib/hooks-probe.sh"
# shellcheck source=scripts/lib/engine-models.sh
source "${SCRIPT_DIR}/lib/engine-models.sh"

MANAGED_FILE="/etc/claude-code/managed-settings.json"
STUB="${SCRIPT_DIR}/hooks-probe-stub.py"
MODEL="${HOOKS_PROBE_MODEL:-haiku}"
# A family name resolves through the fleet's model config (AGENTS.md model
# selection); a concrete model id passes through unchanged.
case "$MODEL" in
  opus|sonnet|haiku|fable) MODEL="$(ai_model_for_family "$MODEL")" || exit 2 ;;
esac
HOP_TIMEOUT="${HOOKS_PROBE_TIMEOUT:-300}"
KILL_AFTER="${HOOKS_PROBE_KILL_AFTER:-30}"
COPILOT="${HOOKS_PROBE_COPILOT:-copilot}"
PROMPT="Reply with the single word: OK."

usage() {
  sed -n '3,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

WORK=""
MANAGED_WRITTEN=0
MANAGED_DIR_CREATED=0
STUB_PID=""

cleanup() {
  if [[ -n "$STUB_PID" ]]; then
    kill "$STUB_PID" 2>/dev/null || true
    wait "$STUB_PID" 2>/dev/null || true
    STUB_PID=""
  fi
  _remove_managed
  [[ -z "$WORK" ]] || rm -rf "$WORK"
}

_remove_managed() {
  if (( MANAGED_WRITTEN )); then
    if sudo -n rm -f "$MANAGED_FILE"; then
      MANAGED_WRITTEN=0
    else
      echo "::warning::hooks-probe: could not remove ${MANAGED_FILE}" >&2
    fi
  fi
  if (( MANAGED_DIR_CREATED )); then
    sudo -n rmdir "$(dirname "$MANAGED_FILE")" 2>/dev/null || true
    MANAGED_DIR_CREATED=0
  fi
}

# json_lines — stdin lines as a compact JSON array of strings.
json_lines() { jq -R . | jq -cs .; }

# probe_claude <dir> <log> [args...] — one claude hop, run from <dir> the way the
# engine runs it. Prints the exit code.
probe_claude() {
  local dir="$1" log="$2" rc=0
  shift 2
  (cd "$dir" && timeout --kill-after="$KILL_AFTER" "$HOP_TIMEOUT" \
    env -u COPILOT_GITHUB_TOKEN \
    claude --print --setting-sources user --add-dir "$PWD" --model "$MODEL" "$@" <<<"$PROMPT") \
    >"$log" 2>&1 || rc=$?
  echo "$rc"
}

# ran_flag <rc> — 1 when a hop ended on its own with success, else 0.
ran_flag() { [[ "$1" == "0" ]] && echo 1 || echo 0; }

# fired_answer <fired-events> <ran> — yes if any hook fired, else no/unknown.
fired_answer() {
  if [[ -n "$1" ]]; then echo yes
  elif [[ "$2" == "1" ]]; then echo no
  else echo unknown
  fi
}

cmd_settings_file() {
  local dir="$WORK/a" marker="$WORK/a.marker" settings="$WORK/a.settings.json"
  local rc fired answer
  mkdir -p "$dir"
  hooks_probe_settings_json "$marker" settings SessionStart UserPromptSubmit Stop > "$settings"
  rc="$(probe_claude "$dir" "$WORK/a.log" --settings "$settings")"
  fired="$(hooks_probe_fired_events "$marker" settings)"
  answer="$(fired_answer "$fired" "$(ran_flag "$rc")")"
  hooks_probe_result a "$answer" \
    "hooks in a --settings file under --setting-sources user, claude --print: fired=[${fired//$'\n'/,}] cli_rc=${rc}" \
    "$(jq -n --argjson f "$(printf '%s' "$fired" | sed '/^$/d' | json_lines)" --argjson rc "$rc" \
        '{fired: $f, installed: ["SessionStart","UserPromptSubmit","Stop"], cli_rc: $rc}')"
}

cmd_managed() {
  local reason
  if ! reason="$(hooks_probe_host_check "${GITHUB_ACTIONS:-}" "${RUNNER_ENVIRONMENT:-}" "$(uname -s)")"; then
    hooks_probe_result b unknown \
      "refused: ${reason}. The managed-settings file is machine-wide and is written only on an ephemeral GitHub-hosted runner."
    return 3
  fi
  if [[ -e "$MANAGED_FILE" ]]; then
    hooks_probe_result b unknown \
      "refused: ${MANAGED_FILE} already exists; the probe never overwrites a managed file."
    return 3
  fi

  local dir="$WORK/b" marker="$WORK/b.marker" doc="$WORK/b.managed.json"
  local rc fired answer
  mkdir -p "$dir"
  hooks_probe_settings_json "$marker" managed SessionStart UserPromptSubmit Stop > "$doc"
  chmod 0644 "$doc"
  if [[ ! -d "$(dirname "$MANAGED_FILE")" ]]; then
    if ! sudo -n mkdir -p "$(dirname "$MANAGED_FILE")"; then
      hooks_probe_result b unknown "could not write ${MANAGED_FILE}: sudo mkdir failed"
      return 0
    fi
    MANAGED_DIR_CREATED=1
  fi
  # Create the file atomically with noclobber so a file another process made after
  # the check above is never replaced; only a file this call created is removed.
  if ! sudo -n sh -c 'set -C; : > "$1"' _ "$MANAGED_FILE"; then
    hooks_probe_result b unknown \
      "refused: could not create ${MANAGED_FILE} exclusively; the probe never overwrites a managed file."
    return 3
  fi
  # Set before install so a failed, partial write is still removed.
  MANAGED_WRITTEN=1
  if ! sudo -n install -m 0644 "$doc" "$MANAGED_FILE"; then
    _remove_managed
    hooks_probe_result b unknown "could not write ${MANAGED_FILE} through sudo"
    return 0
  fi

  rc="$(probe_claude "$dir" "$WORK/b.log")"
  _remove_managed
  fired="$(hooks_probe_fired_events "$marker" managed)"
  answer="$(fired_answer "$fired" "$(ran_flag "$rc")")"
  # A hook that fired proves the file was read. No hook firing does not prove
  # it was not read, so "read" is yes or unknown, never no.
  hooks_probe_result b "$answer" \
    "managed-settings hooks at ${MANAGED_FILE}, claude --print: fired=[${fired//$'\n'/,}] cli_rc=${rc}" \
    "$(jq -n --argjson f "$(printf '%s' "$fired" | sed '/^$/d' | json_lines)" --argjson rc "$rc" \
        --arg p "$MANAGED_FILE" --arg read "$([[ -n "$fired" ]] && echo yes || echo unknown)" \
        '{path: $p, read: $read, fired: $f, installed: ["SessionStart","UserPromptSubmit","Stop"], cli_rc: $rc}')"
}

# stop_failure_case <status> <report_out> — run one hop against the stub; writes the
# case JSON to <report_out>. Runs in the calling shell (not a command substitution) so
# cleanup() can always stop the stub.
stop_failure_case() {
  local status="$1" report_out="$2" marker="$WORK/c.marker" dir="$WORK/c${1}"
  local settings="$WORK/c${1}.settings.json" portf="$WORK/c${1}.port" hits="$WORK/c${1}.hits"
  local port="" rc=124 nhits=0 ran=0 fired error stop_fired
  mkdir -p "$dir"
  hooks_probe_settings_json "$marker" "c${status}" StopFailure Stop > "$settings"
  python3 "$STUB" --status "$status" --port-file "$portf" --hits "$hits" &
  STUB_PID=$!
  for _ in {1..50}; do
    [[ -s "$portf" ]] && break
    kill -0 "$STUB_PID" 2>/dev/null || break
    sleep 0.1
  done
  [[ -s "$portf" ]] && port="$(cat "$portf")"
  if [[ -n "$port" ]]; then
    rc="$(
      # No real credential may reach the stub, and no provider switch may route
      # around it: the hop sees only a dummy key and the loopback base URL.
      unset CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY
      export ANTHROPIC_BASE_URL="http://127.0.0.1:${port}"
      export ANTHROPIC_API_KEY="hooks-probe-dummy-key"
      export CLAUDE_CODE_MAX_RETRIES=0
      export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
      probe_claude "$dir" "$WORK/c${status}.log" --settings "$settings"
    )"
  fi
  kill "$STUB_PID" 2>/dev/null || true
  wait "$STUB_PID" 2>/dev/null || true
  STUB_PID=""
  nhits="$(grep -c . "$hits" 2>/dev/null || true)"
  nhits="${nhits:-0}"
  # The run counts as having got far enough when it reached the stub and ended
  # on its own (not killed by the timeout).
  if (( nhits > 0 )) && [[ "$rc" != "124" && "$rc" != "137" ]]; then ran=1; fi
  fired="$(hooks_probe_verdict "$ran" "$marker" "c${status}:StopFailure")"
  stop_fired="$(hooks_probe_verdict "$ran" "$marker" "c${status}:Stop")"
  error="$(hooks_probe_error_type "$marker" "c${status}:StopFailure")"
  jq -nc --arg f "$fired" --arg e "$error" --arg s "$stop_fired" \
    --argjson h "$nhits" --argjson rc "$rc" \
    '{fired: $f, error: $e, stop_fired: $s, stub_hits: $h, cli_rc: $rc}' > "$report_out"
}

cmd_stop_failure() {
  local c429 c529 answer
  stop_failure_case 429 "$WORK/c429.json"
  stop_failure_case 529 "$WORK/c529.json"
  c429="$(cat "$WORK/c429.json")"
  c529="$(cat "$WORK/c529.json")"
  answer="$(hooks_probe_combine "$(jq -r .fired <<<"$c429")" "$(jq -r .fired <<<"$c529")")"
  hooks_probe_result c "$answer" \
    "$(jq -rn --argjson a "$c429" --argjson b "$c529" \
      '"StopFailure on 429: \($a.fired) (error=\($a.error | if . == "" then "-" else . end)); on 529: \($b.fired) (error=\($b.error | if . == "" then "-" else . end)). Loopback stub, no real API."')" \
    "$(jq -n --argjson a "$c429" --argjson b "$c529" '{status_429: $a, status_529: $b}')"
}

cmd_copilot() {
  if [[ "${HOOKS_PROBE_COPILOT_DISABLED:-}" == "true" ]]; then
    hooks_probe_result d skipped "skipped: copilot input not enabled"
    return 0
  fi
  if ! command -v "$COPILOT" >/dev/null 2>&1; then
    hooks_probe_result d skipped "skipped: copilot not installed"
    return 0
  fi
  # Only a dedicated Copilot token is accepted; never fall back to another one.
  if [[ -z "${COPILOT_GITHUB_TOKEN:-}" ]]; then
    hooks_probe_result d skipped "skipped: no dedicated Copilot token"
    return 0
  fi
  local dir="$WORK/d" marker="$WORK/d.marker" rc=0 fired answer version
  version="$("$COPILOT" --version 2>/dev/null | head -n 1 || true)"
  mkdir -p "$dir/.claude"
  git -C "$dir" init -q 2>/dev/null || true
  hooks_probe_settings_json "$marker" copilot SessionStart UserPromptSubmit Stop > "$dir/.claude/settings.json"
  (cd "$dir" && timeout --kill-after="$KILL_AFTER" "$HOP_TIMEOUT" \
    env -u CLAUDE_CODE_OAUTH_TOKEN \
    "$COPILOT" -p "$PROMPT" --allow-all-tools </dev/null) >"$WORK/d.log" 2>&1 || rc=$?
  fired="$(hooks_probe_fired_events "$marker" copilot)"
  answer="$(fired_answer "$fired" "$(ran_flag "$rc")")"
  hooks_probe_result d "$answer" \
    "hooks in a repo .claude/settings.json, copilot -p: fired=[${fired//$'\n'/,}] cli_rc=${rc}" \
    "$(jq -n --argjson f "$(printf '%s' "$fired" | sed '/^$/d' | json_lines)" --argjson rc "$rc" \
        --arg v "$version" '{fired: $f, cli_rc: $rc, copilot_version: $v}')"
}

cmd_all() {
  local report_path=""
  while (( $# )); do
    case "$1" in
      --out) report_path="${2:-}"; shift 2 || usage ;;
      *) usage ;;
    esac
  done
  [[ -n "$report_path" ]] || usage
  local version
  version="$(hooks_probe_cli_version "$(claude --version 2>/dev/null || true)")"
  # Each question runs in this shell, not a command substitution, so cleanup()
  # sees the stub and the managed file it must remove.
  cmd_settings_file > "$WORK/ra.json"
  cmd_stop_failure > "$WORK/rc.json"
  cmd_copilot > "$WORK/rd.json"
  # (b) last: the managed file is machine-wide, so it must not be in place
  # while (a) and (c) run. A refusal (exit 3) still leaves its result.
  cmd_managed > "$WORK/rb.json" || true
  hooks_probe_report "$version" "$HOOKS_PROBE_MIN_CLAUDE_VERSION" \
    "$(cat "$WORK/ra.json")" "$(cat "$WORK/rb.json")" "$(cat "$WORK/rc.json")" "$(cat "$WORK/rd.json")" > "$report_path"
  echo "hooks-probe: wrote ${report_path} (claude ${version:-unknown})" >&2
}

main() {
  (( $# )) || usage
  local sub="$1"
  shift
  case "$sub" in
    settings-file|managed|stop-failure|copilot|all) ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/hooks-probe.XXXXXX")"
  trap cleanup EXIT
  case "$sub" in
    settings-file) cmd_settings_file ;;
    managed) cmd_managed ;;
    stop-failure) cmd_stop_failure ;;
    copilot) cmd_copilot ;;
    all) cmd_all "$@" ;;
  esac
}

main "$@"
