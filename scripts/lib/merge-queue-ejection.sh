#!/usr/bin/env bash
set -euo pipefail
# merge-queue-ejection.sh — dev-lead's response when the merge queue ejects one of
# its PRs (merge-queue ruling, 2026-12-27; sf-architect MQ2f consult).
#
# The queue removes a PR with a RemovedFromMergeQueueEvent{createdAt, reason,
# beforeCommit}. beforeCommit is the MERGE-GROUP commit (a squash onto the base),
# never the PR head (trial T5, #3072), and no queue event names the head. The
# head at the removal comes from the branch's activity log instead
# (mqe_removal_head: GET repos/{repo}/activity?ref=refs/heads/<ref>, GitHub's own
# timestamped record of every branch update; sf-architect MQ5 ruling): same,
# moved (a new commit since) or unknown. Unknown is never read as a new commit:
# the sweep escalates and the re-enqueue stop stands (fail closed).
# The dev-lead-retry.sh sweep (scan_pr_for_queue_ejections) reads
# the PR's queue timeline and acts once per removal:
#   failed group  -> fix-ci (dev-lead-ci-failure) with the merge group's failed
#                    check runs; none found -> escalate (fail closed)
#   timeout       -> escalate for now; a required context with no check run on
#                    the merge group is a config defect -> also file one issue
#                    per context. PLANNED (follow-up C2): ONE re-enqueue at the
#                    head through the enable-auto-merge intent
#                    (dev-lead-reviews-retry), authorised by the marker below
#   conflict      -> rebase (dev-lead-reviews-retry intent_type=rebase)
#   manual        -> not an ejection (a person, or pr-review's approval-withdrawn
#                    dequeue): nothing
#   unknown       -> escalate (fail closed)
# The bound: MQE_MAX_EJECTIONS (2) ejections since the last human interaction.
# The ejection that reaches it escalates (needs-human-review) instead of acting,
# so dev-lead acts on MQE_MAX_EJECTIONS - 1 of them. "Human interaction" is the
# per-PR budget's definition (a comment or review by a login that is not a bot
# and not agent-marked, pr-automation-budget.sh), narrowed to an OWNER, MEMBER
# or COLLABORATOR author: on a public PR a drive-by comment must not reset it.
# Removals older than MQE_MAX_AGE_DAYS (7) are ignored, so a first deploy does
# not act on old history. If the PR has more comments than the read sees, the
# markers may be out of view: escalate (fail closed). So too when it has more
# queue events than the read sees (the newest 100) and none of the
# comments it does see is a human interaction inside the events read: the count
# may be short.
# Commits and enqueues do not reset it: dev-lead acts as the owner account
# (ADR-0008), so they cannot be told apart from a person's.
#
# Real `reason` values are unverified until trial T5. They are matched on an
# exact allow-list (normalised: upper case, spaces and dashes to underscores);
# anything else is "unknown" and escalates.
#
# Markers (posted by dev-lead, trusted only when authored by its login, never
# edited, not minimized and at the START of the body):
#   <!-- dev-lead-mq-ejection removal=<ISO> sha=<head> class=<c> action=<a> -->
# One per removal, posted BEFORE the dispatch (withdrawn if the dispatch fails),
# so a removal is acted on once. action=reenqueue is also the authorisation the
# enable-auto-merge intent checks (mqe_reenqueue_allowed): exactly one such
# marker at the head, for the latest removal.
#
# PR #3021 (scripts/lib/merge-queue-state.sh) adds a re-enqueue stop: no
# auto-merge at the head the queue just removed the PR at (mq_auto_merge_gate
# rc 3). rc 3 lifts when mqe_reenqueue_allowed_pure holds on the same read, and
# merge-queue-state.sh reads the queue timeline through mqe_read_pr below.
#
# Sourced by scripts/dev-lead-retry.sh, scripts/dev-lead-intent.sh and
# scripts/lib/merge-queue-state.sh.

_MQE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# _PR_BUDGET_JQ_DEFS, PR_BUDGET_AGENT_MARKER_RE, AUTOMATION_BOT_LOGINS.
if [[ -z "${PR_BUDGET_AGENT_MARKER_RE:-}" ]]; then
  # shellcheck source=scripts/lib/pr-automation-budget.sh
  source "$_MQE_LIB_DIR/pr-automation-budget.sh"
fi

