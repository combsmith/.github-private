#!/usr/bin/env bats
# Issue #2117 — engine side of a triage refusal. The Claude CLI reports a
# safety-classifier refusal in its --output-format json envelope as
# stop_reason "refusal", with is_error true and exit code 1 (observed on CLI
# 2.1.358); the exit-0 shape is covered too. run_triage must surface the stop
# reason and record it, without moving to another chain model and without
# changing what it prints or returns.

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"

setup() {
  command -v jq >/dev/null 2>&1 || skip "jq required"
  export DEV_LEAD_SIDECAR_DIR="$BATS_TEST_TMPDIR"
  unset ENGINE_USAGE_JSON CLAUDE_CHAIN_HOP_LOG RUNNER_TEMP ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN
  export CLAUDE_TRIAGE_MODEL_CHAIN="claude-first,claude-second"
  export TOKEN_LOG_FILE="$BATS_TEST_TMPDIR/tokens.jsonl"
  export ENGINE_STOP_REASON_FILE="$BATS_TEST_TMPDIR/stop-reason"
  export CALLS="$BATS_TEST_TMPDIR/calls"; : > "$CALLS"
  export ENVELOPE="$BATS_TEST_TMPDIR/envelope.json"
  PROMPT="$BATS_TEST_TMPDIR/prompt"; echo "triage this" > "$PROMPT"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/claude" <<'CEOF'
#!/bin/bash
while [ "$#" -gt 0 ]; do [ "$1" = "--model" ] && echo "$2" >> "$CALLS"; shift; done
cat "$ENVELOPE"
exit "${CLAUDE_EXIT:-0}"
CEOF
  chmod +x "$BATS_TEST_TMPDIR/bin/claude"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  export REVIEW_ENGINE=claude
  source "$SCRIPT_DIR/scripts/engine.sh"
}

envelope() { # <stop_reason> <is_error> <result>
  jq -cn --arg s "$1" --argjson e "$2" --arg r "$3" \
    '{type:"result",subtype:"success",is_error:$e,api_error_status:null,stop_reason:$s,result:$r,
      usage:{input_tokens:1200,cache_read_input_tokens:30,cache_creation_input_tokens:40,output_tokens:6}}' > "$ENVELOPE"
}

@test "refusal at exit 1: surfaced and recorded, no second chain model, rc and stdout unchanged" {
  envelope refusal true "API Error: Haiku 5.5 can't help with this."
  export CLAUDE_EXIT=1
  run run_triage "$PROMPT"
  [ "$status" -eq 1 ]
  [ "$output" = "$(cat "$ENVELOPE")" ]
  [ "$(cat "$ENGINE_STOP_REASON_FILE")" = "refusal" ]
  [ "$(cat "$CALLS")" = "claude-first" ]
  [ "$(wc -l < "$TOKEN_LOG_FILE")" -eq 1 ]
  [ "$(jq -c '[.tier,.model,.outcome,.input_tokens,.cache_read_tokens,.cache_creation_tokens,.output_tokens]' "$TOKEN_LOG_FILE")" \
    = '["triage","claude-first","refusal",1200,30,40,6]' ]
}

@test "refusal whose text looks like a rate limit is still a refusal, not a chain fallback" {
  envelope refusal true "API Error: can't help with this. Message ID: msg_a429b"
  export CLAUDE_EXIT=1
  run run_triage "$PROMPT"
  [ "$status" -eq 1 ]
  [ "$(cat "$CALLS")" = "claude-first" ]
  [ "$(cat "$ENGINE_STOP_REASON_FILE")" = "refusal" ]
}

@test "refusal at exit 0 is surfaced and recorded" {
  envelope refusal false "I can't help with that."
  run run_triage "$PROMPT"
  [ "$status" -eq 0 ]
  [ "$output" = "I can't help with that." ]
  [ "$(cat "$ENGINE_STOP_REASON_FILE")" = "refusal" ]
  [ "$(jq -r .outcome "$TOKEN_LOG_FILE")" = "refusal" ]
}

@test "normal verdict: output unchanged, no outcome field on the record" {
  envelope end_turn false '{"escalate":false}'
  run run_triage "$PROMPT"
  [ "$status" -eq 0 ]
  [ "$output" = '{"escalate":false}' ]
  [ "$(cat "$ENGINE_STOP_REASON_FILE")" = "end_turn" ]
  [ "$(jq 'has("outcome")' "$TOKEN_LOG_FILE")" = "false" ]
}

@test "a verdict that only talks about a refusal is not one" {
  envelope end_turn false '{"escalate":false,"summary":"handles stop_reason: refusal"}'
  run run_triage "$PROMPT"
  [ "$(cat "$ENGINE_STOP_REASON_FILE")" = "end_turn" ]
  [ "$(jq 'has("outcome")' "$TOKEN_LOG_FILE")" = "false" ]
}

@test "a throttled hop still falls through the chain and records no refusal" {
  envelope end_turn true "You've hit your limit"
  export CLAUDE_EXIT=1
  run run_triage "$PROMPT"
  [ "$status" -eq 2 ]
  [ "$(wc -l < "$CALLS")" -eq 2 ]
  ! grep -q refusal "$ENGINE_STOP_REASON_FILE" || false
  # An unparsed limit message may log its own rate_limit_sample record.
  ! grep -q '"tier":"triage"' "$TOKEN_LOG_FILE" || false
}

@test "without ENGINE_STOP_REASON_FILE nothing is written and the refusal is still recorded" {
  unset ENGINE_STOP_REASON_FILE
  envelope refusal true "no"
  export CLAUDE_EXIT=1
  run run_triage "$PROMPT"
  [ "$status" -eq 1 ]
  [ ! -e "$BATS_TEST_TMPDIR/stop-reason" ]
  [ "$(jq -r .outcome "$TOKEN_LOG_FILE")" = "refusal" ]
}
