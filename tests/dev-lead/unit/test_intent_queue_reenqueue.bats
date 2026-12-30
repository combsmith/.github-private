#!/usr/bin/env bats
# dev-lead-intent.sh: the enable-auto-merge intent on a dev-lead-reviews-retry
# dispatch — the one re-enqueue after a merge-queue timeout
# (classify_queue_reenqueue, scripts/lib/merge-queue-ejection.sh). Nothing is
# taken from the payload on trust: every condition is re-read live.

bats_require_minimum_version 1.5.0

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
INTENT_SCRIPT="$SCRIPT_DIR/scripts/dev-lead-intent.sh"

H1="1111111111111111111111111111111111111111"
AT="2026-12-27T10:00:00Z"

setup() {
  # These tests stub the queue reads themselves: drop the suite's merge-queue
  # read shim (mq_gh_shim.bash), which would answer them first.
  unset -f gh
  export GITHUB_ENV="$BATS_TEST_TMPDIR/env" GITHUB_OUTPUT="$BATS_TEST_TMPDIR/out"
  : > "$GITHUB_ENV"; : > "$GITHUB_OUTPUT"
  export BOT_USER="don-petry"
  export TRUSTED_BOTS="coderabbitai[bot]" TRIGGER_PHRASES="@dev-lead"
  export GITHUB_REPOSITORY="owner/repo" GITHUB_EVENT_NAME="repository_dispatch"
  export GITHUB_EVENT_PATH="$BATS_TEST_TMPDIR/event.json"
  export AUTOMATION_BOT_LOGINS="donpetry-bot" MQ_READ_RETRY_DELAY_SEC=0
  MOCK_BIN="$BATS_TEST_TMPDIR/bin"; mkdir -p "$MOCK_BIN"
  export PATH="$MOCK_BIN:$PATH"
  # Live state knobs.
  export PR_AUTHOR="don-petry" CROSS="false" LIVE_HEAD="$H1" QUEUED=null APPROVED=true
  export LABELS="" REASON="CI_TIMEOUT" STATE_FAIL="" MARKER_LOGIN="don-petry" MARKER_AT="2026-12-27T10:01:00Z"
  cat > "$MOCK_BIN/gh" <<'GHEOF'
#!/usr/bin/env bash
case "$*" in
  *"/labels"*) printf '%s' "$LABELS" ;;
  *"api graphql"*"latestOpinionatedReviews"*)
    [ -n "$STATE_FAIL" ] && exit 1
    if [ "$APPROVED" = true ]; then rv=$(printf '[{"state":"APPROVED","commit":{"oid":"%s"},"author":{"login":"donpetry-bot"}}]' "$LIVE_HEAD"); else rv='[]'; fi
    printf '{"data":{"repository":{"pullRequest":{"id":"PR_1","state":"OPEN","headRefOid":"%s","mergeQueueEntry":%s,"latestOpinionatedReviews":{"nodes":%s}}}}}' "$LIVE_HEAD" "$QUEUED" "$rv" ;;
  *"repos/owner/repo/activity?ref=refs%2Fheads%2Ffeature&"*)
    # The head branch's activity log: the head pushed before the removal.
    printf '[{"timestamp":"2026-12-27T08:00:00Z","activity_type":"push","after":"%s"}]' "$LIVE_HEAD" ;;
  *"api graphql"*"timelineItems"*)
    m="<!-- dev-lead-mq-ejection removal=2026-12-27T10:00:00Z sha=${LIVE_HEAD} class=timeout action=reenqueue -->"
    jq -cn --arg h "$LIVE_HEAD" --arg r "$REASON" --arg m "$m" --arg ml "$MARKER_LOGIN" --arg ma "$MARKER_AT" \
      '{data: {repository: {pullRequest: {state: "OPEN", headRefOid: $h, baseRefName: "main",
        headRefName: "feature", headRepository: {nameWithOwner: "owner/repo"}, mergeQueueEntry: null,
        labels: {nodes: []},
        timelineItems: {nodes: [{__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T10:00:00Z", reason: $r, beforeCommit: {oid: "9999999999999999999999999999999999999999"}}], pageInfo: {hasPreviousPage: false}},
        comments: {totalCount: 1, nodes: [{author: {login: $ml}, createdAt: $ma, lastEditedAt: null, isMinimized: false, body: $m}]},
        reviews: {nodes: []}}}}}' ;;
  *"/pulls/"*) printf '%s|%s' "$PR_AUTHOR" "$CROSS" ;;
  *) exit 0 ;;
