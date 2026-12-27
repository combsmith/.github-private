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
| T2 | A behind PR can enqueue while strict is true | Running | This PR: branched one commit behind `main`, enqueued without a branch update |
| T3 | How the Dependabot App behaves under the queue | Running | |
| T4 | dev-lead's squash subject and body survive the queue | Running | This PR is enqueued with an explicit subject and body |
| T5 | A failed group ejects the PR and dev-lead responds | Running | |

The results are completed in a follow-up to this file once each trial has run.
