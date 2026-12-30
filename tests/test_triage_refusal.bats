#!/usr/bin/env bats
# Issue #2117 — a triage refusal (`stop_reason: "refusal"`) escalates the PR to deep
# review instead of failing the review, and is recorded as the triage outcome.
# Issue #3000 — a deep-review refusal tries the next deep model, then a person
# (the "deep:" tests; the same refusal under the model sandbox is in
# tests/test_model_sandbox.bats).
#
# Routing: scripts/review-one-pr.sh runs end to end from a copy of scripts/ whose
# engine.sh has a stubbed run_triage appended. Recording: the real run_triage runs
# against a stub `claude` CLI. The refusal envelope has the fields Claude Code 2.1.358
# prints for a refusal; it exits 1, with api_error_status null.
#
# Run with: bats tests/test_triage_refusal.bats

FIRST="claude-haiku-5-5"
SECOND="claude-sonnet-5-6"
# duration_ms 429 is deliberate: read as text, this envelope looks like a rate limit.
REFUSAL='{"type":"result","subtype":"success","is_error":true,"api_error_status":null,"stop_reason":"refusal","duration_ms":429,"result":"API Error: the model cannot help with this.","usage":{"input_tokens":2468,"output_tokens":6}}'
DEEP_ONE="claude-opus-5-6"
DEEP_TWO="claude-opus-4-8"
CLEARED='{"escalate":false,"risk":"LOW","type":"logic","signals":[],"summary":"ok"}'

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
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

  # claude stub. The triage tier is the one called with --disallowed-tools and acts on
  # $TRIAGE_MODE; every other tier approves through $OUTPUT_FILE.
  cat > "$TEST_DIR/bin/claude" <<'CEOF'
#!/bin/bash
model=""; prev=""
for a in "$@"; do [ "$prev" = "--model" ] && model="$a"; prev="$a"; done
cat > /dev/null
envelope() { jq -cn --arg r "$1" '{type:"result",subtype:"success",is_error:false,stop_reason:"end_turn",result:$r,usage:{input_tokens:1000,output_tokens:100}}'; }
case "$*" in
  *--disallowed-tools*)
    printf 'triage %s\n' "$model" >> "$CLAUDE_CALLS"
    case "$TRIAGE_MODE" in
      throttled-then-refusal)
        if [ "$model" = "$FIRST" ]; then echo "Claude AI usage limit reached"; else printf '%s\n' "$REFUSAL"; fi
        exit 1 ;;
      refusal)      printf '%s\n' "$REFUSAL"; exit 1 ;;
      refusal-rc0)  printf '%s\n' "$REFUSAL"; exit 0 ;;
      nonjson)      envelope 'Looks good to me.' ;;
      ratelimit)    echo "Claude AI usage limit reached, resets 11:20pm (UTC)"; exit 1 ;;
      *)            envelope "$CLEARED" ;;
    esac ;;
  *)
    printf 'review %s\n' "$model" >> "$CLAUDE_CALLS"
    printf '%s\n' "${TRIAGE_RESULT:-}" > "$TEST_DIR/triage_result_seen"
    mode=""
    [ "$model" = "$DEEP_ONE" ] && mode="${DEEP_ONE_MODE:-}"
    [ "$model" = "$DEEP_TWO" ] && mode="${DEEP_TWO_MODE:-}"
    case "$mode" in
      refusal)     printf '%s\n' "$REFUSAL"; exit 1 ;;
      refusal-rc0) printf '%s\n' "$REFUSAL"; exit 0 ;;
      # Wrote an approval, then refused: that file is no verdict.
      late-refusal)
        printf '%s' '{"decision":"approve","risk":"LOW","escalate_to_opus":false}' > "$OUTPUT_FILE"
        printf '%s\n' "$REFUSAL"; exit 1 ;;
      silent)      envelope "I wrote no verdict."; exit 0 ;;
      # Drops a verdict an earlier run left at the shared path; it writes none.
      ratelimit)   rm -f "$OUTPUT_FILE"; echo "Claude AI usage limit reached, resets 11:20pm (UTC)"; exit 1 ;;
    esac
    jq -cn --arg b "Fine. <!-- pr-review-agent v1 sha=$FIXED_SHA decision=approved risk=LOW -->" \
      '{decision:"approve",risk:"LOW",escalate_to_opus:false,summary:"fine",findings:[],body:$b}' > "$OUTPUT_FILE"
    envelope "done" ;;
