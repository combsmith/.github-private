#!/usr/bin/env bats
# Issue #2117 — how scripts/review-one-pr.sh routes the triage (tier 1) result,
# driven end to end with a stubbed run_triage:
#
#   - refusal (exit 1 or exit 0)      → escalate, deep review runs
#   - plain non-JSON                  → exit 1
#   - rate limit                      → exit 2
#   - valid JSON                      → its own escalate value, as before
#
# The script sources engine.sh from its own directory, so the suite runs a copy of
# scripts/ whose engine.sh ends with the stubs. run_agentic only logs its tier and
# fails: every case that reaches a model tier therefore ends in exit 1, and
# $TIERS says which tier it reached.
#
# Run with: bats tests/test_review_one_pr_triage_refusal.bats

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  export FIXED_SHA="d53a7fc6b0718dd3d672fed4eec8394e5d372900"
  export PR_URL="https://github.com/combsmith/.github-private/pull/1703"
  export TEST_DIR="$BATS_TEST_TMPDIR"
  mkdir -p "$TEST_DIR/bin" "$TEST_DIR/repo"
  cp -R "$REPO_ROOT/scripts" "$REPO_ROOT/prompts" "$REPO_ROOT/config" "$TEST_DIR/repo/"
  export REVIEW_SCRIPT="$TEST_DIR/repo/scripts/review-one-pr.sh"
  export TIERS="$TEST_DIR/tiers"; : > "$TIERS"
  cat >> "$TEST_DIR/repo/scripts/engine.sh" <<'EEOF'

run_triage() {
  [[ -z "${STUB_STOP_REASON:-}" ]] || printf '%s\n' "$STUB_STOP_REASON" > "${ENGINE_STOP_REASON_FILE:-/dev/null}"
  printf '%s\n' "${STUB_TRIAGE_OUT:-}"
  return "${STUB_TRIAGE_RC:-0}"
}
run_agentic() { printf '%s %s\n' "$3" "$TRIAGE_RESULT" >> "$TIERS"; return 1; }
run_duck_chain() { return 1; }
EEOF
  cd "$TEST_DIR/repo"
  export SNAPSHOT="$TEST_DIR/snapshot.json" GH_LOG="$TEST_DIR/gh_calls.log"
  : > "$GH_LOG"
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
  path=""
  for a in "$@"; do
    case "$a" in repos/*) path="$a" ;; esac
  done
  case "$path" in
    */pulls/*/reviews)
      printf '[[]]'; exit 0 ;;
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
  export PATH="$TEST_DIR/bin:$PATH"

  export REVIEW_ENGINE="claude" GH_TOKEN="fake-token" BOT_USER="donpetry-bot" DRY_RUN="true"
  export SINGLE_REVIEW_MAX_RETRIES=1 SINGLE_REVIEW_RETRY_DELAY_SEC=0
  unset FORCE_REVIEW PR_REVIEW_ADJUDICATE TOKEN_LOG_FILE STUB_STOP_REASON STUB_TRIAGE_OUT STUB_TRIAGE_RC
}

run_review() {
  run bash "$REVIEW_SCRIPT" "$PR_URL"
  echo "status=$status" >&2; echo "$output" >&2; cat "$TIERS" >&2
}

@test "refusal at exit 1 escalates to deep review" {
  # The CLI's envelope reaches stdout raw; its ids may contain "429".
  export STUB_STOP_REASON=refusal STUB_TRIAGE_RC=1
  export STUB_TRIAGE_OUT='{"type":"result","is_error":true,"stop_reason":"refusal","result":"cannot help","uuid":"a-429-b"}'
  run_review
  [[ "$output" == *"[tier1] triage refusal — escalating to deep review"* ]]
  [[ "$output" == *"[tier2] deep review"* ]]
  ! grep -q "cascade failed at tier 1" <<< "$output" || false
  [ "$(cut -d' ' -f1 "$TIERS")" = "deep" ]
  # The deep prompt reads TRIAGE_RESULT: it must be a well-formed verdict.
  cut -d' ' -f2- "$TIERS" | jq -e '.escalate == true and (.signals | length) == 1 and (.summary | length) > 0'
}

@test "refusal at exit 0 with prose escalates to deep review" {
  export STUB_STOP_REASON=refusal STUB_TRIAGE_OUT="I can't help with that."
  run_review
  [[ "$output" == *"[tier1] triage refusal — escalating to deep review"* ]]
  [ "$(cut -d' ' -f1 "$TIERS")" = "deep" ]
}

@test "refusal outranks a clearing verdict in the refused output" {
  export STUB_STOP_REASON=refusal STUB_TRIAGE_OUT='{"escalate":false,"risk":"LOW","signals":[]}'
  run_review
  [ "$(cut -d' ' -f1 "$TIERS")" = "deep" ]
}

@test "plain non-JSON output still exits 1 at tier 1" {
  export STUB_STOP_REASON=end_turn STUB_TRIAGE_OUT="I refuse. stop_reason: refusal"
  run_review
  [ "$status" -eq 1 ]
  [[ "$output" == *"cascade failed at tier 1 (triage non-JSON)"* ]]
  [ ! -s "$TIERS" ]
}

@test "rate limit still exits 2, whether triage exits 0 or 1" {
  export STUB_TRIAGE_OUT="You've hit your limit"
  run_review
  [ "$status" -eq 2 ]
  export STUB_TRIAGE_RC=1
  run_review
  [ "$status" -eq 2 ]
  [ ! -s "$TIERS" ]
}

@test "a stop reason left by an earlier PR in the batch is not reused" {
  export STUB_STOP_REASON=refusal
  run_review
  [ "$(cut -d' ' -f1 "$TIERS")" = "deep" ]
  : > "$TIERS"
  unset STUB_STOP_REASON
  export STUB_TRIAGE_OUT="not json"
  run_review
  [ "$status" -eq 1 ]
  [ ! -s "$TIERS" ]
}

@test "valid JSON keeps its own decision" {
  export STUB_STOP_REASON=end_turn
  export STUB_TRIAGE_OUT='{"escalate":false,"risk":"LOW","type":"logic","signals":[],"summary":"s"}'
  run_review
  [[ "$output" == *"[tier1] escalate=false risk=LOW"* ]]
  [ "$(cut -d' ' -f1 "$TIERS")" = "single" ]
  : > "$TIERS"
  export STUB_TRIAGE_OUT='{"escalate":true,"risk":"HIGH","type":"logic","signals":["x"],"summary":"s"}'
  run_review
  [[ "$output" == *"[tier1] escalate=true risk=HIGH signals=[x]"* ]]
  [ "$(cut -d' ' -f1 "$TIERS")" = "deep" ]
}
