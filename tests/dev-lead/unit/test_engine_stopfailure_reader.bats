#!/usr/bin/env bats
# Unit tests for engine.sh — the StopFailure record as a second rate-limit source (#2934).
#
# The #2818 hook appends a JSONL record to the file named by ENGINE_STOPFAILURE_LOG
# when a Claude session dies of a rate limit or an overload. _claude_chain_invoke
# points that variable at a fresh file for every hop, reads it when the hop failed,
# and logs which source (structured, regex or both) made the hop rate-limited. The
# regex still decides alone when the file holds no valid record.
#
# Run: scripts/test-local.sh tests/dev-lead/unit/test_engine_stopfailure_reader.bats

bats_require_minimum_version 1.5.0

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
STUB_ENGINES_DIR="$SCRIPT_DIR/tests/dev-lead/fixtures/engines"

RECORD='{"event":"StopFailure","error":"rate_limit","ts":"2026-12-26T00:00:00Z","session_id":"s1"}'

setup() {
  export GITHUB_ENV="$BATS_TEST_TMPDIR/github_env"
  export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github_output"
  : > "$GITHUB_ENV"
  : > "$GITHUB_OUTPUT"
  export DEV_LEAD_SIDECAR_DIR="$BATS_TEST_TMPDIR"
  export DEV_LEAD_DRY_RUN=false
  unset ENGINE_CLAUDE_HOOKS_FILE ENGINE_USAGE_JSON ENGINE_STOPFAILURE_LOG
  unset ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN PR_REVIEW_MODEL_USER
  export TOKEN_LOG_FILE="$BATS_TEST_TMPDIR/tokens.jsonl"
  export CLAUDE_CHAIN_HOP_LOG="$BATS_TEST_TMPDIR/hops.log"

  # Each stub call notes its record path and the file's size at start, runs the
  # test's ON_HOP snippet (which plays the hook), then acts as the shared stub.
  STUB_BIN_DIR="$BATS_TEST_TMPDIR/bin"
  export SF_SEEN="$BATS_TEST_TMPDIR/sf-seen" ON_HOP=":"
  : > "$SF_SEEN"
  mkdir -p "$STUB_BIN_DIR"
  cp "$STUB_ENGINES_DIR/stub-claude" "$STUB_BIN_DIR/claude.fixture"
  cat > "$STUB_BIN_DIR/claude" <<'STUB'
#!/usr/bin/env bash
sf="${ENGINE_STOPFAILURE_LOG:-}"
size=missing
[ -f "$sf" ] && size="$(wc -c < "$sf" | tr -d ' ')"
printf '%s %s\n' "${sf:-unset}" "$size" >> "$SF_SEEN"
hop="$(wc -l < "$SF_SEEN" | tr -d ' ')"
eval "$ON_HOP"
exec "$0.fixture" "$@"
STUB
  chmod +x "$STUB_BIN_DIR"/*
  export PATH="$STUB_BIN_DIR:$PATH" RECORD

  TEST_PROMPT="$BATS_TEST_TMPDIR/prompt"
  echo "test prompt content" > "$TEST_PROMPT"

  export STUB_ENGINE_EXIT_BY_MODEL="claude-a=1|claude-b=0"
  export STUB_ENGINE_RESPONSE_BY_MODEL="claude-a=something broke|claude-b=ok from b"

  export REVIEW_ENGINE=claude
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/scripts/engine.sh"
}

_chain() { _claude_chain_invoke "$1" "$TEST_PROMPT" 30; }

# No file named in SF_SEEN is still on disk.
_assert_records_removed() {
  local path _size
  while read -r path _size; do
    [ ! -e "$path" ] || return 1
  done < "$SF_SEEN"
}

@test "record present, no regex hit → rate-limited, source=structured, next hop tried" {
  export ON_HOP='[ "$hop" -ne 1 ] || printf "%s\n" "$RECORD" >> "$sf"'
  run _chain "claude-a,claude-b"
  [ "$status" -eq 0 ]
  [[ "$output" == *"claude-a throttled"* ]]
  [[ "$output" == *"ok from b"* ]]
  grep -q "model=claude-a rc=1 class=rate_limit source=structured$" "$CLAUDE_CHAIN_HOP_LOG"
}

@test "a structured hit on the last hop → exit 2, the cross-provider signal" {
  export ON_HOP='printf "%s\n" "$RECORD" >> "$sf"'
  run _chain "claude-a"
  [ "$status" -eq 2 ]
}

@test "run_writer returns 2 on a structured-only hit, so the breaker sees it" {
  export ON_HOP='printf "%s\n" "$RECORD" >> "$sf"'
  run run_writer "$TEST_PROMPT" claude-a
  [ "$status" -eq 2 ]
}

@test "a server_error record (529 overload) counts when no HTTP status shows" {
  export ON_HOP='printf "%s\n" "${RECORD/rate_limit/server_error}" >> "$sf"'
  run _chain "claude-a"
  [ "$status" -eq 2 ]
  grep -q "model=claude-a rc=1 class=rate_limit source=structured$" "$CLAUDE_CHAIN_HOP_LOG"
}

@test "a server_error record does not turn an explicit HTTP 500 into a rate limit" {
  export STUB_CLAUDE_ERROR_STATUS_BY_MODEL="claude-a=500"
  export ON_HOP='printf "%s\n" "${RECORD/rate_limit/server_error}" >> "$sf"'
  run _chain "claude-a"
  [ "$status" -ne 0 ]
  [ "$status" -ne 2 ]
  grep -q "model=claude-a rc=1 class=server_error$" "$CLAUDE_CHAIN_HOP_LOG"
  run ! grep -q "model=claude-a .*source=" "$CLAUDE_CHAIN_HOP_LOG"
}

@test "a server_error record over an explicit HTTP 529 → source=both" {
  export STUB_CLAUDE_ERROR_STATUS_BY_MODEL="claude-a=529"
  export ON_HOP='printf "%s\n" "${RECORD/rate_limit/server_error}" >> "$sf"'
  run _chain "claude-a"
  [ "$status" -eq 2 ]
  grep -q "model=claude-a rc=1 class=rate_limit source=both$" "$CLAUDE_CHAIN_HOP_LOG"
}

@test "a rate_limit record still counts over an explicit HTTP 500" {
  export STUB_CLAUDE_ERROR_STATUS_BY_MODEL="claude-a=500"
  export ON_HOP='printf "%s\n" "$RECORD" >> "$sf"'
  run _chain "claude-a"
  [ "$status" -eq 2 ]
  grep -q "model=claude-a rc=1 class=rate_limit source=structured$" "$CLAUDE_CHAIN_HOP_LOG"
}

@test "a timeout keeps precedence over a record" {
  export STUB_ENGINE_EXIT_BY_MODEL="claude-a=124"
  export ON_HOP='printf "%s\n" "$RECORD" >> "$sf"'
  run _chain "claude-a"
  [ "$status" -ne 2 ]
  run ! grep -q "source=" "$CLAUDE_CHAIN_HOP_LOG"
}

@test "no record, regex hit → source=regex" {
  export STUB_ENGINE_RESPONSE_BY_MODEL="claude-a=You've hit your limit"
  run _chain "claude-a"
  [ "$status" -eq 2 ]
  grep -q "class=rate_limit source=regex$" "$CLAUDE_CHAIN_HOP_LOG"
}

@test "record and regex hit → source=both" {
  export STUB_ENGINE_RESPONSE_BY_MODEL="claude-a=You've hit your limit"
  export ON_HOP='printf "%s\n" "$RECORD" >> "$sf"'
  run _chain "claude-a"
  [ "$status" -eq 2 ]
  grep -q "class=rate_limit source=both$" "$CLAUDE_CHAIN_HOP_LOG"
}

@test "neither → not rate-limited, no source, the failure propagates" {
  run _chain "claude-a,claude-b"
  [ "$status" -eq 1 ]
  grep -q "model=claude-a rc=1 class=error$" "$CLAUDE_CHAIN_HOP_LOG"
  run ! grep -q "source=" "$CLAUDE_CHAIN_HOP_LOG"
  [ "$(wc -l < "$SF_SEEN")" -eq 1 ]
}

@test "malformed content and other error types are ignored; the regex still decides" {
  local content
  for content in 'not json' '{"event":"StopFailure","error":' '"rate_limit"' '["rate_limit"]' 'null' \
    '{"event":"StopFailure","error":{"type":"rate_limit"}}' '{"error":"rate_limit"}' \
    '{"event":"StopFailure","error":"billing_error"}'; do
    export CONTENT="$content" ON_HOP='printf "%s\n" "$CONTENT" >> "$sf"'
    : > "$CLAUDE_CHAIN_HOP_LOG"
    export STUB_ENGINE_RESPONSE_BY_MODEL="claude-a=something broke"
    run _chain "claude-a"
    [ "$status" -eq 1 ] || { echo "content: $content"; false; }
    export STUB_ENGINE_RESPONSE_BY_MODEL="claude-a=You've hit your limit"
    run _chain "claude-a"
    [ "$status" -eq 2 ]
    grep -q "source=regex$" "$CLAUDE_CHAIN_HOP_LOG"
  done
}

@test "a malformed line does not hide a valid record in the same file" {
  export ON_HOP='printf "%s\n" "{broken" "$RECORD" "trailing" >> "$sf"'
  run _chain "claude-a"
  [ "$status" -eq 2 ]
}

@test "an unreadable, deleted or replaced record file is ignored without failing the hop" {
  [ "$(id -u)" -ne 0 ] || skip "root can read every file"
  local action
  for action in 'printf "%s\n" "$RECORD" >> "$sf"; chmod 000 "$sf"' 'rm -f "$sf"' \
    'rm -f "$sf"; mkfifo "$sf"'; do
    export ON_HOP="$action"
    run _chain "claude-a"
    [ "$status" -eq 1 ] || { echo "action: $action"; false; }
    [[ "$output" == *"something broke"* ]]
    [[ "$output" != *"ermission denied"* ]]
  done
  _assert_records_removed
}

@test "a record path replaced by a directory does not abort a set -e caller" {
  export ON_HOP='rm -f "$sf"; mkdir "$sf"'
  # Not under `run` or `||`: errexit has to be live inside the function.
  set -e
  _chain "claude-b" > "$BATS_TEST_TMPDIR/out"
  grep -q "ok from b" "$BATS_TEST_TMPDIR/out"
  rmdir "$(cut -d' ' -f1 "$SF_SEEN")"
}

@test "a record left by a hop that succeeded changes nothing" {
  export ON_HOP='printf "%s\n" "$RECORD" >> "$sf"'
  run _chain "claude-b"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok from b"* ]]
  [ ! -s "$CLAUDE_CHAIN_HOP_LOG" ]
  _assert_records_removed
}

@test "every hop gets its own empty file, and a record does not leak into the next hop" {
  export STUB_ENGINE_EXIT_BY_MODEL="claude-a=1|claude-b=1"
  export ON_HOP='[ "$hop" -ne 1 ] || printf "%s\n" "$RECORD" >> "$sf"'
  run _chain "claude-a,claude-b"
  # Hop 2 left no record, so its own failure is what the chain reports.
  [ "$status" -eq 1 ]
  grep -q "model=claude-b rc=1 class=error$" "$CLAUDE_CHAIN_HOP_LOG"
  [ "$(wc -l < "$SF_SEEN")" -eq 2 ]
  [ "$(cut -d' ' -f1 "$SF_SEEN" | sort -u | wc -l)" -eq 2 ]
  [ "$(cut -d' ' -f2 "$SF_SEEN" | sort -u)" = "0" ]
  _assert_records_removed
}

@test "the OAuth retry of a hop gets its own file too" {
  export ANTHROPIC_API_KEY=dummy-key CLAUDE_CODE_OAUTH_TOKEN=dummy-token
  export CLAUDE_API_KEY_EXHAUSTED_FILE="$BATS_TEST_TMPDIR/spent"
  export STUB_CLAUDE_API_KEY_EXIT=1 STUB_CLAUDE_API_KEY_RESPONSE="Credit balance is too low"
  export ON_HOP='[ "$hop" -ne 1 ] || printf "%s\n" "$RECORD" >> "$sf"'
  run _chain "claude-a"
  [ "$status" -eq 1 ]
  [ "$(cut -d' ' -f1 "$SF_SEEN" | sort -u | wc -l)" -eq 2 ]
  [ "$(cut -d' ' -f2 "$SF_SEEN" | sort -u)" = "0" ]
  _assert_records_removed
}

@test "the caller's ENGINE_STOPFAILURE_LOG is neither used nor changed" {
  export ENGINE_STOPFAILURE_LOG="$BATS_TEST_TMPDIR/outer"
  printf '%s\n' "$RECORD" > "$ENGINE_STOPFAILURE_LOG"
  local rc=0
  _chain "claude-a" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 1 ]
  [ "$ENGINE_STOPFAILURE_LOG" = "$BATS_TEST_TMPDIR/outer" ]
  [ -s "$ENGINE_STOPFAILURE_LOG" ]
  run ! grep -q "outer" "$SF_SEEN"
}

@test "passthrough: a record still gives exit 2 and is logged as structured" {
  # The two capture files fail; the record file (third mktemp) is made.
  export MK_COUNT="$BATS_TEST_TMPDIR/mk"
  : > "$MK_COUNT"
  mktemp() {
    echo x >> "$MK_COUNT"
    [ "$(wc -l < "$MK_COUNT")" -ge 3 ] || return 1
    command mktemp "$@"
  }
  export ON_HOP='printf "%s\n" "$RECORD" >> "$sf"'
  run _chain "claude-a"
  [ "$status" -eq 2 ]
  grep -q "model=claude-a rc=1 class=rate_limit source=structured$" "$CLAUDE_CHAIN_HOP_LOG"
}

@test "the source file gets one line per rate-limited hop, passthrough included (#3114)" {
  export ENGINE_RATE_LIMIT_SOURCE_FILE="$BATS_TEST_TMPDIR/rl-source"
  unset CLAUDE_CHAIN_HOP_LOG RUNNER_TEMP  # it does not depend on the hop log
  export ON_HOP=':'
  run _chain "claude-a"
  [ ! -e "$ENGINE_RATE_LIMIT_SOURCE_FILE" ]
  export ON_HOP='printf "%s\n" "$RECORD" >> "$sf"'
  run _chain "claude-a"
  [ "$(cat "$ENGINE_RATE_LIMIT_SOURCE_FILE")" = "structured" ]
  export STUB_ENGINE_RESPONSE_BY_MODEL="claude-a=rate limit exceeded"
  run _chain "claude-a"
  export ON_HOP=':'
  run _chain "claude-a"
  [ "$(cat "$ENGINE_RATE_LIMIT_SOURCE_FILE")" = "$(printf 'structured\nboth\nregex')" ]
  : > "$ENGINE_RATE_LIMIT_SOURCE_FILE"
  export MK_COUNT="$BATS_TEST_TMPDIR/mk"
  : > "$MK_COUNT"
  mktemp() {
    echo x >> "$MK_COUNT"
    [ "$(wc -l < "$MK_COUNT")" -ge 3 ] || return 1
    command mktemp "$@"
  }
  export ON_HOP='printf "%s\n" "$RECORD" >> "$sf"'
  run _chain "claude-a"
  [ "$(cat "$ENGINE_RATE_LIMIT_SOURCE_FILE")" = "structured" ]
}

@test "an unwritable source file changes nothing and prints nothing (#3114)" {
  export ENGINE_RATE_LIMIT_SOURCE_FILE="$BATS_TEST_TMPDIR/no-such-dir/f"
  export ON_HOP='printf "%s\n" "$RECORD" >> "$sf"'
  run _chain "claude-a"
  [ "$status" -eq 2 ]
  [[ "$output" != *"no-such-dir"* ]]
}

@test "passthrough: a server_error record alone does not count" {
  export MK_COUNT="$BATS_TEST_TMPDIR/mk"
  : > "$MK_COUNT"
  mktemp() {
    echo x >> "$MK_COUNT"
    [ "$(wc -l < "$MK_COUNT")" -ge 3 ] || return 1
    command mktemp "$@"
  }
  export ON_HOP='printf "%s\n" "${RECORD/rate_limit/server_error}" >> "$sf"'
  run _chain "claude-a"
  [ "$status" -eq 1 ]
  run ! grep -q "source=" "$CLAUDE_CHAIN_HOP_LOG"
}

@test "the API-key retry line carries no source (it is not a rate-limit decision)" {
  export ANTHROPIC_API_KEY=dummy-key CLAUDE_CODE_OAUTH_TOKEN=dummy-token
  export CLAUDE_API_KEY_EXHAUSTED_FILE="$BATS_TEST_TMPDIR/spent"
  export STUB_CLAUDE_API_KEY_EXIT=1 STUB_CLAUDE_API_KEY_RESPONSE="Credit balance is too low"
  export ON_HOP='[ "$hop" -ne 1 ] || printf "%s\n" "$RECORD" >> "$sf"'
  run _chain "claude-a"
  grep -q "class=api_key_unusable$" "$CLAUDE_CHAIN_HOP_LOG"
}

@test "no temp file can be made → the variable is empty and the hop still runs" {
  mktemp() { return 1; }
  run _chain "claude-b"
  [ "$status" -eq 0 ]
  [ "$(cat "$SF_SEEN")" = "unset missing" ]
}

@test "contract: the record the real #2818 hook writes is accepted" {
  export HOOK="$SCRIPT_DIR/scripts/hooks/sensors/stop-failure.sh"
  export ON_HOP='printf "%s" "{\"hook_event_name\":\"StopFailure\",\"session_id\":\"s\",\"error\":\"rate_limit\"}" | "$HOOK"'
  run _chain "claude-a"
  [ "$status" -eq 2 ]
  grep -q "source=structured$" "$CLAUDE_CHAIN_HOP_LOG"
}
