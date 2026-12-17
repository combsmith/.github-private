#!/usr/bin/env bash
set -euo pipefail
# scripts/hooks/guards/maintainer-guard.sh — the laptop maintainer guard (#2816,
# epic #2812). Doc: docs/otel-laptop-setup.md, "Maintainer guard hook".
#
# A Claude Code `PreToolUse` command hook for the `Bash` tool. It reads the hook
# input (JSON) on stdin and, when the command breaks one of the maintainer-session
# rules below, prints an `ask` decision whose reason names the rule. Any other
# command gets no output and exit 0, so normal permission handling applies.
#
#   admin-merge     `gh pr merge ... --admin` (bypasses the ruleset and queue)
#   bare-stash      a `git stash` that records an unnamed entry: `git stash`,
#                   `git stash push` or `git stash save` without a message
#   pkill-killall   `pkill` or `killall` (kills by name, other sessions included)
#   headful-chrome  Chrome or Chromium launched without `--headless`
#   commit-identity `git commit` while the identity git would use differs from
#                   MAINTAINER_GIT_EMAIL (unset: every commit asks)
#
# THIS IS A MISTAKE GUARD, NOT A SECURITY BOUNDARY. Reading command text can
# never be exact: a variable, an alias, a script file, `eval` of a computed
# string or an escape it does not decode all get past it. Every rule that must
# hold keeps its required check, ruleset or engine-side control (software-factory
# decision 0041; discussion #2809). The guard only ever asks; it never allows.
#
# Two failure patterns it avoids (the dcg advisories cited on #2809):
#   - Slow matching. Nothing here backtracks: the command is cut into simple
#     commands by `tr` (separators to newlines, quotes dropped) and `awk` (only to
#     join backslash-newline continuations and drop blank lines), and into words
#     by plain word splitting. Rules compare whole words or prefixes. No
#     `${var##*x}`-style removal is used (bash runs those in quadratic time), and
#     a glob with more than one literal part is only tried on words of at most
#     GUARD_WORD_MAX characters. A command over GUARD_MAX_BYTES is not scanned at
#     all: it gets `ask`.
#   - Trusting a decode. ANSI-C quoting ($'...') is never decoded. When a command
#     uses it and a simple command runs a guarded program (or its program name is
#     itself quoted that way), the guard asks instead of guessing.
# Errors fail closed: bad input exits 2, and the hook is installed with
# `onFailure: "block"` and a timeout (otel-laptop-setup.sh guards).
#
# Environment:
#   MAINTAINER_GIT_EMAIL  the email this laptop's commits must use. Never
#                         hard-coded; set it in your shell profile or in the
#                         `env` block of ~/.claude/settings.json.
#   GUARD_MAX_BYTES       scan limit in characters (default 32768)
#
# Bash 3.2 compatible: it runs on macOS's /bin/bash.

# Seconds Claude Code waits for the hook; the installer reads it from here.
# shellcheck disable=SC2034  # read by otel-laptop-setup.sh guards
GUARD_TIMEOUT_SECONDS=10
GUARD_MAX_BYTES_DEFAULT=32768
# Words longer than this are never matched against a multi-wildcard pattern.
GUARD_WORD_MAX=512

# _guard_segments <command>
#   Print one simple command per line: backslash-newline continuations joined,
#   ; & | ( ) ` { } < > and newlines as separators, tabs as spaces, and quote
#   characters and backslashes dropped, blank lines left out. Linear time.
_guard_segments() {
  # shellcheck disable=SC2020  # a character map on purpose: each separator to a newline
  printf '%s\n' "$1" \
    | awk '{ if (sub(/\\$/, "")) printf "%s ", $0; else print }' \
    | tr ';&|()`{}<>\r\t' '\n\n\n\n\n\n\n\n\n\n  ' \
    | tr -d "\"'\\\\" \
    | awk 'NF'
}

