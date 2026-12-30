#!/usr/bin/env bats
# Unit tests for scripts/lib/merge-queue-ejection.sh: classify why the merge
# queue removed a dev-lead PR and decide the fix-flow response, bounded by
# MQE_MAX_EJECTIONS since the last human interaction (merge-queue ruling and
# sf-architect MQ2f consult, 2026-12-27).

bats_require_minimum_version 1.5.0

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
MQE_LIB="$SCRIPT_DIR/scripts/lib/merge-queue-ejection.sh"

H1="1111111111111111111111111111111111111111"
H2="2222222222222222222222222222222222222222"
# RemovedFromMergeQueueEvent.beforeCommit is the merge-group commit, never the
# PR head (T5, #3072): the stubs use a group commit.
GRP="9999999999999999999999999999999999999999"
DL="don-petry"
FIX="$SCRIPT_DIR/tests/dev-lead/fixtures/merge-queue"

setup() {
  export AUTOMATION_BOT_LOGINS="donpetry-bot"
  unset MQE_MAX_EJECTIONS
  export MQE_NOW_EPOCH=1798372800   # 2026-12-27T12:00:00Z
  # shellcheck source=/dev/null
  source "$MQE_LIB"
}

# pr_json [events] [comments] [reviews] [labels] [head] [queued]
#   head_activity (the branch's activity log, newest first): the head was pushed
#   at 08:00, before every removal in these tests.
pr_json() {
  jq -cn --argjson ev "${1:-[]}" --argjson c "${2:-[]}" --argjson r "${3:-[]}" \
    --argjson l "${4:-[]}" --arg h "${5:-$H1}" --argjson q "${6:-false}" \
    '{state: "OPEN", head: $h, base: "main", head_ref: "feature", queued: $q, labels: $l, events: $ev, events_truncated: false, comments_truncated: false, comments: $c, reviews: $r,
      head_activity: [{at: "2026-12-27T08:00:00Z", after: $h}]}'
}
removed() {  # <at> <reason> [before: the merge-group commit]
  printf '{"type":"removed","at":"%s","reason":"%s","before":"%s"}' "$1" "$2" "${3-$GRP}"
}
# activity <json array of [at, after] pairs, newest first>
activity() { jq -c '[.[] | {at: .[0], after: .[1]}]' <<<"$1"; }
added() { printf '{"type":"added","at":"%s"}' "$1"; }
comment() {  # <login> <at> <body> [edited] [minimized] [association]
  jq -cn --arg l "$1" --arg a "$2" --arg b "$3" --argjson e "${4:-false}" --argjson m "${5:-false}" --arg as "${6:-COLLABORATOR}" \
    '{login: $l, assoc: $as, at: $a, edited: $e, minimized: $m, body: $b}'
}
decide() { mqe_decide "$1" "$DL"; }
action() { decide "$1" | jq -r '.action'; }

@test "classify: exact allow-list per class, case and separators normalised; anything else is unknown" {
  [ "$(mqe_classify_reason CI_FAILURE)" = failed ]
  [ "$(mqe_classify_reason 'failed checks')" = failed ]
  [ "$(mqe_classify_reason ci_timeout)" = timeout ]
  [ "$(mqe_classify_reason MERGE_CONFLICT)" = conflict ]
  [ "$(mqe_classify_reason MANUAL)" = manual ]
  [ "$(mqe_classify_reason '')" = unknown ]
  [ "$(mqe_classify_reason 'CI_FAILURE_AND_MORE')" = unknown ]
  [ "$(mqe_classify_reason 'BRANCH_PROTECTIONS')" = unknown ]
}

@test "decide: a failed group -> fix-ci; a conflict -> rebase; a timeout -> reenqueue (first ejection)" {
  [ "$(action "$(pr_json "[$(removed 2026-12-27T10:00:00Z CI_FAILURE)]")")" = fix-ci ]
  [ "$(action "$(pr_json "[$(removed 2026-12-27T10:00:00Z MERGE_CONFLICT)]")")" = rebase ]
  [ "$(action "$(pr_json "[$(removed 2026-12-27T10:00:00Z CI_TIMEOUT)]")")" = reenqueue ]
}

