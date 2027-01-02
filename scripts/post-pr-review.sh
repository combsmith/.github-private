#!/usr/bin/env bash
# Post a PR review based on a verdict JSON.
#
# Inputs:
#   $1 — PR URL
#   $2 — path to verdict JSON (contains decision, risk, summary, findings, body)
#   $3 — DRY_RUN (true/false)
#
# Verdict JSON format:
#   {
#     "decision": "approve|escalate",
#     "risk": "LOW|MEDIUM|HIGH",
#     "summary": "...",
#     "findings": [...],
#     "body": "full markdown review body",
#     "escalate_to_ai": false,
#     "adjudication": {...}   (optional, #2495 tier 4 — see lib/adjudicate.sh)
#   }

set -euo pipefail

PR_URL="${1:?usage: post-pr-review.sh <pr-url> <verdict-json> <dry-run>}"
VERDICT_JSON="${2:?}"
DRY_RUN="${3:-false}"
PR_HEAD_SHA="${PR_HEAD_SHA:?PR_HEAD_SHA must be set}"

if [[ ! -f "$VERDICT_JSON" ]]; then
  echo "ERROR: verdict JSON not found at $VERDICT_JSON"
  exit 1
fi

# PR-metadata digest helper (issue #1551) — used to stamp `meta=<digest>` into a
# metadata-only fix-request marker so a later body/label/linked-issue edit can
# re-arm the review without a new commit.
POST_PR_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/pr-metadata-digest.sh
source "$POST_PR_SCRIPT_DIR/lib/pr-metadata-digest.sh"
# Verdicts withheld only for unfinished CI (#2945); ci-withheld.sh needs ci-status.sh.
# shellcheck source=lib/ci-status.sh
source "$POST_PR_SCRIPT_DIR/lib/ci-status.sh"
# shellcheck source=lib/ci-withheld.sh
source "$POST_PR_SCRIPT_DIR/lib/ci-withheld.sh"
# shellcheck source=lib/verify-approval-review.sh
source "$POST_PR_SCRIPT_DIR/lib/verify-approval-review.sh"
# shellcheck source=lib/merge-queue-dequeue.sh
source "$POST_PR_SCRIPT_DIR/lib/merge-queue-dequeue.sh"
# update_behind_branch_after_approval: the post-approval branch update, skipped
# when the base has a merge queue.
# shellcheck source=lib/approved-branch-update.sh
source "$POST_PR_SCRIPT_DIR/lib/approved-branch-update.sh"
# Tier 4 "adjudicate" (#2495): the human-escalation predicate shared with
# review-one-pr.sh and the tier-4 note/marker builder.
# shellcheck source=lib/adjudicate.sh
source "$POST_PR_SCRIPT_DIR/lib/adjudicate.sh"
# redact_secrets (#2830): the verdict body and summary are model-written and land
# on a public PR, so they are scrubbed of credential-shaped text before posting.
# shellcheck source=lib/redact.sh
source "$POST_PR_SCRIPT_DIR/lib/redact.sh"
# The findings list of the human-escalation comment (#3224); it needs redact.sh.
# shellcheck source=lib/escalation-findings.sh
source "$POST_PR_SCRIPT_DIR/lib/escalation-findings.sh"

# The account this run acts as and the secret holding its PAT — named in the
# #1874 loud-failure diagnostic so a stranded approval points straight at the
# credential. BOT_USER is set by the workflow; POSTING_CREDENTIAL defaults to the
# pr-review posting secret and encodes the known classic-vs-fine-grained hazard.
BOT_USER="${BOT_USER:-donpetry-bot}"
POSTING_CREDENTIAL="${POSTING_CREDENTIAL:-DON_PETRY_BOT_GH_PAT_CLASSIC (classic PAT required for addPullRequestReview; the fine-grained DON_PETRY_BOT_GH_PAT fallback cannot create reviews)}"

# verify_approval_landed <pr_url>
#   Read back GET /pulls/<n>/reviews and decide whether the approval WRITE we just
#   issued actually produced a review object (issue #1874). Echoes one verdict:
#     PRESENT       — an APPROVED review by BOT_USER at PR_HEAD_SHA exists.
#     ABSENT        — the reviews list was read AND no such review exists: a
#                     DEFINITE negative (the write silently failed). Fail loud.
#     INDETERMINATE — the reviews API could not be read: fail OPEN (a transient
#                     blip must not turn a genuine approval into a red run — the
#                     same posture as the #1776 authorization preflight).
#   A short retry absorbs read-your-writes eventual consistency before concluding
#   ABSENT.
verify_approval_landed() {
  local pr_url="$1" owner_repo pr_num reviews rc
  owner_repo=$(echo "$pr_url" | sed -E 's|.*/([^/]+)/([^/]+)/pull/.*|\1/\2|')
  pr_num=$(echo "$pr_url" | sed -E 's|.*/([0-9]+)$|\1|')

  local attempt
  for attempt in 1 2 3; do
    rc=0
    # `gh api --paginate` streams one JSON array per page (`[...][...]`); `--slurp`
    # wraps the pages into a single array and `jq 'add'` concatenates them into one
    # flat reviews array, so an approval that landed on a later page is not missed
    # (#1875).
    reviews=$(
      gh api --paginate --slurp "repos/$owner_repo/pulls/$pr_num/reviews" 2>/dev/null |
        jq 'add'
    ) || rc=$?
    if [ "$rc" -eq 0 ] && [[ -n "$reviews" ]]; then
      if approval_review_present "$reviews" "$BOT_USER" "$PR_HEAD_SHA"; then
        echo "PRESENT"; return 0
      fi
      # Read succeeded but the review is not there yet — retry briefly for
      # eventual consistency, then conclude ABSENT.
      [ "$attempt" -lt 3 ] && sleep 2 && continue
      echo "ABSENT"; return 0
    fi
    [ "$attempt" -lt 3 ] && sleep 2
  done
  echo "INDETERMINATE"
}

# read_live_head_sha <pr_url>
#   Echo the PR's current head SHA from the REST API, retrying briefly. Non-zero
#   with no output when it cannot be read; the caller decides what that means.
read_live_head_sha() {
  local pr_url="$1" owner_repo pr_num sha attempt
  owner_repo=$(echo "$pr_url" | sed -E 's|.*/([^/]+)/([^/]+)/pull/.*|\1/\2|')
  pr_num=$(echo "$pr_url" | sed -E 's|.*/([0-9]+)$|\1|')
  for attempt in 1 2 3; do
    sha=$(gh api "repos/$owner_repo/pulls/$pr_num" --jq '.head.sha' 2>/dev/null) || sha=""
    if [[ "$sha" =~ ^[a-f0-9]{40}$ ]]; then
      echo "$sha"; return 0
    fi
    [ "$attempt" -lt 3 ] && sleep 2
  done
  return 1
}

# read_review_by_id <pr_url> <review_id>
#   Echo the review object from GET /pulls/<n>/reviews/<id> as compact JSON,
#   retrying briefly. Non-zero with no output when the review cannot be found
#   (404, no id, or the API stayed unreadable) (#2898).
read_review_by_id() {
  local pr_url="$1" review_id="$2" owner_repo pr_num review attempt
  [[ "$review_id" =~ ^[0-9]+$ ]] || return 1
  owner_repo=$(sed -E 's|.*/([^/]+)/([^/]+)/pull/.*|\1/\2|' <<<"$pr_url")
  pr_num=$(sed -E 's|.*/([0-9]+)$|\1|' <<<"$pr_url")
  [[ -n "$owner_repo" && -n "$pr_num" ]] || return 1
  for attempt in 1 2 3; do
    review=$(gh api "repos/$owner_repo/pulls/$pr_num/reviews/$review_id" 2>/dev/null) || review=""
    if [[ -n "$review" ]] &&
      review=$(jq -ce 'select(type == "object" and .id != null)' <<<"$review" 2>/dev/null); then
      echo "$review"; return 0
    fi
    [ "$attempt" -lt 3 ] && sleep 2
  done
  return 1
}

# submit_commit_bound_approval <pr_url> <body_file> <response_file>
#   Create the APPROVED review through the REST reviews API with commit_id set to
#   the commit the verdict was reached on, so the review attaches to that commit
#   and never to whatever the head has become. The body travels as JSON on stdin,
#   so its size and leading characters cannot be read as gh arguments.
submit_commit_bound_approval() {
  local pr_url="$1" body_file="$2" response_file="$3" owner_repo pr_num
  owner_repo=$(echo "$pr_url" | sed -E 's|.*/([^/]+)/([^/]+)/pull/.*|\1/\2|')
  pr_num=$(echo "$pr_url" | sed -E 's|.*/([0-9]+)$|\1|')
  jq -n --arg sha "$PR_HEAD_SHA" --rawfile body "$body_file" \
    '{event: "APPROVE", commit_id: $sha, body: ($body | rtrimstr("\n"))}' |
    gh api -X POST "repos/$owner_repo/pulls/$pr_num/reviews" --input - >"$response_file"
}

# withdraw_unbound_approval <pr_url> <review_id> <why>
#   Dismiss an approval that read-back found is not bound to the live head, then
#   dequeue the PR if that was its last approval. Returns non-zero when the
#   approval could not be confirmed withdrawn, so the caller fails loud.
withdraw_unbound_approval() {
  local pr_url="$1" review_id="$2" why="$3" owner_repo pr_num rc=0
  owner_repo=$(echo "$pr_url" | sed -E 's|.*/([^/]+)/([^/]+)/pull/.*|\1/\2|')
  pr_num=$(echo "$pr_url" | sed -E 's|.*/([0-9]+)$|\1|')
  if [[ -z "$review_id" ]]; then
    echo "::error::approval on $pr_url could not be withdrawn ($why): the review API returned no review id"
    rc=1
  elif ! gh api -X PUT "repos/$owner_repo/pulls/$pr_num/reviews/$review_id/dismissals" \
    -f message="Automated approval withdrawn: $why" >/dev/null; then
    echo "::error::approval $review_id on $pr_url could not be dismissed ($why) as '$BOT_USER'; a maintainer must dismiss it"
    rc=1
  fi
  mq_dequeue_if_unapproved "$pr_url" || true
  return "$rc"
}

