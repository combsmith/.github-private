#!/usr/bin/env bash
# checkpoint-resume.sh — decide whether a re-dispatched issue may resume from the
# branch an earlier, timed-out pass saved, and apply that work (#1706, #1784, #1785).
#
# checkpoint_push_partial_work (dev-lead-fix-issue.sh, #1660) saves a timed-out
# pass as `dev-lead/issue-<N>-<YYYYMMDD-HHMM>` whose tip commit starts with
# CHECKPOINT_COMMIT_PREFIX. That is the only marker; nothing here adds another.
#
# A wrong resume is worse than a clean start: it can produce a PR that looks
# complete and is not. So every doubtful case, including any fact that cannot be
# read, is a clean start with a stated reason.
#
# Sourced library: no `set -euo pipefail` (it would change the caller's options).
# Needs git-push-guard.sh (_commit_is_dev_lead, _push_guard_ledger_fetch) and
# git-history.sh (git_history_deepen). Reads ISSUE_NUMBER, REPO and
# CHECKPOINT_COMMIT_PREFIX from the caller.

# Oldest checkpoint that is resumed, in days (AC5 of #1706).
CHECKPOINT_MAX_AGE_DAYS="${CHECKPOINT_MAX_AGE_DAYS:-7}"

# The issue body is read shortly before the branch is named, so an edit this many
# seconds before the branch's own timestamp still counts as "after the read".
CHECKPOINT_BODY_READ_MARGIN_SEC=300

# Set by find_checkpoint / resume_checkpoint for the caller's notice and prompt.
CHECKPOINT_BRANCH=""
CHECKPOINT_SHA=""
CHECKPOINT_VERDICT=""
CHECKPOINT_REASON=""

# evaluate_checkpoint <sanity> <now> <saved_at> <max_age_days> <started_at> <body_edited_at> <merge>
# The policy, as a pure function over facts the caller gathered:
#   sanity          `ok`, or what is structurally wrong with the checkpoint
#   now, saved_at   epoch seconds: now, and the checkpoint commit
#   max_age_days    the age limit
#   started_at      epoch seconds the saved pass started (its branch name)
#   body_edited_at  epoch seconds of the last issue-body edit; 0 = never edited
#   merge           `clean`, `conflict` or `empty`: the checkpoint merged into the
#                   branch this run starts from
# Echoes `<verdict>\t<reason>`; verdict is safe | unsafe | skipped | error. Any
# missing or malformed fact is `error`. Only `safe` may be resumed.
evaluate_checkpoint() {
  local sanity="${1:-}" now="${2:-}" saved_at="${3:-}" max_age_days="${4:-}"
  local started_at="${5:-}" body_edited_at="${6:-}" merge="${7:-}"

  if [[ -z "$sanity" ]]; then
    printf 'error\tthe checkpoint could not be checked\n'; return 0
  fi
  if [[ "$sanity" != ok ]]; then
    printf 'unsafe\tfailed structural sanity check: %s\n' "$sanity"; return 0
  fi
  if [[ ! "$max_age_days" =~ ^[0-9]{1,5}$ ]]; then
    printf 'error\tCHECKPOINT_MAX_AGE_DAYS is not a whole number of days\n'; return 0
  fi
  if [[ ! "$now" =~ ^[0-9]+$ ]] || [[ ! "$saved_at" =~ ^[0-9]+$ ]]; then
    printf 'error\tthe age of the checkpoint could not be read\n'; return 0
  fi
  local age=$(( now - saved_at ))
  if (( age > 10#$max_age_days * 86400 )); then
    printf 'skipped\tcheckpoint is %s old (limit %s days)\n' "$(checkpoint_humanize_age "$age")" "$max_age_days"
    return 0
  fi
  if [[ ! "$started_at" =~ ^[0-9]+$ ]] || [[ ! "$body_edited_at" =~ ^[0-9]+$ ]]; then
    printf 'error\tcould not tell whether the issue body changed since the checkpoint\n'; return 0
  fi
  if (( body_edited_at > started_at - CHECKPOINT_BODY_READ_MARGIN_SEC )); then
    printf 'unsafe\tthe issue body was edited after the saved pass read it\n'; return 0
  fi
  case "$merge" in
    clean)    printf 'safe\tit merges cleanly and the issue body is unchanged\n' ;;
    conflict) printf 'unsafe\tbase diverged: the checkpoint conflicts with the current target branch\n' ;;
    empty)    printf 'skipped\tthe target branch already has everything in the checkpoint\n' ;;
    *)        printf 'error\tcould not test-merge the checkpoint into the target branch\n' ;;
  esac
}

