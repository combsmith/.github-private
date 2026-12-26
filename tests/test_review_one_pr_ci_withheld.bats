#!/usr/bin/env bats
# #2945: a verdict withheld only for unfinished CI must not be final.
#
# Incident (PR #2939 at f9ce202, 2026-12-23): the CI gate counted only required
# checks and passed while the bats shards were still running. The review looked at
# every check, found nothing to change, and withheld approval because of them. That
# verdict was final at the commit, so the PR sat green and unapproved.
#
# Two fixes, both covered here:
#   - the gate waits for running non-required checks, within CI_PENDING_MAX_AGE_SEC;
#   - a verdict withheld only for CI carries `decision=ci-withheld`, and the same
#     commit is reviewed again once the checks finish without a new failure.
#
# Offline and stubbed. Run with: bats tests/test_review_one_pr_ci_withheld.bats

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  export REVIEW_SCRIPT="$REPO_ROOT/scripts/review-one-pr.sh"
  # shellcheck source=../scripts/lib/ci-status.sh
  source "$REPO_ROOT/scripts/lib/ci-status.sh"
  # shellcheck source=../scripts/lib/ci-withheld.sh
  source "$REPO_ROOT/scripts/lib/ci-withheld.sh"

  export SHA="f9ce202000000000000000000000000000000000"
  export PR_URL="https://github.com/combsmith/.github-private/pull/2939"
  export TEST_DIR="$BATS_TEST_TMPDIR"
  mkdir -p "$TEST_DIR/bin"
  ln -s "$REPO_ROOT/prompts" "$TEST_DIR/prompts"
  cd "$TEST_DIR"
  export SNAPSHOT="$TEST_DIR/snapshot.json"
  export GH_LOG="$TEST_DIR/gh_calls.log"
  : > "$GH_LOG"

  # The ruleset requires CodeQL only; `bats` is a non-required check.
  cat > "$TEST_DIR/bin/gh" <<'GHEOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_LOG"
if [ "$1" = "pr" ] && [ "$2" = "view" ]; then
  jqf=""; prev=""
  for a in "$@"; do
    [ "$prev" = "--jq" ] && jqf="$a"
    prev="$a"
  done
  if [ -n "$jqf" ]; then jq -r "$jqf" "$SNAPSHOT"; else cat "$SNAPSHOT"; fi
  exit 0
fi
if [ "$1" = "api" ]; then
  case "$*" in
    *rules/branches*) printf '%s' '["CodeQL"]'; exit 0 ;;
    *reviewThreads*) printf '%s' '{"data":{"resource":{"reviewThreads":{"pageInfo":{"hasNextPage":false},"nodes":[]}}}}' ;;
    *pushedDate*)    printf '%s' '{"data":{"resource":{"commits":{"nodes":[{"commit":{"pushedDate":"2020-01-01T00:00:00Z","committer":{"date":"2020-01-01T00:00:00Z"}}}]}}}}' ;;
    *graphql*)       printf '%s\n' '2020-01-01T00:00:00Z' ;;
  esac
  exit 0
fi
exit 0
GHEOF
  chmod +x "$TEST_DIR/bin/gh"
  for e in claude copilot gemini; do
    printf '#!/bin/bash\necho "$0" >> "$TEST_DIR/engine.log"\nexit 0\n' > "$TEST_DIR/bin/$e"
    chmod +x "$TEST_DIR/bin/$e"
  done
  export PATH="$TEST_DIR/bin:$PATH"
  export REVIEW_ENGINE="claude" GH_TOKEN="fake" DRY_RUN="true" BOT_USER="donpetry-bot"
  unset FORCE_REVIEW FORCE_RE_REVIEW CI_PENDING_MAX_AGE_SEC
}

GREEN='{"name":"CodeQL","status":"COMPLETED","conclusion":"SUCCESS"}'
BATS_GREEN='{"name":"bats","status":"COMPLETED","conclusion":"SUCCESS"}'
BATS_RED='{"name":"bats","status":"COMPLETED","conclusion":"FAILURE"}'
DRIFT_RED='{"name":"template-drift","status":"COMPLETED","conclusion":"FAILURE"}'

bats_running() { # <seconds ago>
  jq -cn --argjson t "$(( $(date -u +%s) - $1 ))" \
    '{name:"bats", status:"IN_PROGRESS", conclusion:null, startedAt:($t | todate)}'
}

# write_snapshot <rollup> [marker-body] [author]
write_snapshot() {
  jq -n --arg sha "$SHA" --argjson r "$1" --arg body "${2:-}" --arg a "${3:-donpetry-bot}" '{
    headRefOid: $sha, baseRefName: "main", statusCheckRollup: $r, reviewDecision: "",
    reviews: [], labels: [], closingIssuesReferences: [], body: "PR body",
    comments: (if $body == "" then [] else
      [{author: {login: $a}, createdAt: "2026-12-23T15:20:00Z", body: $body}] end)
  }' > "$SNAPSHOT"
}

