#!/usr/bin/env bats
# Unit tests for scripts/hooks/sensors/stop-failure.sh (#2818, epic #2812).
#
# The StopFailure sensor is an asynchronous `command` hook (no LLM call). When a Claude
# session dies of a rate limit (429 -> error=rate_limit) or an overload
# (529 -> error=server_error), it appends one JSONL record to the file named by
# ENGINE_STOPFAILURE_LOG. Anything else, or any failure, writes nothing and exits 0.
# StopFailure output is ignored by Claude Code, so the file is the only channel.
#
# Run: scripts/test-local.sh tests/dev-lead/unit/test_stop_failure_hook.bats

bats_require_minimum_version 1.5.0

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
HOOK="$SCRIPT_DIR/scripts/hooks/sensors/stop-failure.sh"
HOOKS_FILE="$SCRIPT_DIR/config/claude-hooks.json"

setup() {
  export ENGINE_STOPFAILURE_LOG="$BATS_TEST_TMPDIR/stopfailure.jsonl"
}

# _input <error> [session_id]
_input() {
  if [[ -n "${2:-}" ]]; then
    jq -nc --arg e "$1" --arg s "$2" '{session_id:$s, hook_event_name:"StopFailure", error:$e}'
  else
    jq -nc --arg e "$1" '{hook_event_name:"StopFailure", error:$e}'
  fi
}

_run_hook() {
  run --separate-stderr bash "$HOOK" <<< "$1"
}

_lines() { [[ -f "$ENGINE_STOPFAILURE_LOG" ]] && wc -l < "$ENGINE_STOPFAILURE_LOG" | tr -d ' ' || echo 0; }