esac
GHEOF
  chmod +x "$MOCK_BIN/gh"
}

event() {  # [removal_at] [head]
  jq -n --arg at "${1-$AT}" --arg h "${2-$H1}" \
    '{action: "dev-lead-reviews-retry", client_payload: ({pr_number: 7, head_sha: $h, repo: "owner/repo", intent_type: "enable-auto-merge"}
      + (if $at == "" then {} else {reenqueue_removal_at: $at} end))}' > "$GITHUB_EVENT_PATH"
}
env_of() { grep "^$1=" "$GITHUB_ENV" | head -1 | cut -d= -f2-; }
intent() { event "$@"; run bash "$INTENT_SCRIPT"; [ "$status" -eq 0 ]; }

@test "re-enqueue: authorised live -> enable-auto-merge for the PR at its head" {
  intent
  [ "$(env_of INTENT_TYPE)" = enable-auto-merge ]
  [ "$(env_of INTENT_REASON)" = queue-timeout-reenqueue ]
  grep -q "\"head_sha\":\"${H1}\"" "$GITHUB_ENV"
}

@test "re-enqueue: no removal in the payload (a field-less dispatch) is skipped" {
  intent ""
  [ "$(env_of INTENT_TYPE)" = skip ]
  [ "$(env_of INTENT_REASON)" = reenqueue-without-removal ]
  : > "$GITHUB_ENV"
  intent "not-a-time"
  [ "$(env_of INTENT_REASON)" = reenqueue-without-removal ]
}

@test "re-enqueue: a removal other than the latest one is not authorised" {
  intent "2026-12-27T09:00:00Z"
  [ "$(env_of INTENT_REASON)" = reenqueue-not-authorised ]
}

@test "re-enqueue: not dev-lead's PR, or from a fork -> skipped" {
  PR_AUTHOR=someone intent
  [ "$(env_of INTENT_REASON)" = not-dev-lead-authored ]
  : > "$GITHUB_ENV"
  CROSS=true intent
  [ "$(env_of INTENT_REASON)" = not-dev-lead-authored ]
}

@test "re-enqueue: no approval, queued already, or a different head -> not ready" {
  APPROVED=false intent
  [ "$(env_of INTENT_REASON)" = reenqueue-not-ready ]
  : > "$GITHUB_ENV"
  QUEUED='{"id":"MQE_1"}' intent
  [ "$(env_of INTENT_REASON)" = reenqueue-not-ready ]
  : > "$GITHUB_ENV"
  intent "$AT" "2222222222222222222222222222222222222222"
  [ "$(env_of INTENT_REASON)" = reenqueue-not-ready ]
}

@test "re-enqueue: an unreadable live state is skipped (fail closed)" {
  STATE_FAIL=1 intent
  [ "$(env_of INTENT_REASON)" = reenqueue-state-unreadable ]
}

@test "re-enqueue: without dev-lead's own reenqueue marker, or for a non-timeout removal -> not authorised" {
  MARKER_LOGIN=mallory intent
  [ "$(env_of INTENT_REASON)" = reenqueue-not-authorised ]
  : > "$GITHUB_ENV"
  REASON=CI_FAILURE intent
  [ "$(env_of INTENT_REASON)" = reenqueue-not-authorised ]
  : > "$GITHUB_ENV"
  MARKER_AT="2026-12-27T09:59:00Z" intent
  [ "$(env_of INTENT_REASON)" = reenqueue-not-authorised ]
}

@test "re-enqueue: a hold label stops it at intent time" {
  LABELS="needs-human-review" intent
  [ "$(env_of INTENT_TYPE)" = skip ]
  [ "$(env_of INTENT_REASON)" != queue-timeout-reenqueue ]
}