esac
CEOF
  chmod +x "$TEST_DIR/bin/claude"
  export PATH="$TEST_DIR/bin:$PATH"

  export REVIEW_ENGINE="claude" GH_TOKEN="fake-token" BOT_USER="donpetry-bot" DRY_RUN="false"
  export LABEL_RETRY_DELAY=0 MQ_READ_ATTEMPTS=1 MQ_READ_RETRY_DELAY_SEC=0
  export RETRY_BASE_DELAY_SEC=0 SINGLE_REVIEW_RETRY_DELAY_SEC=0
  export TOKEN_LOG_FILE="$TEST_DIR/tokens.jsonl" TOKEN_WORKFLOW="pr-review"
  : > "$TOKEN_LOG_FILE"
  export DEV_LEAD_SIDECAR_DIR="$TEST_DIR/sidecar"
  export CLAUDE_API_KEY_EXHAUSTED_FILE="$TEST_DIR/api-key-exhausted"
  export CLAUDE_TRIAGE_MODEL_CHAIN="$FIRST,$SECOND" REFUSAL CLEARED
  export CLAUDE_DEEP_MODEL_CHAIN="$DEEP_ONE,$DEEP_TWO" FIRST DEEP_ONE DEEP_TWO
  unset DEEP_ONE_MODE DEEP_TWO_MODE AI_DELEGATION_ENABLED DELEGATION_ORGS CLAUDE_ORGS
  unset FORCE_REVIEW PR_REVIEW_ADJUDICATE PR_REVIEW_DIAGNOSE PR_REVIEW_MODEL_USER TRIAGE_MODE \
        TRIAGE_SHADOW_MODEL TRIAGE_SHADOW_END_DATE TRIAGE_SHADOW_TIMEOUT_SEC RUNNER_TEMP \
        ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN _CLAUDE_API_KEY_EXHAUSTED \
        ENGINE_CLAUDE_HOOKS_FILE ENGINE_CLAUDE_HOOKS_SHA256 ENGINE_USAGE_JSON TRIAGE_TOKEN_TIER
}

# review_with_triage <rc> <stdout> [stderr] — review-one-pr.sh with run_triage stubbed.
review_with_triage() {
  export STUB_RC="$1" STUB_OUT="$2" STUB_ERR="${3:-}"
  mkdir -p "$TEST_DIR/repo"
  cp -R "$REPO_ROOT/scripts" "$REPO_ROOT/config" "$REPO_ROOT/prompts" "$TEST_DIR/repo/"
  cat >> "$TEST_DIR/repo/scripts/engine.sh" <<'EOF'
run_triage() {
  if [[ -n "$STUB_ERR" ]]; then printf '%s\n' "$STUB_ERR" >&2; fi
  printf '%s\n' "$STUB_OUT"
  return "$STUB_RC"
}
EOF
  cd "$TEST_DIR/repo"
  run bash scripts/review-one-pr.sh "$PR_URL"
  echo "$output" >&2
}

# The real run_triage, called directly.
triage() {
  # shellcheck source=../scripts/engine.sh
  source "$REPO_ROOT/scripts/engine.sh"
  echo "prompt" > "$TEST_DIR/prompt.md"
  run run_triage "$TEST_DIR/prompt.md"
  echo "$output" >&2; cat "$TOKEN_LOG_FILE" >&2
}