# maybe_post_deferred_partial_evidence <pr_url>
#   Post the partial-evidence announcement (#1596) that the advisory gate DEFERRED
#   into PARTIAL_EVIDENCE_STATE_FILE — but only now, AFTER the approval has been
#   verified to exist (issue #1874 AC3). If the gate did not defer anything, this
#   is a no-op. The gate no longer posts this comment itself precisely so a
#   never-landed approval can never be announced.
maybe_post_deferred_partial_evidence() {
  local pr_url="$1"
  local statefile="${PARTIAL_EVIDENCE_STATE_FILE:-}"
  [[ -n "$statefile" ]] && [[ -s "$statefile" ]] || return 0

  local submitted required reason
  read -r submitted required reason < "$statefile" || return 0
  [[ -n "$submitted" ]] || return 0

  # Compose the marker + gate log helpers, then dedup against existing comments.
  # shellcheck source=lib/advisory-review-gate.sh
  source "$POST_PR_SCRIPT_DIR/lib/advisory-review-gate.sh" 2>/dev/null || true
  # shellcheck source=lib/partial-evidence-marker.sh
  source "$POST_PR_SCRIPT_DIR/lib/partial-evidence-marker.sh"
  local comments_json
  comments_json=$(gh pr view "$pr_url" --json comments 2>/dev/null || echo '{}')
  # Only discard the deferred facts once the marker has actually landed. If the
  # post fails, keep the state file so a later sweep can retry — deleting it here
  # would permanently lose the partial-evidence facts (#1875).
  if maybe_post_partial_evidence_marker "$pr_url" "$PR_HEAD_SHA" "$submitted" "$required" "$reason" "$comments_json"; then
    rm -f "$statefile"
  else
    echo "::warning::partial-evidence marker post failed on ${pr_url} — approval may be uncounted by the miss-rate metric (#1596); retaining $statefile for a later sweep"
  fi
}

# Extract fields from verdict
DECISION=$(jq -r '.decision' "$VERDICT_JSON")
RISK=$(jq -r '.risk' "$VERDICT_JSON")
# The body is model-written: redact it once here (#2830), so every artifact built
# from it (approval review, fix-request, gate blocker) posts the scrubbed text.
# Marker checks below run on the redacted body.
#
# redact_secrets drops everything after a private-key header with no footer, and
# that can include the pr-review-agent marker. A random end line, appended before
# redacting, survives only when nothing was dropped. When it is gone the text was
# cut short (BODY_WITHHELD). The model's own markers are not copied back: they may
# sit inside the dropped text. For an approve verdict the marker is rebuilt from
# the verdict (decision, risk) and this run's head, as #2169 does for its word,
# but only when the model's text held an approval marker for this head;
# the fix-request and escalation posts build their own markers. A note says text
# was withheld, and a cut-short fix-request goes to a human instead (it has lost
# findings dev-lead would never see).
NL=$'\n'
RAW_BODY=$(jq -r '.body // ""' "$VERDICT_JSON")
REDACT_END="redact-end-$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')-$$"
BODY_WITHHELD=false
BODY=$(printf '%s\n%s\n' "$RAW_BODY" "$REDACT_END" | redact_secrets)
if [[ "$BODY" == "$REDACT_END" || "$BODY" == *"$NL$REDACT_END" ]]; then
  BODY=${BODY%"$REDACT_END"}
  while [[ "$BODY" == *"$NL" ]]; do BODY=${BODY%"$NL"}; done
else
  BODY_WITHHELD=true
  echo "::warning::the review text quoted a private-key header with no footer; the text after it is withheld from every post (#2830)"
  # Strip markers from the REDACTED text, never from the raw text: a marker's
  # [^>]* can span a key header, and stripping it first would hide the header
  # from redact_secrets. Redact again, since removing a marker can join the two
  # halves of a token. The strip repeats until nothing changes, and any marker
  # text left after it is defused, so the pieces either side of a stripped marker
  # cannot join into a new one: only the marker rebuilt below can pass the guard.
  BODY=$(printf '%s\n' "$BODY" \
    | sed -zE -e ':a' -e 's/<!-- pr-review-agent v1 sha=[a-f0-9]+[^>]*-->//' -e 'ta' \
              -e 's/pr-review-agent v1 sha=/[marker removed]/g' \
    | redact_secrets)
  # Only when the model's own text holds an approval marker for this head and its
  # FIRST marker names this head (as the approve guard below requires of BODY),
  # so the guard still fails closed on a missing or contradictory marker.
  RAW_APPROVAL_RE="<!-- pr-review-agent v1 sha=${PR_HEAD_SHA}[[:space:]][^>]*decision=approved?([[:space:]][^>]*)?-->"
  RAW_FIRST_SHA=""
  if [[ "$RAW_BODY" =~ pr-review-agent\ v1\ sha=([a-f0-9]+) ]]; then RAW_FIRST_SHA="${BASH_REMATCH[1]}"; fi
  if [[ "$DECISION" == "approve" || "$DECISION" == "approved" ]] && [[ "$RISK" =~ ^[A-Z]+$ ]] \
     && [[ "$RAW_FIRST_SHA" == "$PR_HEAD_SHA" ]] && [[ "$RAW_BODY" =~ $RAW_APPROVAL_RE ]]; then
    BODY="<!-- pr-review-agent v1 sha=${PR_HEAD_SHA} decision=approved risk=${RISK} -->$NL$NL$BODY"
  fi
  BODY="$BODY${NL}${NL}_Part of this review was withheld: it quoted a private-key header with no footer, so the text after the header was removed before posting (#2830)._"
fi
# metadata_only (#1551): the reviewer sets this true when EVERY blocking finding
# is fixable by editing PR metadata alone (body / labels / linked issues) with no
# code change. Absent/false ⇒ current behavior (no digest stamp, commit-only
# re-arm), so an un-flagged or code-change fix-request cannot be re-armed by a
# body edit (AC3).
METADATA_ONLY=$(jq -r '.metadata_only // false' "$VERDICT_JSON")
# carried_forward (#1865): an earlier approval re-issued with no model review.
CARRIED_FORWARD=$(jq -r '.carried_forward // false' "$VERDICT_JSON")
APPROVAL_KIND="approval"
[[ "$CARRIED_FORWARD" != "true" ]] || APPROVAL_KIND="carried-forward approval"

# Tier 4 "adjudicate" (#2495). review-one-pr.sh attaches a structured
# `.adjudication` record when Fable adjudicated a verdict that would have gone to
# a human. The record, never model text, decides two things here:
#   - decision=request_changes posts a fix-request, even where the cascade's own
#     escalate would have gone to a human;
#   - every posted artifact (approval, fix-request, escalation comment) carries
#     the tier-4 note: that tier 4 ran, its model, its decision, whether it
#     overrode the escalation, and the per-SHA marker.
# Absent ⇒ ADJ_NOTE is empty and every path is unchanged.
ADJUDICATION_JSON=$(jq -c '.adjudication // empty | select(type == "object")' "$VERDICT_JSON" 2>/dev/null || true)
ADJ_DECISION=""
ADJ_NOTE=""
if [[ -n "$ADJUDICATION_JSON" ]]; then
  ADJ_DECISION=$(jq -r '.decision // ""' <<<"$ADJUDICATION_JSON" 2>/dev/null || true)
  ADJ_NOTE=$(adjudicate_note "$ADJUDICATION_JSON" "$PR_HEAD_SHA")
fi

# Derive the approval marker word from the verdict, not from model-written text
# (issue #2169). The verdict vocabulary is `approve`, but every marker consumer
# (the #1754 guard below, review-one-pr.sh, carry-forward, the miss-rate metric)
# expects the past tense `decision=approved`. cascade-action.md substituted the
# raw verdict word, so a valid approve verdict failed the guard on formatting
# alone and nothing was posted. Normalize only the present-tense word inside the
# head-SHA v1 marker; a missing or contradictory decision still fails closed.
if [[ "$DECISION" == "approve" ]]; then
  # -z treats the body as one record so a marker wrapped across lines still
  # matches. Detect changes without command substitution stripping newlines: write
  # to temp files and compare via cmp, so a trailing-newline-only difference
  # doesn't falsely trigger a substitution when sed made no actual change (#2169).
  BODY_FILE="$(mktemp)"
  NORMALIZED_FILE="$(mktemp)"
  printf '%s' "$BODY" > "$BODY_FILE"
  sed -E -z \
    "s/(<!-- pr-review-agent v1 sha=${PR_HEAD_SHA}[[:space:]][^>]*decision=)approve([[:space:]]|-->)/\1approved\2/" \
    "$BODY_FILE" > "$NORMALIZED_FILE"
  if ! cmp -s "$BODY_FILE" "$NORMALIZED_FILE"; then
    echo "  approval marker said decision=approve — normalized to decision=approved from the verdict (#2169)"
    BODY="$(cat "$NORMALIZED_FILE")"
  fi
  rm -f "$BODY_FILE" "$NORMALIZED_FILE"
fi

# Marker keying the single human-escalation artifact (issue #1754 AC2). An
# escalation must leave a visible, updatable comment on the PR — not just a
# label. The comment is upserted (created once, then patched in place) so a
# repeated escalation at an unchanged head does not append a fresh copy.
ESCALATION_COMMENT_MARKER='<!-- pr-review-agent human-escalation v1 -->'