@test "decide: not an ejection to act on — queued, re-added, manual dequeue, new commit since, not open" {
  local ev; ev="[$(removed 2026-12-27T10:00:00Z CI_FAILURE)]"
  [ "$(decide "$(pr_json "$ev" '[]' '[]' '[]' "$H1" true)" | jq -r .why)" = queued ]
  [ "$(decide "$(pr_json "[$(removed 2026-12-27T10:00:00Z CI_FAILURE),$(added 2026-12-27T10:05:00Z)]")" | jq -r .why)" = no-removal ]
  [ "$(decide "$(pr_json "[$(removed 2026-12-27T10:00:00Z MANUAL)]")" | jq -r .why)" = manual-dequeue ]
  [ "$(decide "$(pr_json "$ev" '[]' '[]' '[]' "$H2" | jq -c --argjson a "$(activity "[[\"2026-12-27T10:30:00Z\",\"$H2\"],[\"2026-12-27T08:00:00Z\",\"$H1\"]]")" '.head_activity = $a')" | jq -r .why)" = new-commit-since ]
  [ "$(decide "$(pr_json "$ev" | jq -c '.state = "MERGED"')" | jq -r .why)" = not-open ]
  [ "$(action "$(pr_json '[]')")" = none ]
}

@test "decide: unknown reason escalates (fail closed); a removal with no beforeCommit is still tied by the activity log" {
  [ "$(decide "$(pr_json "[$(removed 2026-12-27T10:00:00Z ROLL_BACK)]")" | jq -r '.action + " " + .why')" = "escalate unknown-reason" ]
  [ "$(action "$(pr_json "[$(removed 2026-12-27T10:00:00Z CI_FAILURE '')]")")" = fix-ci ]
}

@test "decide: the reason is sanitised before it reaches a log line or a comment" {
  run decide "$(pr_json "[$(removed 2026-12-27T10:00:00Z '::error::x<!--')]")"
  [[ "$(jq -r .reason <<<"$output")" != *"<"* ]]
  [[ "$(jq -r .reason <<<"$output")" != *":"* ]]
}

@test "decide: the second ejection since the last human interaction escalates (exhausted)" {
  local ev; ev="[$(removed 2026-12-27T09:00:00Z CI_TIMEOUT '0000000000000000000000000000000000000000'),$(added 2026-12-27T09:10:00Z),$(removed 2026-12-27T10:00:00Z CI_FAILURE)]"
  run decide "$(pr_json "$ev")"
  [ "$(jq -r .action <<<"$output")" = escalate ]
  [ "$(jq -r .why <<<"$output")" = exhausted ]
  [ "$(jq -r .count <<<"$output")" = 2 ]
}

@test "decide: manual dequeues do not count toward the bound" {
  local ev; ev="[$(removed 2026-12-27T09:00:00Z MANUAL),$(added 2026-12-27T09:10:00Z),$(removed 2026-12-27T10:00:00Z CI_FAILURE)]"
  [ "$(action "$(pr_json "$ev")")" = fix-ci ]
}

@test "decide: a human comment or review resets the count; bot, agent-marked and backticked-marker comments do not" {
  local ev; ev="[$(removed 2026-12-27T09:00:00Z CI_TIMEOUT),$(added 2026-12-27T09:10:00Z),$(removed 2026-12-27T10:00:00Z CI_FAILURE)]"
  [ "$(action "$(pr_json "$ev" "[$(comment maintainer 2026-12-27T09:30:00Z 'please retry')]")")" = fix-ci ]
  [ "$(action "$(pr_json "$ev" '[]' '[{"login":"maintainer","assoc":"MEMBER","at":"2026-12-27T09:30:00Z","body":"LGTM"}]')")" = fix-ci ]
  # A drive-by commenter on a public PR (no write association) does not reset it.
  [ "$(action "$(pr_json "$ev" "[$(comment passerby 2026-12-27T09:30:00Z '+1' false false NONE)]")")" = escalate ]
  [ "$(action "$(pr_json "$ev" "[$(comment passerby 2026-12-27T09:30:00Z '+1' false false CONTRIBUTOR)]")")" = escalate ]
  [ "$(action "$(pr_json "$ev" "[$(comment donpetry-bot 2026-12-27T09:30:00Z 'review')]")")" = escalate ]
  [ "$(action "$(pr_json "$ev" "[$(comment some-app[bot] 2026-12-27T09:30:00Z 'hello')]")")" = escalate ]
  [ "$(action "$(pr_json "$ev" "[$(comment "$DL" 2026-12-27T09:30:00Z '<!-- dev-lead-fix-reviews pr=1 -->')]")")" = escalate ]
  # A human comment BEFORE both ejections does not reset them.
  [ "$(action "$(pr_json "$ev" "[$(comment maintainer 2026-12-27T08:00:00Z 'hi')]")")" = escalate ]
}

@test "decide: MQE_MAX_EJECTIONS raises the bound" {
  local ev; ev="[$(removed 2026-12-27T09:00:00Z CI_TIMEOUT),$(added 2026-12-27T09:10:00Z),$(removed 2026-12-27T10:00:00Z CI_FAILURE)]"
  MQE_MAX_EJECTIONS=3
  [ "$(action "$(pr_json "$ev")")" = fix-ci ]
}

@test "decide: a removal dev-lead already marked is done; a marker by anyone else, edited, minimized or quoted is not" {
  local ev m; ev="[$(removed 2026-12-27T10:00:00Z CI_FAILURE)]"
  m=$(mqe_marker 2026-12-27T10:00:00Z "$H1" failed fix-ci)
  [ "$(action "$(pr_json "$ev" "[$(comment "$DL" 2026-12-27T10:01:00Z "$m")]")")" = done ]
  [ "$(action "$(pr_json "$ev" "[$(comment mallory 2026-12-27T10:01:00Z "$m")]")")" = fix-ci ]
  [ "$(action "$(pr_json "$ev" "[$(comment "$DL" 2026-12-27T10:01:00Z "$m" true)]")")" = fix-ci ]
  [ "$(action "$(pr_json "$ev" "[$(comment "$DL" 2026-12-27T10:01:00Z "$m" false true)]")")" = fix-ci ]
  [ "$(action "$(pr_json "$ev" "[$(comment "$DL" 2026-12-27T10:01:00Z "quoted: $m")]")")" = fix-ci ]
  # A marker for an earlier removal does not cover this one.
  m=$(mqe_marker 2026-12-27T09:00:00Z "$H1" failed fix-ci)
  [ "$(action "$(pr_json "$ev" "[$(comment "$DL" 2026-12-27T10:01:00Z "$m")]")")" = fix-ci ]
}

@test "decide: a second timeout at a head dev-lead already re-enqueued escalates, whatever the bound" {
  local m0; m0=$(mqe_marker 2026-12-27T09:00:00Z "$H1" timeout reenqueue)
  local ev; ev="[$(removed 2026-12-27T09:00:00Z CI_TIMEOUT),$(added 2026-12-27T09:05:00Z),$(removed 2026-12-27T10:00:00Z CI_TIMEOUT)]"
  MQE_MAX_EJECTIONS=5
  [ "$(decide "$(pr_json "$ev" "[$(comment "$DL" 2026-12-27T09:01:00Z "$m0")]")" | jq -r '.action + " " + .why')" = "escalate timeout-again" ]
}

@test "decide: more comments than the read sees escalates (markers may be out of view); a stale removal is history" {
  local ev; ev="[$(removed 2026-12-27T10:00:00Z CI_FAILURE)]"
  [ "$(decide "$(pr_json "$ev" | jq -c '.comments_truncated = true')" | jq -r '.action + " " + .why')" = "escalate history-truncated" ]
  MQE_NOW_EPOCH=$(( 1798372800 + 8 * 86400 ))
  [ "$(decide "$(pr_json "$ev")" | jq -r .why)" = stale-removal ]
  MQE_NOW_EPOCH=$(( 1798372800 + 6 * 86400 ))
  [ "$(action "$(pr_json "$ev")")" = fix-ci ]
}

@test "decide: a queue history older than the read (more events than it holds) escalates unless a human interaction lies inside it" {
  # Two ejections, but only the latest is in view: the count would read 1.
  local ev; ev="[$(added 2026-12-27T09:10:00Z),$(removed 2026-12-27T10:00:00Z CI_FAILURE)]"
  [ "$(decide "$(pr_json "$ev" | jq -c '.events_truncated = true')" | jq -r '.action + " " + .why')" = "escalate history-truncated" ]
  # A human comment after the oldest event read: every counted ejection is in view.
  [ "$(action "$(pr_json "$ev" "[$(comment maintainer 2026-12-27T09:30:00Z 'retry')]" | jq -c '.events_truncated = true')")" = fix-ci ]
  # A human comment older than the oldest event read: the gap may hold ejections.
  [ "$(action "$(pr_json "$ev" "[$(comment maintainer 2026-12-27T09:00:00Z 'retry')]" | jq -c '.events_truncated = true')")" = escalate ]
  # Not truncated: as before.
  [ "$(action "$(pr_json "$ev")")" = fix-ci ]
}

@test "added_before: the last enqueue at or before the removal" {
  local pj; pj=$(pr_json "[$(added 2026-12-27T08:00:00Z),$(added 2026-12-27T09:00:00Z),$(removed 2026-12-27T10:00:00Z CI_FAILURE),$(added 2026-12-27T11:00:00Z)]")
  [ "$(mqe_added_before "$pj" 2026-12-27T10:00:00Z)" = 2026-12-27T09:00:00Z ]
  [ -z "$(mqe_added_before "$(pr_json "[$(removed 2026-12-27T10:00:00Z CI_FAILURE)]")" 2026-12-27T10:00:00Z)" ]
}

# ── the one post-timeout re-enqueue ──────────────────────────────────────────

reenq_pr() {  # [extra comments json array] [labels] [events]
  local ev="${3:-[$(removed 2026-12-27T10:00:00Z CI_TIMEOUT)]}" m
  m=$(mqe_marker 2026-12-27T10:00:00Z "$H1" timeout reenqueue)
  pr_json "$ev" "$(jq -cn --argjson x "${1:-[]}" --argjson c "[$(comment "$DL" 2026-12-27T10:01:00Z "$m")]" '$c + $x')" '[]' "${2:-[]}"
}

@test "reenqueue_allowed: dev-lead's reenqueue marker for the latest timeout removal at the head authorises it" {
  mqe_reenqueue_allowed_pure "$(reenq_pr)" "$DL" "$H1"
}

@test "reenqueue_allowed: refused without the marker, at another head, or for a non-timeout removal" {
  run ! mqe_reenqueue_allowed_pure "$(pr_json "[$(removed 2026-12-27T10:00:00Z CI_TIMEOUT)]")" "$DL" "$H1"
  run ! mqe_reenqueue_allowed_pure "$(reenq_pr)" "$DL" "$H2"
  run ! mqe_reenqueue_allowed_pure "$(reenq_pr '[]' '[]' "[$(removed 2026-12-27T10:00:00Z CI_FAILURE)]")" "$DL" "$H1"
  run ! mqe_reenqueue_allowed_pure "$(reenq_pr '[]' '[]' "[$(removed 2026-12-27T10:00:00Z CI_TIMEOUT),$(added 2026-12-27T10:02:00Z)]")" "$DL" "$H1"
  run ! mqe_reenqueue_allowed_pure "$(reenq_pr)" "$DL" "not-a-sha"
}

@test "reenqueue_allowed: refused on a closed or queued PR" {
  local m ev
  m=$(mqe_marker 2026-12-27T10:00:00Z "$H1" timeout reenqueue)
  ev="[$(removed 2026-12-27T10:00:00Z CI_TIMEOUT)]"
  local c; c="[$(comment "$DL" 2026-12-27T10:01:00Z "$m")]"
  run ! mqe_reenqueue_allowed_pure "$(pr_json "$ev" "$c" | jq -c '.state = "CLOSED"')" "$DL" "$H1"
  run ! mqe_reenqueue_allowed_pure "$(pr_json "$ev" "$c" '[]' '[]' "$H1" true)" "$DL" "$H1"
  run ! mqe_reenqueue_allowed_pure "$(pr_json "$ev" "$c" | jq -c 'del(.queued)')" "$DL" "$H1"
}

@test "reenqueue_allowed: refused when the marker is someone else's, edited, or created before the removal" {
  local m; m=$(mqe_marker 2026-12-27T10:00:00Z "$H1" timeout reenqueue)
  local ev; ev="[$(removed 2026-12-27T10:00:00Z CI_TIMEOUT)]"
  run ! mqe_reenqueue_allowed_pure "$(pr_json "$ev" "[$(comment mallory 2026-12-27T10:01:00Z "$m")]")" "$DL" "$H1"
  run ! mqe_reenqueue_allowed_pure "$(pr_json "$ev" "[$(comment "$DL" 2026-12-27T10:01:00Z "$m" true)]")" "$DL" "$H1"
  run ! mqe_reenqueue_allowed_pure "$(pr_json "$ev" "[$(comment "$DL" 2026-12-27T09:59:00Z "$m")]")" "$DL" "$H1"
}

@test "reenqueue_allowed: only ONE re-enqueue per head — a second timeout at the same head is refused" {
  local m0; m0=$(mqe_marker 2026-12-27T09:00:00Z "$H1" timeout reenqueue)
  local ev; ev="[$(removed 2026-12-27T09:00:00Z CI_TIMEOUT),$(added 2026-12-27T09:05:00Z),$(removed 2026-12-27T10:00:00Z CI_TIMEOUT)]"
  MQE_MAX_EJECTIONS=5
  run ! mqe_reenqueue_allowed_pure "$(reenq_pr "[$(comment "$DL" 2026-12-27T09:01:00Z "$m0")]" '[]' "$ev")" "$DL" "$H1"
}

@test "reenqueue_allowed: refused at the bound and under a hold label" {
  local ev; ev="[$(removed 2026-12-27T09:00:00Z CI_FAILURE),$(added 2026-12-27T09:05:00Z),$(removed 2026-12-27T10:00:00Z CI_TIMEOUT)]"
  run ! mqe_reenqueue_allowed_pure "$(reenq_pr '[]' '[]' "$ev")" "$DL" "$H1"
  run ! mqe_reenqueue_allowed_pure "$(reenq_pr '[]' '["needs-human-review"]')" "$DL" "$H1"
  run ! mqe_reenqueue_allowed_pure "$(reenq_pr '[]' '["dev-lead:hands-off"]')" "$DL" "$H1"
}

@test "reenqueue_allowed: refused when the comments were not all read" {
  run ! mqe_reenqueue_allowed_pure "$(reenq_pr | jq -c '.comments_truncated = true')" "$DL" "$H1"
}

@test "reenqueue_allowed: refused when the queue history is older than the read" {
  run ! mqe_reenqueue_allowed_pure "$(reenq_pr | jq -c '.events_truncated = true')" "$DL" "$H1"
  run ! mqe_reenqueue_allowed_pure "$(reenq_pr | jq -c 'del(.events_truncated)')" "$DL" "$H1"
}

@test "reenqueue_allowed: unreadable input fails closed" {
  run ! mqe_reenqueue_allowed_pure 'not json' "$DL" "$H1"
  run ! mqe_reenqueue_allowed_pure '{}' "$DL" "$H1"
}

# ── reader ───────────────────────────────────────────────────────────────────

@test "mqe_read_pr: normalises the GraphQL read; a failed or partial read is non-zero" {
  gh() {
    [ "${GH_FAIL:-0}" = 1 ] && return 1
    printf '%s' "${GH_OUT}"
  }
  GH_OUT=$(jq -cn --arg h "$H1" '{data: {repository: {pullRequest: {
    state: "OPEN", headRefOid: $h, baseRefName: "main", mergeQueueEntry: null,
    labels: {nodes: [{name: "dev-lead"}]},
    timelineItems: {nodes: [{__typename: "AddedToMergeQueueEvent", createdAt: "2026-12-27T09:00:00Z"},
                            {__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T10:00:00Z", reason: "CI_TIMEOUT", beforeCommit: {oid: $h}}],
                   pageInfo: {hasPreviousPage: false}},
    comments: {totalCount: 1, nodes: [{author: {login: "x"}, authorAssociation: "NONE", createdAt: "2026-12-27T10:01:00Z", lastEditedAt: null, isMinimized: false, body: "b"}]},
    reviews: {nodes: []}}}}}')
  run mqe_read_pr owner/repo 5
  [ "$status" -eq 0 ]
  [ "$(jq -r '.events[1].type + " " + .events[1].reason + " " + .events[1].before' <<<"$output")" = "removed CI_TIMEOUT $H1" ]
  [ "$(jq -r '.labels[0]' <<<"$output")" = dev-lead ]
  [ "$(jq -r '.comments[0].edited' <<<"$output")" = false ]
  [ "$(jq -r '.comments[0].assoc + " " + (.comments_truncated | tostring)' <<<"$output")" = "NONE false" ]
  GH_OUT=$(jq -c '.data.repository.pullRequest.comments.totalCount = 250' <<<"$GH_OUT") run mqe_read_pr owner/repo 5
  [ "$(jq -r '.comments_truncated' <<<"$output")" = true ]
  [ "$(jq -r '.events_truncated' <<<"$(GH_OUT="$GH_OUT" mqe_read_pr owner/repo 5)")" = false ]
  # Earlier queue events than the read holds, or no page info: truncated (fail closed).
  GH_OUT=$(jq -c '.data.repository.pullRequest.timelineItems.pageInfo.hasPreviousPage = true' <<<"$GH_OUT") run mqe_read_pr owner/repo 5
  [ "$(jq -r '.events_truncated' <<<"$output")" = true ]
  GH_OUT=$(jq -c 'del(.data.repository.pullRequest.timelineItems.pageInfo)' <<<"$GH_OUT") run mqe_read_pr owner/repo 5
  [ "$(jq -r '.events_truncated' <<<"$output")" = true ]
  # No comment count: the comments may be partial (fail closed).
  GH_OUT=$(jq -c 'del(.data.repository.pullRequest.comments.totalCount)' <<<"$GH_OUT") run mqe_read_pr owner/repo 5
  [ "$(jq -r '.comments_truncated' <<<"$output")" = true ]
  GH_FAIL=1 run mqe_read_pr owner/repo 5
  [ "$status" -ne 0 ]
  GH_OUT='{"data":{"repository":{"pullRequest":{"state":"OPEN","headRefOid":"x"}}}}' run mqe_read_pr owner/repo 5
  [ "$status" -ne 0 ]
  run mqe_read_pr owner 5
  [ "$status" -ne 0 ]
}

# ── which head the queue removed the PR at (#3072) ───────────────────────────
# beforeCommit is the merge-group commit, so the head at the removal comes from
# the branch's activity log (GET repos/{repo}/activity?ref=refs/heads/<ref>):
# the `after` of the newest entry at or before the removal.

with_activity() {  # <pr_json> <[[at, after], ...] newest first | null>
  if [ "$2" = null ]; then jq -c '.head_activity = null' <<<"$1"
  else jq -c --argjson a "$(activity "$2")" '.head_activity = $a' <<<"$1"; fi
}

@test "removal_head: same when the branch's head at the removal is the current head" {
  local pj; pj=$(pr_json "[$(removed 2026-12-27T10:00:00Z CI_FAILURE)]")
  [ "$(mqe_removal_head "$pj")" = same ]
  # A push after the removal and a force push back to the same head: still same.
  pj=$(with_activity "$pj" "[[\"2026-12-27T10:40:00Z\",\"$H1\"],[\"2026-12-27T10:20:00Z\",\"$H2\"],[\"2026-12-27T08:00:00Z\",\"$H1\"]]")
  [ "$(mqe_removal_head "$pj")" = same ]
  # An entry in the cut's own second cannot be ordered against it: unknown
  # (the stop and an escalation), never same or moved.
  pj=$(with_activity "$pj" "[[\"2026-12-27T10:00:00Z\",\"$H1\"],[\"2026-12-27T08:00:00Z\",\"$H2\"]]")
  [ "$(mqe_removal_head "$pj")" = unknown ]
  # Fractional seconds on the removal do not matter.
  pj=$(pr_json "[$(removed 2026-12-27T10:00:00.250Z CI_FAILURE)]")
  [ "$(mqe_removal_head "$pj")" = same ]
}

@test "removal_head: moved only when the head at the removal differs and the current head was pushed after it" {
  local pj; pj=$(pr_json "[$(removed 2026-12-27T10:00:00Z CI_FAILURE)]" '[]' '[]' '[]' "$H2")
  [ "$(mqe_removal_head "$(with_activity "$pj" "[[\"2026-12-27T10:30:00Z\",\"$H2\"],[\"2026-12-27T08:00:00Z\",\"$H1\"]]")")" = moved ]
}

@test "removal_head: unknown, never moved, when the head at the removal cannot be told (fail closed)" {
  local pj; pj=$(pr_json "[$(removed 2026-12-27T10:00:00Z CI_FAILURE)]" '[]' '[]' '[]' "$H2")
  # The activity log was not read, or is empty.
  [ "$(mqe_removal_head "$(with_activity "$pj" null)")" = unknown ]
  [ "$(mqe_removal_head "$(with_activity "$pj" '[]')")" = unknown ]
  [ "$(mqe_removal_head "$(jq -c 'del(.head_activity)' <<<"$pj")")" = unknown ]
  # No entry at or before the removal (the log does not reach back that far).
  [ "$(mqe_removal_head "$(with_activity "$pj" "[[\"2026-12-27T10:30:00Z\",\"$H2\"]]")")" = unknown ]
  # The head at the removal differs, but no entry after it reaches the current head.
  [ "$(mqe_removal_head "$(with_activity "$pj" "[[\"2026-12-27T08:00:00Z\",\"$H1\"]]")")" = unknown ]
  # The branch was deleted at the removal's time (the entry names no commit).
  [ "$(mqe_removal_head "$(with_activity "$pj" "[[\"2026-12-27T10:30:00Z\",\"$H2\"],[\"2026-12-27T09:00:00Z\",\"0000000000000000000000000000000000000000\"]]")")" = unknown ]
  # A malformed entry.
  [ "$(mqe_removal_head "$(jq -c '.head_activity = [{"at": "2026-12-27T08:00:00Z"}]' <<<"$pj")")" = unknown ]
  [ "$(mqe_removal_head "$(jq -c --arg h "$H2" '.head_activity = [{"at": "yesterday", "after": $h}]' <<<"$pj")")" = unknown ]
  # Not a removal, or unreadable input.
  [ "$(mqe_removal_head "$(pr_json "[$(added 2026-12-27T10:00:00Z)]")")" = unknown ]
  [ "$(mqe_removal_head 'not json')" = unknown ]
  [ "$(mqe_removal_head '')" = unknown ]
}

@test "decide: a head the activity log cannot tie to the removal escalates (head-unknown), never reads as a new commit" {
  local ev; ev="[$(removed 2026-12-27T10:00:00Z CI_FAILURE)]"
  [ "$(decide "$(with_activity "$(pr_json "$ev")" null)" | jq -r '.action + " " + .why')" = "escalate head-unknown" ]
  [ "$(decide "$(with_activity "$(pr_json "$ev" '[]' '[]' '[]' "$H2")" "[[\"2026-12-27T10:30:00Z\",\"$H2\"]]")" | jq -r '.action + " " + .why')" = "escalate head-unknown" ]
  # Already marked, or stale: no escalation.
  local m; m=$(mqe_marker 2026-12-27T10:00:00Z "$H1" failed fix-ci)
  [ "$(action "$(with_activity "$(pr_json "$ev" "[$(comment "$DL" 2026-12-27T10:01:00Z "$m")]")" null)")" = done ]
  MQE_NOW_EPOCH=$(( 1798372800 + 8 * 86400 ))
  [ "$(decide "$(with_activity "$(pr_json "$ev")" null)" | jq -r .why)" = stale-removal ]
}

@test "reenqueue_allowed: refused when the activity log cannot tie the removal to the head, or ties it to another" {
  run ! mqe_reenqueue_allowed_pure "$(with_activity "$(reenq_pr)" null)" "$DL" "$H1"
  run ! mqe_reenqueue_allowed_pure "$(with_activity "$(reenq_pr)" "[[\"2026-12-27T10:30:00Z\",\"$H1\"],[\"2026-12-27T08:00:00Z\",\"$H2\"]]")" "$DL" "$H1"
}

@test "fixci_removal: needs the removal tied to the head; untied is \"?\", never a head lookup" {
  local m pj; m=$(mqe_marker 2026-12-27T10:00:00Z "$H1" failed fix-ci)
  pj=$(pr_json "[$(removed 2026-12-27T10:00:00Z CI_FAILURE)]" "[$(comment "$DL" 2026-12-27T10:01:00Z "$m")]")
  [ "$(mqe_fixci_removal "$pj" "$DL" "$H1")" = 2026-12-27T10:00:00Z ]
  # Not tied (unknown): it cannot tell, so "?" (the caller fails closed, no head lookup).
  [ "$(mqe_fixci_removal "$(with_activity "$pj" null)" "$DL" "$H1")" = "?" ]
  # A new commit since: not this head's removal.
  [ -z "$(mqe_fixci_removal "$(with_activity "$pj" "[[\"2026-12-27T10:30:00Z\",\"$H1\"],[\"2026-12-27T08:00:00Z\",\"$H2\"]]")" "$DL" "$H1")" ]
}

# ── the real T5 ejection (#3056, fixtures from GitHub) ───────────────────────

t5_gh() {  # gh stub answering #3056's reads from the fixtures
  gh() {
    case "$*" in
      *"api graphql"*) cat "$FIX/pr3056-mqe-read.json" ;;
      *"/activity?ref=refs%2Fheads%2Ftrial%2Fmerge-queue-t5-eject"*)
        [ "${ACT_FAIL:-0}" = 1 ] && return 1
        cat "$FIX/pr3056-activity-after-close.json" ;;
      *"actions/runs?event=merge_group"*) cat "$FIX/pr3056-merge-group-runs.json" ;;
      *"/commits/256e26160926a39b994904ab808260924592fd7d/check-runs?filter=all&"*) cat "$FIX/pr3056-group-check-runs.json" ;;
      *"/commits/256e26160926a39b994904ab808260924592fd7d/status"*) printf '{"state":"pending","statuses":[]}' ;;
      *) return 1 ;;
    esac
  }
}

