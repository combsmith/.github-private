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
  # These tests stub the queue reads themselves: drop the suite's merge-queue
  # read shim (mq_gh_shim.bash), which would answer them first.
  unset -f gh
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
  # BEFORE is the removal's beforeCommit: the merge-group commit (T5, #3072).
  export REASON="CI_FAILURE" BEFORE="$MG" EVENTS="" COMMENTS="[]" QUEUED=null
  # The head branch's activity log (REST entries, newest first). Empty: the live
  # head pushed at 08:00, before the removal.
  export ACTIVITY="" ACTIVITY_FAIL=""
  # Merge-group runs and check runs.
  export MG_RUNS MG_CHECKS
  MG_RUNS=$(jq -cn --arg s "$MG" '{workflow_runs: [{head_branch: "gh-readonly-queue/main/pr-7-abc", head_sha: $s, created_at: "2026-12-27T09:50:00Z"}]}')
  MG_CHECKS='{"check_runs":[{"name":"unit","conclusion":"failure","details_url":"https://x/1","id":11,"started_at":"2026-12-27T09:51:00Z","completed_at":"2026-12-27T09:55:00Z","app":{"slug":"github-actions"}},{"name":"lint","conclusion":"success","details_url":"https://x/2","id":12,"started_at":"2026-12-27T09:51:00Z","completed_at":"2026-12-27T09:55:00Z","app":{"slug":"github-actions"}}]}'
  export REQUIRED='["unit","lint"]'
  # The merge-group commit's combined status, every page (gh --paginate concatenates them).
  export STATUSES_OUT='{"state":"pending","statuses":[]}'
  unset EVENTS_MORE
  # Failure knobs (exported so the stub sees them).
  export DISPATCH_FAILS="" POST_FAILS="" RUNS_FAIL="" RULES_FAIL="" ISSUES_FAIL="" LABEL_FAILS="" READ_FAILS=""
  unset COMMENTS_TOTAL
  export MARKER_LOGIN="don-petry" OPEN_ISSUES="[]" LIVE_HEAD="$H1" STATUS_FAILS="" ISSUE_POST_FAILS="" RL_COMMENTS="[]"
  cat > "$MOCK_BIN/gh" <<'GHEOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in
  *"/dispatches"*) cat > "$GH_LOG.payload"; [ -n "${DISPATCH_FAILS:-}" ] && exit 1; exit 0 ;;
  *"api graphql"*"mergeQueueEntry"*"latestOpinionatedReviews"*)
    # merge-queue-state.sh's queue read (mq_pr_is_queued), e.g. before --disable-auto.
    jq -cn --arg h "${LIVE_HEAD:-1111111111111111111111111111111111111111}" --argjson q "$QUEUED" \
      '{data: {repository: {pullRequest: {id: "PR_7", state: "OPEN", headRefOid: $h, mergeQueueEntry: $q, latestOpinionatedReviews: {nodes: []}}}}}' ;;
  *"api graphql"*"timelineItems"*)
    [ -n "${READ_FAILS:-}" ] && exit 1
    ev="${EVENTS:-}"
    if [ -z "$ev" ]; then
      ev=$(jq -cn --arg r "$REASON" --arg b "$BEFORE" '[{__typename: "AddedToMergeQueueEvent", createdAt: "2026-12-27T09:45:00Z"}, {__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T10:00:00Z", reason: $r, beforeCommit: (if $b == "" then null else {oid: $b} end)}]')
    fi
    jq -cn --arg h "${LIVE_HEAD:-1111111111111111111111111111111111111111}" --argjson ev "$ev" --argjson c "$COMMENTS" --argjson q "$QUEUED" \
      --argjson tc "${COMMENTS_TOTAL:-0}" --argjson more "${EVENTS_MORE:-false}" \
      '{data: {repository: {pullRequest: {number: 7, state: "OPEN", headRefOid: $h, baseRefName: "main",
        headRefName: "feature", headRepository: {nameWithOwner: "owner/repo"}, mergeQueueEntry: $q,
        labels: {nodes: []}, timelineItems: {nodes: $ev, pageInfo: {hasPreviousPage: $more}}, comments: {totalCount: $tc, nodes: $c}, reviews: {nodes: []}}}}}' ;;
  *"repos/owner/repo/activity?ref=refs%2Fheads%2Ffeature&"*)
    # A failed read: gh prints the error body (ACTIVITY, if set) and fails.
    [ -n "${ACTIVITY_FAIL:-}" ] && { printf '%s' "${ACTIVITY:-}"; exit 1; }
    if [ -n "${ACTIVITY:-}" ]; then printf '%s' "$ACTIVITY"
    else printf '[{"timestamp":"2026-12-27T08:00:00Z","activity_type":"push","after":"%s"}]' "${LIVE_HEAD:-1111111111111111111111111111111111111111}"; fi ;;
  *"--method POST"*"/issues/7/comments"*|*"-X POST"*"/issues/7/comments"*)
    [ -n "${POST_FAILS:-}" ] && exit 1
    echo "888 ${MARKER_LOGIN:-don-petry}" ;;
  *"-X DELETE"*) exit 0 ;;
  *"/labels"*) [ -n "${LABEL_FAILS:-}" ] && exit 1; echo "[]" ;;
  *"actions/runs?event=merge_group"*) [ -n "${RUNS_FAIL:-}" ] && exit 1; printf '%s' "$MG_RUNS" ;;
  *"/check-runs"*) printf '%s' "$MG_CHECKS" ;;
  *"/status"*) [ -n "${STATUS_FAILS:-}" ] && exit 1; printf '%s' "$STATUSES_OUT" ;;
  *"rules/branches/main"*) [ -n "${RULES_FAIL:-}" ] && exit 1; printf '%s' "$REQUIRED" ;;
  *"issues?state=all&creator=don-petry"*) [ -n "${ISSUES_FAIL:-}" ] && exit 1; printf '%s' "${OPEN_ISSUES:-[]}" ;;
  *"-X POST"*"repos/owner/repo/issues "*|*"-X POST repos/owner/repo/issues"*) [ -n "${ISSUE_POST_FAILS:-}" ] && exit 1; echo '{"number":99}' ;;
  *"issues/7/comments?per_page=100"*) printf '%s' "${RL_COMMENTS:-[]}" ;;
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
# The escalation notice body dev-lead posted (the -f body= argument, joined).
notice_has() { notice | grep -q "$1"; }
notice() { awk '/dev-lead-mq-ejection .*action=escalate/{f=1} f' "$GH_LOG"; }
escalate_marker_comment() {  # the trusted escalate marker for the default removal
  jq -cn --arg b "<!-- dev-lead-mq-ejection removal=2026-12-27T10:00:00Z sha=${H1} class=unknown action=escalate -->" \
    '[{author: {login: "don-petry"}, createdAt: "2026-12-27T10:01:00Z", lastEditedAt: null, isMinimized: false, body: $b}]'
}
payload() { cat "$GH_LOG.payload"; }
fixci_bodies() { jq -cn --arg b "<!-- dev-lead-mq-ejection removal=2026-12-27T10:00:00Z sha=${H1} class=failed action=fix-ci -->" '[$b]'; }
defect_marker() { printf '<!-- dev-lead-mq-config-defect context=%s key=%s -->' "$1" "$(printf '%s' "$1" | sha256sum | cut -c1-16)"; }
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
  EVENTS=$(jq -cn --arg h "$H1" --arg g "$MG" '[
    {__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T09:00:00Z", reason: "CI_FAILURE", beforeCommit: {oid: "0000000000000000000000000000000000000000"}},
    {__typename: "AddedToMergeQueueEvent", createdAt: "2026-12-27T09:30:00Z"},
    {__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T10:00:00Z", reason: "CI_FAILURE", beforeCommit: {oid: $g}}]')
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

@test "sweep: a timeout escalated at the bound still files the config-defect issue" {
  EVENTS=$(jq -cn --arg h "$H1" --arg g "$MG" '[
    {__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T09:00:00Z", reason: "CI_FAILURE", beforeCommit: {oid: "0000000000000000000000000000000000000000"}},
    {__typename: "AddedToMergeQueueEvent", createdAt: "2026-12-27T09:45:00Z"},
    {__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T10:00:00Z", reason: "CI_TIMEOUT", beforeCommit: {oid: $g}}]')
  REQUIRED='["unit","lint","SonarCloud"]'
  scan
  [ "${lines[-1]}" = "0" ]
  grep -q "class=timeout action=escalate" "$GH_LOG"
  grep -q "dev-lead-mq-config-defect context=SonarCloud" "$GH_LOG"
  notice | grep -q "the bound"
  notice | grep -q "never reported on it"
}

@test "sweep: a timeout escalated for a truncated history still files the config-defect issue" {
  export REASON=CI_TIMEOUT COMMENTS_TOTAL=500
  REQUIRED='["unit","lint","SonarCloud"]'
  scan
  grep -q "class=timeout action=escalate" "$GH_LOG"
  grep -q "dev-lead-mq-config-defect context=SonarCloud" "$GH_LOG"
  notice | grep -q "more comments or merge-queue events than dev-lead reads"
}

@test "sweep: a timeout escalated at the bound whose group cannot be read says a config defect is possible" {
  EVENTS=$(jq -cn --arg h "$H1" --arg g "$MG" '[
    {__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T09:00:00Z", reason: "CI_FAILURE", beforeCommit: {oid: "0000000000000000000000000000000000000000"}},
    {__typename: "AddedToMergeQueueEvent", createdAt: "2026-12-27T09:45:00Z"},
    {__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T10:00:00Z", reason: "CI_TIMEOUT", beforeCommit: {oid: $g}}]')
  RULES_FAIL=1
  scan
  grep -q "class=timeout action=escalate" "$GH_LOG"
  notice | grep -q "the bound"
  notice | grep -q "could not read"
}

@test "sweep: an escalation that is not a timeout reads no merge-group checks" {
  REASON=ROLL_BACK
  scan
  grep -q "class=unknown action=escalate" "$GH_LOG"
  run ! grep -q "rules/branches\|/status" "$GH_LOG"
}

@test "sweep: queue history older than the read escalates instead of acting (the count may be short)" {
  export EVENTS_MORE=true
  scan
  [ "${lines[-1]}" = "0" ]
  grep -q "class=failed action=escalate" "$GH_LOG"
  run ! grep -q "/dispatches" "$GH_LOG"
}

@test "sweep: the merge-group commit's statuses are read on every page and combined" {
  REASON=CI_TIMEOUT
  REQUIRED='["unit","lint","SonarCloud"]'
  STATUSES_OUT='{"statuses":[{"context":"a"}]}{"statuses":[{"context":"SonarCloud"}]}'
  scan
  grep -q -- "--paginate repos/owner/repo/commits/${MG}/status" "$GH_LOG"
  grep -q "class=timeout action=escalate" "$GH_LOG"
  run ! grep -q "dev-lead-mq-config-defect" "$GH_LOG"
  # A page that is not a status object proves nothing: no issue, and the notice says so.
  : > "$GH_LOG"
  STATUSES_OUT='{"statuses":[{"context":"a"}]}{"message":"Server Error"}'
  scan
  run ! grep -q "dev-lead-mq-config-defect" "$GH_LOG"
  notice | grep -q "could not read"
}

@test "sweep: the config-defect issue is not filed twice" {
  REASON=CI_TIMEOUT
  REQUIRED='["unit","lint","SonarCloud"]'
  OPEN_ISSUES=$(jq -cn --arg m "$(defect_marker SonarCloud)" '[{number: 5, user: {login: "don-petry"}, body: ($m + "\nx")}]')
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

@test "sweep: the hold label failing withdraws the notice (the next sweep tries again) and says so once" {
  REASON=ROLL_BACK LABEL_FAILS=1
  scan
  [ "${lines[-1]}" = "0" ]
  # The notice carrying the marker went first, and is withdrawn.
  grep -q "class=unknown action=escalate" "$GH_LOG"
  grep -q -- "-X DELETE repos/owner/repo/issues/comments/888" "$GH_LOG"
  grep -q "pr comment\|hold-failed" "$GH_LOG"
}

@test "sweep: an escalation notice that cannot be posted holds nothing, so the next sweep retries it whole" {
  REASON=ROLL_BACK POST_FAILS=1
  scan
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "/labels" "$GH_LOG"
  run ! grep -q -- "--disable-auto" "$GH_LOG"
}

@test "sweep: escalation turns auto-merge off after the label and the notice" {
  REASON=ROLL_BACK
  scan
  grep -q "pr merge 7 --repo owner/repo --disable-auto" "$GH_LOG"
  [ "$(grep -n 'action=escalate' "$GH_LOG" | head -1 | cut -d: -f1)" -lt "$(grep -n '/labels' "$GH_LOG" | head -1 | cut -d: -f1)" ]
  [ "$(grep -n '/labels' "$GH_LOG" | head -1 | cut -d: -f1)" -lt "$(grep -n -- '--disable-auto' "$GH_LOG" | head -1 | cut -d: -f1)" ]
}

@test "sweep: a held PR whose escalated removal still has auto-merge on gets auto-merge off again" {
  pr_resume_suppressed() { return 0; }
  PR_JSON=$(jq -cn --arg h "$H1" '{state: "open", head: {sha: $h, repo: {full_name: "owner/repo"}}, user: {login: "don-petry"}, labels: [{name: "needs-human-review"}], auto_merge: {merge_method: "squash"}}')
  REASON=ROLL_BACK COMMENTS=$(escalate_marker_comment)
  scan
  [ "${lines[-1]}" = "0" ]
  grep -q "pr merge 7 --repo owner/repo --disable-auto" "$GH_LOG"
  run ! grep -q "/dispatches\|/labels\|-X POST" "$GH_LOG"
  # The branch's activity log failing does not stop it: this step needs no head.
  : > "$GH_LOG"; ACTIVITY_FAIL=1
  scan
  grep -q "pr merge 7 --repo owner/repo --disable-auto" "$GH_LOG"
}

@test "sweep: a held PR is not touched when auto-merge is off, or the removal is not dev-lead's escalation, or it rejoined the queue" {
  pr_resume_suppressed() { return 0; }
  REASON=ROLL_BACK
  # auto-merge off: not even read.
  PR_JSON=$(jq -cn --arg h "$H1" '{state: "open", head: {sha: $h, repo: {full_name: "owner/repo"}}, user: {login: "don-petry"}, labels: [{name: "needs-human-review"}], auto_merge: null}')
  COMMENTS=$(escalate_marker_comment)
  scan
  run ! grep -q "graphql\|--disable-auto" "$GH_LOG"
  # auto-merge on, but no escalate marker for the latest removal (held for another reason).
  PR_JSON=$(jq -cn --arg h "$H1" '{state: "open", head: {sha: $h, repo: {full_name: "owner/repo"}}, user: {login: "don-petry"}, labels: [{name: "needs-human-review"}], auto_merge: {merge_method: "squash"}}')
  COMMENTS="[]"
  : > "$GH_LOG"; scan
  run ! grep -q -- "--disable-auto" "$GH_LOG"
  # auto-merge on, marker present, but the PR was added to the queue again since.
  COMMENTS=$(escalate_marker_comment)
  EVENTS=$(jq -cn --arg h "$H1" --arg g "$MG" '[{__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T10:00:00Z", reason: "ROLL_BACK", beforeCommit: {oid: $g}}, {__typename: "AddedToMergeQueueEvent", createdAt: "2026-12-27T11:00:00Z"}]')
  : > "$GH_LOG"; scan
  run ! grep -q -- "--disable-auto" "$GH_LOG"
  # Held by hands-off only (not needs-human-review): not touched.
  EVENTS=""
  PR_JSON=$(jq -cn --arg h "$H1" '{state: "open", head: {sha: $h, repo: {full_name: "owner/repo"}}, user: {login: "don-petry"}, labels: [{name: "dev-lead:hands-off"}], auto_merge: {merge_method: "squash"}}')
  : > "$GH_LOG"; scan
  run ! grep -q "graphql\|--disable-auto" "$GH_LOG"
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
  run ! grep -q "/dispatches\|/comments\|/labels\|pr merge" "$GH_LOG"
  : > "$GH_LOG"; REASON=CI_FAILURE QUEUED='{"id":"MQE_1"}'
  scan
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "/dispatches\|/comments\|/labels\|pr merge" "$GH_LOG"
  # A new commit since: H1 was the head at the removal, H2 was pushed after it.
  : > "$GH_LOG"; QUEUED=null LIVE_HEAD="2222222222222222222222222222222222222222"
  ACTIVITY=$(printf '[{"timestamp":"2026-12-27T10:30:00Z","after":"%s"},{"timestamp":"2026-12-27T08:00:00Z","after":"%s"}]' "$LIVE_HEAD" "$H1")
  scan
  [ "$(mqe_decide "$(mqe_read_pr owner/repo 7)" don-petry | jq -r .why)" = new-commit-since ]
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "/dispatches\|/comments\|/labels\|pr merge" "$GH_LOG"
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

@test "sweep: DRY_RUN files no config-defect issue on a timeout" {
  DRY_RUN=true REASON=CI_TIMEOUT REQUIRED='["unit","lint","SonarCloud"]'
  scan
  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run] would file"* ]]
  run ! grep -q -- "-X POST\|--method POST\|/labels\|pr merge\|/dispatches" "$GH_LOG"
}

@test "sweep: two contexts that sanitise alike get one issue each (the key is the full name)" {
  REASON=CI_TIMEOUT
  REQUIRED='["unit","lint","CI: unit","CI? unit"]'
  OPEN_ISSUES=$(jq -cn --arg m "$(defect_marker 'CI? unit')" '[{number: 5, user: {login: "don-petry"}, body: ($m + "\nx")}]')
  scan
  # "CI? unit" already has its issue; "CI: unit" is filed under its own key.
  [ "$(grep -c -- "-X POST repos/owner/repo/issues -f title" "$GH_LOG")" -eq 1 ]
  grep -qF "context=CI? unit key=$(printf '%s' 'CI: unit' | sha256sum | cut -c1-16) -->" "$GH_LOG"
}

@test "sweep: an unreadable commit-status list proves no missing context: no issue, and the notice says the checks were not read" {
  REASON=CI_TIMEOUT STATUS_FAILS=1
  REQUIRED='["unit","lint","SonarCloud"]'
  scan
  grep -q "class=timeout action=escalate" "$GH_LOG"
  run ! grep -q -- "-X POST repos/owner/repo/issues -f title" "$GH_LOG"
  notice | grep -q "could not read"
}

@test "sweep: unreadable required contexts get the same caveat in the timeout notice" {
  REASON=CI_TIMEOUT RULES_FAIL=1
  scan
  grep -q "class=timeout action=escalate" "$GH_LOG"
  notice | grep -q "could not read"
}

@test "sweep: a config-defect issue that could not be filed is not reported as filed" {
  REASON=CI_TIMEOUT REQUIRED='["unit","lint","SonarCloud"]' ISSUE_POST_FAILS=1
  scan
  grep -q "class=timeout action=escalate" "$GH_LOG"
  run ! notice_has "filed as an issue"
  notice | grep -q "could not be filed"
  : > "$GH_LOG"; ISSUE_POST_FAILS="" ISSUES_FAIL=1
  scan
  notice | grep -q "could not be filed"
}

@test "sweep: a failed group at a head fix-ci already finished escalates (fix-ci would skip it)" {
  COMMENTS=$(jq -cn --arg b "<!-- dev-lead-fix-ci sha=${H1} status=no-changes -->" \
    '[{author: {login: "don-petry"}, createdAt: "2026-12-27T09:00:00Z", lastEditedAt: null, isMinimized: false, body: $b}]')
  scan
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "/dispatches" "$GH_LOG"
  grep -q "class=failed action=escalate" "$GH_LOG"
  : > "$GH_LOG"
  COMMENTS=$(jq -cn '[{author: {login: "don-petry"}, createdAt: "2026-12-27T09:00:00Z", lastEditedAt: null, isMinimized: false, body: "<!-- dev-lead-fix-ci pr=7 status=exhausted -->"}]')
  scan
  run ! grep -q "/dispatches" "$GH_LOG"
  grep -q "class=failed action=escalate" "$GH_LOG"
}

@test "sweep: a recent dispatch guard on the head defers the ejection dispatch; an accepted dispatch posts one" {
  export NOW_ISO="2026-12-27T12:00:00Z"
  COMMENTS=$(jq -cn --arg b "<!-- dev-lead-dispatch-guard sha=${H1} at=2026-12-27T11:58:00Z -->" \
    '[{author: {login: "don-petry"}, createdAt: "2026-12-27T11:58:00Z", lastEditedAt: null, isMinimized: false, body: $b}]')
  scan
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "/dispatches\|dev-lead-mq-ejection" "$GH_LOG"
  # Another author's guard does not count.
  COMMENTS=$(jq -cn --arg b "<!-- dev-lead-dispatch-guard sha=${H1} at=2026-12-27T11:58:00Z -->" \
    '[{author: {login: "mallory"}, createdAt: "2026-12-27T11:58:00Z", lastEditedAt: null, isMinimized: false, body: $b}]')
  : > "$GH_LOG"; scan
  [ "${lines[-1]}" = "1" ]
  grep -q "dev-lead-dispatch-guard sha=${H1}" "$GH_LOG"
}

@test "fix-ci rate-limit retry after a failed-group ejection re-sends the group's failed checks, not a head lookup" {
  MG_CHECKS='{"check_runs":[{"name":"unit","conclusion":"failure","details_url":"https://x/1","id":11,"started_at":"2026-12-27T09:51:00Z","completed_at":"2026-12-27T09:55:00Z","app":{"slug":"github-actions"}},{"name":"e2e","conclusion":"failure","details_url":"https://x/3","id":13,"started_at":"2026-12-27T09:51:00Z","completed_at":"2026-12-27T09:55:00Z","app":{"slug":"github-actions"}}]}'
  COMMENTS=$(jq -cn --arg b "<!-- dev-lead-mq-ejection removal=2026-12-27T10:00:00Z sha=${H1} class=failed action=fix-ci -->" \
    '[{author: {login: "don-petry"}, createdAt: "2026-12-27T10:01:00Z", lastEditedAt: null, isMinimized: false, body: $b}]')
  run dispatch_ci_retry owner/repo 7 "$H1" unit "$(fixci_bodies)"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.client_payload.checks[].name]' <<<"$(payload)")" = '["e2e","unit"]' ]
  [ "$(jq -c '[.client_payload.checks[].id]' <<<"$(payload)")" = '[13,11]' ]
  grep -q "commits/${MG}/check-runs" "$GH_LOG"
  run ! grep -q "commits/${H1}/check-runs" "$GH_LOG"
}

@test "fix-ci rate-limit retry: an ejection marker whose removal is no longer current dispatches nothing (no PR-head fallback)" {
  # Re-enqueued at the same head since: the latest queue event is an enqueue.
  EVENTS=$(jq -cn --arg h "$H1" --arg g "$MG" '[{__typename: "AddedToMergeQueueEvent", createdAt: "2026-12-27T09:45:00Z"},
    {__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T10:00:00Z", reason: "CI_FAILURE", beforeCommit: {oid: $g}},
    {__typename: "AddedToMergeQueueEvent", createdAt: "2026-12-27T10:30:00Z"}]')
  COMMENTS=$(jq -cn --arg b "<!-- dev-lead-mq-ejection removal=2026-12-27T10:00:00Z sha=${H1} class=failed action=fix-ci -->" \
    '[{author: {login: "don-petry"}, createdAt: "2026-12-27T10:01:00Z", lastEditedAt: null, isMinimized: false, body: $b}]')
  run dispatch_ci_retry owner/repo 7 "$H1" unit "$(fixci_bodies)"
  [ "$status" -ne 0 ]
  run ! grep -q "/dispatches" "$GH_LOG"
  run ! grep -q "commits/${H1}/check-runs" "$GH_LOG"
}

@test "rate-limit step: a fix-ci retry whose group removal is no longer current posts no guard, so the ejection step still acts" {
  # fix-ci was rate-limited on the failed group; the PR was re-added, then
  # removed again at the same head for a conflict.
  EVENTS=$(jq -cn --arg h "$H1" --arg g "$MG" '[{__typename: "AddedToMergeQueueEvent", createdAt: "2026-12-27T09:45:00Z"},
    {__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T10:00:00Z", reason: "CI_FAILURE", beforeCommit: {oid: "0000000000000000000000000000000000000000"}},
    {__typename: "AddedToMergeQueueEvent", createdAt: "2026-12-27T10:30:00Z"},
    {__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T11:00:00Z", reason: "MERGE_CONFLICT", beforeCommit: {oid: $g}}]')
  local mq="<!-- dev-lead-mq-ejection removal=2026-12-27T10:00:00Z sha=${H1} class=failed action=fix-ci -->"
  COMMENTS=$(jq -cn --arg b "$mq" '[{author: {login: "don-petry"}, createdAt: "2026-12-27T10:01:00Z", lastEditedAt: null, isMinimized: false, body: $b}]')
  RL_COMMENTS=$(jq -cn --arg b "$mq" --arg r "<!-- dev-lead-fix-ci sha=${H1} status=rate-limited reset=2026-12-27T10:05:00Z -->" \
    '[$b, $r]')   # the stub ignores --jq: our automation's bodies, as the read yields them
  export NOW_ISO="2026-12-27T12:00:00Z"
  run scan_pr_for_rate_limits owner/repo 7
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "dev-lead-dispatch-guard" "$GH_LOG"
  run ! grep -q "/dispatches" "$GH_LOG"
  # The ejection step then dispatches the rebase the new removal needs (a bound
  # of 3, so the earlier failed group does not exhaust it).
  MQE_MAX_EJECTIONS=3
  : > "$GH_LOG"
  scan
  [ "${lines[-1]}" = "1" ]
  [ "$(jq -r '.client_payload.intent_type' <<<"$(payload)")" = rebase ]
}

@test "rate-limit step: a fix-ci retry whose group removal is current posts the guard and re-sends the group's checks" {
  local mq="<!-- dev-lead-mq-ejection removal=2026-12-27T10:00:00Z sha=${H1} class=failed action=fix-ci -->"
  COMMENTS=$(jq -cn --arg b "$mq" '[{author: {login: "don-petry"}, createdAt: "2026-12-27T10:01:00Z", lastEditedAt: null, isMinimized: false, body: $b}]')
  RL_COMMENTS=$(jq -cn --arg b "$mq" --arg r "<!-- dev-lead-fix-ci sha=${H1} status=rate-limited reset=2026-12-27T10:05:00Z -->" '[$b, $r]')
  export NOW_ISO="2026-12-27T12:00:00Z"
  run scan_pr_for_rate_limits owner/repo 7
  [ "${lines[-1]}" = "1" ]
  grep -q "dev-lead-dispatch-guard sha=${H1}" "$GH_LOG"
  [ "$(jq -c '[.client_payload.checks[].name]' <<<"$(payload)")" = '["unit"]' ]
}

@test "the merge group's check runs must all read: a page without the list is unreadable (no false config defect)" {
  REASON=CI_TIMEOUT
  REQUIRED='["unit","lint"]'
  MG_CHECKS='{"check_runs":[{"name":"unit","conclusion":"success","details_url":"https://x/1","id":11,"started_at":"2026-12-27T09:51:00Z","completed_at":"2026-12-27T09:55:00Z","app":{"slug":"github-actions"}}]}{"message":"Server Error"}'
  scan
  grep -q "class=timeout action=escalate" "$GH_LOG"
  run ! grep -q "dev-lead-mq-config-defect" "$GH_LOG"
  notice | grep -q "could not read"
}

@test "fix-ci rate-limit retry: with the ejection marker possibly out of view (truncated comments), nothing is dispatched" {
  export COMMENTS_TOTAL=500
  run dispatch_ci_retry owner/repo 7 "$H1" unit "$(fixci_bodies)"
  [ "$status" -ne 0 ]
  run ! grep -q "/dispatches" "$GH_LOG"
}

@test "the merge-group lookup is bounded to the enqueue..removal window and paginated" {
  scan
  grep -q -- "--paginate repos/owner/repo/actions/runs?event=merge_group&created=2026-12-27T09:45:00Z..2026-12-27T10:00:00Z" "$GH_LOG"
}

@test "sweep: another PR's fix-ci exhaustion notice quoted here does not count" {
  COMMENTS=$(jq -cn '[{author: {login: "someone"}, createdAt: "2026-12-27T09:00:00Z", lastEditedAt: null, isMinimized: false, body: "see <!-- dev-lead-fix-ci pr=8 status=exhausted -->"}]')
  scan
  [ "${lines[-1]}" = "1" ]
  grep -q "class=failed action=fix-ci" "$GH_LOG"
}

@test "sweep: once the hold-failed note is up, a retry tries the label before posting the notice again" {
  REASON=ROLL_BACK LABEL_FAILS=1
  COMMENTS=$(jq -cn '[{author: {login: "don-petry"}, createdAt: "2026-12-27T10:02:00Z", lastEditedAt: null, isMinimized: false, body: "<!-- dev-lead:hold-failed -->\n## Dev-Lead — hold failed"}]')
  scan
  [ "${lines[-1]}" = "0" ]
  grep -q "/labels" "$GH_LOG"
  run ! grep -q "action=escalate" "$GH_LOG"
  # The label lands: then the notice.
  : > "$GH_LOG"; LABEL_FAILS=""
  scan
  grep -q "class=unknown action=escalate" "$GH_LOG"
  [ "$(grep -n '/labels' "$GH_LOG" | head -1 | cut -d: -f1)" -lt "$(grep -n 'action=escalate' "$GH_LOG" | head -1 | cut -d: -f1)" ]
}

@test "sweep: a label-first retry whose notice then fails turns auto-merge off and takes the label back off" {
  REASON=ROLL_BACK POST_FAILS=1
  COMMENTS=$(jq -cn '[{author: {login: "don-petry"}, createdAt: "2026-12-27T10:02:00Z", lastEditedAt: null, isMinimized: false, body: "<!-- dev-lead:hold-failed -->\n## Dev-Lead — hold failed"}]')
  scan
  [ "${lines[-1]}" = "0" ]
  grep -q "pr merge 7 --repo owner/repo --disable-auto" "$GH_LOG"
  # No notice: nothing stays held, so pr_resume_suppressed does not stop the next sweep.
  grep -q -- "-X DELETE repos/owner/repo/issues/7/labels/needs-human-review" "$GH_LOG"
  [ "$(grep -n '/labels' "$GH_LOG" | head -1 | cut -d: -f1)" -lt "$(grep -n -- '-X DELETE' "$GH_LOG" | head -1 | cut -d: -f1)" ]
}

@test "fix-ci rate-limit retry: no ejection marker keeps the head lookup; an unreadable group dispatches nothing" {
  run dispatch_ci_retry owner/repo 7 "$H1" unit
  [ "$status" -eq 0 ]
  grep -q "commits/${H1}/check-runs" "$GH_LOG"
  # No marker among our comments: no queue read at all, even when it would fail.
  run ! grep -q "graphql" "$GH_LOG"
  : > "$GH_LOG"
  COMMENTS=$(jq -cn --arg b "<!-- dev-lead-mq-ejection removal=2026-12-27T10:00:00Z sha=${H1} class=failed action=fix-ci -->" \
    '[{author: {login: "don-petry"}, createdAt: "2026-12-27T10:01:00Z", lastEditedAt: null, isMinimized: false, body: $b}]')
  RUNS_FAIL=1
  run dispatch_ci_retry owner/repo 7 "$H1" unit "$(fixci_bodies)"
  [ "$status" -ne 0 ]
  run ! grep -q "/dispatches" "$GH_LOG"
  : > "$GH_LOG"; RUNS_FAIL="" READ_FAILS=1
  run dispatch_ci_retry owner/repo 7 "$H1" unit "$(fixci_bodies)"
  [ "$status" -ne 0 ]
  run ! grep -q "/dispatches" "$GH_LOG"
}

@test "scan_repo: an earlier step's dispatch keeps the ejection step from dispatching on the same PR" {
  gh_api_list() { echo '[{"number":7,"head_sha":"1111111111111111111111111111111111111111"}]'; }
  scan_pr_for_rate_limits() { echo 1; }
  scan_repo_issues() { :; }
  run scan_repo owner/repo
  [ "$status" -eq 0 ]
  run ! grep -q "/dispatches\|graphql" "$GH_LOG"
  # With nothing dispatched before it, the ejection step acts.
  scan_pr_for_rate_limits() { echo 0; }
  scan_pr_for_undispositioned_bot_comments() { echo 0; }
  scan_pr_for_unreplied_bot_threads() { echo 0; }
  scan_pr_for_qa_advisories() { echo 0; }
  : > "$GH_LOG"
  run scan_repo owner/repo
  grep -q "/dispatches" "$GH_LOG"
}

@test "sweep: a check that failed after the removal (CodeQL on the deleted queue branch, T5) is not sent to fix-ci" {
  MG_CHECKS='{"check_runs":[{"name":"unit","conclusion":"failure","details_url":"https://x/1","id":11,"started_at":"2026-12-27T09:51:00Z","completed_at":"2026-12-27T09:55:00Z","app":{"slug":"github-actions"}},{"name":"CodeQL","conclusion":"failure","details_url":"https://x/4","id":14,"started_at":"2026-12-27T10:01:10Z","completed_at":"2026-12-27T10:01:12Z","app":{"slug":"github-actions"}},{"name":"Analyze (python)","conclusion":"failure","details_url":"https://x/5","id":15,"started_at":"2026-12-27T09:51:00Z","completed_at":"2026-12-27T10:00:52Z","app":{"slug":"github-actions"}}]}'
  scan
  [ "${lines[-1]}" = "1" ]
  [ "$(jq -c '[.client_payload.checks[].name]' <<<"$(payload)")" = '["unit"]' ]
}

@test "sweep: only failures after the removal: nothing to fix is identified, so it escalates" {
  MG_CHECKS='{"check_runs":[{"name":"CodeQL","conclusion":"failure","details_url":"https://x/4","id":14,"started_at":"2026-12-27T10:01:10Z","completed_at":"2026-12-27T10:01:12Z","app":{"slug":"github-actions"}}]}'
  scan
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "/dispatches" "$GH_LOG"
  grep -q "class=failed action=escalate" "$GH_LOG"
}

@test "sweep: a failed activity-log read skips (the next sweep retries); no hold, no dispatch" {
  ACTIVITY_FAIL=1
  scan
  [ "${lines[-1]}" = "0" ]
  [[ "$output" == *"could not read"*"activity log"* ]]
  run ! grep -q "/dispatches\|/labels\|/comments" "$GH_LOG"
  # It recovers: the next sweep acts.
  : > "$GH_LOG"; ACTIVITY_FAIL=""
  scan
  [ "${lines[-1]}" = "1" ]
}

@test "sweep: an activity log the token may not read (403) escalates (head-unknown), it does not skip forever" {
  ACTIVITY='{"message":"Resource not accessible by integration","status":"403"}' ACTIVITY_FAIL=1
  scan
  [ "${lines[-1]}" = "0" ]
  [[ "$output" == *"head-unknown"* ]]
  grep -q "class=failed action=escalate" "$GH_LOG"
}

@test "sweep: a removal the branch's activity log cannot tie to the head escalates (head-unknown), never reads as a new commit" {
  ACTIVITY='[{"timestamp":"2026-12-27T10:30:00Z","after":"1111111111111111111111111111111111111111"}]'
  scan
  [ "${lines[-1]}" = "0" ]
  [[ "$output" == *"head-unknown"* ]]
  run ! grep -q "/dispatches" "$GH_LOG"
  grep -q "class=failed action=escalate" "$GH_LOG"
  notice_has "cannot tell which head"
}

@test "sweep: the group found must be the merge-group commit the removal names" {
  BEFORE="8888888888888888888888888888888888888888"
  scan
  [ "${lines[-1]}" = "0" ]
  run ! grep -q "/dispatches" "$GH_LOG"
  grep -q "class=failed action=escalate" "$GH_LOG"
}