withheld_marker() { # <red-json>
  printf '<!-- pr-review-agent v1 sha=%s --> %s\n\nwaiting for CI' "$SHA" "$(ci_withheld_marker LOW "$1")"
}

run_review() {
  run timeout 30 bash "$REVIEW_SCRIPT" "$PR_URL"
  echo "status=$status" >&2
  echo "$output" >&2
}

# ── the gate and the review agree on running checks (AC1) ─────────────────────

@test "gate: a running non-required check defers the review" {
  write_snapshot "[$GREEN,$(bats_running 60)]"
  run_review
  [ "$status" -eq 100 ]
  [[ "$output" == *'"reason":"ci-pending"'* ]]
}

@test "gate: a non-required check running past the bound no longer defers" {
  write_snapshot "[$GREEN,$(bats_running 7200)]"
  run_review
  [[ "$output" == *"ci-pending bounded out"* ]]
  [[ "$output" != *'"reason":"ci-pending"'* ]]
}

@test "gate: CI_PENDING_MAX_AGE_SEC sets the bound for non-required checks" {
  export CI_PENDING_MAX_AGE_SEC=30
  write_snapshot "[$GREEN,$(bats_running 60)]"
  run_review
  [[ "$output" != *'"reason":"ci-pending"'* ]]
}

@test "gate: FORCE_REVIEW does not wait for a non-required check" {
  export FORCE_REVIEW=true FORCE_REVIEW_POLL_ATTEMPTS=1 FORCE_REVIEW_POLL_INTERVAL_SEC=1
  write_snapshot "[$GREEN,$(bats_running 60)]"
  run_review
  [[ "$output" != *"ci-pending-after-poll"* ]]
  [[ "$output" != *"waiting 1s for checks"* ]]
}

@test "gate: a failing non-required check still does not block (#1795)" {
  write_snapshot "[$GREEN,$DRIFT_RED]"
  run_review
  [[ "$output" == *"proceeding past non-required failing check"* ]]
  [[ "$output" != *'"reason":"ci-'* ]]
}

# ── same-commit re-review (AC2, AC3, AC4) ─────────────────────────────────────

@test "withheld for CI, then green: the same commit is reviewed again" {
  write_snapshot "[$GREEN,$BATS_GREEN]" "$(withheld_marker '[]')"
  run_review
  [[ "$output" == *"withheld only for unfinished CI"* ]]
  [[ "$output" != *"already-reviewed-at-head"* ]]
  [ "$status" -ne 100 ]
  [ -s "$TEST_DIR/engine.log" ]
}

@test "withheld for CI, then a non-required check fails: not reviewed again" {
  write_snapshot "[$GREEN,$BATS_RED]" "$(withheld_marker '[]')"
  run_review
  [ "$status" -eq 100 ]
  [[ "$output" == *'"reason":"ci-withheld-failed"'* ]]
}

@test "withheld for CI, then a required check fails: the ci-failing gate holds it" {
  write_snapshot "[{\"name\":\"CodeQL\",\"status\":\"COMPLETED\",\"conclusion\":\"FAILURE\"},$BATS_GREEN]" "$(withheld_marker '[]')"
  run_review
  [ "$status" -eq 100 ]
  [[ "$output" == *'"reason":"ci-failing"'* ]]
}

@test "withheld for CI: a check already red at that review does not hold the re-review" {
  write_snapshot "[$GREEN,$BATS_GREEN,$DRIFT_RED]" "$(withheld_marker '["template-drift"]')"
  run_review
  [[ "$output" == *"withheld only for unfinished CI"* ]]
  [ "$status" -ne 100 ]
  [ -s "$TEST_DIR/engine.log" ]
}

@test "withheld for CI, still running within the bound: not reviewed again yet" {
  write_snapshot "[$GREEN,$(bats_running 60)]" "$(withheld_marker '[]')"
  run_review
  [ "$status" -eq 100 ]
  [[ "$output" != *"withheld only for unfinished CI"* ]]
}

@test "withheld for CI, a check hung past the bound: reviewed again, not held forever" {
  write_snapshot "[$GREEN,$(bats_running 7200)]" "$(withheld_marker '[]')"
  run_review
  [ "$status" -ne 100 ]
  [[ "$output" == *"withheld only for unfinished CI"* ]]
  [[ "$output" != *'"reason":"ci-withheld-pending"'* ]]
  [ -s "$TEST_DIR/engine.log" ]
}