@test "T5 #3056: the real failed-group ejection at the current head gives fix-ci, not new-commit-since" {
  t5_gh
  export MQE_NOW_EPOCH=1798432980   # 2026-12-28T04:43:00Z, the sweep that ignored it
  local pj; pj=$(mqe_read_pr combsmith/.github-private 3056)
  [ "$(jq -r '.events[-1].before' <<<"$pj")" = 256e26160926a39b994904ab808260924592fd7d ]
  [ "$(jq -r '.head' <<<"$pj")" = c257d790b64184dffb7e8a5fb4850cab48be0cc7 ]
  [ "$(mqe_removal_head "$pj")" = same ]
  run decide "$pj"
  [ "$(jq -r '.class + " " + .action' <<<"$output")" = "failed fix-ci" ]
}

@test "T5 #3056: a failed activity-log read is unreadable: the sweep waits (log-unreadable), never a hold" {
  t5_gh
  export MQE_NOW_EPOCH=1798432980
  local pj; pj=$(ACT_FAIL=1 mqe_read_pr combsmith/.github-private 3056)
  [ "$(jq -r '.head_activity_error' <<<"$pj")" = true ]
  [ "$(mqe_removal_head "$pj")" = unreadable ]
  [ "$(decide "$pj" | jq -r '.action + " " + .why')" = "none log-unreadable" ]
  # Nor does a fix-ci retry fall back to a lookup on the head: it cannot tell.
  local m; m=$(mqe_marker 2026-12-28T03:14:37Z c257d790b64184dffb7e8a5fb4850cab48be0cc7 failed fix-ci)
  pj=$(jq -c --arg b "$m" '.comments = [{login: "don-petry", assoc: "OWNER", at: "2026-12-28T03:20:00Z", edited: false, minimized: false, body: $b}]' <<<"$pj")
  [ "$(mqe_fixci_removal "$pj" "$DL" c257d790b64184dffb7e8a5fb4850cab48be0cc7)" = "?" ]
}

