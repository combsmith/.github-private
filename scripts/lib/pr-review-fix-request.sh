#!/usr/bin/env bash
# pr-review-fix-request.sh — select pr-review's fix request for the fix-reviews
# pass (#2168).
#
# pr-review posts a fix request as a PR issue comment, not a review thread, so the
# fix-reviews pass (which reads threads) never saw it, and its prompt told the model
# to skip every comment carrying a `<!-- pr-review-agent … -->` marker. The harness
# now picks the request out before the engine runs and hands its body to the
# prompt as a declared variable.
#
# WHO MAY PUT TEXT INTO THE PROMPT THROUGH THIS ROUTE:
#   - The marker alone never makes a comment trusted: anyone can type it. Only a
#     comment AUTHORED by pr-review's own login (exact match) is selected, and that
#     login comes from the pr-review persona manifest next to the running scripts
#     (PR_REVIEW_USER override, donpetry-bot fallback). It is never BOT_USER (that
#     is dev-lead's own login) and never read from the PR's worktree.
#   - Text from any other account never reaches the prompt this way.
#   - An edited comment keeps its author's login whoever edited it, so an edited
#     (lastEditedAt set) or minimized comment is never selected.
#   - The pr-review body is itself written by a model that read an untrusted diff,
#     so even a selected body is passed as FINDINGS TO CHECK against the code,
#     JSON-encoded, never as commands.
#
# STARTING THE PASS: the selector above only feeds a pass that is already running.
# dev-lead-intent.sh starts one from the comment event (prfr_is_fix_request_body),
# and the retry sweep re-dispatches a request whose pass was lost
# (prfr_unanswered_node). Neither puts any comment text into the prompt: the pass
# itself selects the request again, by the rules above.
#
# Sourced by dev-lead-fix-reviews.sh, dev-lead-intent.sh and dev-lead-retry.sh.
# Pure functions apart from the persona lookup.

# PRFR_MAX_CHARS: the cap on the selected body, the same bound as the other
# harness-computed prompt variables (an env string over 128 KiB stops envsubst and
# the agent subprocess from starting).
PRFR_MAX_CHARS=30000
# PRFR_MAX_BYTES: a second bound on the ENCODED body. JSON escapes control
# characters as six bytes each, so a 30,000-character body could still exceed
# MAX_ARG_STRLEN once encoded; the body is shortened until it fits.
PRFR_MAX_BYTES=100000

# prfr_pr_review_login <scripts_dir>: pr-review's acting login — the same lookup
# as pr_review_identity in dev-lead-retry.sh. <scripts_dir> is the directory of the
# RUNNING scripts (AGENT_SCRIPT_DIR), never a path inside the PR's worktree.
prfr_pr_review_login() {
  local scripts_dir="$1" login="${PR_REVIEW_USER:-}"
  if [[ -z "$login" ]]; then
    login=$(bash "$scripts_dir/lib/resolve-persona-identity.sh" pr-review \
      "$scripts_dir/../personas" account 2>/dev/null || true)
    login="${login:-donpetry-bot}"
  fi
  printf '%s' "$login"
}