# checkpoint_humanize_age <seconds> — e.g. `9 days`, `5 hours`.
checkpoint_humanize_age() {
  local s="${1:-0}"
  if (( s >= 172800 )); then printf '%d days' $(( s / 86400 ))
  else printf '%d hours' $(( s / 3600 )); fi
}

# _checkpoint_epoch <ISO date> — epoch seconds, or non-zero.
_checkpoint_epoch() {
  [[ -n "${1:-}" ]] || return 1
  date -u -d "$1" +%s 2>/dev/null
}

# find_checkpoint — look at the newest branch dev-lead made for this issue.
#   0  it holds a checkpoint: CHECKPOINT_BRANCH and CHECKPOINT_SHA are set
#   1  there is no checkpoint (no branch, or an ordinary one): say nothing
#   2  could not tell; CHECKPOINT_REASON says what failed
# Only the newest branch counts: an older one was superseded by a later pass.
find_checkpoint() {
  CHECKPOINT_BRANCH="" CHECKPOINT_SHA="" CHECKPOINT_REASON=""
  local refs ref
  if ! refs=$(git ls-remote --heads origin "refs/heads/dev-lead/issue-${ISSUE_NUMBER}-*" 2>/dev/null); then
    CHECKPOINT_REASON="could not list the branches on the remote"
    return 2
  fi
  # The name ends in a fixed-width UTC timestamp, so a text sort is a time sort.
  ref=$(awk '{print $2}' <<<"$refs" | sed 's#^refs/heads/##' \
    | { grep -E "^dev-lead/issue-${ISSUE_NUMBER}-[0-9]{8}-[0-9]{4}$" || true; } | sort | tail -n 1)
  [[ -n "$ref" ]] || return 1

  CHECKPOINT_BRANCH="$ref"
  git_history_deepen "${BASE_REF:-main}"
  if ! git fetch --quiet origin "+refs/heads/${ref}:refs/remotes/origin/${ref}" 2>/dev/null \
    || ! CHECKPOINT_SHA=$(git rev-parse --verify --quiet "refs/remotes/origin/${ref}^{commit}"); then
    CHECKPOINT_REASON="could not fetch the branch"
    return 2
  fi
  local subjects
  if ! subjects=$(git log --format=%s "HEAD..${CHECKPOINT_SHA}" 2>/dev/null); then
    CHECKPOINT_REASON="could not read the commits on the branch"
    return 2
  fi
  # No marker anywhere on it: an ordinary branch, e.g. one whose PR was closed.
  [[ "$subjects" == *"$CHECKPOINT_COMMIT_PREFIX"* ]] || return 1
  return 0
}

