#!/usr/bin/env bats
# Unit tests for scripts/lib/merge-queue-state.sh and the dev-lead paths that
# consult it: a queued PR is handled (merge-queue ruling, 2026-12-27; Factory
# decision 0085).
#
#  - pass start (hold_auto_merge): a queued PR ends the pass cleanly before any
#    write; an unreadable queue state skips the pass (exit 0), except for the
#    enable-auto-merge intent and the push phase, which go on without the hold.
#  - push (push_no_clobber, push_with_merge_guard): never to a queued branch; an
#    unreadable state pushes with a warning; a refused push on a queued PR is benign.
#  - arming (try_enable_auto_merge, restore_auto_merge): never on a queued PR, and
#    not at the head the queue just removed the PR at, unless pr-review's own
#    approval-withdrawn dequeue is cured by a standing approval.

bats_require_minimum_version 1.5.0

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
MQS_LIB="$SCRIPT_DIR/scripts/lib/merge-queue-state.sh"
AM_LIB="$SCRIPT_DIR/scripts/lib/auto-merge.sh"
FIX_REVIEWS_SCRIPT="$SCRIPT_DIR/scripts/dev-lead-fix-reviews.sh"

HEAD1="1111111111111111111111111111111111111111"
HEAD2="2222222222222222222222222222222222222222"
# RemovedFromMergeQueueEvent.beforeCommit is the merge-group commit, never the
# PR head (trial T5, #3072).
GRP="9999999999999999999999999999999999999999"

setup() {
  # These tests stub the queue reads themselves: drop the suite's shim.
  unset -f gh
  STUB_BIN_DIR="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN_DIR"
  export PATH="$STUB_BIN_DIR:$PATH"
  export GH_CALLS="$BATS_TEST_TMPDIR/gh-calls"
  : > "$GH_CALLS"
  export PR_NUMBER=77 REPO="owner/repo" DEV_LEAD_DRY_RUN=false
  export MQ_READ_ATTEMPTS=3 MQ_READ_RETRY_DELAY_SEC=0
  export PR_REVIEW_USER="donpetry-bot"
  unset INTENT_TYPE DEV_LEAD_PHASE GITHUB_STEP_SUMMARY
  # The live PR the gh stub reports.
  #   PR_QUEUED       true|false        mergeQueueEntry present
  #   PR_APPROVED     true|false        an APPROVED review on the live head
  #   LIVE_HEAD                         headRefOid
  #   STATE_FAIL      0|1|N             1: every state read fails; N>1: the first N-1 fail
  #   EVENT           none|added|removed   the latest queue timeline event
  #   EVENT_BEFORE / EVENT_AT / EVENT_REASON / EVENT_ACTOR   the removal's fields
  #                                     (EVENT_ACTOR empty: a null actor;
  #                                     EVENT_BEFORE: the merge-group commit)
  #   ACTIVITY        the head branch's activity log (REST entries, newest first);
  #                   default: LIVE_HEAD pushed at 08:00, before the removal
  #   ACTIVITY_FAIL   0|1               the activity-log read fails
  #   EVENT_FAIL      0|1               every timeline read fails
  #   COMMENTS_JSON                     GraphQL comment nodes (array)
  #   COMMENTS_FAIL   0|1|N             1: every comment read fails; N>1: the first N-1 fail
  export PR_QUEUED=false PR_APPROVED=true LIVE_HEAD="$HEAD1" STATE_FAIL=0
  export ACTIVITY="" ACTIVITY_FAIL=0
  export EVENT=none EVENT_BEFORE="$GRP" EVENT_AT="2026-12-27T10:00:00Z" EVENT_REASON="" EVENT_ACTOR="" EVENT_FAIL=0
  export COMMENTS_JSON='[]' COMMENTS_FAIL=0
  export AM_STATE="" PR_STATE="open" HEAD_SHA_API="$HEAD1" GH_MERGE_RC=0
  export STATE_COUNT="$BATS_TEST_TMPDIR/state-count"
  : > "$STATE_COUNT"
  export COMMENTS_COUNT="$BATS_TEST_TMPDIR/comments-count"
  : > "$COMMENTS_COUNT"
  export EVENT_COUNT="$BATS_TEST_TMPDIR/event-count"
  : > "$EVENT_COUNT"
  unset FIRST_COMMENTS_JSON EVENT_SECOND_AT EVENT_SECOND_ACTOR EVENT_FAIL_FROM
  export MQE_COMMENTS='[]'
  export DEV_LEAD_USER="don-petry" MQE_NOW_EPOCH=1798372800 AUTOMATION_BOT_LOGINS="donpetry-bot"

  cat > "$STUB_BIN_DIR/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >> "${GH_CALLS:-/dev/null}"
case "$*" in
  *"api graphql"*"latestOpinionatedReviews"*)
    echo x >> "$STATE_COUNT"
    n=$(wc -l < "$STATE_COUNT" | tr -d ' ')
    if [ "${STATE_FAIL:-0}" = "1" ] || { [ "${STATE_FAIL:-0}" -gt 1 ] && [ "$n" -lt "$STATE_FAIL" ]; }; then
      echo "gh: HTTP 502" >&2; exit 1
    fi
    if [ "$PR_QUEUED" = "true" ]; then mqe='{"id":"MQE_1"}'; else mqe=null; fi
    if [ "$PR_APPROVED" = "true" ]; then
      rv=$(printf '[{"state":"APPROVED","commit":{"oid":"%s"},"author":{"login":"donpetry-bot"}}]' "$LIVE_HEAD")
    else rv='[]'; fi
    printf '{"data":{"repository":{"pullRequest":{"id":"PR_1","state":"OPEN","headRefOid":"%s","mergeQueueEntry":%s,"latestOpinionatedReviews":{"nodes":%s}}}}}' \
      "$LIVE_HEAD" "$mqe" "$rv" ;;
  *"api graphql"*"timelineItems"*)
    [ "${EVENT_FAIL:-0}" = "1" ] && { echo "gh: HTTP 502" >&2; exit 1; }
    echo x >> "$EVENT_COUNT"
    if [ -n "${EVENT_FAIL_FROM:-}" ] && [ "$(wc -l < "$EVENT_COUNT" | tr -d ' ')" -ge "$EVENT_FAIL_FROM" ]; then
      echo "gh: HTTP 502" >&2; exit 1
    fi
    if [ -n "${EVENT_SECOND_AT:-}" ] && [ "$(wc -l < "$EVENT_COUNT" | tr -d ' ')" -ge 2 ]; then
      EVENT_AT="$EVENT_SECOND_AT" EVENT_ACTOR="${EVENT_SECOND_ACTOR:-}"
    fi
    case "$EVENT" in
      none)    nodes='[]' ;;
      added)   nodes='[{"__typename":"AddedToMergeQueueEvent","createdAt":"2026-12-27T09:00:00Z"}]' ;;
      removed)
        if [ -n "$EVENT_BEFORE" ]; then bc=$(printf '{"oid":"%s"}' "$EVENT_BEFORE"); else bc=null; fi
        if [ -n "${EVENT_ACTOR:-}" ]; then ac=$(printf '{"login":"%s"}' "$EVENT_ACTOR"); else ac=null; fi
        nodes=$(printf '[{"__typename":"RemovedFromMergeQueueEvent","createdAt":"%s","reason":"%s","beforeCommit":%s,"actor":%s}]' \
          "$EVENT_AT" "$EVENT_REASON" "$bc" "$ac") ;;
    esac
    # The one queue-timeline read (merge-queue-ejection.sh mqe_read_pr):
    # MQE_COMMENTS are its comment nodes (dev-lead's ejection markers).
    jq -cn --arg h "$LIVE_HEAD" --argjson ev "$nodes" --argjson c "${MQE_COMMENTS:-[]}" \
      '{data: {repository: {pullRequest: {number: 77, state: "OPEN", headRefOid: $h, baseRefName: "main",
        headRefName: "feature", headRepository: {nameWithOwner: "owner/repo"}, mergeQueueEntry: null,
        labels: {nodes: []}, timelineItems: {pageInfo: {hasPreviousPage: false}, nodes: $ev},
        comments: {totalCount: ($c | length), nodes: $c}, reviews: {nodes: []}}}}}' ;;
  *"api graphql"*"lastEditedAt"*)
    echo x >> "$COMMENTS_COUNT"
    n=$(wc -l < "$COMMENTS_COUNT" | tr -d ' ')
    if [ "${COMMENTS_FAIL:-0}" = "1" ] || { [ "${COMMENTS_FAIL:-0}" -gt 1 ] && [ "$n" -lt "$COMMENTS_FAIL" ]; }; then
      echo "gh: HTTP 502" >&2; exit 1
    fi
    printf '{"data":{"repository":{"pullRequest":{"first":{"nodes":%s},"last":{"nodes":%s}}}}}' "${FIRST_COMMENTS_JSON:-[]}" "$COMMENTS_JSON" ;;
  *"repos/owner/repo/activity?ref=refs%2Fheads%2Ffeature&"*)
    [ "${ACTIVITY_FAIL:-0}" = "1" ] && { echo "gh: HTTP 502" >&2; exit 1; }
    if [ -n "${ACTIVITY:-}" ]; then printf '%s' "$ACTIVITY"
    else printf '[{"timestamp":"2026-12-27T08:00:00Z","activity_type":"push","after":"%s"}]' "$LIVE_HEAD"; fi ;;
  *"pr merge"*)            exit "${GH_MERGE_RC:-0}" ;;
  *"commit_title"*)        printf '' ;;
  *"commit_message"*)      printf '' ;;
  *"head.sha"*)            printf '%s' "${HEAD_SHA_API:-}" ;;
  *auto_merge*)            printf '%s' "${AM_STATE:-}" ;;
  *".state"*)              printf '%s' "${PR_STATE:-open}" ;;
  # The whole-PR read the auto-merge base gate (#3012) takes: base is the default branch.
  "api repos/owner/repo/pulls/77")
    if [ -n "${AM_STATE:-}" ]; then am=$(printf '{"merge_method":"%s"}' "$AM_STATE"); else am=null; fi
    printf '{"state":"%s","base":{"ref":"main","repo":{"default_branch":"main"}},"auto_merge":%s}' \
      "${PR_STATE:-open}" "$am" ;;
  *)                       echo "{}" ;;
