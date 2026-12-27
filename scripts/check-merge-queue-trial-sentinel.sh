#!/usr/bin/env bash
# check-merge-queue-trial-sentinel.sh — TEMPORARY test hook for merge-queue trial
# T5 (combsmith/.github merge-queue ADR §6.2; docs/initiatives/merge-queue-trials.md).
#
# T5 needs a merge group that fails while the same PR's pull_request run passes,
# so the queue ejects the PR and dev-lead's ejection handling
# (scripts/lib/merge-queue-ejection.sh) can be watched on a real removal. For a
# one-PR group the pull_request merge commit and the group commit have the same
# tree, so no content check can tell them apart. This hook can.
#
# It fails ONLY when the event is merge_group AND the group commit's own diff
# (HEAD^1..HEAD) ADDS the exact file SENTINEL below. The T5 trial PR adds that
# file and nothing else, and is closed unmerged after the trial, so nothing it
# carries reaches main. A pull_request or push run always passes.
# "Never reaches main" relies on the queue's ALLGREEN grouping (ruleset
# merge-queue): under HEADGREEN a passing later group could merge this entry
# despite its own failed group. Confirm the strategy before each T5 run.
# Each queue entry has its own group commit (SQUASH: one parent, the entry
# ahead or the base), so an entry behind the trial PR does not see the file
# in its HEAD^1..HEAD and passes.
#
# It is a lever, not a gate: whenever the diff cannot be computed (no HEAD^1, a
# git error) it passes with a notice, so it can never eject a real PR.
#
# Remove it once the T5 result is recorded (sf-architect ruling, 2026-12-27):
# this script, its test, and in duplicate-decl-gate.yml the sentinel step, its
# comment, and the checkout's `fetch-depth: 2` with its comment (back to depth 1).
#
# Usage: check-merge-queue-trial-sentinel.sh <event_name> [repo_dir]
#   exit 0 = pass, exit 1 = the sentinel was added on a merge group.
set -euo pipefail

SENTINEL='docs/initiatives/merge-queue-trial/t5-eject-me'

event="${1:-}"
dir="${2:-.}"

if [[ "$event" != "merge_group" ]]; then
  echo "merge-queue trial sentinel: not a merge group (${event:-none}); pass"
  exit 0
fi

if ! git -C "$dir" rev-parse --verify --quiet 'HEAD^1^{commit}' >/dev/null 2>&1; then
  echo "::notice::merge-queue trial sentinel: HEAD^1 is not available; pass (fail open)"
  exit 0
fi

added=""
added=$(git -C "$dir" diff --no-renames --diff-filter=A --name-only 'HEAD^1' HEAD \
          -- ":(literal)${SENTINEL}" 2>/dev/null) || {
  echo "::notice::merge-queue trial sentinel: the group diff could not be read; pass (fail open)"
  exit 0
}

if [[ "$added" == "$SENTINEL" ]]; then
  echo "::error::merge-queue trial T5: this merge group adds ${SENTINEL}, so it fails on purpose and the queue ejects the PR. The trial PR is never merged."
  exit 1
fi

echo "merge-queue trial sentinel: not added by this merge group; pass"
exit 0