# _guard_base <word>
#   Set _G_BASE to the last path component, without a `*/` prefix pattern
#   (quadratic in bash) and without a command substitution (a fork per word).
_guard_base() {
  local dir="${1%/*}"
  if [[ "$dir" == "$1" ]]; then
    _G_BASE="$1"
  else
    _G_BASE="${1:${#dir}+1}"
  fi
}

# _guard_is_assignment <word>: NAME=value, as a command prefix.
_guard_is_assignment() {
  local name="${1%%=*}"
  [[ "$name" != "$1" && -n "$name" && "$name" != *[!A-Za-z0-9_]* && "$name" != [0-9]* ]]
}

_guard_add() {
  case $'\n'"$_G_REASONS" in
    *$'\n'"$1"$'\n'*) ;;
    *) _G_REASONS+="$1"$'\n' ;;
  esac
}

# _guard_find_command
#   Over _G_W (the words of one simple command), skip variable assignments and
#   wrappers (sudo, env, nohup, bash -c, ...) and set _G_C to the index of the
#   word that names the program, or -1. GIT_AUTHOR_EMAIL / GIT_COMMITTER_EMAIL
#   assignments are collected in _G_ENV_EMAILS (newline separated).
_guard_find_command() {
  local i=0 n=${#_G_W[@]} w base saw_c
  _G_C=-1
  _G_ENV_EMAILS=""
  while (( i < n )); do
    w="${_G_W[i]}"
    if _guard_is_assignment "$w"; then
      case "${w%%=*}" in
        GIT_AUTHOR_EMAIL) _G_ENV_EMAILS+="${w:17}"$'\n' ;;
        GIT_COMMITTER_EMAIL) _G_ENV_EMAILS+="${w:20}"$'\n' ;;
      esac
      i=$(( i + 1 ))
      continue
    fi
    _guard_base "$w"
    base="$_G_BASE"
    case "$base" in
      sudo|doas)
        i=$(( i + 1 ))
        while (( i < n )); do
          case "${_G_W[i]}" in
            --) i=$(( i + 1 )); break ;;
            -u|-g|-h|-p|-C|-D|-U|-r|-t|-T|--user|--group|--host|--prompt) i=$(( i + 2 )) ;;
            -*) i=$(( i + 1 )) ;;
            *) break ;;
          esac
        done
        ;;
      env)
        i=$(( i + 1 ))
        while (( i < n )); do
          w="${_G_W[i]}"
          case "$w" in
            -u|-C|--unset|--chdir) i=$(( i + 2 )) ;;
            -*) i=$(( i + 1 )) ;;
            *) if _guard_is_assignment "$w"; then
                 case "${w%%=*}" in
                   GIT_AUTHOR_EMAIL) _G_ENV_EMAILS+="${w:17}"$'\n' ;;
                   GIT_COMMITTER_EMAIL) _G_ENV_EMAILS+="${w:20}"$'\n' ;;
                 esac
                 i=$(( i + 1 ))
               else
                 break
               fi ;;
          esac
        done
        ;;
      command|builtin)
        # `command -v X` looks X up; it does not run it.
        case "${_G_W[i+1]:-}" in -v|-V) return 0 ;; esac
        i=$(( i + 1 ))
        while (( i < n )) && [[ "${_G_W[i]}" == -* ]]; do i=$(( i + 1 )); done
        ;;
      exec|nohup|time|caffeinate|eval|watch|stdbuf|unbuffer)
        i=$(( i + 1 ))
        while (( i < n )); do
          case "${_G_W[i]}" in
            -a|-n|-w|-t|-s) i=$(( i + 2 )) ;;
            -*) i=$(( i + 1 )) ;;
            *) break ;;
          esac
        done
        ;;
      nice|ionice)
        i=$(( i + 1 ))
        while (( i < n )); do
          case "${_G_W[i]}" in
            -n|-c|-p) i=$(( i + 2 )) ;;
            -*) i=$(( i + 1 )) ;;
            *) break ;;
          esac
        done
        ;;
      timeout|gtimeout)
        i=$(( i + 1 ))
        while (( i < n )); do
          case "${_G_W[i]}" in
            -s|-k|--signal|--kill-after) i=$(( i + 2 )) ;;
            -*) i=$(( i + 1 )) ;;
            *) break ;;
          esac
        done
        i=$(( i + 1 ))   # the duration
        ;;
      xargs)
        i=$(( i + 1 ))
        while (( i < n )); do
          case "${_G_W[i]}" in
            -I|-n|-P|-L|-s|-d|-E|-a) i=$(( i + 2 )) ;;
            -*) i=$(( i + 1 )) ;;
            *) break ;;
          esac
        done
        ;;
      bash|sh|zsh|dash|ksh|fish)
        saw_c=0
        i=$(( i + 1 ))
        while (( i < n )) && [[ "${_G_W[i]}" == -* ]]; do
          case "${_G_W[i]}" in
            --*) ;;
            -*c*) saw_c=1 ;;
          esac
          i=$(( i + 1 ))
        done
        if (( !saw_c )); then
          # `bash script.sh`: the program is the shell itself.
          _G_C=$(( i - 1 ))
          while (( _G_C > 0 )) && [[ "${_G_W[_G_C]}" == -* ]]; do _G_C=$(( _G_C - 1 )); done
          return 0
        fi
        ;;
      *)
        _G_C=$i
        return 0
        ;;
    esac
  done
}