esac
EOF
  chmod +x "$STUB_BIN_DIR/gh"
}

# The real try_enable_auto_merge body from dev-lead-fix-reviews.sh, with HEAD at HEAD1.
load_try_enable() {
  source "$AM_LIB"
  eval "$(sed -n '/^try_enable_auto_merge()/,/^}/p' "$FIX_REVIEWS_SCRIPT")"
  git() { if [ "$1" = "rev-parse" ]; then echo "$HEAD1"; else command git "$@"; fi; }
}

pr_review_marker_comment() {  # <login> <created_at> <sha> [lastEditedAt|null] [isMinimized]
  printf '[{"author":{"login":"%s"},"createdAt":"%s","lastEditedAt":%s,"isMinimized":%s,"body":"<!-- pr-review-agent dequeued sha=%s -->\\n## Removed from the merge queue: approval withdrawn"}]' \
    "$1" "$2" "${4:-null}" "${5:-false}" "$3"
}

# moved_activity <old> <new>: <old> was the head at the removal (10:00), <new>
# was pushed after it.
moved_activity() {
  printf '[{"timestamp":"2026-12-27T10:30:00Z","activity_type":"push","after":"%s"},{"timestamp":"2026-12-27T08:00:00Z","activity_type":"push","after":"%s"}]' "$2" "$1"
}

# ── reads ─────────────────────────────────────────────────────────────────────

@test "mq_pr_is_queued: 0 queued, 1 not queued, 2 unreadable after the bounded retry" {
  source "$MQS_LIB"
  PR_QUEUED=true
  run mq_pr_is_queued owner/repo 77
  [ "$status" -eq 0 ]
  PR_QUEUED=false
  run mq_pr_is_queued owner/repo 77
  [ "$status" -eq 1 ]
  : > "$STATE_COUNT"; : > "$GH_CALLS"
  STATE_FAIL=1
  run mq_pr_is_queued owner/repo 77
  [ "$status" -eq 2 ]
  [ "$(grep -c 'latestOpinionatedReviews' "$GH_CALLS")" -eq 3 ]
}

