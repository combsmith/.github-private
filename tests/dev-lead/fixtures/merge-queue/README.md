# Merge-queue fixtures (PR #3056, ring-0 trial T5, 2026-12-28)

What GitHub returned for combsmith/.github-private#3056, the T5 PR the merge
queue ejected on purpose (issue #3072).

- `pr3056-mqe-read.json`: the `mqe_read_pr` GraphQL answer. The queue events
  (`AddedToMergeQueueEvent` 03:13:21Z, `RemovedFromMergeQueueEvent` 03:14:37Z,
  reason `failed_checks`, `beforeCommit` 256e2616, the merge-group commit) and
  the head (c257d790) are the live values. Comments, reviews and labels are left
  empty.
- `pr3056-activity-after-close.json`: `GET repos/.../activity?ref=refs/heads/trial/merge-queue-t5-eject`,
  read after the PR was closed (the branch deletion at 05:04:20Z is the last entry).
- `pr3056-merge-group-runs.json`: the `merge_group` workflow runs between the
  enqueue and the removal.
- `pr3056-group-check-runs.json`: the check runs on the merge-group commit.
  `duplicate-decl-gate` failed (the T5 hook) and ejected the PR. `CodeQL`,
  `Analyze (actions)` and `Analyze (python)` failed after the removal, because
  the queue branch they upload to was deleted.

Actor objects are trimmed to `login`.