# upsert_escalation_comment <pr_url> <body>
# Post the escalation artifact if the marker is not yet present, otherwise edit
# the existing marker-keyed comment in place. Best-effort: an API failure emits a
# ::warning:: (so a silently-dropped artifact is visible) but never aborts the
# escalation — the label + CODEOWNERS request still stand. Returns 0 only when
# the artifact is confirmed written (comment created or patched), 1 otherwise, so
# the caller never reports an escalation that left nothing visible (#1754).
upsert_escalation_comment() {
  local pr_url="$1" body="$2"
  local owner_repo pr_num comments_file existing_id bot_user
  owner_repo=$(echo "$pr_url" | sed -E 's|.*/([^/]+)/([^/]+)/pull/.*|\1/\2|')
  pr_num=$(echo "$pr_url" | sed -E 's|.*/([0-9]+)$|\1|')
  # The escalation artifact is authored by BOT_USER (gh posts as the
  # authenticated account). Selecting the comment to patch requires BOTH the
  # marker AND a matching author: a human (or another bot) who happens to quote
  # the marker must never be selected and PATCHed over (#1754).
  bot_user="${BOT_USER:-donpetry-bot}"

  comments_file=$(mktemp)
  existing_id=""
  if gh api --paginate "repos/$owner_repo/issues/$pr_num/comments" >"$comments_file" 2>/dev/null; then
    existing_id=$(jq -s -r --arg m "$ESCALATION_COMMENT_MARKER" --arg bot "$bot_user" '
      flatten
      | map(select(.body != null and (.body | contains($m)) and ((.user.login // "") == $bot)))
      | (.[0].id // "")
    ' "$comments_file" 2>/dev/null || true)
  else
    echo "::warning::escalation: could not list comments on $pr_url — posting a fresh escalation note"
  fi
  rm -f "$comments_file"

  # The body goes by file, never as an argument: a long comment can exceed the
  # per-argument limit (128 KiB on Linux) while under GitHub's 65,536 characters.
  local body_file
  body_file=$(mktemp)
  printf '%s' "$body" >"$body_file"

  local rc=0
  if [[ -n "${existing_id:-}" ]]; then
    echo "  updating human-escalation comment $existing_id in place"
    if ! jq -Rs '{body: .}' "$body_file" \
         | gh api -X PATCH "repos/$owner_repo/issues/comments/$existing_id" --input - >/dev/null 2>&1; then
      # The in-place update failed — fall back to posting a fresh agent comment
      # so the escalation still leaves a visible artifact rather than only a
      # ::warning:: and a bare label (#1754 AC2).
      echo "::warning::escalation: failed to update human-escalation comment $existing_id on $pr_url — posting a fresh escalation note instead"
      if ! gh pr comment "$pr_url" --body-file "$body_file" >/dev/null 2>&1; then
        echo "::warning::escalation: also failed to post a fresh human-escalation comment on $pr_url — the PR carries only the label"
        rc=1
      fi
    fi
  else
    echo "  posting human-escalation comment"
    if ! gh pr comment "$pr_url" --body-file "$body_file" >/dev/null 2>&1; then
      echo "::warning::escalation: failed to post human-escalation comment on $pr_url — the PR carries only the label"
      rc=1
    fi
  fi
  rm -f "$body_file"
  return "$rc"
}

# mark_prior_agent_items_obsolete <pr_url>
#   Dismiss stale prior agent reviews and collapse prior agent comments,
#   keeping only the globally newest agent review/comment by timestamp.
#   Preserves human reviews unchanged. After successfully posting a new review/comment,
#   identify agent items by the body marker `<!-- pr-review-agent v1 sha=<HEX> -->`.
#   The newest agent item by timestamp (which is the just-posted one) is preserved.
#   Idempotent: prior comments already wrapped in a `<!-- pr-review-agent
#   superseded -->` sentinel are skipped to avoid recursive nesting.
#
#   API failures here do NOT abort the workflow — the new post has already
#   landed. They DO emit ::warning:: annotations so silent stack-up of
#   duplicates becomes visible in the Actions UI rather than degrading
#   unnoticed (e.g., a permissions change on the dismissal endpoint).
mark_prior_agent_items_obsolete() {
  local pr_url="$1"
  local owner_repo pr_num
  owner_repo=$(echo "$pr_url" | sed -E 's|.*/([^/]+)/([^/]+)/pull/.*|\1/\2|')
  pr_num=$(echo "$pr_url" | sed -E 's|.*/([0-9]+)$|\1|')

  # Stage the API responses to disk. Routing the JSON through shell vars
  # (or --argjson) breaks on rare unescaped control chars in user-authored
  # comment bodies — jq sees raw control characters and refuses to parse.
  # Reading from a file with `jq ... <file>` sidesteps this entirely.
  local reviews_file comments_file fetch_err
  reviews_file=$(mktemp)
  comments_file=$(mktemp)
  if ! gh api --paginate "repos/$owner_repo/pulls/$pr_num/reviews" >"$reviews_file" 2>/tmp/agent-cleanup-err.$$; then
    fetch_err=$(cat /tmp/agent-cleanup-err.$$ 2>/dev/null || true)
    rm -f /tmp/agent-cleanup-err.$$ "$reviews_file" "$comments_file"
    echo "::warning::cleanup: failed to list reviews for $pr_url — duplicates may stack until resolved. API said: $fetch_err"
    return 0
  fi
  rm -f /tmp/agent-cleanup-err.$$
  if ! gh api --paginate "repos/$owner_repo/issues/$pr_num/comments" >"$comments_file" 2>/tmp/agent-cleanup-err.$$; then
    fetch_err=$(cat /tmp/agent-cleanup-err.$$ 2>/dev/null || true)
    echo "::warning::cleanup: failed to list comments for $pr_url — stale comments may persist until resolved. API said: $fetch_err"
    echo '[]' > "$comments_file"
  fi
  rm -f /tmp/agent-cleanup-err.$$

  # Compute the timestamp of the just-posted item: the globally-latest agent
  # item across BOTH reviews and comments (whichever category we just posted
  # to). Items at this timestamp are preserved; everything else is stale.
  # An earlier version preserved "newest of each category" separately, which
  # incorrectly left a stale comment in place when the new post was a review
  # (or vice versa).
  local newest_when
  newest_when=$(jq -rn --slurpfile r "$reviews_file" --slurpfile c "$comments_file" '
    (($r[0] // []) | map(select(.body != null and (.body | test("<!-- pr-review-agent v1 sha=[a-f0-9]+"))) | .submitted_at)) +
    (($c[0] // []) | map(select(.body != null and (.body | test("<!-- pr-review-agent v1 sha=[a-f0-9]+"))) | .created_at))
    | max // ""
  ' 2>/dev/null || true)

  # Reviews: dismiss every prior agent review except the just-posted one.
  # State must be APPROVED, COMMENTED, or CHANGES_REQUESTED to be dismissable;
  # DISMISSED ones are already handled, and PENDING ones aren't ours.
  local stale_review_ids
  stale_review_ids=$(jq -r --arg keep "$newest_when" '
    map(select(.body != null and (.body | test("<!-- pr-review-agent v1 sha=[a-f0-9]+"))))
    | map(select(.submitted_at != $keep))
    | .[]
    | select(.state == "APPROVED" or .state == "COMMENTED" or .state == "CHANGES_REQUESTED")
    | .id
  ' "$reviews_file" 2>/dev/null || true)

  local dismiss_err current_state
  if [[ -n "$stale_review_ids" ]]; then
    while IFS= read -r review_id; do
      [[ -z "$review_id" ]] && continue
      # Re-check the review's current state to avoid 422s from race conditions
      # (state may have changed between enumeration and dismissal).
      current_state=$(gh api "repos/$owner_repo/pulls/$pr_num/reviews/$review_id" \
        --jq '.state' 2>/dev/null || echo "UNKNOWN")
      case "$current_state" in
        APPROVED|COMMENTED|CHANGES_REQUESTED)
          echo "  dismissing prior agent review $review_id (superseded by $PR_HEAD_SHA)"
          dismiss_err=$(gh api -X PUT "repos/$owner_repo/pulls/$pr_num/reviews/$review_id/dismissals" \
            -f message="Superseded by automated re-review at $PR_HEAD_SHA." \
            2>&1 >/dev/null) || {
            echo "::warning::cleanup: failed to dismiss prior agent review $review_id on $pr_url — duplicates will stack until resolved. API said: $(echo "$dismiss_err" | head -3 | tr '\n' ' ')"
          }
          ;;
        *)
          echo "  skipping review $review_id (state: $current_state — already dismissed or not dismissable)"
          ;;
      esac
    done <<< "$stale_review_ids"
  fi

  # Comments: edit each prior agent comment to wrap its body in a collapsed
  # <details> block. The sentinel `<!-- pr-review-agent superseded -->`
  # prevents re-wrapping on subsequent runs. Pull just the IDs here and
  # re-fetch each body individually — keeping the body off the shell pipeline
  # avoids the same control-char issue noted on the file-staging block above.
  local stale_comment_ids
  stale_comment_ids=$(jq -r --arg keep "$newest_when" '
    map(select(.body != null and (.body | test("<!-- pr-review-agent v1 sha=[a-f0-9]+"))))
    | map(select(.created_at != $keep))
    | .[]
    | select(.body | test("<!-- pr-review-agent superseded -->") | not)
    | .id
  ' "$comments_file" 2>/dev/null || true)

  local edit_err old_body new_body
  if [[ -n "$stale_comment_ids" ]]; then
    while IFS= read -r cid; do
      [[ -z "$cid" ]] && continue
      echo "  collapsing prior agent comment $cid (superseded by $PR_HEAD_SHA)"
      old_body=$(gh api "repos/$owner_repo/issues/comments/$cid" --jq '.body' 2>/dev/null) || {
        echo "::warning::cleanup: failed to fetch prior agent comment $cid on $pr_url — skipping collapse"
        continue
      }
      new_body=$(printf '<!-- pr-review-agent superseded -->\n<details><summary><em>Superseded by automated re-review at <code>%s</code> — click to expand prior review.</em></summary>\n\n%s\n\n</details>' \
        "$PR_HEAD_SHA" "$old_body")
      edit_err=$(jq -n --arg b "$new_body" '{body: $b}' \
        | gh api -X PATCH "repos/$owner_repo/issues/comments/$cid" --input - 2>&1 >/dev/null) || {
        echo "::warning::cleanup: failed to collapse prior agent comment $cid on $pr_url — stale comment will persist. API said: $(echo "$edit_err" | head -3 | tr '\n' ' ')"
      }
    done <<< "$stale_comment_ids"
  fi

  rm -f "$reviews_file" "$comments_file"
}

# ── needs-human-review label state helpers (#1754) ──────────────────────────
# A dropped label mutation is a correctness bug, not a cosmetic one: a stale
# needs-human-review left after a fix-request keeps review-one-pr.sh on hold
# while this script reports success; a missing label after an escalation lets
# review-one-pr.sh re-engage the cascade even though this branch returned 101.
# So label reads and mutations are retried, and the required state is CONFIRMED
# by a follow-up read before the caller reports success.
LABEL_MAX_ATTEMPTS="${LABEL_MAX_ATTEMPTS:-3}"
LABEL_RETRY_DELAY="${LABEL_RETRY_DELAY:-2}"

# read_hold_label <pr_url> — prints "true"/"false"; returns non-zero if the read
# itself failed (so a failed read is distinguishable from a confirmed absence).
read_hold_label() {
  local pr_url="$1" out
  out=$(gh pr view "$pr_url" --json labels \
    --jq '[.labels[].name] | any(. == "needs-human-review")' 2>/dev/null) || return 1
  [[ -n "$out" ]] || return 1
  printf '%s' "$out"
}

# ensure_hold_label_present <pr_url> — add needs-human-review and CONFIRM it is
# present, retrying read+mutation. Idempotent: an already-present label short-
# circuits with no redundant add (#1754 AC3 — no unlabel/relabel churn). Returns
# 0 once presence is confirmed, non-zero if it cannot be established.
ensure_hold_label_present() {
  local pr_url="$1" attempt present
  for attempt in $(seq 1 "$LABEL_MAX_ATTEMPTS"); do
    present=$(read_hold_label "$pr_url") || present="unknown"
    if [[ "$present" = "true" ]]; then
      [ "$attempt" -eq 1 ] && echo "  needs-human-review already present — leaving label unchanged (idempotent, #1754 AC3)"
      return 0
    fi
    gh pr edit "$pr_url" --add-label needs-human-review >/dev/null 2>&1 || true
    present=$(read_hold_label "$pr_url") || present="unknown"
    [[ "$present" = "true" ]] && return 0
    [ "$attempt" -lt "$LABEL_MAX_ATTEMPTS" ] && sleep "$LABEL_RETRY_DELAY"
  done
  return 1
}

# latest_hold_event <pr_url> — print the LATEST `labeled` event for
# needs-human-review as compact JSON {id, at, actor}. With no output it returns 1 when
# the timeline cannot be read and 2 when it holds no such event.
latest_hold_event() {
  local pr_url="$1" owner_repo pr_num event
  owner_repo=$(echo "$pr_url" | sed -E 's|.*/([^/]+)/([^/]+)/pull/.*|\1/\2|')
  pr_num=$(echo "$pr_url" | sed -E 's|.*/([0-9]+)$|\1|')
  event=$(gh api --paginate "repos/$owner_repo/issues/$pr_num/events?per_page=100" 2>/dev/null \
    | jq -s -c 'flatten
        | map(select(.event == "labeled" and .label.name == "needs-human-review"))
        | last // empty
        | {id, at: .created_at, actor: (.actor.login // "")}' 2>/dev/null) || return 1
  [[ -n "$event" ]] || return 2
  printf '%s' "$event"
}

# hold_event_is_automated <event-json> — exit 0 only when the event's actor is
# automation (a `[bot]` App, BOT_USER, or an AUTOMATION_BOT_LOGINS account). A
# human-set hold is deliberate and re-engagement is human-gated (#926/#1754), so
# a human or missing actor is NOT automated (fail closed: the hold is left alone).
hold_event_is_automated() {
  local actor bot_logins
  actor=$(jq -r '.actor' <<<"$1" 2>/dev/null) || return 1
  [[ -n "$actor" ]] || return 1
  bot_logins="${AUTOMATION_BOT_LOGINS:-donpetry-bot github-actions[bot] repair-pr-approvals} ${BOT_USER:-donpetry-bot}"
  case "$actor" in *"[bot]") return 0 ;; esac
  case " $bot_logins " in *" $actor "*) return 0 ;; esac
  return 1
}

# record_hold_at_decision <pr_url> — remember the hold as it stands when this run's
# verdict arrives, so the cleanup can tell the hold the verdict answers from one set
# later (#3060). The `labeled` event identifies the hold, which avoids comparing the
# runner's clock with GitHub's. A carried-forward approval is issued only on a PR
# just read as not held, so any hold it meets is newer. The event read is retried:
# without it the cleanup cannot tell an old hold from a new one.
HOLD_AT_DECISION="unknown"
HOLD_EVENT_AT_DECISION=""
record_hold_at_decision() {
  local pr_url="$1" attempt boundary ev at
  if [[ "$CARRIED_FORWARD" = "true" ]]; then
    HOLD_AT_DECISION="false"
    return 0
  fi
  # The decision boundary is fixed here and never moves: a retry must not adopt a
  # hold set after it. Subtract clock skew tolerance to account for runner clock
  # potentially being ahead of GitHub's clock.
  boundary=$(date -u -d '2 seconds ago' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || boundary=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  HOLD_AT_DECISION=$(read_hold_label "$pr_url") || HOLD_AT_DECISION="unknown"
  [[ "$HOLD_AT_DECISION" = "false" ]] && return 0
  for attempt in $(seq 1 "$LABEL_MAX_ATTEMPTS"); do
    if ev=$(latest_hold_event "$pr_url"); then
      # Any read may be of a hold set after the boundary: keep it only if it provably
      # predates it (a missing timestamp does not prove it).
      at=$(jq -r '.at // ""' <<<"$ev" 2>/dev/null) || at=""
      if [[ -n "$at" ]] && [[ "$at" < "$boundary" ]]; then
        HOLD_EVENT_AT_DECISION="$ev"
        return 0
      fi
      echo "::warning::hold event on $pr_url was read after the decision boundary and is not shown to predate it (#3060)"
      return 0
    fi
    [[ "$attempt" -lt "$LABEL_MAX_ATTEMPTS" ]] && sleep "$LABEL_RETRY_DELAY"
  done
  return 0
}

# hold_removable <pr_url> — may this run remove the hold now?
#   0 yes: automation set it, before this run's decision, and the live head is still
#     the commit this run reviewed
#   1 no: a person's hold, a newer one, or one belonging to a newer head
#   2 the hold stays because something could not be read: who set it, the live head, or
#     which hold was there at the decision. Reporting success would hide a stale hold (#1754).
CHECKED_HOLD_EVENT=""
# Set once this run attempts to remove the hold; restore_hold_without_approval only
# puts back a label this run tried to remove, never one a person removed.
HOLD_REMOVAL_ATTEMPTED=false
hold_removable() {
  local pr_url="$1" event live_head rc=0
  event=$(latest_hold_event "$pr_url") || rc=$?
  if [[ "$rc" -eq 1 ]]; then
    echo "::warning::could not read who set needs-human-review on $pr_url — leaving the hold in place (#3060)"
    return 2
  fi
  if ! hold_event_is_automated "$event"; then
    echo "  needs-human-review not provably automation-set (human actor or undeterminable provenance) — leaving the hold in place (#926/#1754)"
    return 1
  fi
  if [[ "$HOLD_AT_DECISION" != "false" ]] && [[ -z "$HOLD_EVENT_AT_DECISION" ]]; then
    echo "::warning::could not read which hold $pr_url carried when this run decided — leaving needs-human-review in place (#3060)"
    return 2
  fi
  if [[ "$HOLD_AT_DECISION" = "false" ]] || [[ "$event" != "$HOLD_EVENT_AT_DECISION" ]]; then
    echo "  needs-human-review was not shown to predate this run's decision — leaving the hold in place (#3060)"
    return 1
  fi
  # Last, so as little time as possible passes between this read and the removal.
  if ! live_head=$(read_live_head_sha "$pr_url"); then
    echo "::warning::could not read the current head of $pr_url — leaving needs-human-review in place (#3060)"
    return 2
  fi
  if [[ "$live_head" != "$PR_HEAD_SHA" ]]; then
    echo "  head moved from $PR_HEAD_SHA to $live_head — leaving needs-human-review for the new head's review (#3060)"
    return 1
  fi
  # A person can replace the hold during the head read: look once more, right before
  # the removal. This narrows the race; the label removal itself is not conditional.
  local again arc=0
  again=$(latest_hold_event "$pr_url") || arc=$?
  if [[ "$arc" -ne 0 ]]; then
    echo "::warning::could not re-read who set needs-human-review on $pr_url before removing it — leaving the hold in place (#3060)"
    return 2
  fi
  if [[ "$again" != "$event" ]]; then
    echo "  needs-human-review was set again while the head was read — leaving the hold in place (#3060)"
    return 1
  fi
  CHECKED_HOLD_EVENT="$event"
  return 0
}

# hold_unchanged_since_check <pr_url> — after a removal, the latest hold event must
# still be the one hold_removable checked; otherwise a newer hold may have been removed.
hold_unchanged_since_check() {
  local now rc=0
  now=$(latest_hold_event "$1") || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    echo "::error::could not read the hold history of $1 after removing needs-human-review — cannot confirm only this run's hold was removed (#3060)"
    return 1
  fi
  if [[ "$now" != "$CHECKED_HOLD_EVENT" ]]; then
    echo "::error::needs-human-review on $1 was set again around its removal — a newer hold may have been removed; a maintainer must check (#3060)"
    return 1
  fi
}

# clear_automated_hold_label <pr_url> — remove needs-human-review and CONFIRM it is
# gone, retrying read+mutation, but only while hold_removable allows it. That is
# asked again before every attempt, since another run can set the label again between
# them. Returns 0 when the label is absent or is deliberately left in place, non-zero
# when a hold this run should have cleared could not be confirmed removed.
clear_automated_hold_label() {
  local pr_url="$1" attempt present rc removal_attempted=false
  for attempt in $(seq 1 "$LABEL_MAX_ATTEMPTS"); do
    present=$(read_hold_label "$pr_url") || present="unknown"
    if [[ "$present" = "false" ]]; then
      # A timed-out removal can still apply: verify the history before reporting success.
      if [[ "$removal_attempted" = "true" ]]; then
        hold_unchanged_since_check "$pr_url" || return 1
      fi
      return 0
    fi
    rc=0
    hold_removable "$pr_url" || rc=$?
    [[ "$rc" -eq 1 ]] && return 0
    if [[ "$rc" -eq 0 ]]; then
      removal_attempted=true
      # Caller-owned state, set BEFORE the call so a timed-out removal that still
      # takes effect stays restorable by the EXIT trap.
      HOLD_REMOVAL_ATTEMPTED=true
      gh pr edit "$pr_url" --remove-label needs-human-review >/dev/null 2>&1 || true
      present=$(read_hold_label "$pr_url") || present="unknown"
      if [[ "$present" = "false" ]]; then
        hold_unchanged_since_check "$pr_url" || return 1
        return 0
      fi
      # The label is confirmed still there: this removal did nothing, so a later
      # removal by a person must not be read as ours and put back.
      [[ "$present" != "true" ]] || HOLD_REMOVAL_ATTEMPTED=false
    fi
    [ "$attempt" -lt "$LABEL_MAX_ATTEMPTS" ] && sleep "$LABEL_RETRY_DELAY"
  done
  return 1
}

# read_hold_state <pr_url> — print "true", "false" or "unknown" for the hold label,
# retrying a failed read so one API blip does not throw a finished review away.
read_hold_state() {
  local attempt out
  for attempt in $(seq 1 "$LABEL_MAX_ATTEMPTS"); do
    if out=$(read_hold_label "$1") && [[ "$out" = "true" || "$out" = "false" ]]; then
      printf '%s' "$out"
      return 0
    fi
    [[ "$attempt" -lt "$LABEL_MAX_ATTEMPTS" ]] && sleep "$LABEL_RETRY_DELAY"
  done
  printf 'unknown'
}

# approval_may_clear_hold — may this run's approval answer the hold? Only when a
# person mentioned the bot (FORCE_REVIEW), or when review-one-pr.sh found the hold is
# rate-limit-only, which no reviewer decided (#1550). hold_removable still decides
# whether this particular hold can go: a person's hold never does.
approval_may_clear_hold() {
  [[ "$CARRIED_FORWARD" != "true" ]] || return 1
  [[ "${FORCE_REVIEW:-false}" = "true" || "${HOLD_RATE_LIMIT_ONLY:-false}" = "true" ]]
}

# restore_hold_without_approval — EXIT trap, set once this run starts clearing a hold
# for an approval. If the run ends with no standing approval, the PR still waits for a
# person: put the label back.
APPROVAL_STANDS=false
restore_hold_without_approval() {
  local rc=$?
  if [[ "$APPROVAL_STANDS" != "true" ]] && [[ "$HOLD_REMOVAL_ATTEMPTED" = "true" ]] \
     && ! ensure_hold_label_present "$PR_URL"; then
    echo "::error::$PR_URL has no approval from this run, and needs-human-review could not be put back — a maintainer must add it (#3158)"
    rc=1
  fi
  exit "$rc"
}

[[ "$DRY_RUN" = "true" ]] || record_hold_at_decision "$PR_URL"

# Mechanical enforcement of decision gate 4 (#1766). Gate 4 — "No unresolved
# review threads requesting changes" (prompts/shared.md) — was prompt-advisory
# only, and the cascade posted APPROVED on PR #1742 over 15 unresolved threads.
# Here an APPROVE verdict is IMPOSSIBLE while any review thread is unresolved, or
# while the thread set cannot be enumerated (API failure / pagination /
# permissions) — an unknown count must never read as zero. In either case the
# decision is rewritten to escalate BEFORE any approval is posted. This runs at
# the single point both the tier-2 and tier-3 cascade paths funnel through, and
# ahead of the DRY_RUN branch so the downgrade is visible in dry runs too. It is
# the ONE thread check, run immediately before the approve/escalate dispatch (and
# so before the APPROVE review is submitted); there is no second recheck, since
# one placed right after it would narrow no race.
GATE4_DOWNGRADED="false"
if [ "$DECISION" = "approve" ]; then
  # shellcheck source=lib/unresolved-review-thread-gate.sh
  source "$POST_PR_SCRIPT_DIR/lib/unresolved-review-thread-gate.sh"
  URT_SNAPSHOT=$(urtg_fetch_review_threads "$PR_URL")
  URT_RC=0
  check_unresolved_review_threads "$URT_SNAPSHOT" || URT_RC=$?
  if [ "$URT_RC" -eq 1 ]; then
    URT_COUNT=$(printf '%s' "$URT_SNAPSHOT" | jq -r '[ (.reviewThreads // [])[] | select(.isResolved != true) ] | length' 2>/dev/null || echo "One or more")
    echo "    gate4: $URT_COUNT unresolved review thread(s) — downgrading approve → escalate (#1766)"
    DECISION="escalate"
    GATE4_DOWNGRADED="true"
    # Prepend the gate blocker to the original review body so the escalation
    # carries the full review summary and findings, not just the gate note.
    BODY=$(printf -- '- **blocker (decision gate 4)**: %s unresolved review thread(s) request changes and must be resolved before this PR can be approved. Resolve each open thread (or push a commit that addresses it and mark the thread resolved). Resolving threads does not by itself trigger a re-review at the same commit: push a new commit, or mention the review bot by its login (donpetry-bot) to force a re-review. (External contributors: ask a maintainer to mention the bot for you.)\n\n---\n\n%s' "$URT_COUNT" "$BODY")
  elif [ "$URT_RC" -ne 0 ]; then
    echo "    gate4: review threads could not be enumerated (rc=$URT_RC) — failing closed, downgrading approve → escalate (#1766)"
    DECISION="escalate"
    GATE4_DOWNGRADED="true"
    # Prepend the gate blocker to the original review body so the escalation
    # carries the full review summary and findings, not just the gate note.
    BODY=$(printf -- '- **blocker (decision gate 4)**: the PR review-thread state could not be enumerated (API failure, pagination beyond one page, or permissions), so approval is withheld (fail-closed). An unknown thread count must not be treated as zero. Once the thread set is readable, push a new commit or mention the review bot by its login (donpetry-bot) to force a re-review. (External contributors: ask a maintainer to mention the bot for you.) (The same-commit verdict is otherwise a no-op.)\n\n---\n\n%s' "$BODY")
  fi
fi

if [[ "$DRY_RUN" = "true" ]]; then
  echo "=== DRY RUN: Would post review ==="
  echo "Decision: $DECISION"
  echo "Risk: $RISK"
  echo "Body:"
  echo "$BODY"
  if [[ -n "$ADJ_NOTE" ]]; then
    echo "Tier 4:"
    echo "$ADJ_NOTE"
  fi
  exit 0
fi

if [[ "$DECISION" = "skip" ]]; then
  REASON=$(jq -r '.reason // "unspecified"' "$VERDICT_JSON")
  echo "    reviewer returned skip ($REASON) — treating as no-op"
  # The verdict line review-batch.sh reads the skip reason from (#2545).
  jq -cn --arg pr "$PR_URL" --arg sha "$PR_HEAD_SHA" --arg reason "$REASON" \
    '{pr:$pr, sha:$sha, decision:"skip", reason:$reason}'
  exit 100
fi
if [[ "$DECISION" != "approve" ]] && [[ "$DECISION" != "escalate" ]]; then
  echo "ERROR: invalid decision '$DECISION'"
  exit 1
fi

# Post the review/comment based on decision
if [[ "$DECISION" = "approve" ]]; then
  # Fail closed on an empty or marker-less body (issue #1754 AC4). A review with
  # `body=0chars`, or one lacking the `<!-- pr-review-agent v1 sha=… -->` marker,
  # is discarded on the next cycle ("prior review body missing valid marker") —
  # the PR looks unreviewed while the run claims success. Either the review
  # carries its marker AND a body, or it is not submitted.
  if [[ -z "${BODY//[[:space:]]/}" ]] || [[ "$BODY" != *"pr-review-agent v1 sha="* ]]; then
    echo "::error::approve verdict has an empty or marker-less body — refusing to submit a bodyless review (fail closed, #1754 AC4)"
    exit 1
  fi

  # Verify the SHA in the approval marker matches the current PR_HEAD_SHA
  if [[ "$BODY" =~ pr-review-agent\ v1\ sha=([a-f0-9]+) ]]; then
    MARKER_SHA="${BASH_REMATCH[1]}"
  else
    MARKER_SHA=""
  fi
  if [[ -z "$MARKER_SHA" ]] || [[ "$MARKER_SHA" != "$PR_HEAD_SHA" ]]; then
    echo "::error::approve verdict marker SHA ($MARKER_SHA) does not match PR_HEAD_SHA ($PR_HEAD_SHA) — refusing to submit (fail closed)"
    exit 1
  fi

  # Require one COMPLETE approval marker for PR_HEAD_SHA — sha= and
  # decision=approved in the SAME marker comment (issue #1754). An approval
  # marker is `<!-- pr-review-agent v1 sha=<SHA> decision=approved risk=... -->`
  # (sha and decision together), whereas a fix-request keeps them in SEPARATE
  # markers (`… sha=<SHA> --> <!-- decision=fix-requested …>`). Matching sha and
  # decision within one marker (no `>` between them) therefore accepts only a
  # genuine approval and rejects a current-SHA fix-request or a decision-less
  # body from reaching `gh pr review --approve`.
  approval_pattern="<!-- pr-review-agent v1 sha=${PR_HEAD_SHA}[[:space:]][^>]*decision=approved[^>]*-->"
  if ! [[ "$BODY" =~ $approval_pattern ]]; then
    echo "::error::approve verdict body lacks a complete approval marker (sha=$PR_HEAD_SHA with decision=approved in one marker) — refusing to submit (fail closed, #1754)"
    exit 1
  fi

  # The verdict is only about PR_HEAD_SHA. Re-read the head right before posting:
  # a commit pushed during the review gets its own review, so this one is a no-op.
  # An unreadable head fails closed, since nothing has been posted yet.
  if ! LIVE_HEAD=$(read_live_head_sha "$PR_URL"); then
    echo "::error::could not read the current head of $PR_URL — refusing to submit an approval it cannot compare against $PR_HEAD_SHA (fail closed)"
    exit 1
  fi
  if [[ "$LIVE_HEAD" != "$PR_HEAD_SHA" ]]; then
    echo "::warning::$PR_URL head moved from $PR_HEAD_SHA to $LIVE_HEAD during the review — not approving; the new head gets its own review (exit 100)"
    exit 100
  fi

  # No approval is submitted while the PR carries needs-human-review (#3060, #3158):
  # auto-merge would act on it at once. A hold this run may answer is cleared, and
  # confirmed gone, first. An unreadable label fails closed.
  HOLD_STATE=$(read_hold_state "$PR_URL")
  if [[ "$HOLD_STATE" = "true" ]] && approval_may_clear_hold; then
    trap restore_hold_without_approval EXIT
    if ! clear_automated_hold_label "$PR_URL"; then
      echo "::error::approve: could not confirm needs-human-review removed from $PR_URL — not submitting the approval (#1754, #3158)"
      exit 1
    fi
    HOLD_STATE=$(read_hold_state "$PR_URL")
  fi
  if [[ "$HOLD_STATE" != "false" ]]; then
    HOLD_WHY="it carries needs-human-review" HOLD_REASON="human-escalated"
    if [[ "$HOLD_STATE" != "true" ]]; then
      HOLD_WHY="its labels could not be read, so needs-human-review cannot be ruled out" HOLD_REASON="labels-unreadable"
    fi
    echo "::warning::$PR_URL: $HOLD_WHY — not submitting the $APPROVAL_KIND (exit 100) (#3060, #3158)"
    # The verdict line review-batch.sh reads the skip reason from (#2545).
    jq -cn --arg pr "$PR_URL" --arg sha "$PR_HEAD_SHA" --arg reason "$HOLD_REASON" \
      '{pr:$pr, sha:$sha, decision:"skip", reason:$reason}'
    exit 100
  fi

  # Tier 4 (#2495): record that adjudication produced this approval. Appended
  # after the marker checks above, so it cannot affect them.
  if [[ -n "$ADJ_NOTE" ]]; then
    BODY="$BODY"$'\n\n'"$ADJ_NOTE"
  fi

  # Post an APPROVED review
  BODY_FILE="/tmp/pr-review-body-$$.txt"
  echo "$BODY" > "$BODY_FILE"

  echo "Posting APPROVED review..."
  REVIEW_ERR_FILE="/tmp/pr-review-err-$$.txt"
  REVIEW_RESPONSE_FILE="/tmp/pr-review-response-$$.json"
  review_err=""
  # Use an explicit else branch (no `!`) so `rc=$?` captures the REAL exit code.
  # With `if ! gh …; then rc=$?` the `!` inverts the status, so the failure branch
  # always saw rc=0 and the #1874 diagnostic misreported a success.
  if submit_commit_bound_approval "$PR_URL" "$BODY_FILE" "$REVIEW_RESPONSE_FILE" 2>"$REVIEW_ERR_FILE"; then
    REVIEW_ID=$(jq -r '.id // empty' "$REVIEW_RESPONSE_FILE" 2>/dev/null || true)
    POSTED_COMMIT=$(jq -r '.commit_id // empty' "$REVIEW_RESPONSE_FILE" 2>/dev/null || true)
    rm -f "$BODY_FILE" "$REVIEW_ERR_FILE" "$REVIEW_RESPONSE_FILE"
  else
    rc=$?
    # `gh api` prints the error response body on stdout and a short summary on
    # stderr, so the reason can be in either.
    review_err=$(cat "$REVIEW_ERR_FILE" "$REVIEW_RESPONSE_FILE" 2>/dev/null || true)
    cat "$REVIEW_ERR_FILE" >&2 2>/dev/null || true
    rm -f "$BODY_FILE" "$REVIEW_ERR_FILE" "$REVIEW_RESPONSE_FILE"
    # Self-approval is a permanent, PR-specific constraint — never the runner's
    # fault and never recoverable on retry. Exit 100 (no-op sentinel) so the
    # workflow loop skips this PR without aborting the rest of the session.
    # See issue #96: a single self-authored PR at the top of the queue
    # previously starved every batch.
    if [[ "$review_err" =~ [Cc]an\ not\ approve\ your\ own\ pull\ request ]]; then
      echo "::warning::Cannot self-approve $PR_URL — skipping (exit 100)"
      exit 100
    fi
    # A force-push between the re-read and the write can make the API refuse the
    # commit_id. That is the same no-op as a head that moved before the re-read.
    LIVE_HEAD=$(read_live_head_sha "$PR_URL" || true)
    if [[ -n "$LIVE_HEAD" ]] && [[ "$LIVE_HEAD" != "$PR_HEAD_SHA" ]]; then
      echo "::warning::$PR_URL head moved from $PR_HEAD_SHA to $LIVE_HEAD while the approval was being submitted — no approval created; the new head gets its own review (exit 100)"
      exit 100
    fi
    # The approval write FAILED (issue #1874). Fail loud and name every fact a
    # human needs — the PR, the account we acted as, the credential secret, and
    # the raw API error — then exit non-zero. Never treat a failed write as
    # success: doing so is exactly how a PR stranded behind an approval that
    # existed only in a comment (PRs #1788/#1858/#1860).
    echo "::error::pr-review approval WRITE FAILED on $PR_URL as '$BOT_USER' (credential $POSTING_CREDENTIAL): the reviews API call exited $rc and created NO review object. API said: $(echo "$review_err" | head -3 | tr '\n' ' '). The PR is stranded at REVIEW_REQUIRED — do NOT announce an approval that did not land (#1874)."
    exit 1
  fi

  # A hold set between the pre-submit read and the write must not stand beside the
  # approval: read it again and withdraw the approval if present or unreadable. This
  # narrows the window; the review write takes no label condition.
  if [[ "$(read_hold_state "$PR_URL")" != "false" ]]; then
    echo "::warning::$PR_URL carries needs-human-review (or its labels could not be read) after the $APPROVAL_KIND was posted — withdrawing it (exit 100) (#3060, #3158)"
    withdraw_unbound_approval "$PR_URL" "$REVIEW_ID" "needs-human-review present, or labels unreadable, after the $APPROVAL_KIND was posted" || exit 1
    exit 100
  fi

  # A write can succeed and still not leave a usable approval, so check the
  # post-condition by reading the review and the head back (#1874). Any approval
  # that is not on the live head is withdrawn rather than left standing.
  if [[ "$POSTED_COMMIT" != "$PR_HEAD_SHA" ]]; then
    echo "::error::the reviews API attached the approval on $PR_URL to '${POSTED_COMMIT:-unknown}', not the reviewed commit $PR_HEAD_SHA — withdrawing it"
    withdraw_unbound_approval "$PR_URL" "$REVIEW_ID" "not attached to the reviewed commit $PR_HEAD_SHA" || true
    exit 1
  fi
  LIVE_HEAD=$(read_live_head_sha "$PR_URL" || true)
  if [[ -n "$LIVE_HEAD" ]] && [[ "$LIVE_HEAD" != "$PR_HEAD_SHA" ]]; then
    echo "::warning::$PR_URL head moved from $PR_HEAD_SHA to $LIVE_HEAD as the approval landed — withdrawing it; the new head gets its own review"
    withdraw_unbound_approval "$PR_URL" "$REVIEW_ID" "the head moved to $LIVE_HEAD after commit $PR_HEAD_SHA was reviewed" || exit 1
    exit 100
  fi
  APPROVAL_STATE=$(verify_approval_landed "$PR_URL")
  APPROVAL_VERIFIED=false
  case "$APPROVAL_STATE" in
    PRESENT)
      APPROVAL_VERIFIED=true # verified — the review object exists at head
      ;;
    ABSENT)
      # Before failing, look the review up by id and re-read the head (#2898). A
      # push that lands during the write can leave the post-write head read stale
      # while GitHub already lists the review against the new head; that is the
      # same head-moved no-op as the checks above, not a missing review.
      REVIEW_BY_ID=$(read_review_by_id "$PR_URL" "$REVIEW_ID" || true)
      LIVE_HEAD=$(read_live_head_sha "$PR_URL" || true)
      FOUND_STATE="" FOUND_COMMIT="" FOUND_USER=""
      if [[ -n "$REVIEW_BY_ID" ]]; then
        FOUND_STATE=$(jq -r '.state // "unknown"' <<<"$REVIEW_BY_ID")
        FOUND_COMMIT=$(jq -r '.commit_id // empty' <<<"$REVIEW_BY_ID")
        FOUND_USER=$(jq -r '.user.login // empty' <<<"$REVIEW_BY_ID")
      fi
      # The head-moved check does not depend on the by-id read succeeding.
      MOVED_TO=""
      if [[ -n "$LIVE_HEAD" ]] && [[ "$LIVE_HEAD" != "$PR_HEAD_SHA" ]]; then
        MOVED_TO="$LIVE_HEAD"
      elif [[ -n "$FOUND_COMMIT" ]] && [[ "$FOUND_COMMIT" != "$PR_HEAD_SHA" ]]; then
        MOVED_TO="$FOUND_COMMIT"
      fi
      if [[ -n "$MOVED_TO" ]]; then
        echo "::warning::$PR_URL head moved from $PR_HEAD_SHA to $MOVED_TO as the approval landed — withdrawing it; the new head gets its own review"
        withdraw_unbound_approval "$PR_URL" "$REVIEW_ID" "the head moved to $MOVED_TO after commit $PR_HEAD_SHA was reviewed" || exit 1
        exit 100
      fi
      if [[ -n "$REVIEW_BY_ID" ]]; then
        if [[ "$FOUND_STATE" = "APPROVED" ]] && [[ "$FOUND_COMMIT" = "$PR_HEAD_SHA" ]] \
           && [[ -z "$FOUND_USER" || "$FOUND_USER" = "$BOT_USER" ]]; then
          # Only the list read-back lagged; the approval stands at the reviewed head.
          APPROVAL_VERIFIED=true
        else
          echo "::error::pr-review approval WRITE reported success but GET /pulls/.../reviews on $PR_URL contains no APPROVED review by '$BOT_USER' (credential $POSTING_CREDENTIAL) at $PR_HEAD_SHA. Review $REVIEW_ID was found by id with state $FOUND_STATE at commit_id ${FOUND_COMMIT:-unknown}, and the head has not moved. Failing the run rather than announcing an approval that does not stand (#1874, #2898)."
          withdraw_unbound_approval "$PR_URL" "$REVIEW_ID" "read-back found review $REVIEW_ID in state $FOUND_STATE, not an approval at $PR_HEAD_SHA" || true
          exit 1
        fi
      else
        echo "::error::pr-review approval WRITE reported success but NO review object exists on $PR_URL for '$BOT_USER' (credential $POSTING_CREDENTIAL). GET /pulls/.../reviews contains no APPROVED review by that account at $PR_HEAD_SHA, and review ${REVIEW_ID:-<no id>} was not found by id. The PR is stranded at REVIEW_REQUIRED; failing the run rather than announcing a phantom approval (#1874)."
        withdraw_unbound_approval "$PR_URL" "$REVIEW_ID" "read-back found no approval at $PR_HEAD_SHA" || true
        exit 1
      fi
      ;;
    *)
      # INDETERMINATE — the reviews API could not be read. Fail OPEN: a transient
      # blip must not turn a genuine approval into a red run (#1776 posture).
      echo "::warning::could not read back reviews on $PR_URL to confirm the approval landed (transient API error) — proceeding without gating; a later sweep re-verifies (#1874)"
      ;;
  esac

  APPROVAL_STANDS=true

  # Dismiss prior agent reviews / collapse prior agent comments now that the
  # newest review has landed. Best-effort: failures here don't break the run.
  mark_prior_agent_items_obsolete "$PR_URL"

  # The cleanup above dismissed the prior approval. The new one normally stands,
  # so this is a no-op; it dequeues only if no approval stands for the head on the
  # live PR (#2174). Never fails the run.
  mq_dequeue_if_unapproved "$PR_URL" || true

  # Only a VERIFIED-present approval may trigger the deferred partial-evidence
  # announcement (#1874 AC3). On INDETERMINATE we could not confirm the review
  # object exists, so announcing would claim approval evidence that was never
  # verified — leave the deferred state intact for a later sweep to re-verify (#1875).
  if [[ "$APPROVAL_VERIFIED" = "true" ]]; then
    maybe_post_deferred_partial_evidence "$PR_URL"
  else
    echo "::warning::approval unverified on $PR_URL — NOT posting the deferred partial-evidence announcement; the state file is retained for a later sweep to re-verify (#1874 AC3 / #1875)"
  fi

  # Bring a BEHIND branch up to date, unless its base has a merge queue (or its
  # rules cannot be read): under a queue the update is not needed, and as a push
  # by the approving account it can cost the approval just posted. Best-effort;
  # never fails the run.
  update_behind_branch_after_approval "$PR_URL" "$PR_HEAD_SHA" || true

  echo "Review posted"

elif [[ "$DECISION" = "escalate" ]]; then
  # Post a fix-request when AI delegation applies (delegation on, cycles left, risk
  # not HIGH — adjudicate_escalates_to_human is that rule, shared with
  # review-one-pr.sh), or when tier 4 adjudicated this verdict to request_changes
  # (#2495) and the risk is not HIGH. HIGH never delegates (#2522):
  # adjudicate_guard already turns a HIGH request_changes into escalate, and the
  # risk check here keeps that true for any record that reaches this script.
  # Everything else escalates to a human.
  # Withheld only for unfinished CI (#2945): nothing to fix, so no commit will
  # follow. Record a decision that is not final, once the live checks confirm the
  # reviewer's claim. Classified before the delegation test: a CI-only verdict asks
  # for no fix, so it must not fall to the human hold when delegation is off. An unconfirmed claim stays an ordinary fix-request.
  CI_WITHHELD="false"
  if [[ "$GATE4_DOWNGRADED" != "true" ]] && [[ "$(jq -r '.ci_pending_only // false' "$VERDICT_JSON")" = "true" ]]; then
    # The rollup is the live head's; trust it only while the head is still PR_HEAD_SHA.
    LIVE_ROLLUP=$(gh pr view "$PR_URL" --json statusCheckRollup,headRefOid \
      --jq 'if .headRefOid == "'"$PR_HEAD_SHA"'" then .statusCheckRollup else empty end' 2>/dev/null || true)
    if ci_withheld_claim_valid "$VERDICT_JSON" "$LIVE_ROLLUP" "${CI_GATE_AT:-}" "${CI_PENDING_AT_GATE_JSON:-[]}"; then
      CI_WITHHELD="true"
    else
      echo "::warning::the review says approval is withheld only for unfinished CI, but the verdict or the live checks on $PR_URL do not confirm it — decision will be made by the standard delegation rules (#2945)"
    fi
  fi
  # A fix-request whose text was cut short by redaction has lost findings that
  # dev-lead would then never see, so it goes to a human instead (#2830).
  if [[ "$BODY_WITHHELD" = "true" ]]; then
    echo "::warning::findings were withheld by redaction — escalating $PR_URL to a human instead of posting an incomplete fix-request (#2830)"
  fi
  if [[ "$BODY_WITHHELD" != "true" ]] && {
       [[ "$CI_WITHHELD" = "true" ]] \
       || { [[ "$ADJ_DECISION" == "request_changes" ]] && [[ "$RISK" != "HIGH" ]]; } \
       || ! adjudicate_escalates_to_human "$DECISION" "$RISK"; }; then
    # Post fix-request comment
    COMMENT_FILE="/tmp/pr-comment-$$.txt"
    NEXT_CYCLE=$(( ${REVIEW_CYCLE:-0} + 1 ))
    # Strip any embedded marker from BODY before inserting — the cascade-action body
    # already carries its own marker, and a second copy would cause review-one-pr.sh
    # to count this cycle as 2 (grep -c counts matching lines), prematurely hitting
    # the max-cycle escalation cap.
    BODY_FOR_COMMENT=$(printf '%s' "$BODY" | sed 's/<!-- pr-review-agent v1 sha=[a-f0-9][^>]*-->//g')
    # For a metadata-only fix-request, stamp a metadata digest into the marker so a
    # PR body/label/linked-issue edit (which mints no new commit) re-arms the review
    # (#1551). The re-arm condition stated in the footer must match the marker: a
    # metadata-only marker re-arms on a metadata change too; every other marker
    # re-arms only on a new commit (AC3/AC4).
    META_ATTR=""
    REARM_FOOTER="_The review cascade will automatically re-review after new commits are pushed._"
    if [[ "$METADATA_ONLY" = "true" ]]; then
      # Only stamp `meta=` when the metadata snapshot fetch actually succeeds. A
      # transient `gh pr view` failure that fell back to `{}` would record the
      # digest of EMPTY metadata; the next re-review would compare real metadata
      # against it, spuriously conclude "metadata changed", and launch an
      # unnecessary same-SHA cascade. On fetch failure, omit `meta=` and keep the
      # commit-only footer — the metadata-only deadlock persists (safe, prior
      # behavior) rather than manufacturing false re-arm churn.
      META_SNAPSHOT=$(gh pr view "$PR_URL" --json body,closingIssuesReferences,labels 2>/dev/null || true)
      if [[ -n "$META_SNAPSHOT" ]] && printf '%s' "$META_SNAPSHOT" | jq -e . >/dev/null 2>&1; then
        META_DIGEST=$(compute_pr_metadata_digest "$META_SNAPSHOT")
        META_ATTR=" meta=$META_DIGEST"
        REARM_FOOTER="_The review cascade will automatically re-review after new commits are pushed, or after a change to the PR body, labels, or linked issues._"
      else
        echo "::warning::metadata snapshot fetch failed for $PR_URL — stamping a commit-only marker (no meta=)"
      fi
    fi
    if [[ "$CI_WITHHELD" = "true" ]]; then
      cat > "$COMMENT_FILE" <<COMMENT_END
<!-- pr-review-agent v1 sha=$PR_HEAD_SHA --> $(ci_withheld_marker "$RISK" "${CI_RED_AT_GATE_JSON:-[]}")

## Review — waiting for CI (cycle $NEXT_CYCLE/${MAX_REVIEW_CYCLES:-3})

The automated review found nothing to change. It withheld approval only because CI checks had not finished.

$BODY_FOR_COMMENT

_The review cascade will review this same commit again once every check has finished. If a check fails, approval stays withheld until it passes or a new commit is pushed._
COMMENT_END
    else
      cat > "$COMMENT_FILE" <<COMMENT_END
<!-- pr-review-agent v1 sha=$PR_HEAD_SHA --> <!-- decision=fix-requested risk=$RISK$META_ATTR -->

## Review — fix requested (cycle $NEXT_CYCLE/${MAX_REVIEW_CYCLES:-3})

The automated review identified the following issues. Please address each one:

### Findings to fix
$BODY_FOR_COMMENT

### Additional tasks
1. Resolve all unresolved review thread comments from other reviewers
2. Ensure all CI checks pass after your changes
3. Rebase on the target branch if behind
4. Do NOT modify files unrelated to the findings above

$REARM_FOOTER
COMMENT_END
    fi
    if [[ -n "$ADJ_NOTE" ]]; then
      printf '\n%s\n' "$ADJ_NOTE" >> "$COMMENT_FILE"
    fi

    echo "Posting fix-request comment..."
    # The hold is cleared only after the fix request is CONFIRMED posted: a failed
    # comment must not re-enable a held PR with no fix request on it.
    if ! gh pr comment "$PR_URL" --body "$(cat "$COMMENT_FILE")"; then
      rm -f "$COMMENT_FILE"
      echo "::error::fix-request: failed to post the fix-request comment on $PR_URL — leaving needs-human-review untouched and failing so the run is retried (#1754)"
      exit 1
    fi
    rm -f "$COMMENT_FILE"

    # Supersede prior agent reviews/comments now that the newest fix-request
    # has landed. A new fix-request also invalidates any prior approval.
    mark_prior_agent_items_obsolete "$PR_URL"

    # GitHub checks reviews only when a PR joins the merge queue. If the dismissal
    # above withdrew the last approval of a queued PR, remove it from the queue
    # (#2174). Never fails the run.
    mq_dequeue_if_unapproved "$PR_URL" || true

    # A fix-request re-engages the cascade, so clear a prior AUTOMATION-set hold —
    # a PR left carrying needs-human-review while the author works is a stale hold
    # that also exempts it from the stuck-review sweep. A hold a human set
    # deliberately is left alone (provenance check). CONFIRM the removal
    # (retrying reads+mutations): a stale label left behind would keep
    # review-one-pr.sh on hold while this branch reports success (#1754). Fail
    # rather than report a false success so the run is retried.
    if ! clear_automated_hold_label "$PR_URL"; then
      echo "::error::fix-request: could not confirm needs-human-review removed from $PR_URL — failing rather than reporting a false success (#1754)"
      exit 1
    fi
  else
    # Escalate to human via CODEOWNERS — avoid hard-coding a single reviewer.
    echo "Escalating to human review..."

    # Post the gate blocker message if present (e.g., gate 4 downgrade reason) so
    # the author knows why approval was withheld. Keyed on the flag the gate-4
    # block sets when it downgrades, never on text in the (model-written) body.
    if [[ "$GATE4_DOWNGRADED" = "true" ]]; then
      # Re-stamp as an escalation verdict instead of posting markerless: the
      # same-SHA idempotency no-op in review-one-pr.sh keys on a bot marker at
      # head (decision=(approved|escalated)), and a markerless comment lets the
      # next trigger re-run the cascade and post a duplicate blocker at the
      # same SHA. decision=escalated does not match standing-approval/
      # carry-forward/miss-rate scans, which all require decision=approved.
      BODY_WITHOUT_OLD_MARKER=$(printf '%s' "$BODY" | sed 's/<!-- pr-review-agent v1 sha=[a-f0-9][^>]*-->//g')
      BODY_FOR_COMMENT="<!-- pr-review-agent v1 sha=$PR_HEAD_SHA decision=escalated risk=$RISK -->
$BODY_WITHOUT_OLD_MARKER"
      # Fail rather than escalate without the blocker comment: without the newest
      # marker, a prior standing APPROVED review would stay active on a PR that is
      # being held for a human. The run is retried.
      if ! gh pr comment "$PR_URL" --body "$BODY_FOR_COMMENT"; then
        echo "::error::escalation: failed to post the gate blocker comment on $PR_URL — failing so the run is retried and a prior approval is not left standing"
        exit 1
      fi
      # A gate downgrade invalidates any prior agent approval at an earlier SHA.
      # The just-posted escalation carries the newest marker so it is preserved;
      # everything older (notably a stale APPROVED review) is superseded, closing
      # the window where standing-approval/carry-forward could act on it.
      mark_prior_agent_items_obsolete "$PR_URL"
      # If the dismissal withdrew the last approval of a queued PR, remove it from
      # the merge queue (#2174). Never fails the run.
      mq_dequeue_if_unapproved "$PR_URL" || true
    fi
    # AC3 (#1754): add the hold label only when it is absent, and CONFIRM it is
    # present before returning 101. Re-escalating an already-held PR must not
    # unlabel-then-relabel (four toggles in one day on an unchanged PR was the
    # reported symptom) — ensure_hold_label_present short-circuits on an
    # already-present label with no mutation. A failed add must not be reported
    # as an escalation: without the label, review-one-pr.sh re-engages the
    # cascade on the next sweep even though this branch returned 101.
    if ! ensure_hold_label_present "$PR_URL"; then
      echo "::error::escalation: could not confirm needs-human-review present on $PR_URL after $LABEL_MAX_ATTEMPTS attempts — failing so the escalation is retried rather than under-reported (#1754)"
      exit 1
    fi

    # AC2 (#1754): leave a visible artifact, not just a label. Upsert a single
    # marker-keyed comment stating the escalation, the cycle it happened at, why,
    # and what the findings are (#3224). Updated in place on re-escalation so it
    # never becomes sweep noise.
    escalation_findings "$VERDICT_JSON"
    ESC_SUMMARY=$(escalation_summary "$VERDICT_JSON")
    # Stamp a fresh reset timestamp on every (re-)escalation. The comment is
    # PATCHed in place, so its createdAt is frozen at the FIRST escalation; a
    # later in-place re-escalation would otherwise keep the original reset time
    # and let fix requests from before the re-escalation count toward the next
    # cycle cap (#1754). compute_review_cycle prefers this embedded `reset=<ts>`
    # over the comment's createdAt, so re-escalation resets the budget. Regenerated
    # here (not derived from the API) because gh's issue-comment view exposes no
    # updatedAt field.
    ESC_RESET_TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    # Tier 4 (#2495): state that adjudication ran and confirmed (or could not
    # replace) this escalation. Empty when tier 4 did not run.
    ESC_ADJ_SECTION=""
    if [[ -n "$ADJ_NOTE" ]]; then
      ESC_ADJ_SECTION=$'\n\n'"$ADJ_NOTE"
    fi
    if [[ "$BODY_WITHHELD" = "true" ]]; then
      ESC_ADJ_SECTION="$ESC_ADJ_SECTION"$'\n\n'"**Findings withheld:** the review quoted a private-key header with no footer, so its text after the header was removed before posting and no fix-request was sent (#2830). A human must read the findings from the reviewer's verdict in the run, not from this PR${ESCALATION_FINDINGS:+$([[ "$ESCALATION_WITHHELD" == "true" ]] || echo ": the list above may be incomplete")}."
    fi
    # esc_compose <findings section> — the comment, with that section in the findings' place.
    esc_compose() {
      local findings="$1"
      cat <<ESC_END
$ESCALATION_COMMENT_MARKER
<!-- pr-review-agent human-escalation reset=$ESC_RESET_TS -->
## Automated review — escalated to human

The automated review cascade escalated this PR to a human reviewer at review cycle ${REVIEW_CYCLE:-0}/${MAX_REVIEW_CYCLES:-3} (risk: $RISK, reviewed commit \`$PR_HEAD_SHA\`).

Why: the cascade could neither approve the PR nor auto-request fixes, so it requested human review via CODEOWNERS and set the \`needs-human-review\` label. A human should review the PR, or remove the \`needs-human-review\` label to re-engage the automated cascade.${ESC_SUMMARY:+

**Reviewer summary:** $ESC_SUMMARY}${findings:+

$findings}$ESC_ADJ_SECTION

_This note is updated in place on re-escalation; it is not re-posted._
ESC_END
    }
    ESC_BODY=$(esc_compose "$ESCALATION_FINDINGS")
    # One final limit on the whole comment (GitHub's is 65536 characters): over 65000, the findings
    # list is left out and one line says so. The markers and the last line stay (#3224).
    # Counted in characters through jq, so the shell's locale (LC_ALL=C counts bytes) cannot change it.
    ESC_BODY_CHARS=$(printf '%s' "$ESC_BODY" | jq -Rrs 'length')
    if [[ "$ESC_BODY_CHARS" -gt "${ESCALATION_COMMENT_MAX_CHARS:-65000}" ]]; then
      # The summary's credit line names the findings the list does not credit; with no list, it names all.
      # shellcheck disable=SC2034  # read by escalation_summary, sourced
      ESCALATION_LISTED="[]"
      ESC_SUMMARY=$(escalation_summary "$VERDICT_JSON")
      ESC_BODY=$(esc_compose "### Findings"$'\n\n'"_The findings list is left out of this comment: the comment would be too long for GitHub. A human must read the findings from the reviewer's verdict in the run._")
    fi
    ESC_ARTIFACT_OK=true
    upsert_escalation_comment "$PR_URL" "$ESC_BODY" || ESC_ARTIFACT_OK=false

    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    bash "$SCRIPT_DIR/request-codeowners-review.sh" "$PR_URL" || true

    # Only report an escalation when its visible artifact is confirmed. A bare
    # label with no comment leaves nothing for compute_review_cycle to reset on,
    # so downgrade to the no-op 100 rather than overstate the escalated count.
    if [[ "$ESC_ARTIFACT_OK" != "true" ]]; then
      echo "::error::escalation: no human-escalation comment could be confirmed on $PR_URL (label + CODEOWNERS request only) — exiting 100 (no-op) so the escalated count is not overstated (#1754)"
      exit 100
    fi

    # Escalation has its own exit status (issue #1754 AC1): distinct from 0
    # (review posted) and 100 (no-op). review-one-pr.sh propagates it and
    # review-batch.sh counts it as `escalated`, never as a posted review.
    echo "Escalated to human review"
    exit 101
  fi
fi

echo "Review action completed"

