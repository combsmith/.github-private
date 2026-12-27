#!/usr/bin/env bats
# The dev-lead-retry.sh sweep step for merge-queue ejections
# (scan_pr_for_queue_ejections, scripts/lib/merge-queue-ejection.sh): one action
# per removal, the marker posted before the dispatch and withdrawn when it fails,
# escalation to needs-human-review with one notice.

bats_require_minimum_version 1.5.0

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
RETRY_SCRIPT="$SCRIPT_DIR/scripts/dev-lead-retry.sh"

H1="1111111111111111111111111111111111111111"
MG="9999999999999999999999999999999999999999"

setup() {
  MOCK_BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$MOCK_BIN"
  export PATH="$MOCK_BIN:$PATH"
  export DRY_RUN="false"
  export GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  : > "$GH_LOG"
  export DEV_LEAD_USER="don-petry" PR_REVIEW_USER="donpetry-bot"
  export MQE_NOW_EPOCH=1798372800   # 2026-12-27T12:00:00Z
  export AUTOMATION_BOT_LOGINS="donpetry-bot"
  export PR_JSON
  PR_JSON=$(jq -cn --arg h "$H1" '{state: "open", head: {sha: $h, repo: {full_name: "owner/repo"}}, user: {login: "don-petry"}, labels: []}')
  # The queue read the stub returns: EVENTS (timeline nodes) and COMMENTS (nodes).
  export REASON="CI_FAILURE" BEFORE="$H1" EVENTS="" COMMENTS="[]" QUEUED=null
  # Merge-group runs and check runs.
  export MG_RUNS MG_CHECKS
  MG_RUNS=$(jq -cn --arg s "$MG" '{workflow_runs: [{head_branch: "gh-readonly-queue/main/pr-7-abc", head_sha: $s, created_at: "2026-12-27T09:50:00Z"}]}')
  MG_CHECKS='{"check_runs":[{"name":"unit","conclusion":"failure","details_url":"https://x/1","id":11,"started_at":"2026-12-27T09:51:00Z","app":{"slug":"github-actions"}},{"name":"lint","conclusion":"success","details_url":"https://x/2","id":12,"started_at":"2026-12-27T09:51:00Z","app":{"slug":"github-actions"}}]}'
  export REQUIRED='["unit","lint"]'
  # Failure knobs (exported so the stub sees them).
  export DISPATCH_FAILS="" POST_FAILS="" RUNS_FAIL="" RULES_FAIL="" ISSUES_FAIL="" LABEL_FAILS="" READ_FAILS=""
  export MARKER_LOGIN="don-petry" OPEN_ISSUES="[]" LIVE_HEAD="$H1"
  cat > "$MOCK_BIN/gh" <<'GHEOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in
  *"/dispatches"*) cat > "$GH_LOG.payload"; [ -n "${DISPATCH_FAILS:-}" ] && exit 1; exit 0 ;;
  *"api graphql"*"timelineItems"*)
    [ -n "${READ_FAILS:-}" ] && exit 1
    ev="${EVENTS:-}"
    if [ -z "$ev" ]; then
      ev=$(jq -cn --arg r "$REASON" --arg b "$BEFORE" '[{__typename: "AddedToMergeQueueEvent", createdAt: "2026-12-27T09:45:00Z"}, {__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T10:00:00Z", reason: $r, beforeCommit: (if $b == "" then null else {oid: $b} end)}]')
    fi
    jq -cn --arg h "${LIVE_HEAD:-1111111111111111111111111111111111111111}" --argjson ev "$ev" --argjson c "$COMMENTS" --argjson q "$QUEUED" \
      '{data: {repository: {pullRequest: {state: "OPEN", headRefOid: $h, baseRefName: "main", mergeQueueEntry: $q,
        labels: {nodes: []}, timelineItems: {nodes: $ev}, comments: {nodes: $c}, reviews: {nodes: []}}}}}' ;;
  *"--method POST"*"/issues/7/comments"*|*"-X POST"*"/issues/7/comments"*)
    [ -n "${POST_FAILS:-}" ] && exit 1
    echo "888 ${MARKER_LOGIN:-don-petry}" ;;
  *"-X DELETE"*) exit 0 ;;
  *"/labels"*) [ -n "${LABEL_FAILS:-}" ] && exit 1; echo "[]" ;;
  *"actions/runs?event=merge_group"*) [ -n "${RUNS_FAIL:-}" ] && exit 1; printf '%s' "$MG_RUNS" ;;
  *"/check-runs"*) printf '%s' "$MG_CHECKS" ;;
  *"/status"*) echo '[]' ;;
  *"rules/branches/main"*) [ -n "${RULES_FAIL:-}" ] && exit 1; printf '%s' "$REQUIRED" ;;
  *"issues?state=all&creator=don-petry"*) [ -n "${ISSUES_FAIL:-}" ] && exit 1; printf '%s' "${OPEN_ISSUES:-[]}" ;;
  *"-X POST"*"repos/owner/repo/issues "*|*"-X POST repos/owner/repo/issues"*) echo '{"number":99}' ;;
  *"pr merge"*) exit 0 ;;
  *"pr comment"*) exit 0 ;;
  *"/pulls/7"*) printf '%s' "$PR_JSON" ;;
  *) echo "[]" ;;
