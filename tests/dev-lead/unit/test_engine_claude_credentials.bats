#!/usr/bin/env bats
# Unit tests for engine.sh — the Claude credential order: each hop holds one
# credential, the API key first, and a hop the key cannot pay for (credit spent)
# or that the API refuses (401) is retried on the OAuth token, which then serves
# the rest of the job.

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
ENGINE_SCRIPT="$SCRIPT_DIR/scripts/engine.sh"
STUB_ENGINES_DIR="$SCRIPT_DIR/tests/dev-lead/fixtures/engines"

setup() {
  export GITHUB_ENV="$BATS_TEST_TMPDIR/env"
  export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output"
  export DEV_LEAD_SIDECAR_DIR="$BATS_TEST_TMPDIR"
  unset CLAUDE_TRIAGE_MODEL_CHAIN CLAUDE_DEEP_MODEL_CHAIN CLAUDE_AUDIT_MODEL_CHAIN
  unset CLAUDE_ACTION_MODEL_CHAIN CLAUDE_SINGLE_MODEL_CHAIN TOKEN_LOG_FILE
  unset _CLAUDE_API_KEY_EXHAUSTED RUNNER_TEMP PR_REVIEW_MODEL_USER

  STUB_BIN_DIR="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN_DIR"
  cp "$STUB_ENGINES_DIR/stub-claude" "$STUB_BIN_DIR/claude"
  chmod +x "$STUB_BIN_DIR/claude"
  export PATH="$STUB_BIN_DIR:$PATH"

  TEST_PROMPT="$BATS_TEST_TMPDIR/prompt"
  echo "test prompt content" > "$TEST_PROMPT"
  export STUB_CLAUDE_RECORD_CREDS="$BATS_TEST_TMPDIR/creds"
  export STUB_ENGINE_RECORD_MODELS="$BATS_TEST_TMPDIR/models"
  export CLAUDE_API_KEY_EXHAUSTED_FILE="$BATS_TEST_TMPDIR/cascade/claude-api-key-exhausted"
  export DEV_LEAD_DRY_RUN="false"
  export ANTHROPIC_API_KEY="sk-ant-api03-test"
  export CLAUDE_CODE_OAUTH_TOKEN="sk-ant-oat01-test"
  export REVIEW_ENGINE="claude"
  # shellcheck source=/dev/null
  source "$ENGINE_SCRIPT"
}

teardown() {
  unset STUB_CLAUDE_API_KEY_EXIT STUB_CLAUDE_API_KEY_RESPONSE STUB_CLAUDE_API_KEY_STATUS
  unset STUB_ENGINE_EXIT STUB_ENGINE_RESPONSE STUB_CLAUDE_ERROR_STATUS_BY_MODEL
  unset STUB_ENGINE_EXIT_BY_MODEL STUB_ENGINE_RESPONSE_BY_MODEL CLAUDE_CHAIN_HOP_LOG
  unset ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN _CLAUDE_API_KEY_EXHAUSTED
}

@test "credentials: both set → a hop holds only the API key, never both" {
  run _claude_chain_invoke "claude-sonnet-5-5" "$TEST_PROMPT" 30
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB_CLAUDE_RECORD_CREDS")" = "api_key" ]
  [ ! -f "$CLAUDE_API_KEY_EXHAUSTED_FILE" ]
}

@test "credentials: API key credit spent → same model retried on the OAuth token" {
  export STUB_CLAUDE_API_KEY_EXIT=1
  export STUB_CLAUDE_API_KEY_RESPONSE="Credit balance is too low"
  export STUB_ENGINE_RESPONSE="oauth review"
  run _claude_chain_invoke "claude-sonnet-5-5,claude-opus-5-5" "$TEST_PROMPT" 30
  [ "$status" -eq 0 ]
  [[ "$output" == *"oauth review"* ]]
  [ "$(paste -sd' ' "$STUB_CLAUDE_RECORD_CREDS")" = "api_key oauth" ]
  # The same model, not the next one in the chain.
  [ "$(paste -sd' ' "$STUB_ENGINE_RECORD_MODELS")" = "claude-sonnet-5-5 claude-sonnet-5-5" ]
  [ -f "$CLAUDE_API_KEY_EXHAUSTED_FILE" ]
  [[ "$output" == *"retrying claude-sonnet-5-5 on the OAuth token"* ]]
}