@test "T5 #3056: the group's failures that finished after the removal (CodeQL on the deleted queue branch) are left out" {
  t5_gh
  run mqe_merge_group_checks combsmith/.github-private 3056 main 2026-12-28T03:14:37Z 2026-12-28T03:13:21Z 256e26160926a39b994904ab808260924592fd7d
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.runs[] | select(.conclusion == "failure") | .name]' <<<"$output")" = '["duplicate-decl-gate"]' ]
  # Every check that reported still counts as a context (the timeout defect check).
  [ "$(jq -r '.contexts | index("CodeQL") != null' <<<"$output")" = true ]
}

@test "merge_group_checks: a later collateral run of the same name does not mask the failure that ejected" {
  gh() {
    case "$*" in
      *"actions/runs?event=merge_group"*)
        printf '{"workflow_runs":[{"head_branch":"gh-readonly-queue/main/pr-7-abc","head_sha":"%s","created_at":"2026-12-27T09:50:00Z"}]}' "$GRP" ;;
      *"/check-runs"*)
        # GitHub's default filter is latest: the earlier unit run only with filter=all.
        if [[ "$*" != *"filter=all"* ]]; then
          printf '{"check_runs":[{"name":"unit","conclusion":"failure","id":2,"started_at":"2026-12-27T10:01:00Z","completed_at":"2026-12-27T10:02:00Z"},{"name":"lint","conclusion":"success","id":4,"started_at":"2026-12-27T09:51:00Z","completed_at":"2026-12-27T09:52:00Z"}]}'
          return 0
        fi
        printf '{"check_runs":[{"name":"unit","conclusion":"failure","id":1,"started_at":"2026-12-27T09:51:00Z","completed_at":"2026-12-27T09:55:00Z"},{"name":"unit","conclusion":"failure","id":2,"started_at":"2026-12-27T10:01:00Z","completed_at":"2026-12-27T10:02:00Z"},{"name":"slow","conclusion":"failure","id":3,"started_at":"2026-12-27T09:51:00Z","completed_at":null},{"name":"lint","conclusion":"success","id":4,"started_at":"2026-12-27T09:51:00Z","completed_at":"2026-12-27T09:52:00Z"}]}' ;;
      *"/status"*) printf '{"statuses":[]}' ;;
      *) return 1 ;;
    esac
  }
  run mqe_merge_group_checks owner/repo 7 main 2026-12-27T10:00:00Z 2026-12-27T09:45:00Z "$GRP"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.runs[] | [.name, .id]]' <<<"$output")" = '[["lint",4],["unit",1]]' ]
  [ "$(jq -c '.contexts' <<<"$output")" = '["lint","slow","unit"]' ]
  # The group found is not the commit the removal names: nothing is guessed.
  run mqe_merge_group_checks owner/repo 7 main 2026-12-27T10:00:00Z 2026-12-27T09:45:00Z "$H2"
  [ "$status" -ne 0 ]
  # No beforeCommit: the run search alone, as before.
  run mqe_merge_group_checks owner/repo 7 main 2026-12-27T10:00:00Z 2026-12-27T09:45:00Z
  [ "$status" -eq 0 ]
}