@test "rate_limit: writes one line with event, error, ts and session_id" {
  _run_hook "$(_input rate_limit sess-42)"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(_lines)" -eq 1 ]
  line="$(cat "$ENGINE_STOPFAILURE_LOG")"
  [ "$(jq -r '.event' <<< "$line")" = "StopFailure" ]
  [ "$(jq -r '.error' <<< "$line")" = "rate_limit" ]
  [ "$(jq -r '.session_id' <<< "$line")" = "sess-42" ]
  [[ "$(jq -r '.ts' <<< "$line")" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
  [ "$(jq -r 'keys | sort | join(",")' <<< "$line")" = "error,event,session_id,ts" ]
}

@test "server_error: writes one line" {
  _run_hook "$(_input server_error sess-1)"
  [ "$status" -eq 0 ]
  [ "$(_lines)" -eq 1 ]
  [ "$(jq -r '.error' "$ENGINE_STOPFAILURE_LOG")" = "server_error" ]
  [ "$(jq -r '.event' "$ENGINE_STOPFAILURE_LOG")" = "StopFailure" ]
}

@test "no session_id in the input: the line omits session_id" {
  _run_hook "$(_input rate_limit)"
  [ "$status" -eq 0 ]
  [ "$(_lines)" -eq 1 ]
  [ "$(jq -r 'has("session_id")' "$ENGINE_STOPFAILURE_LOG")" = "false" ]
}

@test "another error type writes nothing" {
  for e in authentication_failed billing_error invalid_request unknown max_output_tokens ""; do
    _run_hook "$(_input "$e" sess-1)"
    [ "$status" -eq 0 ]
  done
  [ ! -e "$ENGINE_STOPFAILURE_LOG" ]
}

@test "error as an object with a type field is read too" {
  _run_hook '{"session_id":"s","error":{"type":"rate_limit"}}'
  [ "$status" -eq 0 ]
  [ "$(_lines)" -eq 1 ]
  [ "$(jq -r '.error' "$ENGINE_STOPFAILURE_LOG")" = "rate_limit" ]
}

@test "env var unset: nothing is written and the exit is 0" {
  local log="$ENGINE_STOPFAILURE_LOG"
  unset ENGINE_STOPFAILURE_LOG
  _run_hook "$(_input rate_limit sess-1)"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$log" ]
}

@test "env var empty: nothing is written and the exit is 0" {
  local log="$ENGINE_STOPFAILURE_LOG"
  ENGINE_STOPFAILURE_LOG="" run --separate-stderr bash "$HOOK" <<< "$(_input rate_limit sess-1)"
  [ "$status" -eq 0 ]
  [ ! -e "$log" ]
}

@test "a NUL byte in stdin is rejected, not stripped into a rate_limit record" {
  printf '{"error":"rate_\0limit"}' > "$BATS_TEST_TMPDIR/in.json"
  run --separate-stderr bash "$HOOK" < "$BATS_TEST_TMPDIR/in.json"
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
  [ ! -e "$ENGINE_STOPFAILURE_LOG" ]
}

@test "an error with a trailing newline is not recorded as rate_limit" {
  printf '{"error":"rate_limit\\n"}' > "$BATS_TEST_TMPDIR/in.json"
  run --separate-stderr bash "$HOOK" < "$BATS_TEST_TMPDIR/in.json"
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
  [ ! -e "$ENGINE_STOPFAILURE_LOG" ]
}

@test "malformed JSON exits 0 with nothing written" {
  for bad in '{"error":"rate_limit"' 'not json at all' '' '["rate_limit"]' '"rate_limit"' \
    '{"error":"rate_limit"} {}' '{"error":"rate_limit"}{"error":"rate_limit"}'; do
    _run_hook "$bad"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
  [ ! -e "$ENGINE_STOPFAILURE_LOG" ]
}

@test "unwritable log exits 0 with nothing written" {
  local log="$BATS_TEST_TMPDIR/missing-dir/stopfailure.jsonl"
  ENGINE_STOPFAILURE_LOG="$log" run --separate-stderr bash "$HOOK" <<< "$(_input rate_limit sess-1)"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$log" ]
  mkdir -p "$BATS_TEST_TMPDIR/ro"
  chmod 0555 "$BATS_TEST_TMPDIR/ro"
  log="$BATS_TEST_TMPDIR/ro/stopfailure.jsonl"
  ENGINE_STOPFAILURE_LOG="$log" run --separate-stderr bash "$HOOK" <<< "$(_input rate_limit sess-1)"
  chmod 0755 "$BATS_TEST_TMPDIR/ro"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$log" ]
}

@test "two occurrences append two lines" {
  _run_hook "$(_input rate_limit sess-1)"
  [ "$status" -eq 0 ]
  _run_hook "$(_input server_error sess-1)"
  [ "$status" -eq 0 ]
  [ "$(_lines)" -eq 2 ]
  [ "$(jq -sr 'map(.error) | join(",")' "$ENGINE_STOPFAILURE_LOG")" = "rate_limit,server_error" ]
}

@test "session_id with quotes and newlines stays valid JSON" {
  _run_hook "$(_input rate_limit $'a"b\nc')"
  [ "$status" -eq 0 ]
  [ "$(_lines)" -eq 1 ]
  [ "$(jq -r '.session_id' "$ENGINE_STOPFAILURE_LOG")" = $'a"b\nc' ]
}

@test "hooks file: parses as JSON and the StopFailure matcher is exactly rate_limit|server_error" {
  jq -e . "$HOOKS_FILE" >/dev/null
  [ "$(jq -r '.hooks.StopFailure | length' "$HOOKS_FILE")" -eq 1 ]
  [ "$(jq -r '.hooks.StopFailure[0].matcher' "$HOOKS_FILE")" = "rate_limit|server_error" ]
  [ "$(jq -r '.hooks.StopFailure[0].hooks[0].type' "$HOOKS_FILE")" = "command" ]
  [ "$(jq -r '.hooks.StopFailure[0].hooks[0].async // false' "$HOOKS_FILE")" = "true" ]
  [ "$(jq -r '.hooks.StopFailure[0].hooks[0].timeout' "$HOOKS_FILE")" = "10" ]
}

@test "hooks file: the existing Stop entry is kept" {
  [[ "$(jq -r '.hooks.Stop[0].hooks[0].command' "$HOOKS_FILE")" == *CLAIM_CORRECTION_HOOK_SCRIPT* ]]
}

@test "hooks file: the StopFailure command runs the script found next to the hooks file" {
  cmd="$(jq -r '.hooks.StopFailure[0].hooks[0].command' "$HOOKS_FILE")"
  ENGINE_CLAUDE_HOOKS_FILE="$HOOKS_FILE" run bash -c "$cmd" <<< "$(_input server_error sess-9)"
  [ "$status" -eq 0 ]
  [ "$(_lines)" -eq 1 ]
  [ "$(jq -r '.session_id' "$ENGINE_STOPFAILURE_LOG")" = "sess-9" ]
}

@test "hooks file: the StopFailure command is a no-op without ENGINE_STOPFAILURE_LOG" {
  cmd="$(jq -r '.hooks.StopFailure[0].hooks[0].command' "$HOOKS_FILE")"
  local log="$ENGINE_STOPFAILURE_LOG"
  unset ENGINE_STOPFAILURE_LOG
  ENGINE_CLAUDE_HOOKS_FILE="$HOOKS_FILE" run bash -c "$cmd" <<< "$(_input rate_limit sess-1)"
  [ "$status" -eq 0 ]
  [ ! -e "$log" ]
}

@test "hooks file: the StopFailure command exits 0 when the hooks file path is unset or the script is missing" {
  cmd="$(jq -r '.hooks.StopFailure[0].hooks[0].command' "$HOOKS_FILE")"
  run env -u ENGINE_CLAUDE_HOOKS_FILE bash -c "$cmd" <<< "$(_input rate_limit sess-1)"
  [ "$status" -eq 0 ]
  ENGINE_CLAUDE_HOOKS_FILE="$BATS_TEST_TMPDIR/nowhere/config/claude-hooks.json" run bash -c "$cmd" <<< "$(_input rate_limit sess-1)"
  [ "$status" -eq 0 ]
  [ ! -e "$ENGINE_STOPFAILURE_LOG" ]
}

@test "sf_should_record: only rate_limit and server_error" {
  # shellcheck source=/dev/null
  source "$HOOK"
  sf_should_record rate_limit
  sf_should_record server_error
  run sf_should_record rate_limit_x
  [ "$status" -ne 0 ]
  run sf_should_record ""
  [ "$status" -ne 0 ]
}