@test "credentials: JSON envelope with HTTP 401 on the key → falls back to OAuth" {
  export TOKEN_LOG_FILE="$BATS_TEST_TMPDIR/tokens.log"
  export STUB_CLAUDE_API_KEY_EXIT=1
  export STUB_CLAUDE_API_KEY_STATUS=401
  export STUB_CLAUDE_API_KEY_RESPONSE="Invalid API key"
  export STUB_ENGINE_RESPONSE="oauth review"
  run _claude_chain_invoke "claude-sonnet-5-5" "$TEST_PROMPT" 30
  [ "$status" -eq 0 ]
  [ "$(paste -sd' ' "$STUB_CLAUDE_RECORD_CREDS")" = "api_key oauth" ]
  [ -f "$CLAUDE_API_KEY_EXHAUSTED_FILE" ]
}

@test "credentials: API key workspace usage limit (plain stdout) → same model retried on OAuth" {
  export STUB_CLAUDE_API_KEY_EXIT=1
  export STUB_CLAUDE_API_KEY_RESPONSE="API Error: 400 You have reached your specified workspace API usage limits. You will regain access on 2027-01-01 at 00:00 UTC."
  export STUB_ENGINE_RESPONSE="oauth review"
  run _claude_chain_invoke "claude-sonnet-5-5,claude-opus-5-5" "$TEST_PROMPT" 30
  [ "$status" -eq 0 ]
  [[ "$output" == *"oauth review"* ]]
  [ "$(paste -sd' ' "$STUB_CLAUDE_RECORD_CREDS")" = "api_key oauth" ]
  [ "$(paste -sd' ' "$STUB_ENGINE_RECORD_MODELS")" = "claude-sonnet-5-5 claude-sonnet-5-5" ]
  [ -f "$CLAUDE_API_KEY_EXHAUSTED_FILE" ]
  [[ "$output" == *"retrying claude-sonnet-5-5 on the OAuth token"* ]]
}

@test "credentials: JSON envelope HTTP 400 workspace usage limit on the key → same model retried on OAuth" {
  export TOKEN_LOG_FILE="$BATS_TEST_TMPDIR/tokens.log"
  export CLAUDE_CHAIN_HOP_LOG="$BATS_TEST_TMPDIR/hops.log"
  export STUB_CLAUDE_API_KEY_EXIT=1
  export STUB_CLAUDE_API_KEY_STATUS=400
  export STUB_CLAUDE_API_KEY_RESPONSE="API Error: 400 You have reached your specified workspace API usage limits. You will regain access on 2027-01-01 at 00:00 UTC."
  export STUB_ENGINE_RESPONSE="oauth review"
  run _claude_chain_invoke "claude-sonnet-5-5,claude-opus-5-5" "$TEST_PROMPT" 30
  [ "$status" -eq 0 ]
  [[ "$output" == *"oauth review"* ]]
  [ "$(paste -sd' ' "$STUB_CLAUDE_RECORD_CREDS")" = "api_key oauth" ]
  [ "$(paste -sd' ' "$STUB_ENGINE_RECORD_MODELS")" = "claude-sonnet-5-5 claude-sonnet-5-5" ]
  [ -f "$CLAUDE_API_KEY_EXHAUSTED_FILE" ]
  [[ "$output" == *"spend cap hit"* ]]
  [[ "$output" == *"retrying claude-sonnet-5-5 on the OAuth token"* ]]
  if is_rate_limited "$output"; then false; fi
  grep -q 'class=api_key_unusable' "$CLAUDE_CHAIN_HOP_LOG"
  grep -q '"api_error_status":400' "$CLAUDE_CHAIN_HOP_LOG"
}