# _checkpoint_sanity — echo `ok`, or what is wrong. Echoes nothing when a fact
# could not be read (evaluate_checkpoint then reports `error`).
_checkpoint_sanity() {
  local subject prs comments saved_at superseded
  subject=$(git show -s --format=%s "$CHECKPOINT_SHA" 2>/dev/null) || return 0
  if [[ "$subject" != "$CHECKPOINT_COMMIT_PREFIX"* ]]; then
    echo "commits were added on top of the checkpoint commit"; return 0
  fi
  # Anyone with push access can choose a branch name and a message. Resume only
  # what dev-lead's own records vouch for (#2313).
  _push_guard_ledger_fetch origin || true
  if ! _commit_is_dev_lead "$CHECKPOINT_SHA"; then
    echo "the checkpoint commit is not recorded as dev-lead's own"; return 0
  fi
  if ! git merge-base HEAD "$CHECKPOINT_SHA" >/dev/null 2>&1; then
    echo "it shares no history with the target branch"; return 0
  fi
  # -f encodes the values, and the ref is compared again here on every page: GitHub
  # has been seen to ignore an unencoded `head` filter and return every PR.
  prs=$(gh api --paginate -X GET "repos/${REPO}/pulls" -f state=all -f per_page=100 \
    -f head="${REPO%%/*}:${CHECKPOINT_BRANCH}" \
    --jq ".[] | select(.head.ref == \"${CHECKPOINT_BRANCH}\") | .number" 2>/dev/null) || return 0
  if [[ -n "$prs" ]]; then
    echo "a pull request was already opened from it"; return 0
  fi
  # A later pass that finished replaced this work, even if its own branch is gone.
  saved_at=$(git show -s --format=%ct "$CHECKPOINT_SHA" 2>/dev/null) || return 0
  comments=$(gh api --paginate "repos/${REPO}/issues/${ISSUE_NUMBER}/comments?per_page=100" 2>/dev/null) || return 0
  superseded=$(jq -s --arg m "<!-- dev-lead-issue ${ISSUE_NUMBER} status=completed" --argjson t "$saved_at" '
    [ .[][] | select((.body // "") | contains($m)) | select((.created_at | fromdateiso8601) > $t) ] | length
  ' <<<"$comments" 2>/dev/null) || return 0
  [[ "$superseded" =~ ^[0-9]+$ ]] || return 0
  if (( superseded > 0 )); then
    echo "a later pass already completed and replaced it"; return 0
  fi
  echo ok
}

# _checkpoint_body_edited_at — epoch of the last issue-body edit, 0 = never.
# Echoes nothing when it cannot be read. REST does not expose this (`updated_at`
# moves on every comment and label), so it is a GraphQL read.
_checkpoint_body_edited_at() {
  local out
  # shellcheck disable=SC2016  # GraphQL variables, not shell ones
  out=$(gh api graphql -f owner="${REPO%%/*}" -f name="${REPO#*/}" -F number="$ISSUE_NUMBER" \
    -f query='query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){issue(number:$number){lastEditedAt}}}' \
    2>/dev/null) || return 0
  out=$(jq -r '.data.repository.issue | if type == "object" and has("lastEditedAt") then (.lastEditedAt // "never") else empty end' \
    <<<"$out" 2>/dev/null) || return 0
  if [[ "$out" = never ]]; then echo 0; return 0; fi
  _checkpoint_epoch "$out" || true
}

# _checkpoint_merge_state — `clean`, `conflict`, `empty`, or nothing on an error.
# A trial merge in the object store: it touches neither the index nor the files.
_checkpoint_merge_state() {
  local out rc=0
  out=$(git merge-tree --write-tree --no-messages HEAD "$CHECKPOINT_SHA" 2>/dev/null) || rc=$?
  case "$rc" in
    0) if [[ -z "$out" ]]; then return 0
       elif [[ "$out" = "$(git rev-parse 'HEAD^{tree}')" ]]; then echo empty
       else echo clean; fi ;;
    1) echo conflict ;;
  esac
  return 0
}

# judge_checkpoint — gather the facts for the found checkpoint and set
# CHECKPOINT_VERDICT and CHECKPOINT_REASON.
# shellcheck disable=SC2034  # both are read by dev-lead-fix-issue.sh
judge_checkpoint() {
  local stamp started_at saved_at sanity edited merge verdict
  stamp="${CHECKPOINT_BRANCH: -13}"
  started_at=$(_checkpoint_epoch "${stamp:0:8} ${stamp:9:2}:${stamp:11:2}") || started_at=""
  saved_at=$(git show -s --format=%ct "$CHECKPOINT_SHA" 2>/dev/null) || saved_at=""
  sanity=$(_checkpoint_sanity) || sanity=""
  edited=$(_checkpoint_body_edited_at) || edited=""
  merge=$(_checkpoint_merge_state) || merge=""
  verdict=$(evaluate_checkpoint "$sanity" "$(date -u +%s)" "$saved_at" "$CHECKPOINT_MAX_AGE_DAYS" \
    "$started_at" "$edited" "$merge")
  CHECKPOINT_VERDICT="${verdict%%$'\t'*}"
  CHECKPOINT_REASON="${verdict#*$'\t'}"
}

# apply_checkpoint — put the checkpoint's changes on the current branch as
# UNCOMMITTED changes (a squash merge). The INCOMPLETE commit itself never
# reaches the new branch, so it can never land in a PR, and the pass goes through
# the same lint, commit, net-diff and PR steps as any other. The branch must be
# clean of staged changes. On failure the branch is put back and rc is 1.
apply_checkpoint() {
  if git merge --squash --quiet "$CHECKPOINT_SHA" >/dev/null 2>&1; then
    return 0
  fi
  git reset --quiet --merge >/dev/null 2>&1 || true
  return 1
}