@test "mq_pr_is_queued: one transient failure is retried, not decisive" {
  source "$MQS_LIB"
  PR_QUEUED=true STATE_FAIL=2
  run mq_pr_is_queued owner/repo 77
  [ "$status" -eq 0 ]
}

@test "mq_last_queue_event: a removal is reported only when it is the latest queue event" {
  source "$MQS_LIB"
  EVENT=removed EVENT_REASON="MERGE_GROUP_FAILED"
  run mq_last_queue_event owner/repo 77
  [ "$status" -eq 0 ]
  [ "$(jq -r .removal.before <<<"$output")" = "$GRP" ]
  [ "$(jq -r .removal.reason <<<"$output")" = "MERGE_GROUP_FAILED" ]
  EVENT=added
  run mq_last_queue_event owner/repo 77
  [ "$(jq -c .removal <<<"$output")" = "null" ]
  EVENT=none
  run mq_last_queue_event owner/repo 77
  [ "$(jq -c .removal <<<"$output")" = "null" ]
  EVENT_FAIL=1
  run mq_last_queue_event owner/repo 77
  [ "$status" -ne 0 ]
}

@test "mq_removed_at_head: the real T5 removal (#3056: beforeCommit is the group commit) is at the head" {
  source "$MQS_LIB"
  local fix="$SCRIPT_DIR/tests/dev-lead/fixtures/merge-queue"
  gh() {
    case "$*" in
      *"api graphql"*) cat "$fix/pr3056-mqe-read.json" ;;
      *"/activity?ref=refs%2Fheads%2Ftrial%2Fmerge-queue-t5-eject&"*) cat "$fix/pr3056-activity-after-close.json" ;;
      *) return 1 ;;
    esac
  }
  local ev; ev=$(_mqs_read_last_queue_event combsmith/.github-private 3056)
  [ "$(jq -r .removal.before <<<"$ev")" = 256e26160926a39b994904ab808260924592fd7d ]
  run mq_removed_at_head "$ev" c257d790b64184dffb7e8a5fb4850cab48be0cc7
  [ "$status" -eq 0 ]
  [ "$(_mqs_removal_head "$ev" c257d790b64184dffb7e8a5fb4850cab48be0cc7)" = same ]
  # beforeCommit is not the head: against the merge-group commit the log says
  # nothing (unknown, still the stop), never same.
  [ "$(_mqs_removal_head "$ev" 256e26160926a39b994904ab808260924592fd7d)" = unknown ]
}

@test "mq_removed_at_head: lifted only by a push after the removal (activity log); unknown is the stop (fail closed)" {
  source "$MQS_LIB"
  ev_with() {  # <live head> <activity entries json | null>
    jq -cn --arg h "$1" --arg g "$GRP" --argjson a "$2" '{removal: {at: "2026-12-27T10:00:00Z", before: $g, reason: "failed_checks"},
      pr: {head: $h, events: [{type: "removed", at: "2026-12-27T10:00:00Z", before: $g, reason: "failed_checks"}], head_activity: $a}}'
  }
  # Same head at the removal and now.
  run mq_removed_at_head "$(ev_with "$HEAD1" "[{\"at\":\"2026-12-27T08:00:00Z\",\"after\":\"$HEAD1\"}]")" "$HEAD1"
  [ "$status" -eq 0 ]
  # A new commit since: lifted for the live head only.
  local moved; moved=$(ev_with "$HEAD2" "[{\"at\":\"2026-12-27T10:30:00Z\",\"after\":\"$HEAD2\"},{\"at\":\"2026-12-27T08:00:00Z\",\"after\":\"$HEAD1\"}]")
  run mq_removed_at_head "$moved" "$HEAD2"
  [ "$status" -eq 1 ]
  run mq_removed_at_head "$moved" "$HEAD1"
  [ "$status" -eq 0 ]
  # Just after a push the read's head can lag the log: the pushed head is lifted.
  run mq_removed_at_head "$(jq -c --arg h "$HEAD1" '.pr.head = $h' <<<"$moved")" "$HEAD2"
  [ "$status" -eq 1 ]
  # The log unread, or not reaching back to the removal: the stop at any head.
  run mq_removed_at_head "$(ev_with "$HEAD2" null)" "$HEAD2"
  [ "$status" -eq 0 ]
  run mq_removed_at_head "$(ev_with "$HEAD2" "[{\"at\":\"2026-12-27T10:30:00Z\",\"after\":\"$HEAD2\"}]")" "$HEAD2"
  [ "$status" -eq 0 ]
  # beforeCommit equal to the head proves nothing either way.
  run mq_removed_at_head "$(ev_with "$HEAD2" null | jq -c --arg h "$HEAD2" '.removal.before = $h')" "$HEAD1"
  [ "$status" -eq 0 ]
  run mq_removed_at_head '{"removal":null}' "$HEAD1"
  [ "$status" -eq 1 ]
  run mq_removed_at_head 'not json' "$HEAD1"
  [ "$status" -eq 0 ]
}

# ── mq_auto_merge_gate (the re-enqueue stop) ──────────────────────────────────

@test "mq_auto_merge_gate: arms an unqueued PR with no removal at its head" {
  source "$MQS_LIB"
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 0 ]
  # Removed at HEAD2; HEAD1 was pushed after the removal.
  EVENT=removed ACTIVITY=$(moved_activity "$HEAD2" "$HEAD1")
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 0 ]
}

@test "mq_auto_merge_gate: a queued PR is handled (1)" {
  source "$MQS_LIB"
  PR_QUEUED=true
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 1 ]
  [[ "$output" == *"merge queue"* ]]
}

@test "mq_auto_merge_gate: removed at this head (an ejection, approval standing) is stopped (3)" {
  source "$MQS_LIB"
  EVENT=removed EVENT_REASON="MERGE_GROUP_FAILED"
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  [[ "$output" == *"does not rejoin the queue at the same head"* ]]
  [[ "$output" == *"MERGE_GROUP_FAILED"* ]]
}