@test "withheld for CI, then failing: FORCE_RE_REVIEW does not bypass the hold" {
  export FORCE_RE_REVIEW=true
  write_snapshot "[$GREEN,$BATS_RED]" "$(withheld_marker '[]')"
  run_review
  [ "$status" -eq 100 ]
  [[ "$output" == *'"reason":"ci-withheld-failed"'* ]]
}

@test "a real finding stays final at the commit" {
  write_snapshot "[$GREEN,$BATS_GREEN]" "<!-- pr-review-agent v1 sha=$SHA --> <!-- decision=fix-requested risk=LOW -->"
  run_review
  [ "$status" -eq 100 ]
  [[ "$output" == *'"reason":"already-reviewed-at-head"'* ]]
}

@test "a real finding that quotes the ci-withheld marker stays final" {
  write_snapshot "[$GREEN,$BATS_GREEN]" "<!-- pr-review-agent v1 sha=$SHA --> <!-- decision=fix-requested risk=LOW -->
$(withheld_marker '[]')"
  run_review
  [ "$status" -eq 100 ]
  [[ "$output" == *'"reason":"already-reviewed-at-head"'* ]]
}

# ── lib ───────────────────────────────────────────────────────────────────────

@test "lib: the marker round-trips check names that would break an HTML comment" {
  local red='["a --> b","x / y (1, 2)"]'
  run ci_withheld_red "$(withheld_marker "$red")" "$SHA"
  [ "$status" -eq 0 ]
  [ "$output" = "$red" ]
}

@test "lib: a marker for another commit, or a malformed one, is not ci-withheld" {
  run ci_withheld_red "$(withheld_marker '[]')" "0000000000000000000000000000000000000000"
  [ "$status" -ne 0 ]
  run ci_withheld_red "<!-- pr-review-agent v1 sha=$SHA --> <!-- decision=ci-withheld risk=LOW red=!! -->" "$SHA"
  [ "$status" -ne 0 ]
}

@test "lib: the newest marker counts only when pr-review's own account wrote it" {
  write_snapshot "[$GREEN]" "$(withheld_marker '[]')" "stranger"
  run ci_withheld_latest_marker "$(cat "$SNAPSHOT")" donpetry-bot
  [ -z "$output" ]
}

@test "lib: state is unreadable, never ready, when the rollup is not an array" {
  run ci_withheld_state 'null' '[]'
  [ "$output" = "unreadable" ]
  run ci_withheld_state 'not json' '[]'
  [ "$output" = "unreadable" ]
}

@test "lib: agent and own checks never count as unfinished CI" {
  run ci_external_checks '[{"name":"review","status":"IN_PROGRESS"},{"name":"dev-lead / dispatch","status":"QUEUED"}]' pending
  [ "$output" = "[]" ]
}

@test "lib: state treats a hung check as finished, but a failure stays a failure" {
  run ci_withheld_state "[$GREEN,$(bats_running 7200)]" '[]'
  [ "$output" = "ready" ]
  run ci_withheld_state "[$GREEN,$(bats_running 60)]" '[]'
  [ "$output" = "pending" ]
  run ci_withheld_state "[$GREEN,$(bats_running 7200),$DRIFT_RED]" '[]'
  [ "$output" = "failed: template-drift" ]
}

@test "lib: a cancelled non-required check counts as finished" {
  run ci_withheld_state "[$GREEN,{\"name\":\"bats\",\"status\":\"COMPLETED\",\"conclusion\":\"CANCELLED\"}]" '[]'
  [ "$output" = "ready" ]
}

@test "lib: a same-name check failing later is not hidden by the red baseline" {
  local a='{"name":"CodeQL","workflowName":"CodeQL","status":"COMPLETED","conclusion":"FAILURE"}'
  local b='{"name":"CodeQL","workflowName":"","status":"COMPLETED","conclusion":"FAILURE"}'
  local red; red=$(ci_external_checks "[$a]" failing keyed)
  run ci_withheld_state "[$a]" "$red"
  [ "$output" = "ready" ]
  run ci_withheld_state "[$a,$b]" "$red"
  [[ "$output" == "failed: CodeQL" ]]
}

@test "lib: a plain-name baseline from an older marker still matches" {
  local a='{"name":"CodeQL","workflowName":"CodeQL","status":"COMPLETED","conclusion":"FAILURE"}'
  run ci_withheld_state "[$a]" '["CodeQL"]'
  [ "$output" = "ready" ]
}

claim() { printf '%s' "$1" > "$TEST_DIR/v.json"; ci_withheld_claim_valid "$TEST_DIR/v.json" "$2" "${3:-}"; }
CLAIM='{"decision":"escalate","risk":"LOW","ci_pending_only":true,"findings":[{"severity":"info","category":"ci-pending"}]}'

