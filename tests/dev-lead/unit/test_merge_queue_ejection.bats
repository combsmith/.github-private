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
DL="don-petry"

setup() {
  export AUTOMATION_BOT_LOGINS="donpetry-bot"
  unset MQE_MAX_EJECTIONS
  export MQE_NOW_EPOCH=1798372800   # 2026-12-27T12:00:00Z
  # shellcheck source=/dev/null
  source "$MQE_LIB"
}

# pr_json [events] [comments] [reviews] [labels] [head] [queued]
pr_json() {
  jq -cn --argjson ev "${1:-[]}" --argjson c "${2:-[]}" --argjson r "${3:-[]}" \
    --argjson l "${4:-[]}" --arg h "${5:-$H1}" --argjson q "${6:-false}" \
    '{state: "OPEN", head: $h, base: "main", queued: $q, labels: $l, events: $ev, events_truncated: false, comments_truncated: false, comments: $c, reviews: $r}'
}
removed() {  # <at> <reason> [before]
  printf '{"type":"removed","at":"%s","reason":"%s","before":"%s"}' "$1" "$2" "${3-$H1}"
}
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
  [ "$(decide "$(pr_json "$ev" '[]' '[]' '[]' "$H2")" | jq -r .why)" = new-commit-since ]
  [ "$(decide "$(pr_json "$ev" | jq -c '.state = "MERGED"')" | jq -r .why)" = not-open ]
  [ "$(action "$(pr_json '[]')")" = none ]
}

@test "decide: unknown reason and a removal with no commit escalate (fail closed)" {
  [ "$(decide "$(pr_json "[$(removed 2026-12-27T10:00:00Z ROLL_BACK)]")" | jq -r '.action + " " + .why')" = "escalate unknown-reason" ]
  [ "$(decide "$(pr_json "[$(removed 2026-12-27T10:00:00Z CI_FAILURE '')]")" | jq -r '.action + " " + .why')" = "escalate no-commit" ]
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