# The one re-enqueue after a timeout (merge-queue-ejection.sh mqe_reenqueue_allowed).
reenqueue_marker() {  # [login] [head] [removal]
  jq -cn --arg l "${1:-don-petry}" --arg b "<!-- dev-lead-mq-ejection removal=${3:-2026-12-27T10:00:00Z} sha=${2:-$HEAD1} class=timeout action=reenqueue -->" \
    '[{author: {login: $l}, authorAssociation: "OWNER", createdAt: "2026-12-27T10:01:00Z", lastEditedAt: null, isMinimized: false, body: $b}]'
}

@test "mq_auto_merge_gate: a timeout removal with dev-lead's re-enqueue marker for it lifts the stop (0)" {
  source "$MQS_LIB"
  EVENT=removed EVENT_REASON="CI_TIMEOUT" MQE_COMMENTS=$(reenqueue_marker)
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 0 ]
  [[ "$output" == *"re-enqueue"* ]]
  # One timeline read serves both the stop and the authorisation.
  [ "$(wc -l < "$EVENT_COUNT" | tr -d ' ')" -eq 1 ]
}

@test "mq_auto_merge_gate: the re-enqueue lift needs dev-lead's marker, a timeout, and this head" {
  source "$MQS_LIB"
  EVENT=removed EVENT_REASON="CI_TIMEOUT"
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  MQE_COMMENTS=$(reenqueue_marker mallory) run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  MQE_COMMENTS=$(reenqueue_marker) EVENT_REASON="CI_FAILURE" run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  MQE_COMMENTS=$(reenqueue_marker don-petry "$HEAD2") run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  # A marker for an earlier removal, or a second marker at this head: at most once.
  MQE_COMMENTS=$(reenqueue_marker don-petry "$HEAD1" 2026-12-27T09:00:00Z) run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  MQE_COMMENTS=$(jq -cn --argjson a "$(reenqueue_marker)" --argjson b "$(reenqueue_marker don-petry "$HEAD1" 2026-12-27T09:00:00Z)" '$a + $b') \
    run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  # Production sets no DEV_LEAD_USER: the persona manifest supplies the login, the
  # account dev-lead posts its markers as.
  local persona_login
  persona_login=$(bash "$SCRIPT_DIR/scripts/lib/resolve-persona-identity.sh" dev-lead "$SCRIPT_DIR/personas" account)
  [ -n "$persona_login" ]
  MQE_COMMENTS=$(reenqueue_marker "$persona_login") DEV_LEAD_USER="" run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 0 ]
  # No dev-lead login resolvable: the stop stands (fail closed).
  MQE_COMMENTS=$(reenqueue_marker) DEV_LEAD_USER="" _MQS_PERSONAS_DIR=/nonexistent run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
}

@test "mq_auto_merge_gate: a removal reason cannot inject workflow commands or markup" {
  source "$MQS_LIB"
  EVENT=removed EVENT_REASON='x::error::`<b>'
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  [[ "$output" != *"::error::"* ]]
  [[ "$output" != *'`'* ]]
}

@test "mq_auto_merge_gate: pr-review's approval-withdrawn dequeue, cured by a standing approval, re-arms (#2174)" {
  source "$MQS_LIB"
  EVENT=removed EVENT_ACTOR=donpetry-bot
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T10:00:05Z" "$HEAD1")
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 0 ]
  [[ "$output" == *"#2174"* ]]
}

@test "mq_auto_merge_gate: the pr-review exemption needs pr-review's removal, its marker for the head, and a standing approval" {
  source "$MQS_LIB"
  EVENT=removed EVENT_ACTOR=donpetry-bot
  # Anyone can type the marker: another author does not count.
  COMMENTS_JSON=$(pr_review_marker_comment someone-else "2026-12-27T10:00:05Z" "$HEAD1")
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  # A marker for another head does not count.
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T10:00:05Z" "$HEAD2")
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  # No approval standing yet.
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T10:00:05Z" "$HEAD1")
  PR_APPROVED=false
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  # An edited marker comment does not count: another writer's edit keeps the bot's login.
  PR_APPROVED=true
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T10:00:05Z" "$HEAD1" '"2026-12-27T11:00:00Z"')
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  # A minimized marker comment does not count.
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T10:00:05Z" "$HEAD1" null true)
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  # pr-review's marker, but the removal was not pr-review's (an ejection, or a person).
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T10:00:05Z" "$HEAD1")
  for actor in "" don-petry github-merge-queue; do
    EVENT_ACTOR="$actor"
    run mq_auto_merge_gate owner/repo 77 "$HEAD1"
    [ "$status" -eq 3 ]
  done
}

@test "mq_auto_merge_gate: a person's dequeue after pr-review's, with pr-review's notice posted late, is not re-armed" {
  source "$MQS_LIB"
  # pr-review dequeued at 09:00; a person re-added and removed it at 10:00; the
  # notice for pr-review's dequeue landed at 10:00:05, after the person's removal.
  EVENT=removed EVENT_AT="2026-12-27T10:00:00Z" EVENT_ACTOR=don-petry
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T10:00:05Z" "$HEAD1")
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  [[ "$output" == *"does not rejoin the queue at the same head"* ]]
}

@test "mq_auto_merge_gate: a repeated pr-review dequeue at one head re-arms on the head's single notice" {
  source "$MQS_LIB"
  # _mq_post_notice posts one notice per head, so the notice predates the second
  # removal; the removal is still pr-review's own.
  EVENT=removed EVENT_AT="2026-12-27T12:00:00Z" EVENT_ACTOR=donpetry-bot
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T10:00:05Z" "$HEAD1")
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 0 ]
  [[ "$output" == *"#2174"* ]]
}

@test "mq_auto_merge_gate: a removal by pr-review's login with an ejection reason is the stop, not the exemption" {
  source "$MQS_LIB"
  # pr-review's login can be the enqueuer (repair-pr-approvals.sh arms as it); if
  # GitHub names the enqueuer as an ejection's actor, the reason still tells.
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T09:00:05Z" "$HEAD1")
  EVENT=removed EVENT_ACTOR=donpetry-bot
  for r in CI_FAILURE FAILED_CHECKS MERGE_CONFLICT CI_TIMEOUT checks-timed-out; do
    EVENT_REASON="$r"
    run mq_auto_merge_gate owner/repo 77 "$HEAD1"
    [ "$status" -eq 3 ]
  done
}

