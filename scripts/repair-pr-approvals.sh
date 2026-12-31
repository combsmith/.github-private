#!/usr/bin/env bash
# Repair PRs that have agent approval comments but no actual approval reviews.
#
# Problem: agent was posting comments with decision=approved instead of
# actual approval reviews, so auto-merge never triggered.
#
# Solution: find these PRs across all repos and post proper approval reviews.
#
# Usage: repair-pr-approvals.sh [dry_run]
#   dry_run = "true" for dry-run (default: false)

set -euo pipefail

# auto_merge_base_gate: auto-merge only into the default branch (#3012).
# shellcheck source=scripts/lib/pr-merge-gate.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/pr-merge-gate.sh"
# mq_auto_merge_gate: never arm a queued PR, nor one at the head the merge queue
# just removed it at (the re-enqueue stop, lib/merge-queue-state.sh).
# shellcheck source=scripts/lib/merge-queue-state.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/merge-queue-state.sh"
# mq_dequeue_if_unapproved: remove a queued PR once no approval stands (#2174).
# shellcheck source=scripts/lib/merge-queue-dequeue.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/merge-queue-dequeue.sh"

# Default to dry-run (true) unless explicitly set to false
DRY_RUN="${1:-true}"

# Verify GitHub auth is available
if ! gh auth status &>/dev/null; then
  echo "ERROR: Not authenticated with GitHub. Run 'gh auth login' first."
  exit 1
fi

echo "=== Repairing PRs with missing approval reviews ==="
echo "Dry run: $DRY_RUN"
echo ""

approved=0
failed=0
automerge_enabled=0
skipped=0

# True (rc 0) when the PR carries needs-human-review or its labels are unreadable.
pr_is_held() {
  local held
  held=$(gh pr view "$1" --json labels --jq '[.labels[].name] | any(. == "needs-human-review")' 2>/dev/null || true)
  [[ "$held" != "false" ]]
}

# Withdraw an approval posted just now on a PR that turned out to be held: dismiss the
# review, disarm auto-merge, and dequeue the PR if the approval had queued it. Every
# step is attempted even when an earlier one fails; any failure counts as one failure.
# Args: repo pr_num pr_url review_id
withdraw_approval() {
  local repo="$1" pr_num="$2" pr_url="$3" review_id="$4" bad=0 out active
  if [[ -n "$review_id" ]]; then
    gh api -X PUT "repos/$repo/pulls/$pr_num/reviews/$review_id/dismissals" \
      -f message="Automated approval withdrawn: needs-human-review present after the approval was posted" >/dev/null 2>&1 ||
      { echo "    ✗ could not dismiss review $review_id — a maintainer must dismiss it"; bad=1; }
  else
    echo "    ✗ no review id returned — a maintainer must dismiss the approval"
    bad=1
  fi
  if ! out=$(gh pr merge "$pr_url" --disable-auto 2>&1); then
    # gh also fails when auto-merge was already off; only a still-active (or unreadable)
    # auto-merge is a real failure.
    active=$(gh pr view "$pr_url" --json autoMergeRequest --jq '.autoMergeRequest != null' 2>/dev/null || echo unknown)
    if [[ "$active" != "false" ]]; then
      echo "    ✗ could not disable auto-merge: $out"
      bad=1
    fi
  fi
  mq_dequeue_if_unapproved "$pr_url" || true
  approved=$((approved - 1))
  skipped=$((skipped + 1))
  if [[ "$bad" -ne 0 ]]; then
    failed=$((failed + 1))
  fi
}

