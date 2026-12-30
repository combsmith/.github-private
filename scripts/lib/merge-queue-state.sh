#!/usr/bin/env bash
set -euo pipefail
# merge-queue-state.sh — dev-lead and the merge queue: a queued PR is handled.
#
# Merge-queue ruling (sf-architect, 2026-12-27; Factory decision 0085). A PR with
# a mergeQueueEntry is on its way to merge, so dev-lead:
#   - does not start a pass on it (hold_auto_merge, at pass start, before it
#     touches auto-merge: --disable-auto on a queued PR is untested),
#   - never pushes to its branch (push_no_clobber, push_with_merge_guard): GitHub
#     refused an App's push to a queued branch with 409 (0085; dev-lead pushes
#     with a PAT, which is untested), and a push that did land would eject it,
#   - does not arm auto-merge on it (try_enable_auto_merge, restore_auto_merge).
#
# The minimal re-enqueue stop: when the PR's latest queue event is a removal at
# the head auto-merge would be armed for, try_enable_auto_merge does not arm it,
# so the PR does not rejoin the queue at the head it was just removed at (an
# ejection, or a person's dequeue). The one exception is pr-review's own
# approval-withdrawn dequeue (merge-queue-dequeue.sh, #2174), whose notice says
# dev-lead re-arms once an approval stands again. It applies only when ALL hold:
#   - the removal's actor is pr-review's login: GitHub records who removed the
#     PR, so a person's dequeue or a queue ejection never qualifies, even when a
#     notice for an earlier pr-review dequeue at the same head is posted late;
#   - the removal's reason is a dequeue's: empty or a manual value
#     (_mqs_dequeue_reason, an allow-list). pr-review's login can be the
#     enqueuer (repair-pr-approvals.sh arms auto-merge as it), and how GitHub
#     attributes an ejection is unverified until trial T5, so any other reason
#     is the stop, with a warning naming it. T5 pins the real value;
#   - pr-review's dequeued marker for that exact head is on the PR, in a comment
#     authored by pr-review's login (the marker alone proves nothing: anyone can
#     type it). It may predate the removal: _mq_post_notice posts one notice per
#     head, so a second pr-review dequeue at the same head has no notice of its own;
#   - an approval stands on the current head (_mq_read_state's `approved`);
#   - a second timeline read, after those, still shows the same removal (a
#     person who enqueued and dequeued it meanwhile is not overridden).
# The second exception is the one re-enqueue after a timeout that dev-lead's
# ejection handling authorised (merge-queue-ejection.sh mqe_reenqueue_allowed_pure,
# on the same read). Both libraries read the queue timeline through mqe_read_pr.
#
# Read failures:
#   - the queued state, at pass start: bounded retry, then skip the pass with a
#     warning and exit 0 (fail closed), leaving a status=queue-unreadable hold
#     marker that the dev-lead-retry.sh sweep re-dispatches, bounded. The enable-auto-merge intent (it never
#     pushes) and the push phase (#2143; its push guard checks again) carry on,
#     without holding auto-merge.
#   - the queued state, before a push: warn and push. GitHub itself refuses a
#     push to a queued branch, and push_with_merge_guard treats that as benign.
#   - the removal (re-enqueue stop), and on the pr-review exemption path the
#     live approval and the marker comments: bounded retry, then do not arm
#     (fail closed, rc 2). In strict mode (the enable-auto-merge intent) that is
#     an error.
#
# Sourced by scripts/lib/git-push-guard.sh.

_MQS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# _mq_read_state / _mq_read_state_retry (the live queued + approved read) and
# MQ_DEQUEUE_MARKER_PREFIX.
if ! declare -F _mq_read_state_retry >/dev/null 2>&1; then
  # shellcheck source=scripts/lib/merge-queue-dequeue.sh
  source "$_MQS_LIB_DIR/merge-queue-dequeue.sh"