triage_records() { jq -c 'select(.tier == "triage") | [.model, .outcome, .input_tokens, .output_tokens]' "$TOKEN_LOG_FILE"; }

assert_escalated() {
  [ "$status" -eq 0 ]
  [[ "$output" == *"[tier1] triage refusal — escalating to deep review"* ]]
  [[ "$output" == *"[tier1] escalate=true"* ]]
  [[ "$output" == *"[tier2] deep: decision=approve"* ]]
  [[ "$output" != *"cascade failed at tier 1"* ]]
  [[ "$output" != *"running single confirmation"* ]]
  [ "$(jq -r .event "$POSTED_REVIEW")" = "APPROVE" ]
  # What the deep tier reads: valid triage JSON that says nothing was assessed.
  [ "$(jq -r .escalate "$TEST_DIR/triage_result_seen")" = "true" ]
  grep -q "stop_reason: refusal" "$TEST_DIR/triage_result_seen"
}

# ── routing (stubbed run_triage) ─────────────────────────────────────────────

@test "routing: a refusal escalates to deep review, and its metadata is not read as a rate limit" {
  review_with_triage 1 "$REFUSAL"
  assert_escalated
}

@test "routing: a refusal with exit code 0 escalates too" {
  review_with_triage 0 "$REFUSAL"
  assert_escalated
}

@test "routing: plain non-JSON output still fails the review with exit 1" {
  review_with_triage 0 "I will not produce a refusal here, just prose."
  [ "$status" -eq 1 ]
  [[ "$output" == *"cascade failed at tier 1 (triage non-JSON)"* ]]
  [[ "$output" != *"escalating to deep review"* ]]
}

@test "routing: another failed call still fails the review with exit 1" {
  review_with_triage 1 '{"type":"result","is_error":true,"stop_reason":"end_turn","result":"boom"}'
  [ "$status" -eq 1 ]
  [[ "$output" == *"cascade failed at tier 1 (triage process exit 1)"* ]]
}

@test "routing: a rate limit on stdout or stderr still exits 2" {
  review_with_triage 0 "Claude AI usage limit reached"
  [ "$status" -eq 2 ]
  review_with_triage 1 "Claude AI usage limit reached"
  [ "$status" -eq 2 ]
  review_with_triage 1 "" "HTTP 429 too many requests"
  [ "$status" -eq 2 ]
}

@test "routing: a valid triage JSON takes its usual path" {
  review_with_triage 0 "$CLEARED"
  [ "$status" -eq 0 ]
  [[ "$output" == *"[tier1] escalate=false risk=LOW"* ]]
  [[ "$output" == *"running single confirmation"* ]]
  [[ "$output" != *"triage refusal"* ]]
}

# ── recording (real run_triage, stub claude) ─────────────────────────────────

@test "engine: a refusal is recorded once, with its tokens, and no other chain hop runs" {
  export TRIAGE_MODE=refusal
  triage
  [ "$status" -eq 1 ]
  [ "$output" = "$REFUSAL" ]
  [ "$(cat "$CLAUDE_CALLS")" = "triage $FIRST" ]
  [ "$(triage_records)" = "[\"$FIRST\",\"refusal\",2468,6]" ]
}

@test "engine: a refusal the CLI reports with exit code 0 is the same refusal" {
  export TRIAGE_MODE=refusal-rc0
  triage
  [ "$status" -eq 1 ]
  [ "$output" = "$REFUSAL" ]
  [ "$(triage_records)" = "[\"$FIRST\",\"refusal\",2468,6]" ]
}

@test "engine: an answered call is recorded as ok and its output is unchanged" {
  triage
  [ "$status" -eq 0 ]
  [ "$output" = "$CLEARED" ]
  [ "$(triage_records)" = "[\"$FIRST\",\"ok\",1000,100]" ]
}