@test "mq_auto_merge_gate: the exemption needs a dequeue reason: empty or manual pass, an unrecognised one is the stop" {
  source "$MQS_LIB"
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T09:00:05Z" "$HEAD1")
  EVENT=removed EVENT_ACTOR=donpetry-bot
  for r in "" MANUAL dequeued "removed by user"; do
    EVENT_REASON="$r"
    run mq_auto_merge_gate owner/repo 77 "$HEAD1"
    [ "$status" -eq 0 ]
  done
  EVENT_REASON="BASE_BRANCH_CHANGED"
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  [[ "$output" == *"::warning::"*"BASE_BRANCH_CHANGED"* ]]
}

@test "mq_auto_merge_gate: a failed re-read of the timeline after the exemption holds is unreadable (2)" {
  source "$MQS_LIB"
  EVENT=removed EVENT_ACTOR=donpetry-bot
  export EVENT_FAIL_FROM=2
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T10:00:05Z" "$HEAD1")
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 2 ]
}

@test "mq_auto_merge_gate: the exemption does not arm a head other than the live one" {
  source "$MQS_LIB"
  EVENT=removed EVENT_ACTOR=donpetry-bot LIVE_HEAD="$HEAD2"
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T10:00:05Z" "$HEAD1")
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
}

@test "mq_auto_merge_gate: the dequeue marker is found among the PR's first comments too (an old notice on a busy PR)" {
  source "$MQS_LIB"
  EVENT=removed EVENT_ACTOR=donpetry-bot
  COMMENTS_JSON='[]'
  export FIRST_COMMENTS_JSON
  FIRST_COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T08:00:05Z" "$HEAD1")
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 0 ]
}

@test "mq_auto_merge_gate: a queue event after the exemption check (a person enqueued and dequeued) is not overridden" {
  source "$MQS_LIB"
  EVENT=removed EVENT_ACTOR=donpetry-bot
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T10:00:05Z" "$HEAD1")
  # The second timeline read sees a newer removal by a person.
  export EVENT_SECOND_AT="2026-12-27T10:05:00Z" EVENT_SECOND_ACTOR=don-petry
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
}

@test "mq_auto_merge_gate: an unreadable read on the pr-review exemption path reports unreadable (2), not the stop" {
  source "$MQS_LIB"
  EVENT=removed EVENT_ACTOR=donpetry-bot
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T10:00:05Z" "$HEAD1")
  # Comments unreadable after the bounded retry.
  COMMENTS_FAIL=1
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 2 ]
  [[ "$output" == *"::warning::"* ]]
  [[ "$output" != *"A new commit lifts this"* ]]
  [ "$(grep -c 'last: comments' "$GH_CALLS")" -eq 3 ]
  # The live state unreadable.
  COMMENTS_FAIL=0 STATE_FAIL=1
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 2 ]
  [[ "$output" != *"A new commit lifts this"* ]]
}

@test "mq_auto_merge_gate: one transient comment-read failure on the exemption path is retried" {
  source "$MQS_LIB"
  EVENT=removed EVENT_ACTOR=donpetry-bot COMMENTS_FAIL=2
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot "2026-12-27T10:00:05Z" "$HEAD1")
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 0 ]
}

@test "mq_auto_merge_gate: an unreadable queue timeline fails closed (2)" {
  source "$MQS_LIB"
  EVENT_FAIL=1
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 2 ]
  [[ "$output" == *"::warning::"* ]]
}

@test "mq_auto_merge_gate: an unreadable queued state alone does not block arming" {
  source "$MQS_LIB"
  STATE_FAIL=1
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::"* ]]
}

@test "mq_auto_merge_gate: a removal the activity log cannot tie to a head is stopped (fail closed), with a warning" {
  source "$MQS_LIB"
  # A failed log read is an unreadable timeline (2), after the bounded retry.
  EVENT=removed ACTIVITY_FAIL=1
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 2 ]
  # The log does not reach back to the removal.
  ACTIVITY_FAIL=0 ACTIVITY='[{"timestamp":"2026-12-27T10:30:00Z","activity_type":"push","after":"1111111111111111111111111111111111111111"}]'
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  [[ "$output" == *"::warning::"*"cannot tell whether its latest merge-queue removal"* ]]
  # No beforeCommit: tied by the log as usual (at the head: the stop, a notice).
  ACTIVITY="" EVENT_BEFORE=""
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  [[ "$output" == *"does not rejoin the queue at the same head"* ]]
}

@test "mq_auto_merge_gate: the pr-review exemption needs the removal tied to the head" {
  source "$MQS_LIB"
  # The log does not reach back to the removal: unknown, the stop.
  EVENT=removed EVENT_ACTOR="donpetry-bot" EVENT_REASON="MANUAL"
  ACTIVITY='[{"timestamp":"2026-12-27T10:30:00Z","activity_type":"push","after":"1111111111111111111111111111111111111111"}]'
  COMMENTS_JSON=$(pr_review_marker_comment donpetry-bot 2026-12-27T10:01:00Z "$HEAD1")
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 3 ]
  ACTIVITY=""
  run mq_auto_merge_gate owner/repo 77 "$HEAD1"
  [ "$status" -eq 0 ]
}

# ── pass start: hold_auto_merge ───────────────────────────────────────────────

@test "hold_auto_merge: a queued PR ends the pass cleanly before any write" {
  source "$AM_LIB"
  PR_QUEUED=true AM_STATE="squash"
  export GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary"
  run hold_auto_merge
  [ "$status" -eq 0 ]
  [[ "$output" == *"Exiting cleanly"* ]]
  run ! grep -q -- '--disable-auto' "$GH_CALLS"
  grep -q 'merge queue' "$GITHUB_STEP_SUMMARY"
}