@test "mqe_read_pr: reads the branch's activity log only when the latest queue event is a removal on a same-repo head" {
  gh() {
    echo "gh $*" >> "$BATS_TEST_TMPDIR/calls"
    case "$*" in
      *"api graphql"*) printf '%s' "$GH_OUT" ;;
      *"/activity?"*) printf '%s' "${ACT_OUT:-[]}" ;;
      *) return 1 ;;
    esac
  }
  local base; base=$(jq -c '.data.repository.pullRequest.headRefName = "feat/a b&c"' "$FIX/pr3056-mqe-read.json")
  GH_OUT="$base" ACT_OUT='[{"timestamp":"2026-12-28T00:14:44Z","after":"c257d790b64184dffb7e8a5fb4850cab48be0cc7","activity_type":"branch_creation"}]' \
    run mqe_read_pr combsmith/.github-private 3056
  [ "$(jq -c '.head_activity' <<<"$output")" = '[{"at":"2026-12-28T00:14:44Z","after":"c257d790b64184dffb7e8a5fb4850cab48be0cc7"}]' ]
  # The ref is URL-encoded into the query.
  grep -q 'activity?ref=refs%2Fheads%2Ffeat%2Fa%20b%26c&per_page=100' "$BATS_TEST_TMPDIR/calls"
  # Every page is read (gh --paginate prints one array per page).
  GH_OUT="$base" ACT_OUT='[{"timestamp":"2026-12-28T01:00:00Z","after":"c257d790b64184dffb7e8a5fb4850cab48be0cc7"}][{"timestamp":"2026-12-28T00:14:44Z","after":"1111111111111111111111111111111111111111"}]' \
    run mqe_read_pr combsmith/.github-private 3056
  [ "$(jq -r '.head_activity | length' <<<"$output")" = 2 ]
  # A page that is not a list: unreadable (transient: the caller waits).
  GH_OUT="$base" ACT_OUT='{"message":"Not Found"}' run mqe_read_pr combsmith/.github-private 3056
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.head_activity, .head_activity_error]' <<<"$output")" = '[null,true]' ]
  # A head in another repository (a fork): not read.
  : > "$BATS_TEST_TMPDIR/calls"
  GH_OUT=$(jq -c '.data.repository.pullRequest.headRepository.nameWithOwner = "someone/fork"' <<<"$base") run mqe_read_pr combsmith/.github-private 3056
  [ "$(jq -c '.head_activity' <<<"$output")" = null ]
  run ! grep -q '/activity' "$BATS_TEST_TMPDIR/calls"
  # The latest queue event is an add: not read.
  GH_OUT=$(jq -c '.data.repository.pullRequest.timelineItems.nodes |= .[0:1]' <<<"$base") run mqe_read_pr combsmith/.github-private 3056
  [ "$(jq -c '.head_activity' <<<"$output")" = null ]
  run ! grep -q '/activity' "$BATS_TEST_TMPDIR/calls"
}