@test "engine: a throttled chain still tries every hop, exits 2 and records nothing" {
  export TRIAGE_MODE=ratelimit
  triage
  [ "$status" -eq 2 ]
  [ "$(cat "$CLAUDE_CALLS")" = "$(printf 'triage %s\ntriage %s' "$FIRST" "$SECOND")" ]
  [ -z "$(triage_records)" ]
}

@test "engine: a throttled first model and a refusing second give one refusal record, for the second" {
  export TRIAGE_MODE=throttled-then-refusal
  triage
  [ "$status" -eq 1 ]
  [ "$(cat "$CLAUDE_CALLS")" = "$(printf 'triage %s\ntriage %s' "$FIRST" "$SECOND")" ]
  [ "$(triage_records)" = "[\"$SECOND\",\"refusal\",2468,6]" ]
}

@test "engine: a record of another tier has no outcome field" {
  source "$REPO_ROOT/scripts/engine.sh"
  echo "text" > "$TEST_DIR/f"
  _record_engine_tokens deep claude "$FIRST" "$TEST_DIR/f" "$TEST_DIR/f" 5
  [ "$(jq -c '[.tier, has("outcome")]' "$TOKEN_LOG_FILE")" = '["deep",false]' ]
}

# ── the whole path ───────────────────────────────────────────────────────────

@test "end to end: a refused triage call reaches deep review and is recorded" {
  export TRIAGE_MODE=refusal
  run bash "$REPO_ROOT/scripts/review-one-pr.sh" "$PR_URL"
  echo "$output" >&2
  assert_escalated
  [ "$(triage_records)" = "[\"$FIRST\",\"refusal\",2468,6]" ]
}

@test "shadow: a refused incumbent is not compared as a decision" {
  export TRIAGE_MODE=refusal TRIAGE_SHADOW_MODEL="$SECOND"
  TRIAGE_SHADOW_END_DATE="$(date -u -d '+7 days' +%Y-%m-%d 2>/dev/null || date -u -v+7d +%Y-%m-%d)"
  export TRIAGE_SHADOW_END_DATE
  run bash "$REPO_ROOT/scripts/review-one-pr.sh" "$PR_URL"
  echo "$output" >&2
  assert_escalated
  [ "$(jq -c 'select(.kind == "triage_shadow") | [.outcome, .incumbent_model, .incumbent_escalate, .incumbent_risk, .comparison]' "$TOKEN_LOG_FILE")" = \
    "[\"refusal\",\"$FIRST\",null,null,\"BOTH_FAILED\"]" ]
}

# ── deep review (#3000) ──────────────────────────────────────────────────────

deep_records() { jq -c 'select(.kind == null and .tier == "deep") | [.model, .outcome, .input_tokens, .output_tokens]' "$TOKEN_LOG_FILE"; }

# The real run_agentic on the deep tier, called directly.
deep() {
  # shellcheck source=../scripts/engine.sh
  source "$REPO_ROOT/scripts/engine.sh"
  echo "prompt" > "$TEST_DIR/prompt.md"
  export OUTPUT_FILE="$TEST_DIR/deep.json"
  run run_agentic "$TEST_DIR/prompt.md" "${1:-$ENGINE_DEEP_MODEL}" "${2:-deep}"
  echo "$output" >&2; cat "$TOKEN_LOG_FILE" >&2
}

# A whole review whose triage refuses, so it reaches deep review.
review_deep() {
  export TRIAGE_MODE=refusal
  # `gh pr edit --add-label` has to stick, or the hand-off cannot confirm its label.
  sed -i.bak 's/^if \[ "$1" = "pr" \] && \[ "$2" = "view" \]; then$/if [ "$1 $2 $4 $5" = "pr edit --add-label needs-human-review" ]; then jq ".labels=[{name:\\"needs-human-review\\"}]" "$SNAPSHOT" > "$SNAPSHOT.new" \&\& mv "$SNAPSHOT.new" "$SNAPSHOT"; exit 0; fi\n&/' "$TEST_DIR/bin/gh"
  grep -q 'pr edit --add-label' "$TEST_DIR/bin/gh"
  run bash "$REPO_ROOT/scripts/review-one-pr.sh" "$PR_URL"
  echo "$output" >&2; cat "$TOKEN_LOG_FILE" >&2; cat "$POSTED_COMMENTS" >&2
}