esac
GHEOF
  chmod +x "$MOCK_BIN/gh"
  # shellcheck source=/dev/null
  source "$RETRY_SCRIPT"
  pr_resume_suppressed() { return 1; }
}

scan() { run scan_pr_for_queue_ejections owner/repo 7; }
payload() { cat "$GH_LOG.payload"; }
marker_posts() { grep -c -- "dev-lead-mq-ejection removal=2026-12-27T10:00:00Z sha=${H1}" "$GH_LOG" || true; }

@test "sweep: a failed group dispatches fix-ci with the merge group's failed checks, marker first" {
  scan
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "1" ]
  [ "$(jq -r '.event_type' <<<"$(payload)")" = dev-lead-ci-failure ]
  [ "$(jq -r '.client_payload.head_sha' <<<"$(payload)")" = "$H1" ]
  [ "$(jq -c '[.client_payload.checks[].name]' <<<"$(payload)")" = '["unit"]' ]
  [ "$(jq -r '.client_payload.checks[0].details_url' <<<"$(payload)")" = "https://x/1" ]
  [ "$(jq -r '.client_payload.checks[0].id' <<<"$(payload)")" = "11" ]
  [ "$(marker_posts)" -eq 1 ]
  grep -q "class=failed action=fix-ci" "$GH_LOG"
  # The marker is posted before the dispatch.
  [ "$(grep -n 'dev-lead-mq-ejection' "$GH_LOG" | head -1 | cut -d: -f1)" -lt "$(grep -n '/dispatches' "$GH_LOG" | cut -d: -f1)" ]
}

@test "sweep: a conflict dispatches the rebase intent" {
  REASON=MERGE_CONFLICT
  scan
  [ "${lines[-1]}" = "1" ]
  [ "$(jq -r '.event_type + " " + .client_payload.intent_type' <<<"$(payload)")" = "dev-lead-reviews-retry rebase" ]
  grep -q "class=conflict action=rebase" "$GH_LOG"
}

@test "sweep: a removal already marked by dev-lead is not acted on again" {
  COMMENTS=$(jq -cn --arg b "<!-- dev-lead-mq-ejection removal=2026-12-27T10:00:00Z sha=${H1} class=failed action=fix-ci -->" \
    '[{author: {login: "don-petry"}, createdAt: "2026-12-27T10:01:00Z", lastEditedAt: null, isMinimized: false, body: $b}]')
  scan
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "/dispatches" "$GH_LOG"
}

@test "sweep: a failed dispatch withdraws the marker, so the next tick tries again" {
  DISPATCH_FAILS=1
  scan
  [ "${lines[-1]}" = "0" ]
  grep -q -- "-X DELETE repos/owner/repo/issues/comments/888" "$GH_LOG"
}

@test "sweep: a marker that comes back under another login is withdrawn and nothing is dispatched" {
  MARKER_LOGIN=someone-else
  scan
  [ "${lines[-1]}" = "0" ]
  grep -q -- "-X DELETE repos/owner/repo/issues/comments/888" "$GH_LOG"
  run ! grep -q "/dispatches" "$GH_LOG"
}

@test "sweep: an unposted marker dispatches nothing (dedup unavailable)" {
  POST_FAILS=1
  scan
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "/dispatches" "$GH_LOG"
}

@test "sweep: a failed group whose merge-group checks cannot be found escalates (fail closed)" {
  RUNS_FAIL=1
  scan
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "/dispatches" "$GH_LOG"
  grep -q "labels" "$GH_LOG"
  grep -q "class=failed action=escalate" "$GH_LOG"
}

@test "sweep: an unknown reason escalates — needs-human-review, one notice with the marker, auto-merge off" {
  REASON=ROLL_BACK
  scan
  [ "${lines[-1]}" = "0" ]
  grep -q "needs-human-review" "$GH_LOG"
  grep -q "class=unknown action=escalate" "$GH_LOG"
  run ! grep -q "/dispatches" "$GH_LOG"
}

