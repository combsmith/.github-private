# Merge-queue trials on `.github-private` (ring 0)

The trial log for the ring-0 trials T1–T5 of the merge-queue ADR
([`combsmith/.github` `docs/initiatives/merge-queue-adr.md` §6.2](https://github.com/combsmith/.github/blob/main/docs/initiatives/merge-queue-adr.md#62-trials-ring-0)).
The ADR holds the pass criteria. This file records what each trial did and what it
showed. The background decision is in
[`auto-rebase-vs-merge-queue.md`](auto-rebase-vs-merge-queue.md).

## Setup (2026-12-27)

- The queue is the repo ruleset `merge-queue` (id 30659310) on `main`: `SQUASH`,
  `ALLGREEN`, min 1 entry, wait 0 min, max 5 to merge, max 5 to build, check timeout
  60 min. It was created at 22:48:37Z with
  `apply-rulesets.sh --repo combsmith/.github-private merge-queue`.
- Strict up-to-date is still `true` (the `code-quality` and `duplicate-decl-gate`
  org rulesets).
- Auto-rebase is disabled on this repo, so it does not update a behind trial PR.
- dev-lead and pr-review run from their channel tags (`dev-lead/v139-ring0`,
  `dev-lead/v139-next`, `pr-review/v1-next`), not from `main`. Each tag points at
  `main` commit 97ee7567, so each carries the queue handling (#3019, #3021, #3022).

## Results

| # | Trial | Result | Evidence |
|---|---|---|---|
| T1 | The org rulesets API accepts a `merge_queue` rule on Team | FAIL | `POST /orgs/combsmith/rulesets` returned 422 "Invalid property /rules/0: data matches no possible input". The queue is delivered as a repo ruleset instead |
| T2 | A behind PR can enqueue while strict is true | PASS | #3049 and #3051 (below) |
| T3 | How the Dependabot App behaves under the queue | Not run: no candidate | No Dependabot PR was open (below) |
| T4 | dev-lead's squash subject and body survive the queue | PASS for dev-lead's own path; FAIL for an explicit subject and body | #3049, #3011, #3051 (below) |
| T5 | A failed group ejects the PR and dev-lead responds | PASS on the second rerun (2026-12-29). The first run failed (dev-lead did not respond, #3072); the first rerun was invalidated | #3146; earlier #3056, #3072, #3139 (below) |

### T2: a behind PR enqueues while strict is true

- #3049 started from `f9c586f2`, one commit behind `main`. When it was enqueued,
  `main` was `f92149ad`, three commits ahead, and strict was still `true`. Nobody
  updated the branch.
- pr-review approved it at 00:09:57Z (2026-12-28). The auto-merge that dev-lead armed
  at 22:55:05Z added it to the queue at 00:09:59Z (`AddedToMergeQueueEvent`, enqueuer
  `don-petry`). The group `gh-readonly-queue/main/pr-3049-f92149ad…` passed every
  required check (SonarCloud, CodeQL, AgentShield, Dependency audit,
  nosonar-marker-gate, duplicate-decl-gate, instruction-hygiene). The queue merged it
  at 00:11:38Z as `7b32d94a`, a single-parent commit on `f92149ad`.
- #3051 was also behind when it was enqueued (00:16:15Z) and merged at 00:59:14Z as
  `782390cc`. Its group took 43 minutes: the runs waited for runners, with 117 runs
  queued on this repo. It still finished inside the 60-minute
  `check_response_timeout_minutes`.
- What follows (ADR §4.4): the auto-rebase gate can skip a clean behind PR on a queued
  base before step 3.

### T3: Dependabot under the queue

No candidate. No Dependabot PR was open during the trials. The last ones (#2961,
2026-12-24, merged by `combsmith-dependabot-automrg`) came from the weekly
`github-actions` group, so the next is due around 2026-12-31. To run T3, wait for the
next Dependabot PR on this repo, or use "Check for updates" on the Dependabot page
under Insights → Dependency graph. Then record:

- whether `dependabot-automerge` arms auto-merge and the queue takes the entry, with no
  App bypass;
- the actor of the `AddedToMergeQueueEvent`;
- the squash body on `main`.

The T4 result below predicts that the queue drops the fixed Dependabot body (#1572).

### T4: the squash subject and body

- **dev-lead's path passes.** dev-lead arms with `--auto --squash` and no subject or
  body. Its `autoMergeRequest` then reads `mergeMethod: MERGE` and `commitHeadline: null`,
  because `gh` drops the method under a queue ("The merge strategy for main is set by
  the merge queue"). On `main` the queue writes GitHub's default squash message:
  `<PR title> (#N)`, then the commit messages as bullets, then the co-author trailer.
  That is the same message the pre-queue merges got (`97ee7567`, #3022). Seen on #3049
  (`7b32d94a`) and on #3011 (`bb7323ab`).
- **An explicit subject and body fail.** #3051 was armed with
  `gh pr merge --auto --squash --subject "… [T4 subject probe] (#3051)" --body "T4
  probe: …"`. The `autoMergeRequest` stored both. The queue used neither: the commit on
  `main` (`782390cc`) has the PR-title subject and the commit-message body.
- **What follows:**
  - Under a queue, any path that relies on `--subject` / `--body` loses them:
    - dev-lead's auto-merge restore (`scripts/lib/auto-merge.sh`);
    - the fixed Dependabot body (#1572). On a `COMMIT_MESSAGES` repo the commit messages
      become the body; Dependabot's carry only links and a YAML block (combsmith/.github#1820).
      On a `PR_BODY` repo the body would be the PR body, which holds the upstream release notes.
  - The message the queue writes is the one the repository settings produce
    (`squash_merge_commit_title`, `squash_merge_commit_message`).
  - A fixed body under a queue therefore needs another mechanism.

### T5: a failed group ejects the PR and dev-lead responds

- **The hook.** The temporary sentinel step from #3051 (in `duplicate-decl-gate`,
  merge groups only, since removed under #3052) failed a group whose own commit added
  `docs/initiatives/merge-queue-trial/t5-eject-me`. #3056 added only that file. Its
  `pull_request` checks passed, and pr-review approved it at 03:13:19Z (2026-12-28).
- **The ejection passes.** dev-lead's auto-merge added #3056 to the queue at
  03:13:21Z. In group commit `256e2616`, `duplicate-decl-gate` failed at the sentinel
  step: `merge-queue trial T5: this merge group adds … fails on purpose`. The queue
  removed the PR at 03:14:37Z with `reason: "failed_checks"`. The approval stood:
  `reviewDecision` stayed `APPROVED`, from the approval at the same head `c257d790`.
- **A side effect.** CodeQL failed too, after the removal: its upload could not find
  the deleted `gh-readonly-queue/main/pr-3056-…` ref. So the failed runs of an
  ejected group can include a CodeQL failure that did not cause the ejection.
- **dev-lead's response fails.** The dev-lead-retry sweep (run 52226155015, at
  97ee7567) logged nothing for #3056. `mqe_decide` gives `class: failed` (the reason is
  on the allow-list) but `action: none, why: new-commit-since`. It treats
  `RemovedFromMergeQueueEvent.beforeCommit` as the PR head, but `beforeCommit` is the
  merge-group commit (`256e2616`; for #3049 it was the merge commit `7b32d94a`).
- **The impact.** Every real ejection is ignored. The re-enqueue stop in
  `merge-queue-state.sh` (`mq_removed_at_head`) treats a removal with no
  `beforeCommit` as at every head (fail closed). But a real removal does carry one:
  the group commit, which never equals the head. So for real ejections the stop never
  fires and fails open. Filed as #3072.
- **The fix.** #3074 (`c9c5be65`) resolves the removal to the PR head through the
  activity log instead of comparing `beforeCommit` with the head.
- **First rerun, invalidated (#3139, 2026-12-29).** The ejection passed again
  (16:29:26Z, `failed_checks`, approval standing). Before the sweep ran, a deliberate
  Canary rollback moved `dev-lead/v139-ring0` back to `97ee7567`, which lacks the fix,
  so the sweep ran the old code and logged nothing. That was no verdict. #3139 was
  closed unmerged.
- **Second rerun: PASS (#3146, 2026-12-29).** `dev-lead/v139-ring0` was `2cbba7d9`,
  which contains `c9c5be65`, by normal promotion.
  - pr-review approved #3146 (head `395e46f0`, only the sentinel file) at 22:12:55Z.
    dev-lead's auto-merge added it to the queue at 22:12:56Z.
  - In group commit `3e5f8228`, `duplicate-decl-gate` (run 52625119382) failed at the
    sentinel step. CodeQL failed after the removal, as on #3056. dev-lead left it out:
    since #3074 it keeps only the group checks that completed before the removal.
  - The queue removed the PR at 22:15:45Z with `reason: "failed_checks"`. The approval
    stood, and `autoMergeRequest` was null.
  - The dev-lead-retry sweep (run 52630592381, scripts at `2cbba7d9`) logged this line:

    ```text
    [queue-ejection] PR 3146 in combsmith/.github-private: removed at 2026-12-29T22:15:45Z (reason 'failed_checks', failed; ejection 1 of 2) → fix-ci
    ```

    At 22:56:49Z it posted this marker on the PR:

    ```text
    <!-- dev-lead-mq-ejection removal=2026-12-29T22:15:45Z sha=395e46f08305ec281ade3cd8772ae02fc44ab217 class=failed action=fix-ci -->
    ```

    Then it dispatched fix-ci (`dev-lead-ci-failure`, run 52632040237). The payload
    named head `395e46f0` and one failed check, `duplicate-decl-gate`. The run page
    shows `main` as its head, as it does for every `repository_dispatch` run. fix-ci
    found nothing to change (`status=no-changes`). That is expected, because the
    failure is synthetic.
  - Nothing re-enqueued the PR at the same head: no auto-merge was re-armed and no
    further `AddedToMergeQueueEvent` appeared. #3146 was closed unmerged.
- **The hook is removed** (#3052), now that the result is recorded.
- **Cron latency.** The sweep's 2-hour cron fired late or not at all during the trials
  (no run between 02:40Z and 04:43Z on 2026-12-28; the 22:15Z slot on 2026-12-29 had not
  fired by 22:46Z). Every sweep used here was dispatched by hand, so the trials did not
  test the cron path. In production the cron is the normal trigger, not a deadline. A
  slot can fire late or not at all, and no sweep runs, scheduled or by hand, while
  `AGENTS_PAUSED` is `true`.

### Other observations

- A queue merge records `RemovedFromMergeQueueEvent` with `reason: "merged"` (actor
  `github-merge-queue`). pr-review's dequeue of #3011 at 00:13:29Z recorded
  `reason: "manual"` (actor `donpetry-bot`), which dev-lead's classifier reads as
  "manual".
- #3047 and #3048 were merged directly by an organization admin while the queue was
  live: a `MergedEvent` with no queue event and no `merge_group` run. The
  `merge-queue` ruleset's bypass list gives `OrganizationAdmin` the `always` mode, so
  an admin merge skips the merge group.
