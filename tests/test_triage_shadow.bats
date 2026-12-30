#!/usr/bin/env bats
# Issue #2121 — shadow triage: a candidate triage model runs after the incumbent on
# real PRs and is logged, never acted on. scripts/review-one-pr.sh is driven end to
# end with stub `gh` and `claude` CLIs; the gate and the outcome classes are also
# checked directly on scripts/lib/triage-shadow.sh.
#
# Run with: bats tests/test_triage_shadow.bats

INCUMBENT="claude-incumbent-model"
# A priced id, so the cost-attribution test reads a real row of model-pricing.tsv.
CANDIDATE="claude-haiku-5-5"

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  export REVIEW_SCRIPT="$REPO_ROOT/scripts/review-one-pr.sh"
  export FIXED_SHA="d53a7fc6b0718dd3d672fed4eec8394e5d372900"
  export PR_URL="https://github.com/combsmith/.github-private/pull/1703"

  export TEST_DIR="$BATS_TEST_TMPDIR"
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/sidecar"
  cd "$REPO_ROOT"
  export SNAPSHOT="$TEST_DIR/snapshot.json"
  export GH_LOG="$TEST_DIR/gh_calls.log"; : > "$GH_LOG"
  export POSTED_REVIEW="$TEST_DIR/posted_review.json"; : > "$POSTED_REVIEW"
  export POSTED_COMMENTS="$TEST_DIR/posted_comments.txt"; : > "$POSTED_COMMENTS"
  export CLAUDE_CALLS="$TEST_DIR/claude_calls.log"; : > "$CLAUDE_CALLS"
  export PROMPTS="$TEST_DIR/prompts"; mkdir -p "$PROMPTS"
  cat > "$SNAPSHOT" <<EOF
{
  "headRefOid": "$FIXED_SHA",
  "baseRefName": "main",
  "statusCheckRollup": [
    { "name": "build", "status": "COMPLETED", "conclusion": "SUCCESS" }
  ],
  "reviewDecision": "",
  "reviews": [],
  "labels": [],
  "comments": []
}
EOF

  # gh stub: clears every approval gate, serves the snapshot and records writes.
  cat > "$TEST_DIR/bin/gh" <<'GHEOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_LOG"
if [ "$1" = "api" ] && [ "$2" = "graphql" ]; then
  case "$*" in
    *reviewThreads*) printf '%s' '{"data":{"resource":{"reviewThreads":{"pageInfo":{"hasNextPage":false},"nodes":[]}},"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}' ;;
    *pushedDate*)    printf '%s' '{"data":{"resource":{"commits":{"nodes":[{"commit":{"pushedDate":"2020-01-01T00:00:00Z","committer":{"date":"2020-01-01T00:00:00Z"}}}]}}}}' ;;
    *)               printf '%s\n' '2020-01-01T00:00:00Z' ;;
  esac
  exit 0