assert_handed_to_person() {
  [ "$status" -eq 101 ]
  [[ "$output" == *"[tier2] every deep model left in the chain refused"* ]]
  [ "$(jq -r '.labels[].name' "$SNAPSHOT")" = "needs-human-review" ]
  grep -q "pr-review-agent human-escalation v1" "$POSTED_COMMENTS"
  grep -q "deep review model refused" "$POSTED_COMMENTS"
  ! grep -q "fix-requested" "$POSTED_COMMENTS" || false
  [ ! -s "$POSTED_REVIEW" ]
}

@test "deep engine: the first model refuses, the second answers; one record each" {
  export DEEP_ONE_MODE=refusal
  deep
  [ "$status" -eq 0 ]
  [[ "$output" == *"done"* ]]
  [[ "$output" != *'"stop_reason"'* ]]
  [ "$(cat "$CLAUDE_CALLS")" = "$(printf 'review %s\nreview %s' "$DEEP_ONE" "$DEEP_TWO")" ]
  [ "$(deep_records)" = "$(printf '["%s","refusal",2468,6]\n["%s","ok",1000,100]' "$DEEP_ONE" "$DEEP_TWO")" ]
  [ "$(jq -r .decision "$OUTPUT_FILE")" = "approve" ]
}

@test "deep engine: every model refuses, with exit code 0 or 1: failure, envelope, no verdict" {
  export DEEP_ONE_MODE=refusal-rc0 DEEP_TWO_MODE=refusal
  deep
  [ "$status" -eq 1 ]
  [[ "$output" == *"$REFUSAL"* ]]
  [ ! -e "$OUTPUT_FILE" ]
  [ "$(deep_records)" = "$(printf '["%s","refusal",2468,6]\n["%s","refusal",2468,6]' "$DEEP_ONE" "$DEEP_TWO")" ]
}

@test "deep engine: an answered call is recorded as ok, under the model that answered" {
  export DEEP_ONE_MODE=ratelimit
  deep
  [ "$status" -eq 0 ]
  [ "$(deep_records)" = "[\"$DEEP_TWO\",\"ok\",1000,100]" ]
}

@test "deep engine: time spent on a throttled model is not charged to the next one" {
  # The first deep model throttles after two seconds.
  mv "$TEST_DIR/bin/claude" "$TEST_DIR/bin/claude-stub"
  printf '#!/bin/bash\ncase "$*" in *"--model $SLOW_MODEL "*) sleep 2 ;; esac\nexec claude-stub "$@"\n' > "$TEST_DIR/bin/claude"
  chmod +x "$TEST_DIR/bin/claude"
  deep_ms() { jq -c 'select(.tier == "deep") | [.model, .outcome, (.duration_ms != null and .duration_ms < 2000)]' "$TOKEN_LOG_FILE"; }

  export SLOW_MODEL="$DEEP_ONE" DEEP_ONE_MODE=ratelimit DEEP_TWO_MODE=refusal
  export CLAUDE_DEEP_MODEL_CHAIN="$DEEP_ONE,$DEEP_TWO,$SECOND"
  deep
  [ "$status" -eq 0 ]
  [ "$(deep_ms)" = "$(printf '["%s","refusal",true]\n["%s","ok",true]' "$DEEP_TWO" "$SECOND")" ]

  # Refused, throttled, answered: the answer is not charged for the throttled call.
  : > "$TOKEN_LOG_FILE"
  export SLOW_MODEL="$DEEP_TWO" DEEP_ONE_MODE=refusal DEEP_TWO_MODE=ratelimit
  deep
  [ "$status" -eq 0 ]
  [ "$(deep_ms)" = "$(printf '["%s","refusal",true]\n["%s","ok",true]' "$DEEP_ONE" "$SECOND")" ]
}

