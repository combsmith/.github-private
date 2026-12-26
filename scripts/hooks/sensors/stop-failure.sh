#!/usr/bin/env bash
# stop-failure.sh — the StopFailure breaker sensor for Claude hops (#2818,
# epic #2812, ADR-0021 option B).
#
# WHAT IT DOES
#   A Claude session that dies of a rate limit or an overload leaves one
#   structured record, so the engine can classify the hop from an event instead
#   of only a regex over captured output. On a StopFailure whose error type is
#   `rate_limit` (a 429) or `server_error` (a 529 overload arrives as this), it
#   appends one JSONL line to the file named by ENGINE_STOPFAILURE_LOG:
#
#     {"event":"StopFailure","error":"<type>","ts":"<UTC ISO-8601>","session_id":"<id>"}
#
#   session_id is present only when the input carries one. Any other error type
#   writes nothing. StopFailure output is ignored by Claude Code, so the file is
#   the only channel.
#
# FAIL-SAFE
#   ENGINE_STOPFAILURE_LOG unset or empty, malformed input, or an unwritable file:
#   exit 0 and write nothing. The hook never blocks the session and runs asynchronously
#   (config/claude-hooks.json), and calls jq three times (validate, extract error type, then record) before append.
#
# WHAT IT IS NOT
#   A helper, never the enforcement boundary (software-factory decision 0041). It
#   adds no required check. The engine reader (#2934) sets ENGINE_STOPFAILURE_LOG
#   per hop and reads the file afterwards; it is the only contract with this
#   script. This script does not read engine.sh, rate-limit-markers.sh or
#   budget-breaker.sh.
#
# INPUT (stdin, Claude Code's StopFailure hook input)
#   session_id, hook_event_name, error (a string; an object's .type is read too).
#
# Testing: tests/dev-lead/unit/test_stop_failure_hook.bats (ADR-0004: the sf_*
# helpers are sourced and tested directly; main runs only when executed).

set -euo pipefail

# sf_should_record <error_type> — 0 for the error types the breaker cares about.
sf_should_record() {
  case "${1:-}" in
    rate_limit | server_error) return 0 ;;
    *) return 1 ;;
  esac
}

# sf_single_object — reads stdin; prints it compacted to one line when it holds
# exactly one JSON object, else nothing (adjacent values such as `{...} {}` are
# rejected). jq reads the raw bytes, so a NUL is never silently dropped first.
sf_single_object() {
  jq -ce -s 'if length == 1 and (.[0] | type) == "object" then .[0] else empty end' 2>/dev/null || true
}

# sf_error_type <input_json> — the error type, or nothing when the input is not a
# JSON object or the error is not exactly an allowed type (checked inside jq, before
# command substitution can strip a trailing newline or NUL).
sf_error_type() {
  printf '%s' "${1:-}" | jq -r '
    if type == "object" then
      (.error | if type == "string" then . elif type == "object" then (.type // "") else "" end)
    else "" end
    | if . == "rate_limit" or . == "server_error" then . else "" end' 2>/dev/null || true
}

# sf_record <error_type> <input_json> — the JSONL line (no trailing newline).
sf_record() {
  local err="$1" input="$2" ts
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '%s' "$input" | jq -c --arg e "$err" --arg ts "$ts" '
    {event:"StopFailure", error:$e, ts:$ts}
    + (if (.session_id | type) == "string" and (.session_id | length) > 0
       then {session_id:.session_id} else {} end)' 2>/dev/null
}

main() {
  local log="${ENGINE_STOPFAILURE_LOG:-}" input err line
  [[ -n "$log" ]] || return 0
  input="$(sf_single_object)"
  [[ -n "$input" ]] || return 0
  err="$(sf_error_type "$input")"
  sf_should_record "$err" || return 0
  line="$(sf_record "$err" "$input")" || return 0
  [[ -n "$line" ]] || return 0
  # One write of one short line with O_APPEND, so concurrent hops do not interleave.
  printf '%s\n' "$line" 2>/dev/null >> "$log" || return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@" || true
  exit 0
fi