# Build list of all repos
while IFS= read -r repo; do
  [[ -z "$repo" ]] && continue
  echo "Checking $repo..."

  # Get all open PRs with approval marker comments in this repo
  while IFS='|' read -r pr_url pr_num; do
    # Check if PR has agent approval marker comment
    marker=$(gh pr view "$pr_url" --json comments --jq '.comments[] | select(.body | contains("pr-review-agent") and contains("decision=approved")) | .body' 2>/dev/null | head -1 || true)
    [[ -z "$marker" ]] && continue

    # Check if PR already has an actual approval review
    approval_count=$(gh pr view "$pr_url" --json reviews --jq '[.reviews[] | select(.state == "APPROVED")] | length' 2>/dev/null || echo 0)
    if [ "$approval_count" -gt 0 ]; then
      echo "  ✓ PR #$pr_num - already has approval review"
      skipped=$((skipped + 1))
      continue
    fi

    # Get the approval comment to use as review body
    comment=$(gh pr view "$pr_url" --json comments --jq '.comments[] | select(.body | contains("pr-review-agent") and contains("decision=approved")) | .body' 2>/dev/null | tail -1 || true)
    [[ -z "$comment" ]] && continue

    # Never approve a PR that waits for a person: auto-merge would act on it at once.
    # Unreadable labels count as held (#3158).
    if pr_is_held "$pr_url"; then
      echo "  - PR #$pr_num - labelled needs-human-review, or its labels could not be read — skipping"
      skipped=$((skipped + 1))
      continue
    fi

    echo "  → PR #$pr_num - posting approval review..."
    if [[ "$DRY_RUN" = "true" ]]; then
      echo "    [DRY RUN] Would post approval review"
      approved=$((approved + 1))
    else
      # The marker names the commit that was reviewed. Approve that commit, and only
      # while it is still the head.
      head_sha=$(gh pr view "$pr_url" --json headRefOid --jq '.headRefOid' 2>/dev/null || true)
      if [[ -z "$head_sha" ]] || [[ "$comment" != *"sha=$head_sha"* ]]; then
        echo "    - approval marker is not for the current head — skipping"
        skipped=$((skipped + 1))
        continue
      fi
      # Re-check the hold right before the write: a label added since the first read
      # must not receive an approval.
      if pr_is_held "$pr_url"; then
        echo "    - labelled needs-human-review (or labels unreadable) just before approving — skipping"
        skipped=$((skipped + 1))
        continue
      fi
      review_resp=$(jq -n --arg sha "$head_sha" --arg body "$comment" '{event: "APPROVE", commit_id: $sha, body: $body}' |
        gh api -X POST "repos/$repo/pulls/$pr_num/reviews" --input - 2>/dev/null) && post_ok=true || { post_rc=$?; post_ok=false; }
      if [[ "$post_ok" = "true" ]]; then
        echo "    ✓ Posted approval review"
        approved=$((approved + 1))

        # A hold added after the pre-write check: withdraw the approval and disarm any
        # auto-merge that is already armed, so GitHub cannot merge on it.
        if pr_is_held "$pr_url"; then
          echo "    - labelled needs-human-review (or labels unreadable) after approving — withdrawing the approval and disarming auto-merge"
          review_id=$(jq -r '.id // empty' <<<"$review_resp" 2>/dev/null || true)
          withdraw_approval "$repo" "$pr_num" "$pr_url" "$review_id"
          continue
        fi

        # One PR read: is auto-merge on (the REST auto_merge object), and is the
        # base the default branch? Never into another base: GitHub would merge it
        # at once (#3012). An unreadable PR fails the base gate.
        pr_json=$(gh api "repos/$repo/pulls/$pr_num" 2>/dev/null || true)
        automerge=$(jq -r 'if type == "object" then (.auto_merge != null | tostring) else "unknown" end' <<<"${pr_json:-null}" 2>/dev/null || echo unknown)
        if [[ "$automerge" != "true" ]]; then
          mq_rc=0
          if pr_is_held "$pr_url"; then
            echo "    - labelled needs-human-review after approving — withdrawing the approval, not enabling auto-merge"
            withdraw_approval "$repo" "$pr_num" "$pr_url" "$(jq -r '.id // empty' <<<"$review_resp" 2>/dev/null || true)"
          elif ! auto_merge_base_gate "$pr_json" "$pr_num" >/dev/null; then
            echo "    - base is not the default branch (or unreadable) — not enabling auto-merge (#3012)"
          else
            mq_auto_merge_gate "$repo" "$pr_num" "$head_sha" || mq_rc=$?
            if [[ "$mq_rc" -ne 0 ]]; then
              echo "    - merge queue: the PR is queued, was just removed at this head, or its queue state is unreadable (gate rc ${mq_rc}) — not enabling auto-merge"
            else
              echo "    → Enabling auto-merge..."
              if gh pr merge "$pr_url" --auto --squash --match-head-commit "$head_sha" 2>&1; then
                echo "    ✓ Auto-merge enabled"
                automerge_enabled=$((automerge_enabled + 1))
              else
                echo "    ✗ Failed to enable auto-merge"
              fi
            fi
          fi
        fi
      else
        rc=${post_rc:-1}
        echo "    ✗ Failed to post approval review (exit code $rc)"
        failed=$((failed + 1))
      fi
    fi
  done < <(gh pr list --repo "$repo" --state open --json url,number,comments --limit 100 2>/dev/null | jq -r '.[] | select(.comments | length > 0) | {url, number} | "\(.url)|\(.number)"')
done < <(
  {
    gh repo list "${BOT_USER:-donpetry-bot}" --json nameWithOwner --jq '.[].nameWithOwner' 2>/dev/null || true
    gh repo list "${TARGET_ORG:-combsmith}" --json nameWithOwner --jq '.[].nameWithOwner' 2>/dev/null || true
  } | sort -u
)

echo ""
echo "=== Summary ==="
echo "Skipped (already approved, held/unreadable, or marker mismatch): $skipped"
echo "Approval reviews posted: $approved"
echo "Auto-merge enabled: $automerge_enabled"
echo "Failures: $failed"
