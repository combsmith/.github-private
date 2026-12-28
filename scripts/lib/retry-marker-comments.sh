#!/usr/bin/env bash
# retry-marker-comments.sh — how dev-lead's dedup marker comments look on a PR,
# and when they are hidden (#2200).
# This file is sourced: it sets no shell options (no set -euo pipefail) on purpose,
# so it never changes the errexit/nounset behaviour of the script that sources it.
#
# WHY THIS EXISTS
#   dev-lead records its retry state as PR comments. When the whole body is an
#   HTML comment, GitHub renders an empty box, and a stalled PR collected one per
#   retry and per dispatch (17 on PR #3011). So each marker is posted with one
#   short visible line after it, and the retry sweep minimizes a marker OUTDATED
#   once the attempt it guards has expired.
#
# WHAT IS SAFE TO MINIMIZE
#   Only the kinds in retry_marker_spent_ids. Their readers (has_dispatch_guard,
#   bcr_retry_decisions, btr_retry_decisions, qa_advisory_decisions,
#   stale_disposition_needs_dispatch) still count a minimized marker, so hiding
#   one never gives an attempt back. A merge-queue ejection marker
#   (merge-queue-ejection.sh) is NOT one of them: its reader ignores a minimized
#   marker, and hiding it would make the sweep act on the same removal again.
#
# Env (optional): each marker's own window, the same variable and default its
#   reader uses. DISPATCH_GUARD_WINDOW_SEC (600), BOT_COMMENT_RETRY_PENDING_SEC,
#   BOT_THREAD_RETRY_PENDING_SEC and QA_ADVISORY_RETRY_PENDING_SEC (9000).
#   FIX_REVIEWS_START_SPENT_SEC (9000): the start marker's reader has no window;
#   this outlasts the pass's 120-minute job timeout.
#
# This file is meant to be SOURCED, not executed. It does not set shell options
# (set -euo pipefail) because doing so would change the calling script's options,
# which violates the principle that a library should not modify its caller's state.
# Callers are responsible for their own shell-option configuration.

# retry_marker_comment_body <marker> <visible text>
#   The comment body: the marker first, since readers match it there, then one
#   visible line. The text is one line and must not contain an @mention, which
#   would start a pass or notify someone.
retry_marker_comment_body() {
  printf '%s\n_dev-lead: %s_' "$1" "$2"
}

# retry_marker_spent_ids <comments_json> <now_epoch> <automation_logins_csv>
#   PURE. Echo the node ids, one per line and oldest first, of the marker comments
#   to minimize. Each one:
#     - was posted by our own automation: one of the logins (compared without a
#       `[bot]` suffix) with a trusted author association;
#     - is not minimized yet;
#     - is nothing but one marker of a kind listed below, with or without the
#       visible line. The owner account is also a person's, so a comment with any
#       other text is never touched; and
#     - is at least as old as that kind's window.
#   <comments_json> is bcr_fetch_pr_comments' array. Returns non-zero, echoing
#   nothing, on unreadable input.
retry_marker_spent_ids() {
  local comments="${1:-}" now="${2:-}" automation="${3:-}"
  [[ "$now" =~ ^[0-9]+$ ]] || return 1
  [[ "$automation" =~ [A-Za-z0-9] ]] || return 1
  local guard="${DISPATCH_GUARD_WINDOW_SEC:-600}" comment="${BOT_COMMENT_RETRY_PENDING_SEC:-9000}"
  local thread="${BOT_THREAD_RETRY_PENDING_SEC:-9000}" qa="${QA_ADVISORY_RETRY_PENDING_SEC:-9000}"
  local start="${FIX_REVIEWS_START_SPENT_SEC:-9000}"
  [[ "$guard" =~ ^[0-9]+$ ]] || guard=600
  [[ "$comment" =~ ^[0-9]+$ ]] || comment=9000
  [[ "$thread" =~ ^[0-9]+$ ]] || thread=9000
  [[ "$qa" =~ ^[0-9]+$ ]] || qa=9000
  [[ "$start" =~ ^[0-9]+$ ]] || start=9000
  # Through stdin: a busy PR's comments can exceed the argument size limit.
  printf '%s' "$comments" | jq -r --argjson now "$now" --arg automation "$automation" \
    --argjson guard "$guard" --argjson comment "$comment" --argjson thread "$thread" \
    --argjson qa "$qa" --argjson start "$start" '
    def bare: sub("\\[bot\\]$"; "");
    {"dev-lead-dispatch-guard": $guard, "dev-lead-bot-comment-retry": $comment,
     "dev-lead-bot-thread-retry": $thread, "dev-lead-qa-advisory-retry": $qa,
     "dev-lead-fix-reviews-start": $start} as $windows
    | ($automation | split(",") | map(gsub("^\\s+|\\s+$"; "") | select(length > 0) | bare)) as $auto
    | if type != "array" then error("comments must be an array") else . end
    | [ .[] | objects
        | select(.isMinimized == false)
        | select((.author?.login // "" | bare) as $l | $auto | index($l) != null)
        | select((.authorAssociation // "") as $a | ["OWNER","MEMBER","COLLABORATOR"] | index($a) != null)
        | ((.body // "") | select(type == "string") | capture("\\A\\s*<!-- (?<name>[a-z-]+) [^>]*-->\\s*(_dev-lead: [^\\n]*_)?\\s*\\z")) as $m
        | ($windows[$m.name] // empty) as $window
        | ((.createdAt // "") | sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch null) as $t
        | select($t != null and ($now - $t) >= $window)
        | {id, t: $t} ]
    | sort_by(.t) | .[].id | strings
  ' 2>/dev/null
}