fi
# mqe_read_pr (the one queue-timeline read) and mqe_reenqueue_allowed_pure.
if ! declare -F mqe_read_pr >/dev/null 2>&1; then
  # shellcheck source=scripts/lib/merge-queue-ejection.sh
  source "$_MQS_LIB_DIR/merge-queue-ejection.sh"
fi
# prfr_pr_review_login: pr-review's own login.
if ! declare -F prfr_pr_review_login >/dev/null 2>&1; then
  # shellcheck source=scripts/lib/pr-review-fix-request.sh
  source "$_MQS_LIB_DIR/pr-review-fix-request.sh"
fi

# mq_pr_state <owner/repo> <pr>
#   The live {id, state, head, queued, approved} with a bounded retry
#   (MQ_READ_ATTEMPTS, MQ_READ_RETRY_DELAY_SEC). Non-zero when unreadable.
mq_pr_state() {
  local repo="$1" pr="$2"
  [[ "$repo" == */* && "$pr" =~ ^[0-9]+$ ]] || return 1
  _mq_read_state_retry "${repo%%/*}" "${repo##*/}" "$pr"
}

# mq_pr_is_queued <owner/repo> <pr>
#   0 queued, 1 not queued, 2 unknown (every read failed).
mq_pr_is_queued() {
  local st
  st=$(mq_pr_state "$1" "$2") || return 2
  [[ "$(jq -r '.queued' <<<"$st")" = "true" ]]
}

# _mqs_read_last_queue_event <owner/repo> <pr>
#   Prints {removal: null | {at, before, reason, actor}, pr}: removal is set only
#   when the PR's LATEST merge-queue timeline event is a RemovedFromMergeQueueEvent;
#   pr is the whole read (mqe_read_pr: the one queue-timeline reader, shared with
#   merge-queue-ejection.sh), for the re-enqueue check.
#   Non-zero when the read fails or is not a readable PR timeline.
_mqs_read_last_queue_event() {
  local pr_json
  pr_json=$(mqe_read_pr "$1" "$2") || return 1
  jq -ce '(.events | last) as $ev
    | {removal: (if ($ev.type // "") == "removed"
                 then {at: ($ev.at // ""), before: ($ev.before // ""), reason: ($ev.reason // ""), actor: ($ev.actor // "")}
                 else null end),
       pr: .}' <<<"$pr_json" 2>/dev/null
}

# _mqs_dev_lead_login — dev-lead's login, whose ejection markers are trusted:
#   dev_lead_identity when the caller defines it, else DEV_LEAD_USER, else
#   personas/dev-lead/persona.yml. Empty when none resolves.
_mqs_dev_lead_login() {
  if declare -F dev_lead_identity >/dev/null 2>&1; then
    dev_lead_identity 2>/dev/null || true
  elif [[ -n "${DEV_LEAD_USER:-}" ]]; then
    printf '%s' "$DEV_LEAD_USER"
  else
    bash "$_MQS_LIB_DIR/resolve-persona-identity.sh" dev-lead \
      "${_MQS_PERSONAS_DIR:-$_MQS_LIB_DIR/../../personas}" account 2>/dev/null || true
  fi
}

# mq_last_queue_event <owner/repo> <pr> — _mqs_read_last_queue_event with the
# same bounded retry as mq_pr_state.
mq_last_queue_event() {
  local repo="$1" pr="$2" ev i
  local attempts="${MQ_READ_ATTEMPTS:-3}" delay="${MQ_READ_RETRY_DELAY_SEC:-2}"
  [[ "$attempts" =~ ^[1-9][0-9]*$ ]] || attempts=3
  [[ "$delay" =~ ^[0-9]+$ ]] || delay=2
  for ((i = 1; i <= attempts; i++)); do
    if ev=$(_mqs_read_last_queue_event "$repo" "$pr"); then
      printf '%s' "$ev"
      return 0
    fi
    if [[ "$i" -lt "$attempts" ]]; then
      echo "  merge-queue: PR #${pr} queue-timeline read failed (attempt $i of $attempts) — retrying" >&2
      [[ "$delay" -gt 0 ]] && sleep "$delay"
    fi
  done
  return 1
}

# mq_removed_at_head <event-json> <head>
#   Pure. 0 when the latest queue event is a removal that may be at <head>: 1
#   only when there is no removal, or when the branch's activity log shows
#   <head> was pushed after the enqueue that removal ended (mqe_removal_head
#   <pr> <head> moved: a new commit the queue never had). <head> need not be the
#   live head the read saw: just after a push the GraphQL head can lag the log.
#   beforeCommit is the merge-group commit, not the head (#3072), so it is not
#   compared. A removal the log cannot tie to <head> (unknown) counts as at
#   <head> (fail closed): the PR stays unarmed, with a warning, until the log
#   shows a new push or a person enqueues it (the latest event is then an add).
#   Non-JSON input counts as a removal at <head>.
mq_removed_at_head() {
  local ev="$1" head="$2"
  jq -e '.removal == null' <<<"$ev" >/dev/null 2>&1 && return 1
  [[ "$(_mqs_removal_head "$ev" "$head")" = "moved" ]] && return 1
  return 0
}

# _mqs_removal_head <event-json> [head] — same | moved | unknown for the
# event's removal against <head> (default: the live head in the read).
_mqs_removal_head() {
  mqe_removal_head "$(jq -c '.pr' <<<"$1" 2>/dev/null)" "${2:-}"
}

# _mqs_dequeue_reason <reason> — 0 when <reason> can be a dequeue's: empty, or
#   MANUAL / DEQUEUED / REMOVED_BY_USER (upper-cased, spaces and dashes to
#   underscores). An allow-list: real reason values are unverified until trial
#   T5, and an unknown value must not let an ejection through.
_mqs_dequeue_reason() {
  local r
  r=$(printf '%s' "${1:-}" | tr '[:lower:] -' '[:upper:]__')
  case "$r" in
    ""|MANUAL|DEQUEUED|REMOVED_BY_USER) return 0 ;;
  esac
  return 1
}

# _mqs_read_dequeue_marker <owner/repo> <pr> <head> <login>
#   One read of the PR's first and last 100 comments (the notice can be old: one
#   per head, posted after the first removal there). 0 when pr-review's dequeued marker
#   for <head> starts a comment authored by <login>, never edited and not
#   minimized (another writer's edit keeps the bot's login, as in
#   prfr_select_fix_request); 1 when there is none; 2 when the comments cannot
#   be read.
_mqs_read_dequeue_marker() {
  local repo="$1" pr="$2" head="$3" login="$4" raw n
  raw=$(gh api graphql -F owner="${repo%%/*}" -F name="${repo##*/}" -F number="$pr" -f query='
    query($owner:String!, $name:String!, $number:Int!) {
      repository(owner:$owner, name:$name) {
        pullRequest(number:$number) {
          first: comments(first: 100) { nodes { author { login } createdAt lastEditedAt isMinimized body } }
          last: comments(last: 100) { nodes { author { login } createdAt lastEditedAt isMinimized body } }
        }
      }
    }' 2>/dev/null) || return 2
  n=$(printf '%s' "$raw" | jq -er --arg m "${MQ_DEQUEUE_MARKER_PREFIX}${head} -->" --arg l "$login" '
        .data.repository.pullRequest
        | select(type == "object" and (.first.nodes | type) == "array" and (.last.nodes | type) == "array")
        | (.first.nodes + .last.nodes)
        | map(select((.author.login // "") == $l
                     and .lastEditedAt == null
                     and .isMinimized == false
                     and ((.body // "") | startswith($m))))
        | length' 2>/dev/null) || return 2
  [[ "$n" =~ ^[0-9]+$ ]] || return 2
  [[ "$n" -gt 0 ]] || return 1
  return 0
}

# mq_pr_review_dequeue_exempt <owner/repo> <pr> <head> <removal-actor>
#   Is the removal at <head> pr-review's own approval-withdrawn dequeue (#2174)?
#   0 yes: <removal-actor> is pr-review's login and its dequeued marker for
#     <head> is on the PR (_mqs_read_dequeue_marker).
#   1 no (any other actor, no marker, malformed input).
#   2 the comments could not be read after the bounded retry (MQ_READ_ATTEMPTS,
#     MQ_READ_RETRY_DELAY_SEC); the caller fails closed and says so.
mq_pr_review_dequeue_exempt() {
  local repo="$1" pr="$2" head="$3" actor="$4" login i rc
  local attempts="${MQ_READ_ATTEMPTS:-3}" delay="${MQ_READ_RETRY_DELAY_SEC:-2}"
  [[ "$attempts" =~ ^[1-9][0-9]*$ ]] || attempts=3
  [[ "$delay" =~ ^[0-9]+$ ]] || delay=2
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || return 1
  [[ "$repo" == */* && "$pr" =~ ^[0-9]+$ ]] || return 1
  login=$(prfr_pr_review_login "$_MQS_LIB_DIR/..")
  [[ -n "$login" && "$actor" = "$login" ]] || return 1
  for ((i = 1; i <= attempts; i++)); do
    rc=0
    _mqs_read_dequeue_marker "$repo" "$pr" "$head" "$login" || rc=$?
    [[ "$rc" -ne 2 ]] && return "$rc"
    if [[ "$i" -lt "$attempts" ]]; then
      echo "  merge-queue: PR #${pr} comment read failed (attempt $i of $attempts) — retrying" >&2
      [[ "$delay" -gt 0 ]] && sleep "$delay"
    fi
  done
  return 2
}

# mq_auto_merge_gate <owner/repo> <pr> <head>
#   May dev-lead arm auto-merge on this PR at <head> (default: the live head)?
#   0  yes. Also when only the queued state is unreadable (warns): arming a PR
#      that turns out to be queued is redundant, not harmful.
#   1  no: the PR is in the merge queue (handled) — ::notice::
#   2  no: the latest queue event could not be read, or, on the pr-review
#      exemption path, the live approval or the marker comments (fail closed)
#      — ::warning::
#   3  no: the queue removed the PR at <head> (the re-enqueue stop) — ::notice::
#      Lifted (0) for the one re-enqueue after a timeout: mqe_reenqueue_allowed_pure
#      on the same read (dev-lead's own action=reenqueue marker for that removal,
#      the only one at <head>, under the bound, no hold label). The lift holds
#      while that removal is the latest queue event, so a maintainer who turns
#      auto-merge off to hold the PR is re-armed by the next pass: a hold label
#      (needs-human-review, dev-lead:needs-human, dev-lead:hands-off) is what
#      stops it.
mq_auto_merge_gate() {
  local repo="$1" pr="$2" head="${3:-}" st="" ev reason
  if ! st=$(mq_pr_state "$repo" "$pr"); then
    st=""
    echo "::warning::PR #${pr}: could not read whether it is in the merge queue — going on to the re-enqueue check"
  elif [[ "$(jq -r '.queued' <<<"$st")" = "true" ]]; then
    echo "::notice::PR #${pr} is in the merge queue — handled; auto-merge is not armed again"
    return 1
  fi
  if ! ev=$(mq_last_queue_event "$repo" "$pr"); then
    echo "::warning::PR #${pr}: could not read its merge-queue timeline after ${MQ_READ_ATTEMPTS:-3} attempts — auto-merge not armed (fail closed: it may have just been removed from the queue at this head)"
    return 2
  fi
  [[ -n "$head" ]] || head=$(jq -r '.head // empty' <<<"$st" 2>/dev/null || true)
  if [[ ! "$head" =~ ^[0-9a-f]{40}$ ]]; then
    echo "::warning::PR #${pr}: no head commit to check the merge-queue removal against — auto-merge not armed (fail closed)"
    return 2
  fi
  if [[ "$(jq -r '.removal != null' <<<"$ev" 2>/dev/null)" = "true" ]] \
     && [[ "$(_mqs_removal_head "$ev" "$head")" = "unreadable" ]]; then
    echo "::warning::PR #${pr}: could not read its branch's activity log to tell which head its latest merge-queue removal was at — auto-merge not armed (fail closed); the next pass tries again"
    return 2
  fi
  mq_removed_at_head "$ev" "$head" || return 0
  local live actor exempt_rc ev2 is_pr_review=0
  actor=$(jq -r '.removal.actor // ""' <<<"$ev")
  reason=$(jq -r '.removal.reason // ""' <<<"$ev")
  if [[ -n "$actor" && "$actor" = "$(prfr_pr_review_login "$_MQS_LIB_DIR/..")" ]] \
     && [[ "$(_mqs_removal_head "$ev" "$head")" = "same" ]]; then
    is_pr_review=1
    if ! _mqs_dequeue_reason "$reason"; then
      is_pr_review=0
      echo "::warning::PR #${pr}: removed from the merge queue by pr-review's login with reason '${reason//[^A-Za-z0-9_ -]/?}', which is not a known dequeue reason — not treated as pr-review's approval-withdrawn dequeue"
    fi
  fi
  if [[ "$is_pr_review" -eq 1 ]]; then
    # pr-review's own dequeue: re-arm once an approval stands again (#2174).
    if ! live=$(mq_pr_state "$repo" "$pr" 2>/dev/null); then
      echo "::warning::PR #${pr}: pr-review removed it from the merge queue, and its approval state could not be read after ${MQ_READ_ATTEMPTS:-3} attempts — auto-merge not armed (fail closed)"
      return 2
    fi
    if [[ "$(jq -r '.approved' <<<"$live")" = "true" ]] \
       && [[ "$(jq -r '.head' <<<"$live")" = "$head" ]]; then
      exempt_rc=0
      mq_pr_review_dequeue_exempt "$repo" "$pr" "$head" "$actor" || exempt_rc=$?
      if [[ "$exempt_rc" -eq 0 ]]; then
        # Still the same removal? A person may have enqueued and dequeued it
        # while the reads above ran.
        if ! ev2=$(mq_last_queue_event "$repo" "$pr"); then
          echo "::warning::PR #${pr}: could not re-read its merge-queue timeline — auto-merge not armed (fail closed)"
          return 2
        fi
        if [[ "$(jq -c '.removal | {at, actor}' <<<"$ev2" 2>/dev/null)" != "$(jq -c '.removal | {at, actor}' <<<"$ev")" ]]; then
          echo "::notice::PR #${pr}: its merge-queue timeline changed while dev-lead checked it — auto-merge not armed; the next pass decides"
          return 3
        fi
        echo "::notice::PR #${pr}: pr-review removed it from the merge queue when its approval was withdrawn, and an approval stands again on ${head:0:12} — arming auto-merge so it rejoins (#2174)"
        return 0
      elif [[ "$exempt_rc" -eq 2 ]]; then
        echo "::warning::PR #${pr}: pr-review removed it from the merge queue, and its comments could not be read after ${MQ_READ_ATTEMPTS:-3} attempts to confirm the dequeue notice — auto-merge not armed (fail closed)"
        return 2
      fi
    fi
  fi
  local dl_login
  dl_login=$(_mqs_dev_lead_login)
  if [[ -n "$dl_login" ]] && mqe_reenqueue_allowed_pure "$(jq -c '.pr' <<<"$ev")" "$dl_login" "$head"; then
    echo "::notice::PR #${pr}: the merge queue timed it out at ${head:0:12}, and dev-lead's one re-enqueue for that removal is authorised — arming auto-merge so it rejoins the queue once"
    return 0
  fi
  reason=$(jq -r '.removal.reason // ""' <<<"$ev")
  reason="${reason//[^A-Za-z0-9_ -]/?}"
  if [[ "$(_mqs_removal_head "$ev" "$head")" != "same" ]]; then
    echo "::warning::PR #${pr}: dev-lead cannot tell whether its latest merge-queue removal${reason:+ (reason: ${reason})} was at ${head:0:12} (the branch's activity log is unreadable, does not cover it, or does not show this push yet) — auto-merge not armed (fail closed). A later pass decides again; a maintainer can enqueue it by hand"
  else
    echo "::notice::PR #${pr} was removed from the merge queue at ${head:0:12}${reason:+ (reason: ${reason})} — auto-merge not armed, so it does not rejoin the queue at the same head. A new commit lifts this, or a maintainer enqueues it by hand."
  fi
  return 3
}

# mq_pass_start_gate <owner/repo> <pr>
#   hold_auto_merge's first step.
#   0  go on and hold auto-merge as usual: not queued
#   1  the PR is in the merge queue: end the pass cleanly (exit 0)
#   2  the queued state could not be read: skip the pass (exit 0, fail closed)
#   10 go on WITHOUT holding auto-merge: the enable-auto-merge intent on a failed
#      read (it never pushes), or the push phase when queued or unreadable (its
#      push guard decides, and its failure path retracts the work job's claims)
mq_pass_start_gate() {
  local repo="$1" pr="$2" rc=0
  mq_pr_is_queued "$repo" "$pr" || rc=$?
  [[ "$rc" -eq 1 ]] && return 0
  if [[ "${DEV_LEAD_PHASE:-}" = "push" ]]; then
    if [[ "$rc" -eq 0 ]]; then
      echo "::notice::PR #${pr} is in the merge queue — not holding auto-merge; the push guard refuses the push"
    else
      echo "::warning::PR #${pr}: could not read its merge-queue state — not holding auto-merge; the push guard checks again"
    fi
    return 10
  fi
  if [[ "$rc" -eq 0 ]]; then
    echo "::notice::PR #${pr} is in the merge queue — handled; dev-lead does not work on or push to a queued PR. Exiting cleanly."
    _mqs_summary "- PR #${pr} is in the merge queue; this dev-lead pass did nothing."
    return 1
  fi
  if [[ "${INTENT_TYPE:-}" = "enable-auto-merge" ]]; then
    echo "::warning::PR #${pr}: could not read its merge-queue state — carrying on without holding auto-merge (enable-auto-merge never pushes)"
    return 10
  fi
  echo "::warning::PR #${pr}: could not read its merge-queue state after ${MQ_READ_ATTEMPTS:-3} attempts — skipping this pass (fail closed: dev-lead never works on a PR that may be queued)."
  _mqs_summary "- PR #${pr}: merge-queue state unreadable; this dev-lead pass was skipped."
  mq_post_queue_unreadable_hold "$repo" "$pr"
  return 2
}

# MQ_UNREADABLE_BACKOFF_MIN: the reset= backoff on a queue-unreadable hold.
MQ_UNREADABLE_BACKOFF_MIN="${MQ_UNREADABLE_BACKOFF_MIN:-15}"

# mq_post_queue_unreadable_hold <owner/repo> <pr>
#   After a pass was skipped on an unreadable queue state, leave the retryable
#   hold marker the dev-lead-retry.sh sweep re-dispatches (MQ2f ruling):
#     <!-- dev-lead-fix-reviews pr=N sha=HEAD intent=I status=queue-unreadable reason=queue-unreadable reset=ISO -->
#   Only for the intents the sweep can rebuild from the PR (fix-reviews,
#   review-changes and its legacy alias human-pr, rebase); others (on-mention,
#   fix-bot-comment, fix-ci) keep the warning only. The head is the payload's
#   HEAD_SHA, else the live head; with neither, no marker. The sweep bounds the
#   retries (QUEUE_UNREADABLE_MAX_RETRIES per head) and re-dispatches only once it
#   reads the PR as not queued. Best effort: always returns 0.
mq_post_queue_unreadable_hold() {
  local repo="$1" pr="$2" intent="${INTENT_TYPE:-}" head="${HEAD_SHA:-}" reset backoff body
  case "$intent" in
    fix-reviews|review-changes|rebase) ;;
    human-pr) intent="review-changes" ;;
    *) return 0 ;;
  esac
  [[ "$repo" == */* && "$pr" =~ ^[0-9]+$ ]] || return 0
  if [[ ! "$head" =~ ^[0-9a-f]{40}$ ]]; then
    head=$(gh api "repos/${repo}/pulls/${pr}" --jq '.head.sha' 2>/dev/null || true)
  fi
  if [[ ! "$head" =~ ^[0-9a-f]{40}$ ]]; then
    echo "::warning::PR #${pr}: no head commit to key a retry marker to — the skipped pass is not retried by the sweep; the next event on the PR, or a re-dispatch, runs it again"
    return 0
  fi
  backoff="$MQ_UNREADABLE_BACKOFF_MIN"
  [[ "$backoff" =~ ^[0-9]+$ ]] || backoff=15
  reset=$(date -u -d "+${backoff} minutes" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)
  [[ "$reset" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || reset=""
  body="<!-- dev-lead-fix-reviews pr=${pr} sha=${head} intent=${intent} status=queue-unreadable reason=queue-unreadable${reset:+ reset=${reset}} -->
## Dev-Lead — ${intent} (queue-unreadable)
This pass was skipped: the merge-queue state of this PR could not be read, and dev-lead does not work on a PR that may be queued. The retry sweep runs it again once it reads the PR as not queued (at most ${QUEUE_UNREADABLE_MAX_RETRIES:-3} times at this head)."
  if ! gh pr comment "$pr" --repo "$repo" --body "$body" >/dev/null 2>&1; then
    echo "::warning::PR #${pr}: could not post the queue-unreadable retry marker — the next event on the PR, or a re-dispatch, runs the pass again"
  fi
  return 0
}

# mq_push_gate <owner/repo> <pr> [level]
#   Before a push: 0 push; 1 refuse, the PR is queued (logged at [level], error
#   by default; notice where the caller then exits cleanly). No PR (an issue
#   pass pushing a new branch) is not checked. An unreadable state warns and
#   pushes. Sets MQ_PUSH_REFUSED_QUEUED=1 on a refusal, for the caller's message.
# shellcheck disable=SC2034 # read by dev-lead-fix-reviews.sh's push loop, which stops on a refusal
MQ_PUSH_REFUSED_QUEUED=0
mq_push_gate() {
  local repo="$1" pr="$2" level="${3:-error}" rc=0
  [[ "$level" = "notice" ]] || level=error
  MQ_PUSH_REFUSED_QUEUED=0
  [[ -n "$pr" ]] || return 0
  mq_pr_is_queued "$repo" "$pr" || rc=$?
  case "$rc" in
    0)
      # shellcheck disable=SC2034 # read by the caller
      MQ_PUSH_REFUSED_QUEUED=1
      echo "::${level}::PR #${pr} is in the merge queue — dev-lead never pushes to a queued branch, so this pass's commits are not pushed (Factory decision 0085)" >&2
      _mqs_summary "- PR #${pr} was in the merge queue at push time; this pass's commits were not pushed."
      return 1 ;;
    1) return 0 ;;
    *)
      echo "::warning::PR #${pr}: could not read its merge-queue state before pushing — pushing anyway (GitHub refuses a push to a queued branch)"
      return 0 ;;
  esac
}

_mqs_summary() {
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '%s\n' "$1" >> "$GITHUB_STEP_SUMMARY" 2>/dev/null || true
  fi
  return 0
}