@test "deep engine: another engine's record has no outcome, as its refusals are not detected" {
  printf '#!/bin/bash\ncat > /dev/null\necho done\n' > "$TEST_DIR/bin/gemini"
  chmod +x "$TEST_DIR/bin/gemini"
  export REVIEW_ENGINE=gemini GOOGLE_API_KEY=fake
  deep
  [ "$status" -eq 0 ]
  [ "$(jq -c 'select(.tier == "deep") | [.engine, has("outcome")]' "$TOKEN_LOG_FILE")" = '["gemini",false]' ]
}

@test "deep engine: a refusal is found with token logging off" {
  export DEEP_ONE_MODE=refusal
  unset TOKEN_LOG_FILE
  source "$REPO_ROOT/scripts/engine.sh"
  echo "prompt" > "$TEST_DIR/prompt.md"
  export OUTPUT_FILE="$TEST_DIR/deep.json"
  run run_agentic "$TEST_DIR/prompt.md" "$ENGINE_DEEP_MODEL" deep
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$CLAUDE_CALLS")" -eq 2 ]
}

@test "deep engine: a verdict file written by a model that then refused is removed" {
  export DEEP_ONE_MODE=late-refusal DEEP_TWO_MODE=silent
  deep
  [ "$status" -eq 0 ]
  [ ! -e "$OUTPUT_FILE" ]
}

@test "deep engine: another tier's refusal still ends its chain" {
  export CLAUDE_AUDIT_MODEL_CHAIN="$DEEP_ONE,$DEEP_TWO" DEEP_ONE_MODE=refusal
  deep "$DEEP_ONE" audit
  [ "$status" -eq 1 ]
  [ "$(cat "$CLAUDE_CALLS")" = "review $DEEP_ONE" ]
}

@test "deep: the first model refuses and the second reviews the PR" {
  export DEEP_ONE_MODE=refusal
  review_deep
  assert_escalated
  grep -qx "review $DEEP_TWO" "$CLAUDE_CALLS"
  [ "$(deep_records | jq -c '.[0:2]')" = "$(printf '["%s","refusal"]\n["%s","ok"]' "$DEEP_ONE" "$DEEP_TWO")" ]
}

@test "deep: every model refuses, so the PR goes to a person; 429 in the envelope is no rate limit" {
  export DEEP_ONE_MODE=refusal DEEP_TWO_MODE=refusal-rc0
  review_deep
  assert_handed_to_person
  [[ "$output" != *"rate limit detected"* ]]
  [[ "$output" != *"cascade failed at tier 2"* ]]
}

@test "deep: a refused review goes to a person even with delegation and tier 4 on" {
  export DEEP_ONE_MODE=refusal DEEP_TWO_MODE=refusal PR_REVIEW_ADJUDICATE=true DELEGATION_ORGS=combsmith
  review_deep
  assert_handed_to_person
  [[ "$output" != *"[tier4]"* ]]
}

@test "deep: an approval written before the refusal is never used" {
  export DEEP_ONE_MODE=late-refusal DEEP_TWO_MODE=late-refusal
  review_deep
  assert_handed_to_person
}

@test "deep: a real rate limit still exits 2, also after a refusal" {
  export DEEP_ONE_MODE=ratelimit DEEP_TWO_MODE=ratelimit
  review_deep
  [ "$status" -eq 2 ]
  export DEEP_ONE_MODE=refusal
  : > "$CLAUDE_CALLS"
  run bash "$REPO_ROOT/scripts/review-one-pr.sh" "$PR_URL"
  echo "$output" >&2
  grep -qx "review $DEEP_TWO" "$CLAUDE_CALLS"
  [ "$status" -eq 2 ]
  [[ "$output" == *"[tier2] rate limit detected"* ]]
}
