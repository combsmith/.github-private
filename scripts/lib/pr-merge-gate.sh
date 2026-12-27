#!/usr/bin/env bash
# pr-merge-gate.sh — may dev-lead arm auto-merge on this PR?
#
# Auto-merge only into the default branch (#3012). `gh pr merge --auto` on a PR
# whose base is an unprotected feature branch (every stacked PR) merges at once:
# GitHub has no review or check to wait for. #3004, #3005 and #3008 merged that way
# on 2026-12-27 with no approval. So auto-merge is enabled or restored only when
# the PR's base IS the repository's default branch, and never when either name
# cannot be read (fail closed). A stacked PR stays open; retarget it to the
# default branch once its base has merged, and auto-merge applies from then on.
#
# Sourced by scripts/lib/auto-merge.sh (restore_auto_merge),
# scripts/dev-lead-fix-reviews.sh (try_enable_auto_merge) and
# scripts/repair-pr-approvals.sh.

# auto_merge_base_gate <pulls-json> [pr-number]
#   Pure: decides from one `GET repos/<owner>/<repo>/pulls/<n>` response.
#   0  allowed: .base.ref equals .base.repo.default_branch
#   1  refused: the base is not the default branch — logs a ::notice::
#   2  refused: either name is missing or the JSON is unreadable — logs a ::warning::
auto_merge_base_gate() {
  local json="$1" pr="${2:-${PR_NUMBER:-?}}" base default
  base=$(jq -r '.base.ref // empty' <<<"$json" 2>/dev/null) || base=""
  default=$(jq -r '.base.repo.default_branch // empty' <<<"$json" 2>/dev/null) || default=""
  if [[ -z "$base" ]] || [[ -z "$default" ]]; then
    echo "::warning::PR #${pr}: could not read its base branch or the repository's default branch (GET pulls/${pr} .base.ref / .base.repo.default_branch) — auto-merge not enabled, fail closed (#3012)"
    return 2
  fi
  if [[ "$base" != "$default" ]]; then
    echo "::notice::PR #${pr}: base \`${base}\` is not the default branch \`${default}\` — auto-merge not enabled. A PR into a branch with no review rules merges at once, unreviewed (#3012). Retarget it to \`${default}\` once its base has merged."
    return 1
  fi
  return 0
}