MQE_MAX_EJECTIONS="${MQE_MAX_EJECTIONS:-2}"
[[ "$MQE_MAX_EJECTIONS" =~ ^[1-9][0-9]*$ ]] || MQE_MAX_EJECTIONS=2
MQE_MAX_AGE_DAYS="${MQE_MAX_AGE_DAYS:-7}"
[[ "$MQE_MAX_AGE_DAYS" =~ ^[1-9][0-9]*$ ]] || MQE_MAX_AGE_DAYS=7
MQE_MARKER_PREFIX='<!-- dev-lead-mq-ejection '
# shellcheck disable=SC2034 # read by dev-lead-retry.sh
MQE_DEFECT_MARKER_PREFIX='<!-- dev-lead-mq-config-defect context='

# mqe_classify_reason <reason>
#   Pure. Prints failed | timeout | conflict | manual | unknown (the jq mqe_class
#   below is the one definition).
mqe_classify_reason() {
  jq -rn --arg r "${1:-}" "$(_mqe_jq_defs)"' $r | mqe_class' 2>/dev/null || echo unknown
}

# mqe_read_pr <owner/repo> <pr>
#   One GraphQL read: the PR's head, state, queued state, labels, merge-queue
#   timeline and recent comments and reviews, normalised to
#   {state, head, base, head_ref, queued, labels:[..],
#    events:[{type: added|removed, at, reason, before, actor}], events_truncated,
#    comments:[{login, at, edited, minimized, body}],
#    reviews:[{login, at, body}],
#    head_activity: null | [{at, after}]}
#   When the latest queue event is a removal and the head branch is in <repo>,
#   one more read: the branch's activity log, every page, newest first
#   (head_activity, for mqe_removal_head). It is null when not read (no
#   removal, a fork's branch, or a 4xx answer such as no access), so the head
#   at the removal is unknown (fail closed: the sweep escalates).
#   head_activity_error is true when the log read failed otherwise (5xx, the
#   network, a malformed page): unreadable, a wait, never a hold. Callers that
#   need no head (the held-PR reconcile) are not stopped by it.
#   Non-zero when the GraphQL read fails or is not a readable PR.
mqe_read_pr() {
  local repo="$1" pr="$2" raw
  [[ "$repo" == */* && "$pr" =~ ^[0-9]+$ ]] || return 1
  raw=$(gh api graphql -F owner="${repo%%/*}" -F name="${repo##*/}" -F number="$pr" -f query='
    query($owner:String!, $name:String!, $number:Int!) {
      repository(owner:$owner, name:$name) {
        pullRequest(number:$number) {
          number state headRefOid baseRefName headRefName
          headRepository { nameWithOwner }
          mergeQueueEntry { id }
          labels(first: 100) { nodes { name } }
          timelineItems(last: 100, itemTypes: [ADDED_TO_MERGE_QUEUE_EVENT, REMOVED_FROM_MERGE_QUEUE_EVENT]) {
            pageInfo { hasPreviousPage }
            nodes {
              __typename
              ... on AddedToMergeQueueEvent { createdAt }
              ... on RemovedFromMergeQueueEvent { createdAt reason beforeCommit { oid } actor { login } }
            }
          }
          comments(last: 100) { totalCount nodes { author { login } authorAssociation createdAt lastEditedAt isMinimized body } }
          reviews(last: 100) { nodes { author { login } authorAssociation submittedAt body } }
        }
      }
    }' 2>/dev/null) || return 1
  local pr_json ref activity
  pr_json=$(printf '%s' "$raw" | jq -ce '
    .data.repository.pullRequest
    | select(. != null and (.headRefOid // "") != "" and (.state // "") != ""
             and (.timelineItems.nodes | type) == "array"
             and (.comments.nodes | type) == "array" and (.reviews.nodes | type) == "array")
    | {number: (.number // null), state, head: .headRefOid, base: (.baseRefName // ""),
       head_ref: (.headRefName // ""), head_repo: (.headRepository?.nameWithOwner // ""),
       queued: (.mergeQueueEntry != null),
       labels: [(.labels.nodes // [])[]?.name],
       events: [.timelineItems.nodes[]
                | if .__typename == "AddedToMergeQueueEvent" then {type: "added", at: (.createdAt // "")}
                  elif .__typename == "RemovedFromMergeQueueEvent"
                  then {type: "removed", at: (.createdAt // ""), reason: (.reason // ""),
                        before: (.beforeCommit?.oid // ""), actor: (.actor?.login // "")}
                  else empty end],
       # Earlier queue events than the read holds. No page info: assume so.
       events_truncated: (.timelineItems.pageInfo?.hasPreviousPage | if . == false then false else true end),
       # No comment count: assume the comments are partial.
       comments_truncated: (.comments.totalCount as $n
                            | if ($n | type) == "number" then $n > (.comments.nodes | length) else true end),
       comments: [.comments.nodes[] | {login: (.author?.login // ""), assoc: (.authorAssociation // ""), at: (.createdAt // ""),
                  edited: (.lastEditedAt != null), minimized: (.isMinimized == true), body: (.body // "")}],
       reviews: [.reviews.nodes[] | {login: (.author?.login // ""), assoc: (.authorAssociation // ""),
                 at: (.submittedAt // ""), body: (.body // "")}],
       head_activity: null, head_activity_error: false}
  ' 2>/dev/null) || return 1
  # The head at the removal: only for a removal on a branch in this repository
  # (a fork's branch is not in its activity log).
  ref=$(jq -r --arg repo "$repo" 'select((.events | last | .type) == "removed" and .head_repo == $repo and .head_ref != "") | .head_ref' \
          <<<"$pr_json" 2>/dev/null) || ref=""
  if [[ -n "$ref" ]]; then
    ref=$(jq -rn --arg r "refs/heads/$ref" '$r | @uri')
    # Newest first. Every page must be a list of entries: a partial log could
    # place an older push as the latest before the removal.
    local raw_act act_rc=0 err=false
    raw_act=$(gh api --paginate "repos/${repo}/activity?ref=${ref}&per_page=100" 2>/dev/null) || act_rc=$?
    if [[ "$act_rc" -eq 0 ]] \
       && activity=$(jq -cse 'if length > 0 and all(.[]; type == "array") then [.[][] | {at: (.timestamp // ""), after: (.after // "")}]
                              else error("unreadable") end' <<<"$raw_act" 2>/dev/null); then
      :
    else
      activity=null
      # A lasting answer (gh prints its body: 401, 404, 410, or a 403 that is
      # not a rate limit) is not read: unknown. Anything else may pass (a rate
      # limit, a 5xx, the network, a malformed page): unreadable.
      jq -se 'any(.[]?; type == "object"
                 and (((.status // "") | tostring) as $s
                      | $s == "401" or $s == "404" or $s == "410"
                        or ($s == "403" and ((.message // "") | tostring | test("rate limit"; "i") | not))))' \
        <<<"$raw_act" >/dev/null 2>&1 || err=true
    fi
    pr_json=$(jq -c --argjson a "$activity" --argjson e "$err" '.head_activity = $a | .head_activity_error = $e' <<<"$pr_json") || return 1
  fi
  printf '%s' "$pr_json"
}

# _mqe_jq_defs: shared jq for the pure functions. $login is dev-lead's login.
_mqe_jq_defs() {
  # shellcheck disable=SC2016 # jq program, not shell
  printf '%s' "$_PR_BUDGET_JQ_DEFS"'
    def mqe_class:
      (. // "" | ascii_upcase | gsub("[ -]"; "_")) as $r
      | if   ($r | IN("CI_FAILURE","FAILED_CHECKS","CHECKS_FAILED","STATUS_CHECK_FAILED")) then "failed"
        elif ($r | IN("CI_TIMEOUT","TIMEOUT","TIMED_OUT","CHECKS_TIMED_OUT")) then "timeout"
        elif ($r | IN("MERGE_CONFLICT","CONFLICT","MERGE_CONFLICTS")) then "conflict"
        elif ($r | IN("MANUAL","DEQUEUED","REMOVED_BY_USER")) then "manual"
        else "unknown" end;
    def trusted_markers($login):
      [.comments[] | select(.login == $login and .edited == false and .minimized == false
                            and (.body | startswith("<!-- dev-lead-mq-ejection ")))
       | (.body | capture("^<!-- dev-lead-mq-ejection removal=(?<removal>[0-9T:.Z-]+) sha=(?<sha>[0-9a-f]{40}) class=(?<class>[a-z]+) action=(?<action>[a-z-]+) -->")) + {at}];
    def last_human($bots; $re):
      ([.comments[], .reviews[]
        | select(((.login | is_bot($bots)) | not) and ((.body | agent_marked($re)) | not)
                 and ((.assoc // "") | IN("OWNER", "MEMBER", "COLLABORATOR")))
        | .at] | max // "");
    # Every ejection counted since $since is in view: the read holds the whole
    # queue history, or its oldest event is no later than $since (the timeline
    # is oldest first, so everything before it is too).
    def events_complete($since):
      .events_truncated == false
      or ($since != "" and (.events | length) > 0 and (.events[0].at // "") != "" and .events[0].at <= $since);
    def mqe_ts: tostring | sub("\\.[0-9]+Z$"; "Z");
    # Which head the removal $ev was at, against <head> (removal_head: the
    # current head), from the branch activity log. The queue tests the head it
    # was given at the enqueue, and a push to a queued branch dequeues it with a
    # removal logged AFTER the push, so the cut is the enqueue this removal
    # ended (the last add at or before it; the removal itself when none is in
    # view, which can only read a push-dequeue as "same", the stop).
    # "same": the `after` of the newest entry at or before the cut is <head>.
    # "moved": it is another commit, and an entry after the cut reaches <head>
    # (a new commit since the queue took the PR).
    # "unreadable": the log read failed in a way that may pass (a wait).
    # "unknown" otherwise: log not read or malformed, no entry that old, a
    # deletion, entries in the newest second before the cut that disagree, or
    # an entry in the same second as the cut (it cannot be ordered against it).
    # The entries are ordered here, not trusted to come newest first.
    # beforeCommit, the merge-group commit, says nothing about the head.
    def removal_head_at($ev; $head):
      . as $pr
      | if ($ev | type) != "object" or $ev.type != "removed" or ($ev.at // "") == ""
           or ($head | type) != "string" or ($head | test("^[0-9a-f]{40}$") | not)
        then "unknown"
        elif $pr.head_activity_error == true then "unreadable"
        elif ($pr.head_activity | type) != "array"
           or any($pr.head_activity[]; (type != "object")
                                       or ((.at // "") | tostring | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]+)?Z$") | not)
                                       or ((.after // "") | tostring | test("^[0-9a-f]{40}$") | not))
        then "unknown"
        else ($ev.at | mqe_ts) as $t
          | ([($pr.events // [])[] | select(.type == "added" and (.at // "") != "" and (.at | mqe_ts) <= $t) | .at | mqe_ts]
             | max // $t) as $cut
          | [$pr.head_activity[] | {at: (.at | mqe_ts), after} | select(.at <= $cut)] as $before
          | ($before | map(.at) | max) as $newest
          | ([$before[] | select(.at == $newest) | .after] | unique) as $at_cut
          | if ($at_cut | length) != 1 or $at_cut[0] == "0000000000000000000000000000000000000000"
               or $newest == $cut then "unknown"
            elif $at_cut[0] == $head then "same"
            elif any($pr.head_activity[]; (.at | mqe_ts) > $cut and .after == $head) then "moved"
            else "unknown" end
        end;
    def removal_head($ev): removal_head_at($ev; .head);
  '
}

# mqe_removal_head <pr_json> [head]
#   Pure. same | moved | unreadable | unknown: the PR's latest queue removal against <head>
#   (default: the PR's current head; removal_head_at above). unknown when the
#   latest event is not a removal, or on unreadable input.
mqe_removal_head() {
  local r
  r=$(jq -r --arg h "${2:-}" "$(_mqe_jq_defs)"' (.events | last) as $ev
    | removal_head_at($ev; (if $h == "" then .head else $h end))' <<<"$1" 2>/dev/null) || r=""
  case "$r" in same|moved|unreadable) printf '%s\n' "$r" ;; *) echo unknown ;; esac
}

# mqe_decide <pr_json> <dev_lead_login>
#   Pure. What the sweep does about the PR's latest queue event. Prints
#   {action, class, removal_at, reason, count, why}, action one of:
#     none      no unhandled ejection at the current head (why says which;
#               log-unreadable: the activity log read failed, the next
#               sweep tries again)
#     done      this removal already has dev-lead's marker
#     fix-ci | rebase | reenqueue   act (class failed | conflict | timeout)
#     escalate  needs a human (why: exhausted | unknown-reason |
#               head-unknown: the activity log cannot tie the removal to the
#                 current head (mqe_removal_head unknown) |
#               history-truncated: more comments than the read sees, or
#                 more queue events and the count may be short |
#               timeout-again: a timeout at a head dev-lead already re-enqueued |
#               fix-ci-spent: a failed group at a head where fix-ci already
#               posted a terminal result, or the PR's fix-ci exhaustion marker;
#               fix-ci's own idempotency check would skip the dispatch)
#   count = ejections (non-manual removals) since the last human interaction,
#   this one included. Non-zero on unreadable input.
mqe_decide() {
  local pr_json="$1" login="$2" bots_json
  bots_json=$(printf '%s' "${AUTOMATION_BOT_LOGINS:-}" | jq -R 'split(" ") | map(select(. != ""))' 2>/dev/null) || bots_json='[]'
  local now="${MQE_NOW_EPOCH:-$(date -u +%s)}"
  [[ "$now" =~ ^[0-9]+$ ]] || return 1
  jq -ce --arg login "$login" --argjson bots "$bots_json" --arg re "$PR_BUDGET_AGENT_MARKER_RE" \
     --argjson max "$MQE_MAX_EJECTIONS" --argjson cutoff "$(( now - MQE_MAX_AGE_DAYS * 86400 ))" "$(_mqe_jq_defs)"'
    def out($a; $why): {action: $a, why: $why};
    . as $pr
    | ($pr.events | last) as $ev
    | if ($pr.state // "") != "OPEN" then out("none"; "not-open")
      elif $pr.queued == true then out("none"; "queued")
      elif $ev == null or $ev.type != "removed" then out("none"; "no-removal")
      else
        ($ev.reason | mqe_class) as $class
        | ($pr | last_human($bots; $re)) as $since
        | ([$pr.events[] | select(.type == "removed" and (.reason | mqe_class) != "manual" and .at > $since)]
           | length) as $count
        | {class: $class, removal_at: $ev.at,
           reason: ($ev.reason | tostring | gsub("[^A-Za-z0-9_ -]"; "?") | .[0:60]), count: $count}
        + (if $class == "manual" then out("none"; "manual-dequeue")
           elif ($pr | removal_head($ev)) == "unreadable" then out("none"; "log-unreadable")
           elif ($pr | removal_head($ev)) == "moved" then out("none"; "new-commit-since")
           elif (($ev.at | sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch 0) < $cutoff) then out("none"; "stale-removal")
           elif ([$pr | trusted_markers($login)[] | select(.removal == $ev.at)] | length) > 0 then out("done"; "marked")
           elif $pr.comments_truncated == true or ($pr | events_complete($since) | not)
             then out("escalate"; "history-truncated")
           elif ($pr | removal_head($ev)) != "same" then out("escalate"; "head-unknown")
           elif $class == "unknown" then out("escalate"; "unknown-reason")
           elif $count >= $max then out("escalate"; "exhausted")
           elif $class == "failed" and ([$pr.comments[] | .body
                  | select(test("<!-- dev-lead-fix-ci sha=" + $pr.head + " status=(applied|failed|no-changes|declined|refused)")
                           or contains("<!-- dev-lead-fix-ci pr=" + ($pr.number | tostring) + " status=exhausted -->"))] | length) > 0
             then out("escalate"; "fix-ci-spent")
           elif $class == "failed" then out("fix-ci"; "")
           elif $class == "conflict" then out("rebase"; "")
           elif ([$pr | trusted_markers($login)[] | select(.sha == $pr.head and .action == "reenqueue")] | length) > 0
             then out("escalate"; "timeout-again")
           else out("reenqueue"; "") end)
      end
  ' <<<"$pr_json" 2>/dev/null
}

# mqe_reenqueue_allowed_pure <pr_json> <dev_lead_login> <head>
#   Pure. 0 when the one post-timeout re-enqueue at <head> is authorised:
#     - the PR is open and not queued;
#     - the latest queue event is a removal at <head>, classified timeout;
#     - dev-lead's action=reenqueue marker for that removal and head exists
#       (its login, unedited, not minimized, at the start of the body), created
#       at or after the removal, and it is the ONLY reenqueue marker at <head>;
#     - the ejection count since the last human interaction is below the bound;
#     - no hold label (needs-human-review, dev-lead:needs-human, dev-lead:hands-off);
#     - every comment was read (the markers cannot be out of view), and every
#       queue event the count needs.
#   1 otherwise, and on unreadable input.
mqe_reenqueue_allowed_pure() {
  local pr_json="$1" login="$2" head="$3" bots_json
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || return 1
  bots_json=$(printf '%s' "${AUTOMATION_BOT_LOGINS:-}" | jq -R 'split(" ") | map(select(. != ""))' 2>/dev/null) || bots_json='[]'
  jq -e --arg login "$login" --arg head "$head" --argjson bots "$bots_json" --arg re "$PR_BUDGET_AGENT_MARKER_RE" \
     --argjson max "$MQE_MAX_EJECTIONS" "$(_mqe_jq_defs)"'
    . as $pr
    | ($pr.events | last) as $ev
    | ($pr | last_human($bots; $re)) as $since
    | [$pr | trusted_markers($login)[] | select(.sha == $head and .action == "reenqueue")] as $re_marks
    | $pr.state == "OPEN" and $pr.queued == false
      and $pr.comments_truncated != true and ($pr | events_complete($since))
      and $ev != null and $ev.type == "removed" and $pr.head == $head and ($pr | removal_head($ev)) == "same"
      and ($ev.reason | mqe_class) == "timeout"
      and ($re_marks | length) == 1
      and $re_marks[0].removal == $ev.at and $re_marks[0].at >= $ev.at
      and ([$pr.events[] | select(.type == "removed" and (.reason | mqe_class) != "manual" and .at > $since)] | length) < $max
      and ([$pr.labels[] | select(IN("needs-human-review", "dev-lead:needs-human", "dev-lead:hands-off"))] | length) == 0
  ' <<<"$pr_json" >/dev/null 2>&1
}

# mqe_reenqueue_allowed <owner/repo> <pr> <head> <dev_lead_login>
#   mqe_reenqueue_allowed_pure on a live read. 1 when the read fails (fail closed).
mqe_reenqueue_allowed() {
  local pr_json
  pr_json=$(mqe_read_pr "$1" "$2") || return 1
  mqe_reenqueue_allowed_pure "$pr_json" "$4" "$3"
}

# mqe_fixci_removal <pr_json> <dev_lead_login> <head>
#   Pure. Prints the removal's createdAt when the PR's latest queue event is a
#   failed-group removal at <head> that dev-lead acted on with fix-ci (its
#   trusted action=fix-ci marker for that removal and head). Nothing otherwise.
#   A rate-limited fix-ci retry uses it to re-send the group's failed checks,
#   which a lookup on the (green) PR head cannot find. Prints "?" when the latest
#   event is a failed-group removal at <head> but the PR has more comments than
#   the read sees, so the marker may be out of view, or when the removal cannot
#   be tied to <head> (activity log unreadable or unknown): the caller fails closed.
mqe_fixci_removal() {
  local pr_json="$1" login="$2" head="$3"
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || return 0
  jq -r --arg login "$login" --arg head "$head" "$(_mqe_jq_defs)"'
    . as $pr | ($pr.events | last) as $ev
    | select($ev != null and $ev.type == "removed" and $pr.head == $head
             and ($ev.reason | mqe_class) == "failed")
    | ($pr | removal_head($ev)) as $rh
    | if $rh == "moved" then empty
      elif $rh != "same" then "?"
      elif ([$pr | trusted_markers($login)[]
           | select(.removal == $ev.at and .sha == $head and .action == "fix-ci")] | length > 0) then $ev.at
      elif $pr.comments_truncated == true then "?"
      else empty end' <<<"$pr_json" 2>/dev/null || true
}

# mqe_added_before <pr_json> <removal_at> — the last enqueue before the removal
#   (empty when the timeline has none). Pure.
mqe_added_before() {
  jq -r --arg at "$2" '[.events[] | select(.type == "added" and .at <= $at) | .at] | max // empty' <<<"$1" 2>/dev/null
}

# mqe_marker <removal_at> <head> <class> <action>
mqe_marker() {
  printf '%sremoval=%s sha=%s class=%s action=%s -->' "$MQE_MARKER_PREFIX" "$1" "$2" "$3" "$4"
}

# mqe_merge_group_checks <owner/repo> <pr> <base> <removal_at> [added_at] [before]
#   The check runs of the PR's last merge group before <removal_at>: the newest
#   merge_group workflow run on gh-readonly-queue/<base>/pr-<pr>-* created at or
#   before the removal, and at or after <added_at> (the enqueue that removal
#   ended), names the merge-group commit. Without <added_at> no group is trusted.
#   With <before> (the removal's beforeCommit, the merge-group commit) the group
#   found must be that commit. Prints
#   {sha, runs: [{name, conclusion, details_url, id, app_slug}], contexts: [..]}
#   where runs are the check runs that completed at or before the removal (the
#   newest per name): a run that ended after it (CodeQL's upload to the deleted
#   queue branch, T5) did not eject the PR. contexts are the names of every check
#   run and commit status on the group, whenever it reported.
#   Non-zero when nothing can be read or no such run exists.
mqe_merge_group_checks() {
  local repo="$1" pr="$2" base="$3" at="$4" since="${5:-}" before="${6:-}" runs sha checks statuses
  [[ -n "$since" ]] || return 1
  [[ "$since" =~ ^[0-9T:.Z-]+$ && "$at" =~ ^[0-9T:.Z-]+$ ]] || return 1
  # Only the window between the enqueue and the removal, every page: a retry can
  # run days later, when the group's run is far down the newest-first list.
  runs=$(gh api --paginate "repos/${repo}/actions/runs?event=merge_group&created=${since}..${at}&per_page=100" 2>/dev/null) || return 1
  sha=$(jq -rs --arg p "gh-readonly-queue/${base}/pr-${pr}-" --arg at "$at" --arg since "$since" '
          [.[].workflow_runs[]? | select((.head_branch // "") | startswith($p))
           | select((.created_at // "") <= $at and (.created_at // "") >= $since)]
          | sort_by(.created_at) | last | .head_sha // empty' <<<"$runs" 2>/dev/null) || return 1
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || return 1
  [[ -z "$before" || "$sha" = "$before" ]] || return 1
  # Every page must be a check-runs object: a page without the list would make a
  # check that ran look missing (a false config defect).
  # Filter by completion BEFORE taking the newest run per name: a later
  # collateral run of the same name must not hide the failure that ejected.
  # filter=all: GitHub's default (latest) drops an earlier run of a name that
  # was re-run after the removal, the run the cut below must keep.
  checks=$(gh api --paginate "repos/${repo}/commits/${sha}/check-runs?filter=all&per_page=100" 2>/dev/null \
    | jq -cse --arg at "$at" '
              def ts: tostring | sub("\\.[0-9]+Z$"; "Z");
              if length > 0 and all(.[]; type == "object" and (.check_runs | type) == "array") then . else error("unreadable") end
              | [.[].check_runs[]] as $all
              | {names: ([$all[].name] | unique),
                 runs: ([$all[] | select((.completed_at // "") != "" and (.completed_at | ts) <= ($at | ts))]
                        | group_by(.name) | map(sort_by(.started_at // "") | last)
                        | map({name, conclusion: (.conclusion // ""), details_url: (.details_url // ""),
                               id, app_slug: (.app?.slug // "")}))}' 2>/dev/null) || return 1
  # Unreadable statuses must not read as "no statuses": a required context
  # reported only as a commit status would look missing (a false config defect).
  # Every page: past 100 contexts a required one would fall off the first.
  statuses=$(gh api --paginate "repos/${repo}/commits/${sha}/status?per_page=100" 2>/dev/null \
    | jq -cse 'if length > 0 and all(.[]; type == "object" and (.statuses | type) == "array")
               then [.[].statuses[] | .context? // empty] else error("unreadable") end' 2>/dev/null) || return 1
  [[ "$(jq -r 'type' <<<"$statuses" 2>/dev/null)" = "array" ]] || return 1
  jq -cn --arg sha "$sha" --argjson c "$checks" --argjson st "$statuses" \
    '{sha: $sha, runs: $c.runs, contexts: (($c.names + $st) | unique)}'
}

# mqe_required_contexts <owner/repo> <base>
#   The required status-check contexts the base branch's rules name, one JSON
#   array. Non-zero when the rules cannot be read.
mqe_required_contexts() {
  gh api "repos/${1}/rules/branches/${2}" \
    --jq '[.[]? | select(.type == "required_status_checks") | .parameters.required_status_checks[]?.context] | unique' 2>/dev/null
}