# prfr_select_fix_request <comments_json> <login> <live_head>
#   Prints the newest comment node (compact JSON) that is pr-review's fix request
#   at <live_head>, or nothing. All of these must hold:
#     - author.login == <login> exactly;
#     - the body STARTS with
#       `<!-- pr-review-agent v1 sha=<live_head> --> <!-- decision=fix-requested risk=<RISK>[ meta=<16 hex>] -->`
#       (a stale sha, a superseded body, or a marker quoted further down fails);
#     - isMinimized is false and lastEditedAt is present and null.
#   <live_head> must be a full 40-character sha. Exit status is non-zero when
#   <login> or <live_head> is malformed, or <comments_json> is not parseable.
prfr_select_fix_request() {
  local comments="$1" login="$2" head="$3"
  [[ "$login" =~ ^[A-Za-z0-9][A-Za-z0-9-]*(\[bot\])?$ ]] || return 1
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || return 1
  jq -c --arg login "$login" --arg head "$head" '
    ("\\A<!-- pr-review-agent v1 sha=" + $head
      + " --> <!-- decision=fix-requested risk=[A-Za-z0-9_]*( meta=[0-9a-f]{16})? -->") as $re
    | [ .[]? | objects
        | select((.author.login? // null) == $login)
        | select(.isMinimized == false)
        | select(has("lastEditedAt") and .lastEditedAt == null)
        | select((.body | type) == "string" and (.body | test($re)))
      ]
    | sort_by(.createdAt // "") | last // empty
  ' <<< "$comments" 2>/dev/null
}

# prfr_is_fix_request_body <body>
#   Returns 0 when <body> STARTS with the fix-requested marker pair, for any full
#   sha. It says nothing about the author: the caller must check the login first.
prfr_is_fix_request_body() {
  # Through stdin: a long comment can exceed the per-argument limit.
  printf '%s' "$1" | jq -Rse 'test("\\A<!-- pr-review-agent v1 sha=[0-9a-f]{40} --> <!-- decision=fix-requested risk=[A-Za-z0-9_]*( meta=[0-9a-f]{16})? -->")' >/dev/null 2>&1
}

# prfr_unanswered_node <comments_json> <login> <live_head> <pr_number> <dev_lead_login>
#   Prints pr-review's fix request at <live_head> as a review-thread node that
#   btr_retry_decisions (bot-thread-retry.sh) can evaluate, or nothing when there is
#   no request or a fix-reviews pass already ended on it. The node's id is the
#   comment's id, so the retry marker, the attempt caps and the exhaustion notice
#   work as they do for a thread.
#   A pass ANSWERED the request when dev-lead's own terminal marker for this head
#   says applied or no-changes and the pass started (read_at=) at or after the
#   request was posted. A pass that started earlier never saw it. A failed, partial
#   or rate-limited end does not answer it: the attempt caps bound those.
#   Returns non-zero when the input cannot be evaluated.
prfr_unanswered_node() {
  local comments="$1" login="$2" head="$3" pr="$4" dev_lead="$5" selected
  [[ "$pr" =~ ^[0-9]+$ ]] && [[ -n "$dev_lead" ]] || return 1
  selected=$(prfr_select_fix_request "$comments" "$login" "$head") || return 1
  [[ -n "$selected" ]] || return 0
  # Both through stdin: a busy PR's comments can exceed the per-argument limit.
  printf '%s\n%s\n' "$selected" "$comments" | jq -sc --arg dl "$dev_lead" --arg login "$login" \
    --arg re "<!-- dev-lead-fix-reviews pr=${pr} sha=${head} intent=fix-reviews status=(applied|no-changes) [^>]*read_at=(?<r>[0-9T:-]+(\\.[0-9]+)?Z)" '
      def n: sub("Z$"; "") | split(".") as $p | $p[0] + "." + (($p[1] // "") + "000000000")[0:9];
      .[0] as $req | .[1] as $all
      | ($req.createdAt | n) as $posted
      | if any($all[] | objects | select((.author.login? // "") == $dl) | (.body // "")
               | capture($re)? | .r; n >= $posted)
        then empty
        else {id: $req.id, isResolved: false, isOutdated: false,
              path: "pr-review fix request", line: $req.id,
              comments: {totalCount: 1, nodes: [{author: {login: $login, __typename: "Bot"},
                body: "", createdAt: $req.createdAt}]}}
        end' 2>/dev/null
}

# prfr_encode_body <node_json>: prints the node's body as one JSON string, capped
# at PRFR_MAX_CHARS characters (and PRFR_MAX_BYTES encoded bytes), then a line
# `truncated` when it was shortened.
prfr_encode_body() {
  jq -r --argjson maxc "$PRFR_MAX_CHARS" --argjson maxb "$PRFR_MAX_BYTES" '
    (.body // "") as $b
    | ([($b | length), $maxc] | min) as $n0
    | [$n0] | until(($b[0:.[0]] | tojson | utf8bytelength) <= $maxb; [(.[0] * 3 / 4 | floor)]) | .[0] as $n
    | ($b[0:$n] | tojson), (if $n < ($b | length) then "truncated" else empty end)
  ' <<< "$1"
}