@test "hold_auto_merge: a queued PR exits the caller (the pass does not go on)" {
  source "$AM_LIB"
  PR_QUEUED=true
  run bash -c 'source "$1"; hold_auto_merge; echo PASS-WENT-ON' _ "$AM_LIB"
  [ "$status" -eq 0 ]
  [[ "$output" != *"PASS-WENT-ON"* ]]
}

@test "hold_auto_merge: an unreadable queue state skips the pass (exit 0, fail closed), no disable" {
  STATE_FAIL=1 AM_STATE="squash"
  run bash -c 'source "$1"; hold_auto_merge; echo PASS-WENT-ON' _ "$AM_LIB"
  [ "$status" -eq 0 ]
  [[ "$output" == *"skipping this pass"* ]]
  [[ "$output" != *"PASS-WENT-ON"* ]]
  run ! grep -q -- '--disable-auto' "$GH_CALLS"
}

@test "hold_auto_merge: an unreadable skip leaves a queue-unreadable hold marker the retry sweep re-dispatches" {
  STATE_FAIL=1 INTENT_TYPE=fix-reviews HEAD_SHA="$HEAD1"
  export INTENT_TYPE HEAD_SHA
  run bash -c 'source "$1"; hold_auto_merge; echo PASS-WENT-ON' _ "$AM_LIB"
  [ "$status" -eq 0 ]
  [[ "$output" != *"PASS-WENT-ON"* ]]
  grep -q -- "pr comment 77 --repo owner/repo --body <!-- dev-lead-fix-reviews pr=77 sha=${HEAD1} intent=fix-reviews status=queue-unreadable reason=queue-unreadable reset=20[0-9-]*T[0-9:]*Z -->" "$GH_CALLS"
}

@test "hold_auto_merge: the queue-unreadable marker names review-changes for the legacy human-pr intent, and rebase as itself" {
  STATE_FAIL=1 INTENT_TYPE=human-pr HEAD_SHA="$HEAD1"
  export INTENT_TYPE HEAD_SHA
  run bash -c 'source "$1"; hold_auto_merge' _ "$AM_LIB"
  grep -q "intent=review-changes status=queue-unreadable" "$GH_CALLS"
  : > "$GH_CALLS"
  INTENT_TYPE=rebase
  run bash -c 'source "$1"; hold_auto_merge' _ "$AM_LIB"
  grep -q "intent=rebase status=queue-unreadable" "$GH_CALLS"
}

@test "hold_auto_merge: with no head in the payload the marker is keyed to the live head" {
  STATE_FAIL=1 INTENT_TYPE=fix-reviews HEAD_SHA_API="$HEAD2"
  export INTENT_TYPE
  unset HEAD_SHA
  run bash -c 'source "$1"; hold_auto_merge' _ "$AM_LIB"
  [ "$status" -eq 0 ]
  grep -q "sha=${HEAD2} intent=fix-reviews status=queue-unreadable" "$GH_CALLS"
}

@test "hold_auto_merge: no queue-unreadable marker for intents the sweep cannot rebuild, or without a head" {
  STATE_FAIL=1 HEAD_SHA="$HEAD1"
  export HEAD_SHA
  for intent in on-mention fix-bot-comment fix-ci ""; do
    : > "$GH_CALLS"
    INTENT_TYPE="$intent" run bash -c 'export INTENT_TYPE; source "$1"; hold_auto_merge' _ "$AM_LIB"
    [ "$status" -eq 0 ]
    run ! grep -q "pr comment" "$GH_CALLS"
  done
  : > "$GH_CALLS"
  unset HEAD_SHA
  INTENT_TYPE=fix-reviews HEAD_SHA_API="not-a-sha" run bash -c 'export INTENT_TYPE; source "$1"; hold_auto_merge' _ "$AM_LIB"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no head commit"* ]]
  run ! grep -q "pr comment" "$GH_CALLS"
}

@test "hold_auto_merge: enable-auto-merge on an unreadable queue state goes on without the hold" {
  STATE_FAIL=1 AM_STATE="squash" INTENT_TYPE=enable-auto-merge
  export INTENT_TYPE
  run bash -c 'source "$1"; hold_auto_merge; echo PASS-WENT-ON' _ "$AM_LIB"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS-WENT-ON"* ]]
  run ! grep -q -- '--disable-auto' "$GH_CALLS"
}

@test "hold_auto_merge: the push phase on a queued PR goes on without the hold (the push guard refuses)" {
  PR_QUEUED=true AM_STATE="squash"
  export DEV_LEAD_PHASE=push
  run bash -c 'source "$1"; hold_auto_merge; echo PASS-WENT-ON' _ "$AM_LIB"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS-WENT-ON"* ]]
  run ! grep -q -- '--disable-auto' "$GH_CALLS"
}

@test "hold_auto_merge: an unqueued PR is held as before" {
  source "$AM_LIB"
  AM_STATE="squash"
  run hold_auto_merge
  [ "$status" -eq 0 ]
  grep -q -- '--disable-auto' "$GH_CALLS"
}

@test "hold_auto_merge: the queue is read before auto-merge is touched" {
  source "$AM_LIB"
  AM_STATE="squash"
  run hold_auto_merge
  first_mq=$(grep -n 'latestOpinionatedReviews' "$GH_CALLS" | head -1 | cut -d: -f1)
  first_am=$(grep -n 'auto_merge\|disable-auto' "$GH_CALLS" | head -1 | cut -d: -f1)
  [ -n "$first_mq" ] && [ -n "$first_am" ]
  [ "$first_mq" -lt "$first_am" ]
}

# ── push guards ───────────────────────────────────────────────────────────────

@test "mq_push_gate: refuses a queued PR, pushes when not queued or unreadable (warns), skips with no PR" {
  source "$MQS_LIB"
  PR_QUEUED=true
  run mq_push_gate owner/repo 77
  [ "$status" -eq 1 ]
  PR_QUEUED=false
  run mq_push_gate owner/repo 77
  [ "$status" -eq 0 ]
  STATE_FAIL=1
  run mq_push_gate owner/repo 77
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::"* ]]
  : > "$GH_CALLS"
  run mq_push_gate owner/repo ""
  [ "$status" -eq 0 ]
  [ ! -s "$GH_CALLS" ]
}

