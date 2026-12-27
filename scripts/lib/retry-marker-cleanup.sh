#!/usr/bin/env bash
# retry-marker-cleanup.sh — which of dev-lead's own state comments on a PR are
# spent, so the retry sweep can minimize them (#2200).
#
# WHY THIS EXISTS
#   The sweep and the fix-reviews pass record state as PR comments: a dispatch
#   guard, a retry marker per attempt, a pass start marker. Nothing removed them
#   after a successful dispatch, so a stalled PR collected one per attempt.
#
# WHAT COUNTS AS SPENT
#   A marker is spent once it is older than the window in which it holds a dispatch
#   off. By then the run it stands for has finished or is treated as lost:
#     dev-lead-dispatch-guard       DISPATCH_GUARD_WINDOW_SEC (600)
#     dev-lead-bot-comment-retry    BOT_COMMENT_RETRY_PENDING_SEC (9000)
#     dev-lead-bot-thread-retry     BOT_THREAD_RETRY_PENDING_SEC (9000)
#     dev-lead-qa-advisory-retry    QA_ADVISORY_RETRY_PENDING_SEC (9000)
#     dev-lead-fix-reviews-start    BOT_THREAD_RETRY_PENDING_SEC (a fix-reviews pass)
#
# WHY MINIMIZE AND NOT DELETE
#   A spent marker is still read: the attempt limits count every retry and start
#   marker, however old. Those readers do not look at isMinimized, so minimizing
#   hides the comment and changes no decision. Deleting it would reset the count.
#
# This file is meant to be SOURCED, not executed.

# rmc_spent_marker_ids <comments_json> <now_epoch> <automation_logins_csv>
#   PURE. Echoes the node ids of the spent markers that are not minimized yet, one
#   per line, oldest first. <comments_json> is bcr_fetch_pr_comments' array.
#   Only a comment our own automation posted (login and trusted association, as the
#   retry decisions require) counts, and only when the marker, plus at most its one
#   `_dev-lead: …_` line, is the whole body: dev-lead shares an account with a
#   person, and a comment with anything else in it may be theirs.
#   Returns non-zero (echoing nothing) when the input cannot be evaluated.
rmc_spent_marker_ids() {
  local comments="${1:-}" now="${2:-}" automation="${3:-}"
  [[ "$now" =~ ^[0-9]+$ ]] || return 1
  [[ "$automation" =~ [A-Za-z0-9] ]] || return 1
  local guard="${DISPATCH_GUARD_WINDOW_SEC:-600}" comment="${BOT_COMMENT_RETRY_PENDING_SEC:-9000}"
  local thread="${BOT_THREAD_RETRY_PENDING_SEC:-9000}" advisory="${QA_ADVISORY_RETRY_PENDING_SEC:-9000}"
  [[ "$guard" =~ ^[0-9]+$ ]] || guard=600
  [[ "$comment" =~ ^[0-9]+$ ]] || comment=9000
  [[ "$thread" =~ ^[0-9]+$ ]] || thread=9000
  [[ "$advisory" =~ ^[0-9]+$ ]] || advisory=9000
  jq -r --argjson now "$now" --arg automation "$automation" \
    --argjson guard "$guard" --argjson comment "$comment" \
    --argjson thread "$thread" --argjson advisory "$advisory" '
    def bare: sub("\\[bot\\]$"; "");
    { "dev-lead-dispatch-guard": $guard,
      "dev-lead-bot-comment-retry": $comment,
      "dev-lead-bot-thread-retry": $thread,
      "dev-lead-qa-advisory-retry": $advisory,
      "dev-lead-fix-reviews-start": $thread } as $windows
    | ($automation | split(",") | map(gsub("^\\s+|\\s+$"; "") | bare) | map(select(length > 0))) as $auto
    | if type != "array" then error("comments must be an array") else . end
    | [ .[] | objects
        | select(.isMinimized == false)
        | select((.author?.login // "" | tostring | bare) as $l | $auto | index($l) != null)
        | select((.authorAssociation // "") as $a | ["OWNER","MEMBER","COLLABORATOR"] | index($a) != null)
        | (((.body // "") | capture("^\\s*<!-- (?<name>dev-lead-[a-z-]+) [^>]*-->\\s*(_dev-lead: [^\\n]*_)?\\s*$") | .name) // "") as $name
        | $windows[$name] as $window
        | select($window != null)
        | (.createdAt | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) as $t
        | select(($now - $t) >= $window)
        | {id, t: $t} ]
    | sort_by(.t) | .[].id | strings | select(test("^[-A-Za-z0-9_+/=]+$"))
  ' <<< "$comments" 2>/dev/null
}