@test "removal_head: a push that dequeued the PR (logged just before the removal) is a new commit, cut at the enqueue" {
  # Enqueued at 10:00 at H1; H2 pushed at 10:05; the queue removed it at 10:05:01.
  local pj; pj=$(pr_json "[$(added 2026-12-27T10:00:00Z),$(removed 2026-12-27T10:05:01Z MANUAL)]" '[]' '[]' '[]' "$H2")
  pj=$(with_activity "$pj" "[[\"2026-12-27T10:05:00Z\",\"$H2\"],[\"2026-12-27T08:00:00Z\",\"$H1\"]]")
  [ "$(mqe_removal_head "$pj")" = moved ]
  # Against the head the queue had, it is the same.
  [ "$(mqe_removal_head "$pj" "$H1")" = same ]
  # With no enqueue in view the removal is the cut: the stop (same), never moved.
  pj=$(jq -c '.events |= map(select(.type == "removed"))' <<<"$pj")
  [ "$(mqe_removal_head "$pj")" = same ]
}

@test "removal_head: a push in the enqueue's own second is ambiguous (unknown); an earlier push is same" {
  local pj; pj=$(pr_json "[$(added 2026-12-27T10:00:00Z),$(removed 2026-12-27T10:20:00Z CI_FAILURE)]" '[]' '[]' '[]' "$H2")
  [ "$(mqe_removal_head "$(with_activity "$pj" "[[\"2026-12-27T10:00:00Z\",\"$H2\"],[\"2026-12-27T08:00:00Z\",\"$H1\"]]")")" = unknown ]
  [ "$(mqe_removal_head "$(with_activity "$pj" "[[\"2026-12-27T09:59:59Z\",\"$H2\"],[\"2026-12-27T08:00:00Z\",\"$H1\"]]")")" = same ]
}