@test "push_no_clobber: never pushes to a queued branch, and fails so the caller retracts its claims" {
  source "$AM_LIB"
  PR_QUEUED=true
  git() { echo "git $*" >> "$GH_CALLS"; return 0; }
  run push_no_clobber origin HEAD
  [ "$status" -ne 0 ]
  run ! grep -q '^git push' "$GH_CALLS"
}

@test "push_with_merge_guard: a PR queued mid-run is handled — nothing pushed, exit 0" {
  PR_QUEUED=true
  run bash -c 'source "$1"; git() { echo "git $*" >> "$GH_CALLS"; return 0; }; push_with_merge_guard origin HEAD; echo AFTER' _ "$AM_LIB"
  [ "$status" -eq 0 ]
  [[ "$output" != *"AFTER"* ]]
  run ! grep -q '^git push' "$GH_CALLS"
}

@test "push_with_merge_guard: a push refused because the PR joined the queue is benign (exit 0)" {
  # Not queued at the pre-push check; queued by the time the refused push is examined.
  export STATE_SEQ="$BATS_TEST_TMPDIR/seq"
  : > "$STATE_SEQ"
  run bash -c '
    source "$1"
    mq_push_gate() { return 0; }
    incorporate_remote_head() { return 0; }
    git() { case "$1" in push) echo "remote: refused" >&2; return 1 ;; *) return 1 ;; esac; }
    PR_QUEUED=true
    push_with_merge_guard origin HEAD; echo AFTER rc=$?' _ "$AM_LIB"
  [ "$status" -eq 0 ]
  [[ "$output" == *"the push was refused"* ]]
  [[ "$output" != *"AFTER"* ]]
}

@test "push_with_merge_guard: a refused push on an unqueued open PR still fails" {
  run bash -c '
    source "$1"
    incorporate_remote_head() { return 0; }
    git() { case "$1" in push) echo "remote: denied" >&2; return 1 ;; *) return 1 ;; esac; }
    push_with_merge_guard origin HEAD' _ "$AM_LIB"
  [ "$status" -eq 1 ]
}

# Each guard reads the queue before the reconcile, again before the first push
# (the reconcile can fetch and rebase), and again before the pinned-lease retry
# of a push rejected on rewritten history. REFUSE_FROM is the first read that
# sees the PR queued.
_diverged_push_stubs='
  calls="$BATS_TEST_TMPDIR/gate_calls"; : > "$calls"
  mq_push_gate() {
    echo "$1 $2" >> "$calls"
    if [ "$(wc -l < "$calls" | tr -d " ")" -ge "${REFUSE_FROM:-3}" ]; then MQ_PUSH_REFUSED_QUEUED=1; return 1; fi
    return 0
  }
  incorporate_remote_head() { return 0; }
  _pinned_force_push() { echo "PINNED $*" >> "$GH_CALLS"; return 0; }
  git() {
    case "$1" in
      push) echo " ! [rejected] HEAD -> b (non-fast-forward)" >&2; return 1 ;;
      rev-parse) echo origin/b ;;
      merge-base) return 1 ;;
      rev-list) echo abc ;;
      *) return 0 ;;
    esac
  }'

@test "push_with_merge_guard: no pinned-lease retry on a PR queued after the pre-push check" {
  run bash -c 'source "$1"; eval "$2"; push_with_merge_guard origin HEAD; echo AFTER' _ "$AM_LIB" "$_diverged_push_stubs"
  [ "$status" -eq 0 ]
  [[ "$output" != *"AFTER"* ]]
  [[ "$output" == *"! [rejected]"* ]]   # the rejection is still shown
  run ! grep -q '^PINNED' "$GH_CALLS"
  [ "$(grep -c '^owner/repo 77$' "$BATS_TEST_TMPDIR/gate_calls")" -eq 3 ]
}

@test "push_no_clobber: no pinned-lease retry on a PR queued after the pre-push check, and it fails" {
  run bash -c 'source "$1"; eval "$2"; rc=0; push_no_clobber origin HEAD || rc=$?; echo "rc=$rc queued=$MQ_PUSH_REFUSED_QUEUED"' _ "$AM_LIB" "$_diverged_push_stubs"
  # The caller (dev-lead-fix-reviews.sh) reads the flag to say "queued", not "push failed".
  [[ "$output" == *"rc=1 queued=1"* ]]
  [[ "$output" == *"! [rejected]"* ]]
  run ! grep -q '^PINNED' "$GH_CALLS"
  # All three checks ask about this PR.
  [ "$(grep -c '^owner/repo 77$' "$BATS_TEST_TMPDIR/gate_calls")" -eq 3 ]
}

@test "push guards: no push on a PR queued during the reconcile" {
  REFUSE_FROM=2 run bash -c 'source "$1"; eval "$2"; git() { [ "$1" = push ] && echo "PUSHED" >> "$GH_CALLS"; return 0; }
    push_with_merge_guard origin HEAD; echo AFTER' _ "$AM_LIB" "$_diverged_push_stubs"
  [ "$status" -eq 0 ]
  [[ "$output" != *"AFTER"* ]]
  [ "$(wc -l < "$BATS_TEST_TMPDIR/gate_calls" | tr -d ' ')" -eq 2 ]
  run ! grep -q 'PUSHED' "$GH_CALLS"
  REFUSE_FROM=2 run bash -c 'source "$1"; eval "$2"; git() { [ "$1" = push ] && echo "PUSHED" >> "$GH_CALLS"; return 0; }
    rc=0; push_no_clobber origin HEAD || rc=$?; echo "rc=$rc queued=$MQ_PUSH_REFUSED_QUEUED"' _ "$AM_LIB" "$_diverged_push_stubs"
  [[ "$output" == *"rc=1 queued=1"* ]]
  [ "$(wc -l < "$BATS_TEST_TMPDIR/gate_calls" | tr -d ' ')" -eq 2 ]
  run ! grep -q 'PUSHED' "$GH_CALLS"
}