fi
if [ "$1" = "api" ]; then
  method=GET; path=""; prev=""
  for a in "$@"; do
    [ "$prev" = "-X" ] && method="$a"
    case "$a" in repos/*) path="$a" ;; esac
    prev="$a"
  done
  case "$path" in
    */pulls/*/reviews)
      if [ "$method" = "POST" ]; then
        if [ -n "${FAIL_REVIEW_POST:-}" ]; then
          echo "Unprocessable Entity: $FAIL_REVIEW_POST" >&2
          exit 1
        fi
        cat > "$POSTED_REVIEW"
        printf '{"id":1,"state":"APPROVED","commit_id":"%s"}' "$FIXED_SHA"
      else
        printf '[[{"id":1,"state":"APPROVED","user":{"login":"%s"},"commit_id":"%s","submitted_at":"2026-11-12T00:00:00Z","body":""}]]' "${BOT_USER:-donpetry-bot}" "$FIXED_SHA"
      fi
      exit 0 ;;
    */pulls/[0-9]*/*) printf '[]'; exit 0 ;;
    */pulls/[0-9]*) printf '%s\n' "$FIXED_SHA"; exit 0 ;;
    */issues/*) printf '[]'; exit 0 ;;
  esac
  exit 0
fi
if [ "$1" = "pr" ] && [ "$2" = "diff" ]; then
  printf 'diff --git a/x b/x\n+changed line\n'
  exit 0
fi
if [ "$1" = "pr" ] && [ "$2" = "comment" ]; then
  prev=""
  for a in "$@"; do
    case "$prev" in
      --body) printf '%s\n----\n' "$a" >> "$POSTED_COMMENTS" ;;
      --body-file) cat "$a" >> "$POSTED_COMMENTS"; printf '\n----\n' >> "$POSTED_COMMENTS" ;;
    esac
    prev="$a"
  done
  exit 0
fi
if [ "$1" = "pr" ] && [ "$2" = "view" ]; then
  jqf=""; prev=""
  for a in "$@"; do
    [ "$prev" = "--jq" ] && jqf="$a"
    prev="$a"
  done
  if [ -n "$jqf" ]; then jq -r "$jqf" "$SNAPSHOT"; else cat "$SNAPSHOT"; fi
  exit 0
fi
exit 0
GHEOF
  chmod +x "$TEST_DIR/bin/gh"

  # claude stub. The triage tier is the one called with --disallowed-tools: the
  # incumbent clears the PR, the candidate acts on $SHADOW_MODE. Every other call is
  # the single confirmation review, which approves.
  cat > "$TEST_DIR/bin/claude" <<'CEOF'
#!/bin/bash
model=""; prev=""
for a in "$@"; do [ "$prev" = "--model" ] && model="$a"; prev="$a"; done
envelope() { jq -cn --arg r "$1" '{type:"result",subtype:"success",is_error:false,result:$r,usage:{input_tokens:1000,output_tokens:100}}'; }
case "$*" in
  *--disallowed-tools*)
    printf 'triage %s\n' "$model" >> "$CLAUDE_CALLS"
    cat > "$PROMPTS/$model"
    if [ "$model" != "$CANDIDATE" ] && [ -n "${INCUMBENT_ESCALATES:-}" ]; then
      envelope '{"escalate":true,"risk":"HIGH","type":"logic","signals":["x"],"summary":"ok"}'
      exit 0
    fi
    if [ "$model" != "$CANDIDATE" ]; then
      envelope '{"escalate":false,"risk":"LOW","type":"logic","signals":[],"summary":"ok"}'
      exit 0
    fi
    case "${SHADOW_MODE:-agree}" in
      agree)    envelope '{"escalate":false,"risk":"LOW","type":"logic","signals":[],"summary":"ok"}' ;;
      disagree) envelope '{"escalate":true,"risk":"HIGH","type":"security","signals":["x"],"summary":"ok"}' ;;
      nonjson)  envelope 'Looks good to me.' ;;
      badshape) envelope '{"escalate":"no","risk":"::error::x"}' ;;
      refusal)  echo '{"type":"result","is_error":true,"stop_reason":"refusal","result":"API Error","usage":{"input_tokens":2468,"output_tokens":6}}'; exit 1 ;;
      ratelimit) echo "Claude AI usage limit reached, resets 11:20pm (UTC)"; exit 1 ;;
      error)    echo "internal failure" >&2; exit 1 ;;
      badkey)   echo "Credit balance is too low"; exit 1 ;;
    esac ;;
  *)
    # On the escalated path, answer the deep tier and stop at the action tier.
    if [ -n "${INCUMBENT_ESCALATES:-}" ]; then
      printf '%s' "${DEEP_JSON:-}" > "$OUTPUT_FILE"
      exit 0
    fi
    printf 'single %s\n' "$model" >> "$CLAUDE_CALLS"
    envelope "$(jq -cn --arg b "Fine. <!-- pr-review-agent v1 sha=$FIXED_SHA decision=approved risk=LOW -->" \
      '{decision:"approve",risk:"LOW",summary:"fine",findings:[],body:$b}')" ;;
esac
CEOF
  chmod +x "$TEST_DIR/bin/claude"
  export PATH="$TEST_DIR/bin:$PATH"

  export REVIEW_ENGINE="claude" GH_TOKEN="fake-token" BOT_USER="donpetry-bot" DRY_RUN="false"
  export LABEL_RETRY_DELAY=0 MQ_READ_ATTEMPTS=1 MQ_READ_RETRY_DELAY_SEC=0
  export RETRY_BASE_DELAY_SEC=0 SINGLE_REVIEW_RETRY_DELAY_SEC=0
  export TOKEN_LOG_FILE="$TEST_DIR/tokens.jsonl" TOKEN_WORKFLOW="pr-review"
  export DEV_LEAD_SIDECAR_DIR="$TEST_DIR/sidecar"
  export CLAUDE_API_KEY_EXHAUSTED_FILE="$TEST_DIR/api-key-exhausted"
  export CLAUDE_TRIAGE_MODEL_CHAIN="$INCUMBENT" CANDIDATE
  unset FORCE_REVIEW PR_REVIEW_ADJUDICATE PR_REVIEW_DIAGNOSE PR_REVIEW_MODEL_USER SHADOW_MODE INCUMBENT_ESCALATES DEEP_JSON \
        TRIAGE_SHADOW_MODEL TRIAGE_SHADOW_END_DATE TRIAGE_SHADOW_TIMEOUT_SEC RUNNER_TEMP \
        ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN _CLAUDE_API_KEY_EXHAUSTED \
        ENGINE_CLAUDE_HOOKS_FILE ENGINE_CLAUDE_HOOKS_SHA256 ENGINE_USAGE_JSON
}

shadow_on() { # [mode]
  export TRIAGE_SHADOW_MODEL="$CANDIDATE" SHADOW_MODE="${1:-agree}"
  TRIAGE_SHADOW_END_DATE="$(date -u -d '+7 days' +%Y-%m-%d 2>/dev/null || date -u -v+7d +%Y-%m-%d)"
  export TRIAGE_SHADOW_END_DATE
}

shadow_record() { jq -c 'select(.kind == "triage_shadow")' "$TOKEN_LOG_FILE"; }

# The review must end as it does with the shadow off: approved, exit 0, and the
# single confirmation ran on the incumbent's "no concerns".
assert_review_unaffected() {
  echo "$output" >&2; cat "$CLAUDE_CALLS" >&2; cat "$TOKEN_LOG_FILE" >&2
  [ "$status" -eq 0 ]
  [ "$(jq -r .event "$POSTED_REVIEW")" = "APPROVE" ]
  [ "$(grep -c '^single ' "$CLAUDE_CALLS")" -eq 1 ]
  [[ "$output" == *"[tier1] escalate=false risk=LOW"* ]]
}

assert_shadow_failure() { # <outcome>
  assert_review_unaffected
  [ "$(shadow_record | jq -r .outcome)" = "$1" ]
  [ "$(shadow_record | jq -r .model)" = "$CANDIDATE" ]
  [ "$(shadow_record | jq -c '[.escalate, .risk]')" = "[null,null]" ]
  [ "$(shadow_record | jq -r .comparison)" = "REGRESSION" ]
}

load_lib() {
  # shellcheck source=../scripts/engine.sh
  source "$REPO_ROOT/scripts/engine.sh"
  # shellcheck source=../scripts/lib/triage-shadow.sh
  source "$REPO_ROOT/scripts/lib/triage-shadow.sh"
}

# ── off (default) ────────────────────────────────────────────────────────────

@test "off: no candidate call, no shadow record, no shadow output" {
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  assert_review_unaffected
  [ "$(cut -d' ' -f1 "$CLAUDE_CALLS" | tr '\n' ' ')" = "triage single " ]
  [ -z "$(shadow_record)" ]
  [[ "$output" != *"[shadow]"* ]]
}

@test "off: an end date alone, or an empty model (the workflow default), changes nothing" {
  shadow_on
  export TRIAGE_SHADOW_MODEL=""
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  assert_review_unaffected
  ! grep -q "$CANDIDATE" "$CLAUDE_CALLS" || false
  [[ "$output" != *"[shadow]"* ]]
}

# ── on ───────────────────────────────────────────────────────────────────────

@test "on: the candidate runs once, after the incumbent, on the same prompt" {
  shadow_on
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  assert_review_unaffected
  [ "$(sed -n 1p "$CLAUDE_CALLS")" = "triage $INCUMBENT" ]
  [ "$(sed -n 2p "$CLAUDE_CALLS")" = "triage $CANDIDATE" ]
  [ "$(grep -c "$CANDIDATE" "$CLAUDE_CALLS")" -eq 1 ]
  cmp "$PROMPTS/$INCUMBENT" "$PROMPTS/$CANDIDATE"
}

@test "on: the decision record names both models and both decisions" {
  shadow_on
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  assert_review_unaffected
  [ "$(shadow_record | jq -c '[.workflow, .tier, .model, .outcome, .escalate, .risk, .incumbent_model, .incumbent_escalate, .incumbent_risk, .comparison, .context]')" = \
    "[\"pr-review\",\"triage-shadow\",\"$CANDIDATE\",\"ok\",false,\"LOW\",\"$INCUMBENT\",false,\"LOW\",\"MATCH\",\"$PR_URL\"]" ]
}

@test "on: a candidate that would escalate is logged and does not drive the cascade" {
  shadow_on disagree
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  assert_review_unaffected
  [ "$(shadow_record | jq -c '[.outcome, .escalate, .risk, .comparison]')" = '["ok",true,"HIGH","DIVERGED"]' ]
}

@test "on: shadow tokens carry the candidate id and tier, and the report prices them on its row" {
  shadow_on
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  assert_review_unaffected
  [ "$(jq -c 'select(.kind == null and .tier == "triage-shadow") | [.model, .input_tokens, .output_tokens]' "$TOKEN_LOG_FILE")" = "[\"$CANDIDATE\",1000,100]" ]
  [ "$(jq -r 'select(.kind == null and .tier == "triage") | .model' "$TOKEN_LOG_FILE")" = "$INCUMBENT" ]
  mkdir "$TEST_DIR/report"; cp "$TOKEN_LOG_FILE" "$TEST_DIR/report/t.jsonl"
  # Column 10 is "known": 1 when a price row matched the model.
  priced="$(bash -c 'source "$1/scripts/token_report.sh"; annotate_records "$2"' _ "$REPO_ROOT" "$TEST_DIR/report" \
    | awk -F'\t' '$3 == "triage-shadow" { print $4, $10 }')"
  [ "$priced" = "$CANDIDATE 1" ]
}

# ── the deep-review result, for the shadow report (#2122) ────────────────────

deep_record() { jq -c 'select(.kind == "triage_shadow_deep")' "$TOKEN_LOG_FILE"; }

@test "deep: an escalated PR with a shadow logs the deep decision next to it" {
  shadow_on
  export INCUMBENT_ESCALATES=1 GITHUB_RUN_ID=42 DEEP_JSON='{"tier":"deep","escalate_to_opus":false,"decision":"escalate","risk":"HIGH","findings":[],"summary":"s"}'
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  echo "$output" >&2; cat "$TOKEN_LOG_FILE" >&2
  [[ "$output" == *"[tier2] deep: decision=escalate risk=HIGH"* ]]
  [ "$(deep_record | jq -c '[.workflow, .tier, .decision, .risk, .run_id, .context]')" = \
    "[\"pr-review\",\"deep\",\"escalate\",\"HIGH\",\"42\",\"$PR_URL\"]" ]
}

@test "deep: with the shadow off no deep record is written" {
  export INCUMBENT_ESCALATES=1 DEEP_JSON='{"tier":"deep","escalate_to_opus":false,"decision":"escalate","risk":"HIGH","findings":[],"summary":"s"}'
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  [[ "$output" == *"[tier2] deep: decision=escalate risk=HIGH"* ]]
  [ -z "$(deep_record)" ]
}

@test "deep: only this run's shadow counts, and only a known decision is logged" {
  load_lib
  emit_triage_shadow_record pr-review claude "$CANDIDATE" ok "" "$INCUMBENT" "" MATCH 1 "$PR_URL"
  GITHUB_RUN_ID=other triage_shadow_deep_result approve LOW
  triage_shadow_deep_result "::error::x" LOW
  [ -z "$(deep_record)" ]
  triage_shadow_deep_result approve "made-up"
  [ "$(deep_record | jq -c '[.decision, .risk]')" = '["approve",null]' ]
}

# ── shadow failures never reach the review ───────────────────────────────────

@test "failure: non-JSON output is logged as invalid-json" {
  shadow_on nonjson
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  assert_shadow_failure invalid-json
}

@test "failure: JSON outside the triage contract is invalid-json and its text is not echoed" {
  shadow_on badshape
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  assert_shadow_failure invalid-json
  [[ "$output" != *"::error::x"* ]]
}

@test "failure: a refusal is logged as refusal" {
  shadow_on refusal
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  assert_shadow_failure refusal
  [ "$(jq -c 'select(.kind == null and .tier == "triage-shadow") | [.model, .outcome, .input_tokens, .output_tokens]' "$TOKEN_LOG_FILE")" = \
    "[\"$CANDIDATE\",\"refusal\",2468,6]" ]
}

@test "failure: an engine error is logged as error, with no retry" {
  shadow_on error
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  assert_shadow_failure error
  [ "$(grep -c "$CANDIDATE" "$CLAUDE_CALLS")" -eq 1 ]
}

@test "failure: a rate limit is logged, does not exit 2, and leaves no reset sidecar" {
  shadow_on ratelimit
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  assert_shadow_failure rate-limited
  [ ! -e "$DEV_LEAD_SIDECAR_DIR/dev-lead-rate-limit-reset" ]
}

@test "failure: a candidate refused by the API key does not mark the key spent for the review" {
  shadow_on badkey
  export ANTHROPIC_API_KEY=k CLAUDE_CODE_OAUTH_TOKEN=t
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  assert_review_unaffected
  [ "$(shadow_record | jq -r .outcome)" = "error" ]
  [ ! -e "$CLAUDE_API_KEY_EXHAUSTED_FILE" ]
}

# ── end date ─────────────────────────────────────────────────────────────────

@test "expired: the shadow stops by itself while the variable is still set" {
  shadow_on
  TRIAGE_SHADOW_END_DATE="$(date -u -d '-2 days' +%Y-%m-%d 2>/dev/null || date -u -v-2d +%Y-%m-%d)"
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  assert_review_unaffected
  ! grep -q "$CANDIDATE" "$CLAUDE_CALLS" || false
  [ -z "$(shadow_record)" ]
  [[ "$output" == *"the shadow window ended on"* ]]
}

@test "gate: runs through the end date, up to 14 days ahead, and never without a valid date" {
  load_lib
  export TRIAGE_SHADOW_MODEL="$CANDIDATE"
  TRIAGE_SHADOW_END_DATE=2026-12-31 run triage_shadow_gate 2026-12-31
  [ "$status" -eq 0 ]
  TRIAGE_SHADOW_END_DATE=2026-12-31 run triage_shadow_gate 2026-12-17
  [ "$status" -eq 0 ]
  TRIAGE_SHADOW_END_DATE=2026-12-31 run triage_shadow_gate 2027-01-01
  [ "$status" -eq 1 ]
  TRIAGE_SHADOW_END_DATE=2026-12-31 run triage_shadow_gate 2026-12-16
  [ "$status" -eq 1 ]
  [[ "$output" == *"more than 14 days away"* ]]
  for bad in "" "soon" "2026-02-30" "tomorrow" "2026-12-31; id"; do
    TRIAGE_SHADOW_END_DATE="$bad" run triage_shadow_gate 2026-12-20
    [ "$status" -eq 1 ]
    [[ "$output" == *"valid YYYY-MM-DD"* ]]
  done
}

@test "gate: refuses a chain, another provider's model, and a non-claude engine" {
  load_lib
  export TRIAGE_SHADOW_END_DATE=2026-12-31
  for bad in "$CANDIDATE,$INCUMBENT" "gemini-flash" "haiku"; do
    TRIAGE_SHADOW_MODEL="$bad" run triage_shadow_gate 2026-12-20
    [ "$status" -eq 1 ]
    [[ "$output" == *"one claude-* model id"* ]]
  done
  TRIAGE_SHADOW_MODEL="$CANDIDATE" REVIEW_ENGINE=gemini run triage_shadow_gate 2026-12-20
  [ "$status" -eq 1 ]
  TRIAGE_SHADOW_MODEL="$CANDIDATE" TOKEN_LOG_FILE="" run triage_shadow_gate 2026-12-20
  [ "$status" -eq 1 ]
}

@test "gate: the window cap comes from the rollout policy and fails closed" {
  load_lib
  run triage_shadow_window_cap_days
  [ "$output" = "14" ]
  printf 'other:\n  window_cap_days: 90\nshadow:\n  window_cap_days: 5\n' > "$TEST_DIR/policy.yml"
  run triage_shadow_window_cap_days "$TEST_DIR/policy.yml"
  [ "$output" = "5" ]
  run triage_shadow_window_cap_days "$TEST_DIR/none.yml"
  [ "$status" -eq 1 ]
}

@test "outcome: a timed-out candidate is a timeout, and an accidental 429 is not a rate limit" {
  load_lib
  [ "$(triage_shadow_outcome 124 "" "" "")" = "timeout" ]
  [ "$(triage_shadow_outcome 1 '{"duration_ms": 429 }' "" "")" = "error" ]
}

@test "workflow: pr-review.yml passes both variables, empty by default" {
  grep -qF "TRIAGE_SHADOW_MODEL: \${{ vars.TRIAGE_SHADOW_MODEL || '' }}" .github/workflows/pr-review.yml
  grep -qF "TRIAGE_SHADOW_END_DATE: \${{ vars.TRIAGE_SHADOW_END_DATE || '' }}" .github/workflows/pr-review.yml
}

# ── the candidate's effort (#2127) ───────────────────────────────────────────

@test "effort: the candidate runs at TRIAGE_SHADOW_EFFORT, the incumbent's call is unchanged, and the row records it" {
  shadow_on
  export TRIAGE_SHADOW_EFFORT=low CLAUDE_ARGS="$TEST_DIR/args"
  sed -i '1a printf "%s\\n" "$*" >> "$CLAUDE_ARGS"' "$TEST_DIR/bin/claude"
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  assert_review_unaffected
  grep -- "--model $CANDIDATE" "$CLAUDE_ARGS" | grep -q -- "--effort low"
  ! grep -- "--model $INCUMBENT" "$CLAUDE_ARGS" | grep -- "--disallowed-tools" | grep -q -- "--effort" || false
  [ "$(shadow_record | jq -r .effort)" = low ]
}

@test "effort: unset, the candidate runs at the CLI default even when the incumbent has an effort" {
  shadow_on
  export CLAUDE_TRIAGE_EFFORT=high CLAUDE_ARGS="$TEST_DIR/args"
  sed -i '1a printf "%s\\n" "$*" >> "$CLAUDE_ARGS"' "$TEST_DIR/bin/claude"
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  assert_review_unaffected
  grep -q -- "--model $CANDIDATE" "$CLAUDE_ARGS"
  ! grep -- "--model $CANDIDATE" "$CLAUDE_ARGS" | grep -q -- "--effort" || false
  grep -- "--model $INCUMBENT" "$CLAUDE_ARGS" | grep -q -- "--effort high"
  [ "$(shadow_record | jq -c .effort)" = null ]
}

@test "effort: an unknown level means no shadow run, not a run at another effort" {
  load_lib
  export TRIAGE_SHADOW_MODEL="$CANDIDATE" TRIAGE_SHADOW_END_DATE=2026-12-31
  TRIAGE_SHADOW_EFFORT=turbo run triage_shadow_gate 2026-12-20
  [ "$status" -eq 1 ]
  [[ "$output" == *"TRIAGE_SHADOW_EFFORT must be one of"* ]]
  TRIAGE_SHADOW_EFFORT=low run triage_shadow_gate 2026-12-20
  [ "$status" -eq 0 ]
  grep -qF "TRIAGE_SHADOW_EFFORT: \${{ vars.TRIAGE_SHADOW_EFFORT || '' }}" .github/workflows/pr-review.yml
}