@test "removal_head: the log's order is not trusted; disagreeing entries in one second are unknown" {
  local pj; pj=$(pr_json "[$(removed 2026-12-27T10:00:00Z CI_FAILURE)]" '[]' '[]' '[]' "$H2")
  # Oldest first: the same answer as newest first.
  [ "$(mqe_removal_head "$(with_activity "$pj" "[[\"2026-12-27T08:00:00Z\",\"$H1\"],[\"2026-12-27T10:30:00Z\",\"$H2\"]]")")" = moved ]
  # Two updates in the newest second before the cut, to different commits.
  [ "$(mqe_removal_head "$(with_activity "$pj" "[[\"2026-12-27T10:30:00Z\",\"$H2\"],[\"2026-12-27T09:00:00Z\",\"$H1\"],[\"2026-12-27T09:00:00Z\",\"$H2\"]]")")" = unknown ]
  # The same commit twice in that second is fine.
  [ "$(mqe_removal_head "$(with_activity "$pj" "[[\"2026-12-27T09:00:00Z\",\"$H2\"],[\"2026-12-27T09:00:00Z\",\"$H2\"]]")")" = same ]
  # A head that is not a commit id.
  [ "$(mqe_removal_head "$pj" "not-a-sha")" = unknown ]
}

@test "mqe_read_pr: a failed or malformed later page of the activity log is unreadable; a 4xx answer is not read (unknown)" {
  gh() {
    case "$*" in
      *"api graphql"*) cat "$FIX/pr3056-mqe-read.json" ;;
      *"/activity?"*)
        printf '[{"timestamp":"2026-12-28T00:14:44Z","after":"c257d790b64184dffb7e8a5fb4850cab48be0cc7"}]'
        [ "${PAGE2:-}" = fail ] && return 1
        printf '{"message":"Server Error"}' ;;
      *) return 1 ;;
    esac
  }
  run mqe_read_pr combsmith/.github-private 3056
  [ "$(jq -c '[.head_activity, .head_activity_error]' <<<"$output")" = '[null,true]' ]
  PAGE2=fail run mqe_read_pr combsmith/.github-private 3056
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.head_activity, .head_activity_error]' <<<"$output")" = '[null,true]' ]
  # Access denied (gh prints the 403 body and fails): a lasting answer, so not
  # a wait. The head is unknown and the sweep escalates.
  gh() {
    case "$*" in
      *"api graphql"*) cat "$FIX/pr3056-mqe-read.json" ;;
      *"/activity?"*) printf '{"message":"Resource not accessible by integration","status":"403"}'; return 1 ;;
    esac
  }
  run mqe_read_pr combsmith/.github-private 3056
  [ "$(jq -c '[.head_activity, .head_activity_error]' <<<"$output")" = '[null,false]' ]
  [ "$(mqe_removal_head "$output")" = unknown ]
  # A rate limit (a 403 that says so, or a 429) passes: unreadable, a wait.
  for body in '{"message":"You have exceeded a secondary rate limit. Please wait a few minutes before you try again.","status":"403"}' \
              '{"message":"API rate limit exceeded for user ID 1.","status":"403"}' \
              '{"message":"Too Many Requests","status":"429"}'; do
    gh() {
      case "$*" in
        *"api graphql"*) cat "$FIX/pr3056-mqe-read.json" ;;
        *"/activity?"*) printf '[{"timestamp":"2026-12-28T00:14:44Z","after":"c257d790b64184dffb7e8a5fb4850cab48be0cc7"}]%s' "$BODY"; return 1 ;;
      esac
    }
    BODY="$body" run mqe_read_pr combsmith/.github-private 3056
    [ "$(jq -c '[.head_activity, .head_activity_error]' <<<"$output")" = '[null,true]' ]
  done
}