@test "push guards: the pinned-lease retry still runs on an unqueued PR" {
  run bash -c 'source "$1"; eval "$2"; mq_push_gate() { return 0; }; push_with_merge_guard origin HEAD' _ "$AM_LIB" "$_diverged_push_stubs"
  [ "$status" -eq 0 ]
  grep -q '^PINNED origin HEAD' "$GH_CALLS"
  : > "$GH_CALLS"
  run bash -c 'source "$1"; eval "$2"; mq_push_gate() { return 0; }; push_no_clobber origin HEAD' _ "$AM_LIB" "$_diverged_push_stubs"
  [ "$status" -eq 0 ]
  grep -q '^PINNED origin HEAD' "$GH_CALLS"
}

# ── arming: try_enable_auto_merge / restore_auto_merge ────────────────────────

@test "try_enable_auto_merge: arms an unqueued PR with no removal at its head" {
  load_try_enable
  run try_enable_auto_merge
  [ "$status" -eq 0 ]
  grep -q -- "pr merge 77 --repo owner/repo --auto --squash --match-head-commit $HEAD1" "$GH_CALLS"
}

@test "try_enable_auto_merge: a queued PR is left alone, strict mode too" {
  load_try_enable
  PR_QUEUED=true
  run try_enable_auto_merge
  [ "$status" -eq 0 ]
  run try_enable_auto_merge true
  [ "$status" -eq 0 ]
  run ! grep -q 'pr merge' "$GH_CALLS"
}

@test "try_enable_auto_merge: does not re-enqueue at the head the queue just removed it at, strict mode too" {
  load_try_enable
  EVENT=removed
  run try_enable_auto_merge
  [ "$status" -eq 0 ]
  run try_enable_auto_merge true
  [ "$status" -eq 0 ]
  run ! grep -q 'pr merge' "$GH_CALLS"
}

@test "try_enable_auto_merge: dev-lead's authorised re-enqueue after a timeout arms exactly once, strict mode" {
  load_try_enable
  EVENT=removed EVENT_REASON="CI_TIMEOUT" MQE_COMMENTS=$(reenqueue_marker)
  run try_enable_auto_merge true
  [ "$status" -eq 0 ]
  [ "$(grep -c 'pr merge.*--auto' "$GH_CALLS")" -eq 1 ]
}

@test "try_enable_auto_merge: a new commit since the removal arms again" {
  load_try_enable
  EVENT=removed ACTIVITY=$(moved_activity "$HEAD2" "$HEAD1")
  run try_enable_auto_merge
  [ "$status" -eq 0 ]
  grep -q -- '--auto' "$GH_CALLS"
}

@test "try_enable_auto_merge: an unreadable queue timeline is not armed; strict mode fails" {
  load_try_enable
  EVENT_FAIL=1
  run try_enable_auto_merge
  [ "$status" -eq 0 ]
  run try_enable_auto_merge true
  [ "$status" -ne 0 ]
  run ! grep -q 'pr merge' "$GH_CALLS"
}

@test "restore_auto_merge: does not restore on a PR a person queued mid-run" {
  source "$AM_LIB"
  _AM_NEEDS_RESTORE=1
  PR_QUEUED=true
  run restore_auto_merge
  [ "$status" -eq 0 ]
  run ! grep -q -- '--auto' "$GH_CALLS"
}

@test "restore_auto_merge: restores at the head it was removed at (the stop does not apply to a restore)" {
  source "$AM_LIB"
  _AM_NEEDS_RESTORE=1
  EVENT=removed
  run restore_auto_merge
  [ "$status" -eq 0 ]
  grep -q -- 'pr merge 77 --repo owner/repo --auto --squash' "$GH_CALLS"
}

@test "mq_auto_merge_gate: no valid head to check against fails closed (2), never arms without a head" {
  source "$MQS_LIB"
  EVENT=removed ACTIVITY=$(moved_activity "$HEAD2" "$HEAD1") STATE_FAIL=1
  run mq_auto_merge_gate owner/repo 77 ""
  [ "$status" -eq 2 ]
  run mq_auto_merge_gate owner/repo 77 "not-a-sha"
  [ "$status" -eq 2 ]
}

@test "push guards: a queued refusal is a notice where the run then exits cleanly, an error otherwise" {
  source "$MQS_LIB"
  PR_QUEUED=true
  run mq_push_gate owner/repo 77 notice
  [ "$status" -eq 1 ]
  [[ "$output" == *"::notice::"* && "$output" != *"::error::"* ]]
  run mq_push_gate owner/repo 77
  [[ "$output" == *"::error::"* ]]
  mq_push_gate owner/repo 77 2>/dev/null || true
  [ "$MQ_PUSH_REFUSED_QUEUED" = "1" ]
  PR_QUEUED=false
  mq_push_gate owner/repo 77
  [ "$MQ_PUSH_REFUSED_QUEUED" = "0" ]
}

@test "disable_auto_merge_for_hold: no --disable-auto on a queued PR, and the hold is reported unconfirmed (the queue can still merge it)" {
  source "$AM_LIB"
  source "$SCRIPT_DIR/scripts/lib/hold-label.sh"
  PR_QUEUED=true
  run disable_auto_merge_for_hold owner/repo 77
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"merge queue"*"remove it from the queue"* ]]
  run ! grep -q -- '--disable-auto' "$GH_CALLS"
  # Said on the PR (marker-keyed per head).
  grep -q 'dev-lead:queued-hold-unconfirmed sha=' "$GH_CALLS"
  # It fails the run through the hold guard.
  HOLD_LABEL_FAILED=0
  disable_auto_merge_for_hold owner/repo 77 >/dev/null 2>&1 || true
  [ "$HOLD_LABEL_FAILED" = "1" ]
  PR_QUEUED=false
  run disable_auto_merge_for_hold owner/repo 77
  grep -q -- '--disable-auto' "$GH_CALLS"
}

@test "disable_auto_merge_for_hold: an unreadable queue state does not run --disable-auto and fails the hold" {
  source "$AM_LIB"
  source "$SCRIPT_DIR/scripts/lib/hold-label.sh"
  mq_pr_is_queued() { return 2; }
  : > "$GH_CALLS"
  run disable_auto_merge_for_hold owner/repo 77
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not read the merge-queue state"* ]]
  run ! grep -q -- '--disable-auto' "$GH_CALLS"
}