# _guard_git_sub
#   For a git command at _G_C: skip git's global options and set _G_S to the
#   index of the subcommand (or -1) and _G_GIT_EMAIL to a `-c user.email=` value.
_guard_git_sub() {
  local i=$(( _G_C + 1 )) n=${#_G_W[@]} w
  _G_S=-1
  _G_GIT_EMAIL=""
  _G_GIT_EMAIL_SET=0
  while (( i < n )); do
    w="${_G_W[i]}"
    case "$w" in
      -c)
        w="${_G_W[i+1]:-}"
        if [[ "$w" == user.email=* ]]; then
          _G_GIT_EMAIL="${w:11}"
          _G_GIT_EMAIL_SET=1
        fi
        i=$(( i + 2 ))
        ;;
      -C|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--exec-path) i=$(( i + 2 )) ;;
      -*) i=$(( i + 1 )) ;;
      *) _G_S=$i; return 0 ;;
    esac
  done
}

_rule_admin_merge() {
  local i=$(( _G_C + 1 )) n=${#_G_W[@]} w admin=0 first="" second=""
  while (( i < n )); do
    w="${_G_W[i]}"
    case "$w" in
      -R|--repo) i=$(( i + 1 )) ;;
      --admin|--admin=*) admin=1 ;;
      -*) ;;
      *) if [[ -z "$first" ]]; then first="$w"; elif [[ -z "$second" ]]; then second="$w"; fi ;;
    esac
    i=$(( i + 1 ))
  done
  if (( admin )) && [[ "$first" == pr && "$second" == merge ]]; then
    _guard_add "admin-merge: \`gh pr merge --admin\` bypasses the ruleset and the merge queue; merge through the queue instead"
  fi
}

_rule_bare_stash() {
  local i n=${#_G_W[@]} w action="" named=0 rest=0
  (( _G_S >= 0 )) || return 0
  [[ "${_G_W[_G_S]}" == stash ]] || return 0
  i=$(( _G_S + 1 ))
  while (( i < n )); do
    w="${_G_W[i]}"
    case "$w" in
      -m|--message) named=1; i=$(( i + 1 )) ;;
      -m?*|--message=*) named=1 ;;
      -*) ;;
      *) if [[ -z "$action" ]]; then action="$w"; else rest=1; fi ;;
    esac
    i=$(( i + 1 ))
  done
  case "$action" in
    ""|push) (( named )) && return 0 ;;
    save) (( named || rest )) && return 0 ;;
    *) return 0 ;;
  esac
  _guard_add "bare-stash: an unnamed \`git stash\` is easy to lose or pop in the wrong place; use \`git stash push -m <message>\`"
}