@test "lib: a claim holds while a check runs, or when one finished after the gate" {
  run claim "$CLAIM" "[$(bats_running 60)]"
  [ "$status" -eq 0 ]
  local done='[{"name":"bats","status":"COMPLETED","conclusion":"SUCCESS","completedAt":"2026-12-23T15:37:00Z"}]'
  run claim "$CLAIM" "$done" "2026-12-23T15:20:00Z"
  [ "$status" -eq 0 ]
  run claim "$CLAIM" "$done" "2026-12-23T15:40:00Z"
  [ "$status" -ne 0 ]
}

@test "lib: a claim fails with no running check, a HIGH risk, a real finding, or no flag" {
  run claim "$CLAIM" "[$BATS_GREEN]"
  [ "$status" -ne 0 ]
  local r; r="[$(bats_running 60)]"
  run claim "$(jq -c '.risk="HIGH"' <<< "$CLAIM")" "$r"
  [ "$status" -ne 0 ]
  run claim "$(jq -c '.findings += [{severity:"major",category:"correctness"}]' <<< "$CLAIM")" "$r"
  [ "$status" -ne 0 ]
  run claim "$(jq -c '.ci_pending_only="true"' <<< "$CLAIM")" "$r"
  [ "$status" -ne 0 ]
  run claim "$(jq -c '.adjudication={decision:"request_changes"}' <<< "$CLAIM")" "$r"
  [ "$status" -ne 0 ]
}

@test "lib: a minor or mislabelled finding disqualifies the claim" {
  local r; r="[$(bats_running 60)]"
  run claim "$(jq -c '.findings += [{severity:"minor",category:"correctness"}]' <<< "$CLAIM")" "$r"
  [ "$status" -ne 0 ]
  run claim "$(jq -c '.findings += [{severity:"major",category:"ci-pending"}]' <<< "$CLAIM")" "$r"
  [ "$status" -ne 0 ]
  run claim "$(jq -c '.findings += [{category:"ci-pending"}]' <<< "$CLAIM")" "$r"
  [ "$status" -ne 0 ]
}

@test "lib: pending_at_gate accepts a status that was running at the gate and has finished" {
  run claim "$CLAIM" "[$BATS_GREEN]"
  [ "$status" -ne 0 ]
  run ci_withheld_claim_valid <(printf '%s' "$CLAIM") "[$BATS_GREEN]" "" '["ci/status"]'
  [ "$status" -eq 0 ]
}

@test "lib: a terminal StatusContext created after the gate counts" {
  local ctx='{"context":"ci/status","state":"SUCCESS","createdAt":"2026-12-23T15:37:00Z"}'
  run claim "$CLAIM" "[$ctx]" "2026-12-23T15:20:00Z"
  [ "$status" -eq 0 ]
  run claim "$CLAIM" "[$ctx]" "2026-12-23T15:40:00Z"
  [ "$status" -ne 0 ]
}

@test "lib: ci_withheld_latest_when returns the newest marker's timestamp" {
  write_snapshot "[$GREEN]" "$(withheld_marker '[]')"
  run ci_withheld_latest_when "$(cat "$SNAPSHOT")" donpetry-bot
  [ "$output" = "2026-12-23T15:20:00Z" ]
}

@test "lib: a claim needs a well-formed findings array with the ci-pending entry" {
  local r; r="[$(bats_running 60)]"
  run claim "$(jq -c 'del(.findings)' <<< "$CLAIM")" "$r"
  [ "$status" -ne 0 ]
  run claim "$(jq -c '.findings=["x"]' <<< "$CLAIM")" "$r"
  [ "$status" -ne 0 ]
  run claim "$(jq -c '.findings=[]' <<< "$CLAIM")" "$r"
  [ "$status" -ne 0 ]
}

@test "lib: a tier-4 record that keeps the CI-only escalate still holds, a replacement does not" {
  local r; r="[$(bats_running 60)]"
  run claim "$(jq -c '.adjudication={decision:"escalate",guard:""}' <<< "$CLAIM")" "$r"
  [ "$status" -eq 0 ]
  run claim "$(jq -c '.adjudication={decision:""}' <<< "$CLAIM")" "$r"
  [ "$status" -eq 0 ]
  run claim "$(jq -c '.adjudication={decision:"escalate",guard:"audit-high"}' <<< "$CLAIM")" "$r"
  [ "$status" -ne 0 ]
}

@test "lib: an empty-workflow failure does not hide a later same-name failure in a workflow" {
  local a='{"name":"CodeQL","workflowName":"","status":"COMPLETED","conclusion":"FAILURE"}'
  local b='{"name":"CodeQL","workflowName":"CodeQL","status":"COMPLETED","conclusion":"FAILURE"}'
  local red; red=$(ci_external_checks "[$a]" failing keyed)
  run ci_withheld_state "[$a,$b]" "$red"
  [ "$output" = "failed: CodeQL [CodeQL]" ]
}
