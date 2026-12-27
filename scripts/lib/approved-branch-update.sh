#!/usr/bin/env bash
# approved-branch-update.sh — bring an approved, BEHIND PR up to date, unless its
# base has a merge queue.
#
# After it approves, post-pr-review.sh used to call PUT /pulls/<n>/update-branch
# on a PR whose mergeStateStatus is BEHIND, so the strict "require up to date"
# rule could not hold it back. Under a merge queue that update is wrong twice
# over (merge-queue ruling, 2026-12-27):
#   - it is not needed: the queue builds the PR on top of the latest base and
#     runs the required checks there, whether the branch is behind or not;
#   - it can cost the approval just posted: the update is a push to the PR
#     head, made by the account that just approved. The pull_request rule has
#     dismiss_stale_reviews_on_push and require_last_push_approval both true, so
#     the push can dismiss the approval, and the approver's own push leaves its
#     approval unable to satisfy the last-push rule. Either way the PR goes back
#     for another review. (Whether a merge-method update alone dismisses is the
#     open empirical half of docs/initiatives/auto-rebase-approval-survival-spike.md.)
# So the update is skipped when the base branch's live rules include a
# merge_queue rule, and when they cannot be read (skip and warn, the posture the
# ruling sets for the auto-rebase gate). Without a queue the update runs as before.
#
# Sourced by scripts/post-pr-review.sh. Every path logs and returns 0: the review
# is already posted, so nothing here may fail the run.

set -euo pipefail

# base_has_merge_queue <owner/repo> <branch>
#   0 the branch's live rules include a merge_queue rule
#   1 they do not
#   2 the rules could not be read
#   An empty 200 response reads as no rules (as auto_rebase_health.sh does); any
#   other body that is not a list (null, false, an object, on any page) is
#   unreadable. The
#   read is tried PR_UPDATE_RULES_ATTEMPTS times (default 2), since a failure skips
#   the update and nothing else on this repo brings the branch up to date.
base_has_merge_queue() {
  local repo="$1" branch="$2" raw="" has i attempts="${PR_UPDATE_RULES_ATTEMPTS:-2}"
  [[ -n "$repo" && -n "$branch" ]] || return 2
  [[ "$attempts" =~ ^[1-9][0-9]*$ ]] || attempts=2
  # Percent-encode reserved characters (a '#' would otherwise start a URL fragment
  # and silently read another branch's rules), but keep '/' as a path separator.
  local enc
  enc=$(printf '%s' "$branch" | jq -sRr '@uri' 2>/dev/null) || return 2
  [[ -n "$enc" ]] || return 2
  enc="${enc//%2F//}"
  for ((i = 1; i <= attempts; i++)); do
    if raw=$(gh api --paginate "repos/${repo}/rules/branches/${enc}?per_page=100" 2>/dev/null); then
      break
    fi
    raw=""
    [[ "$i" -lt "$attempts" ]] || return 2
    sleep "${PR_UPDATE_RETRY_DELAY_SEC:-5}"
  done
  has=$(printf '%s' "$raw" | jq -s 'if length == 0 then [] elif all(.[]; type == "array") then add else error("not an array") end | if type == "array" then any(.[]; .type == "merge_queue") else error("not an array") end' 2>/dev/null) || return 2
  [[ "$has" = "true" ]]
}

# update_behind_branch_after_approval <pr-url> <reviewed-head-sha>
#   When the PR is BEHIND its base and the base has no merge queue, ask GitHub to
#   update the branch (pinned to the reviewed head) and wait up to ~30 s for it.
#   Tunables (also for tests): PR_UPDATE_RETRY_DELAY_SEC (default 5) scales the
#   retry back-off; PR_UPDATE_POLL_DELAY_SEC (default 5) is the poll interval.
update_behind_branch_after_approval() {
  local pr_url="$1" head_sha="$2" state facts base owner_repo pr_num rc=0
  local retry_delay="${PR_UPDATE_RETRY_DELAY_SEC:-5}" poll_delay="${PR_UPDATE_POLL_DELAY_SEC:-5}"
  facts=$(gh pr view "$pr_url" --json mergeStateStatus,baseRefName 2>/dev/null) || facts=""
  state=$(jq -r '.mergeStateStatus // "UNKNOWN"' <<<"$facts" 2>/dev/null) || state="UNKNOWN"
  [[ "$state" = "BEHIND" ]] || return 0

  owner_repo=$(echo "$pr_url" | sed -E 's|.*/([^/]+)/([^/]+)/pull/.*|\1/\2|')
  pr_num=$(echo "$pr_url" | sed -E 's|.*/([0-9]+)$|\1|')
  base=$(jq -r '.baseRefName // empty' <<<"$facts" 2>/dev/null) || base=""

  base_has_merge_queue "$owner_repo" "$base" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    echo "::notice::$pr_url is BEHIND, but its base \`$base\` has a merge queue — not updating the branch: the queue tests it on the latest base, and an update would cost the approval just posted"
    return 0
  elif [[ "$rc" -ne 1 ]]; then
    echo "::warning::$pr_url is BEHIND, and the rules of its base \`${base:-<unreadable>}\` could not be read (GET repos/$owner_repo/rules/branches/<base>) — not updating the branch, since under a merge queue the update is not needed and would cost the approval just posted. It stays BEHIND until it is updated by hand or by a new push"
    return 0
  fi

  echo "Branch is BEHIND, requesting rebase..."
  local rebase_ok=false attempt rebase_output rebase_rc delay
  for attempt in 1 2 3; do
    rebase_output=$(gh api -X PUT "repos/$owner_repo/pulls/$pr_num/update-branch" \
      -f expected_head_sha="$head_sha" 2>&1) && { rebase_ok=true; break; }
    rebase_rc=$?
    if echo "$rebase_output" | grep -qE '"status":\s*"4[0-9][0-9]"'; then
      echo "::warning::rebase request rejected (client error) — $rebase_output"
      break
    fi
    if [[ "$attempt" -lt 3 ]]; then
      delay=$(( retry_delay * attempt ))
      echo "  rebase attempt $attempt failed (exit $rebase_rc), retrying in ${delay}s..."
      sleep "$delay"
    else
      echo "::warning::rebase request failed after $attempt attempts — $rebase_output"
    fi
  done

  if [[ "$rebase_ok" = "true" ]]; then
    # Poll for rebase completion (up to 30s)
    local _i
    for _i in 1 2 3 4 5 6; do
      state=$(gh pr view "$pr_url" --json mergeStateStatus --jq '.mergeStateStatus' 2>/dev/null || echo "UNKNOWN")
      [[ "$state" != "BEHIND" ]] && break
      sleep "$poll_delay"
    done
  fi

  if [[ "$state" = "BEHIND" ]]; then
    echo "::warning::still BEHIND after rebase — skipping auto-merge for $pr_url"
  fi
  return 0
}