_rule_pkill_killall() {
  case "$1" in
    pkill|killall) _guard_add "pkill-killall: \`pkill\`/\`killall\` match by name and can kill other sessions' processes; kill a PID you have checked" ;;
  esac
}

_guard_is_chrome_name() {
  case "$1" in
    chrome|chromium|chromium-browser|google-chrome|google-chrome-stable|google-chrome-beta|google-chrome-unstable|google-chrome-canary|chrome-canary) return 0 ;;
  esac
  return 1
}

# A short word naming a Chrome or Chromium app bundle or app name.
_guard_word_is_chrome() {
  (( ${#1} <= GUARD_WORD_MAX )) || return 1
  case "$1" in
    *chrome*|*chromium*) return 0 ;;
  esac
  return 1
}

_rule_headful_chrome() {
  local base="$1" i n=${#_G_W[@]} w launch=0
  if _guard_is_chrome_name "$base"; then
    launch=1
  elif [[ "${_G_W[_G_C]}" == */Applications/* || "${_G_W[_G_C]}" == /Applications* ]]; then
    # "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" is split
    # at its spaces; look at the next few words for the bundle.
    i=$_G_C
    while (( i < n && i <= _G_C + 3 )); do
      w="${_G_W[i]}"
      if (( ${#w} <= GUARD_WORD_MAX )) && [[ "$w" == *.app/Contents/MacOS/* ]] && _guard_word_is_chrome "$w"; then
        launch=1
        break
      fi
      i=$(( i + 1 ))
    done
  elif [[ "$base" == open ]]; then
    i=$(( _G_C + 1 ))
    while (( i < n )); do
      w="${_G_W[i]}"
      case "$w" in
        --args) break ;;
        -a|-b)
          # The app name may have been split at a space: "Google Chrome".
          if _guard_word_is_chrome "${_G_W[i+1]:-}" || _guard_word_is_chrome "${_G_W[i+2]:-}"; then launch=1; fi
          ;;
        *.app) _guard_word_is_chrome "$w" && launch=1 ;;
      esac
      i=$(( i + 1 ))
    done
  fi
  (( launch )) || return 0
  i=$(( _G_C + 1 ))
  while (( i < n )); do
    case "${_G_W[i]}" in
      --headless|--headless=*) return 0 ;;
    esac
    i=$(( i + 1 ))
  done
  _guard_add "headful-chrome: launch Chrome/Chromium with \`--headless\`; a visible browser takes over the maintainer's screen and profile"
}

# _rule_commit_identity <configured-email> <expected-email>
_rule_commit_identity() {
  local have="$1" want="$2" email
  (( _G_S >= 0 )) || return 0
  [[ "${_G_W[_G_S]}" == commit ]] || return 0
  if [[ -z "$want" ]]; then
    _guard_add "commit-identity: MAINTAINER_GIT_EMAIL is not set, so the commit identity cannot be checked"
    return 0
  fi
  (( _G_GIT_EMAIL_SET )) && have="$_G_GIT_EMAIL"
  if [[ "$have" != "$want" ]]; then
    _guard_add "commit-identity: git would commit as '${have:-<no user.email>}', not the maintainer identity in MAINTAINER_GIT_EMAIL"
  fi
  while IFS= read -r email; do
    [[ -n "$email" && "$email" != "$want" ]] || continue
    _guard_add "commit-identity: the command sets a commit email '${email}' that is not the maintainer identity in MAINTAINER_GIT_EMAIL"
  done <<<"$_G_ENV_EMAILS"
}

# _guard_segment <simple-command> <configured-email> <expected-email>
#   _G_ANSI is 1 while the command uses $'...' and that has not been reported.
_guard_segment() {
  local seg="$1" have="$2" want="$3" k=0 n word base
  local -a words
  # Unquoted on purpose: split at IFS whitespace, with globbing off (set -f in
  # guard_decide). Cheaper than `read -a <<<`, which writes a here-string.
  # shellcheck disable=SC2206
  words=($seg)
  n=${#words[@]}
  (( n > 0 )) || return 0
  # A word starting with # begins a comment.
  while (( k < n )); do
    [[ "${words[k]}" == \#* ]] && break
    k=$(( k + 1 ))
  done
  (( k > 0 )) || return 0
  _G_W=("${words[@]:0:k}")
  _guard_find_command
  (( _G_C >= 0 && _G_C < ${#_G_W[@]} )) || return 0
  word="${_G_W[_G_C]}"
  _guard_base "$word"
  base="$_G_BASE"

  if (( _G_ANSI )); then
    case "$base" in
      git|gh|pkill|killall|open) _G_ANSI=2 ;;
      *) if [[ "$word" == \$* ]] || _guard_is_chrome_name "$base"; then _G_ANSI=2; fi ;;
    esac
    if (( _G_ANSI == 2 )); then
      _guard_add "ansi-c-quoting: the command uses \$'...' quoting, which this guard does not decode"
      _G_ANSI=0
    fi
  fi

  case "$base" in
    gh) _rule_admin_merge ;;
    git)
      _guard_git_sub
      _rule_bare_stash
      _rule_commit_identity "$have" "$want"
      ;;
    *)
      _rule_pkill_killall "$base"
      _rule_headful_chrome "$base"
      ;;
  esac
}

# guard_decide <command> <configured-email> <expected-email>
#   Pure: print one "rule-id: reason" line per rule the command breaks, and
#   nothing when it breaks none. <configured-email> is what `git config
#   user.email` returns where the command runs. Program names and emails compare
#   case-insensitively (macOS file systems are case-insensitive). Runs in a
#   subshell so nocasematch and the scratch globals never leak.
guard_decide() (
  local cmd="$1" have="$2" want="$3" seg max="${GUARD_MAX_BYTES:-$GUARD_MAX_BYTES_DEFAULT}"
  shopt -s nocasematch
  set -f
  IFS=$' \t\n'
  _G_REASONS=""
  if (( ${#cmd} > max )); then
    printf 'too-long: the command is over %s bytes, too long for this guard to check\n' "$max"
    return 0
  fi
  _G_ANSI=0
  [[ "$cmd" == *"\$'"* ]] && _G_ANSI=1
  while IFS= read -r seg; do
    # Every rule needs one of these in the simple command, so the rest are
    # skipped without being split into words (one linear match each).
    case "$seg" in
      *gh*|*git*|*kill*|*chrom*|*open*) ;;
      *\$*) (( _G_ANSI )) || continue ;;
      *) continue ;;
    esac
    _guard_segment "$seg" "$have" "$want"
  done < <(_guard_segments "$cmd")
  printf '%s' "$_G_REASONS"
)

main() {
  local input tool cwd cmd have="" reasons
  trap 'echo "maintainer-guard: internal error; failing closed" >&2; exit 2' ERR
  command -v jq >/dev/null 2>&1 || { echo "maintainer-guard: jq is required" >&2; exit 2; }
  input="$(cat)"
  if ! tool="$(jq -er 'if type == "object" then (.tool_name // "") else error("not an object") end' <<<"$input" 2>/dev/null)"; then
    echo "maintainer-guard: hook input is not a JSON object" >&2
    exit 2
  fi
  [[ "$tool" == Bash ]] || exit 0
  cmd="$(jq -r '.tool_input.command // "" | tostring' <<<"$input")"
  cwd="$(jq -r '.cwd // "" | tostring' <<<"$input")"
  case "$cmd" in
    *[Cc][Oo][Mm][Mm][Ii][Tt]*)
      have="$(git -C "${cwd:-.}" config user.email 2>/dev/null || true)" ;;
  esac
  reasons="$(guard_decide "$cmd" "$have" "${MAINTAINER_GIT_EMAIL:-}")"
  [[ -n "$reasons" ]] || exit 0
  jq -n --arg r "$reasons" '{
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "ask",
      permissionDecisionReason: ("maintainer guard (not a security boundary): "
        + ($r | split("\n") | map(select(length > 0)) | join("; ")))
    }
  }'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