@test "credentials: API key org-scoped API usage limit (singular) → same model retried on OAuth" {
  export STUB_CLAUDE_API_KEY_EXIT=1
  export STUB_CLAUDE_API_KEY_RESPONSE="API Error: 400 You have reached your specified API usage limit. You will regain access on 2027-01-01 at 00:00 UTC."
  export STUB_ENGINE_RESPONSE="oauth review"
  run _claude_chain_invoke "claude-sonnet-5-5,claude-opus-5-5" "$TEST_PROMPT" 30
  [ "$status" -eq 0 ]
  [[ "$output" == *"oauth review"* ]]
  [ "$(paste -sd' ' "$STUB_CLAUDE_RECORD_CREDS")" = "api_key oauth" ]
  [ "$(paste -sd' ' "$STUB_ENGINE_RECORD_MODELS")" = "claude-sonnet-5-5 claude-sonnet-5-5" ]
  [ -f "$CLAUDE_API_KEY_EXHAUSTED_FILE" ]
}

@test "credentials: JSON envelope non-credential HTTP 400 on the key → no OAuth retry, chain moves on" {
  export TOKEN_LOG_FILE="$BATS_TEST_TMPDIR/tokens.log"
  export STUB_ENGINE_EXIT_BY_MODEL="claude-sonnet-5-5=1|claude-opus-5-5=0"
  export STUB_CLAUDE_ERROR_STATUS_BY_MODEL="claude-sonnet-5-5=400"
  export STUB_ENGINE_RESPONSE_BY_MODEL="claude-sonnet-5-5=API Error: 400 thinking.type.disabled is not supported for this model|claude-opus-5-5=ok"
  run _claude_chain_invoke "claude-sonnet-5-5,claude-opus-5-5" "$TEST_PROMPT" 30
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok"* ]]
  [ "$(paste -sd' ' "$STUB_CLAUDE_RECORD_CREDS")" = "api_key api_key" ]
  [ "$(paste -sd' ' "$STUB_ENGINE_RECORD_MODELS")" = "claude-sonnet-5-5 claude-opus-5-5" ]
  [ ! -f "$CLAUDE_API_KEY_EXHAUSTED_FILE" ]
}

@test "credentials: key marked spent → later calls go straight to OAuth" {
  mkdir -p "$(dirname "$CLAUDE_API_KEY_EXHAUSTED_FILE")"
  : > "$CLAUDE_API_KEY_EXHAUSTED_FILE"
  run _claude_chain_invoke "claude-sonnet-5-5" "$TEST_PROMPT" 30
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB_CLAUDE_RECORD_CREDS")" = "oauth" ]
}

@test "credentials: a key failure that is not the key's → no OAuth retry, chain moves on" {
  export STUB_CLAUDE_API_KEY_EXIT=1
  export STUB_CLAUDE_API_KEY_RESPONSE="You've hit your limit · resets 5pm (UTC)"
  run _claude_chain_invoke "claude-sonnet-5-5,claude-opus-5-5" "$TEST_PROMPT" 30
  [ "$(paste -sd' ' "$STUB_CLAUDE_RECORD_CREDS")" = "api_key api_key" ]
  [ "$(paste -sd' ' "$STUB_ENGINE_RECORD_MODELS")" = "claude-sonnet-5-5 claude-opus-5-5" ]
  [ ! -f "$CLAUDE_API_KEY_EXHAUSTED_FILE" ]
}

@test "credentials: only the API key set → used alone, spent key is not retried" {
  unset CLAUDE_CODE_OAUTH_TOKEN
  export STUB_CLAUDE_API_KEY_EXIT=1
  export STUB_CLAUDE_API_KEY_RESPONSE="Credit balance is too low"
  run _claude_chain_invoke "claude-sonnet-5-5" "$TEST_PROMPT" 30
  [ "$status" -ne 0 ]
  [ "$(cat "$STUB_CLAUDE_RECORD_CREDS")" = "api_key" ]
}

@test "credentials: only the OAuth token set → behaves as before" {
  unset ANTHROPIC_API_KEY
  run _claude_chain_invoke "claude-sonnet-5-5" "$TEST_PROMPT" 30
  [ "$status" -eq 0 ]
  [ "$(cat "$STUB_CLAUDE_RECORD_CREDS")" = "oauth" ]
}

@test "credentials: the caller keeps both credentials after a hop" {
  _claude_chain_invoke "claude-sonnet-5-5" "$TEST_PROMPT" 30 >/dev/null 2>&1
  [ -n "$ANTHROPIC_API_KEY" ]
  [ -n "$CLAUDE_CODE_OAUTH_TOKEN" ]
  [ "$_CLAUDE_CHAIN_CREDENTIAL_USED" = "api_key" ]
}