@test "sweep: the second ejection since the last human interaction escalates instead of acting" {
  EVENTS=$(jq -cn --arg h "$H1" '[
    {__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T09:00:00Z", reason: "CI_FAILURE", beforeCommit: {oid: "0000000000000000000000000000000000000000"}},
    {__typename: "AddedToMergeQueueEvent", createdAt: "2026-12-27T09:30:00Z"},
    {__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T10:00:00Z", reason: "CI_FAILURE", beforeCommit: {oid: $h}}]')
  scan
  [ "${lines[-1]}" = "0" ]
  grep -q "class=failed action=escalate" "$GH_LOG"
  grep -q "needs-human-review" "$GH_LOG"
  run ! grep -q "/dispatches" "$GH_LOG"
}

@test "sweep: a timeout with a required context that never reported on the merge group escalates and files one issue" {
  REASON=CI_TIMEOUT
  REQUIRED='["unit","lint","SonarCloud"]'
  scan
  [ "${lines[-1]}" = "0" ]
  grep -q "class=timeout action=escalate" "$GH_LOG"
  grep -q "needs-human-review" "$GH_LOG"
  grep -q "dev-lead-mq-config-defect context=SonarCloud" "$GH_LOG"
  run ! grep -q "/dispatches" "$GH_LOG"
}

@test "sweep: the config-defect issue is not filed twice" {
  REASON=CI_TIMEOUT
  REQUIRED='["unit","lint","SonarCloud"]'
  OPEN_ISSUES='[{"number":5,"user":{"login":"don-petry"},"body":"<!-- dev-lead-mq-config-defect context=SonarCloud -->\nx"}]'
  scan
  grep -q "class=timeout action=escalate" "$GH_LOG"
  run ! grep -q -- "-X POST repos/owner/repo/issues -f title" "$GH_LOG"
}

@test "sweep: a group older than the enqueue the removal ended is not used (no stale failures)" {
  MG_RUNS=$(jq -cn --arg s "$MG" '{workflow_runs: [{head_branch: "gh-readonly-queue/main/pr-7-abc", head_sha: $s, created_at: "2026-12-27T09:40:00Z"}]}')
  scan
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "/dispatches" "$GH_LOG"
  grep -q "class=failed action=escalate" "$GH_LOG"
}

@test "sweep: the hold label failing leaves the removal unmarked (the next sweep tries again) and says so once" {
  REASON=ROLL_BACK LABEL_FAILS=1
  scan
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "action=escalate" "$GH_LOG"
  grep -q "pr comment\|hold-failed" "$GH_LOG"
}

@test "sweep: a removal older than MQE_MAX_AGE_DAYS is history, not acted on" {
  MQE_NOW_EPOCH=$(( 1798372800 + 8 * 86400 ))
  scan
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "/dispatches\|/labels" "$GH_LOG"
}

@test "sweep: manual dequeue, a queued PR, a new commit and an unreadable read do nothing" {
  REASON=MANUAL
  scan
  [ "${lines[-1]}" = "0" ]
  : > "$GH_LOG"; REASON=CI_FAILURE QUEUED='{"id":"MQE_1"}'
  scan
  [ "${lines[-1]}" = "0" ]
  : > "$GH_LOG"; QUEUED=null LIVE_HEAD="2222222222222222222222222222222222222222"
  scan
  [ "${lines[-1]}" = "0" ]
  : > "$GH_LOG"; unset LIVE_HEAD; READ_FAILS=1
  scan
  [ "${lines[-1]}" = "0" ]
  [[ "$output" == *"could not read"* ]]
  run ! grep -q "/dispatches\|/comments\|/labels" "$GH_LOG"
}

@test "sweep: only dev-lead's own PRs from this repository, and never a suppressed one" {
  PR_JSON=$(jq -cn --arg h "$H1" '{state: "open", head: {sha: $h, repo: {full_name: "owner/repo"}}, user: {login: "someone"}, labels: []}')
  scan
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "graphql" "$GH_LOG"
  PR_JSON=$(jq -cn --arg h "$H1" '{state: "open", head: {sha: $h, repo: {full_name: "fork/repo"}}, user: {login: "don-petry"}, labels: []}')
  scan
  [ "${lines[-1]}" = "0" ]
  pr_resume_suppressed() { return 0; }
  PR_JSON=$(jq -cn --arg h "$H1" '{state: "open", head: {sha: $h, repo: {full_name: "owner/repo"}}, user: {login: "don-petry"}, labels: []}')
  scan
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "graphql" "$GH_LOG"
}

@test "sweep: DRY_RUN posts and dispatches nothing" {
  DRY_RUN=true
  scan
  [ "$status" -eq 0 ]
  run ! grep -q "/dispatches\|--method POST\|-X POST" "$GH_LOG"
}

@test "scan_repo: the ejection step runs under the one-dispatch-per-PR rule" {
  grep -q 'dispatched=$(scan_pr_for_queue_ejections "$repo" "$pr_number")' "$RETRY_SCRIPT"
}
