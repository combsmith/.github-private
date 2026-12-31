# 0027. Fleet automation serves an adopted fork like any other repository

## Status

proposed

The maintainer decides this record in the pull request that carries it (issue
[#3185](https://github.com/combsmith/.github-private/issues/3185)).

## Context

`combsmith/prettypleaseprint` is a public fork of `danileau/prettypleaseprint`. We adopted it on
2026-12-29 as a maintained product line, with the org's gates, rulesets and review workflows. It is the
only repository in the org with GitHub's fork flag.

Three scripts drop every repository that has the flag:

| Script | What is lost |
|---|---|
| `scripts/dev-lead-retry.sh` | The scheduled retry never scans the repository |
| `scripts/lib/budget-breaker.sh` | Its quota refusals are not counted as evidence for a pause |
| `scripts/hooks-soak-baseline.sh` | Its runs are missing from the soak figures |

The retry filter arrived in #196 with no reason given. The breaker copied it to match the retry, and the
soak script has it too. The three lists have since drifted: only the soak script leaves out archived
repositories, and only the retry leaves out temporary security-advisory ones.

The soak baseline names security-advisory forks as the reason for its filter. GitHub does not set the fork
flag on those. The retry and `scripts/list-prs.sh` exclude them by name instead.

The rest of the fleet includes the adopted fork: the review sweep, Fleet Monitor, the reports, the
telemetry shipper and standards sync. The two halves now disagree. The review sweep skips a pull request
held by an unanswered comment and leaves it to the scheduled retry, which does not look there.

No accepted ADR governs this. [ADR-0017](0017-stuck-review-sweep-dispatches-each-repos-own-entrypoint.md)
comes closest: one central sweep covers the whole org and starts each repository's own workflow.

### What does and does not protect us

- **The filters are not a security boundary.** An adopted fork whose workflows run can receive the same org
  secrets as any other repository here, whatever these scripts list.
- **A repository opts in by merging the `dev-lead.yml` stub.** The retry starts nothing in a repository
  without it (`scripts/lib/dispatch-channel-gate.sh`).
- **Where a pull request comes from decides whether it gets secrets.** One opened from upstream's own
  repository runs its `pull_request` workflows without them. One opened from a branch in our fork gets them,
  even if every commit in it came from upstream.

## Decision

We will treat an adopted fork as an ordinary repository of the org, and will not use GitHub's fork flag to
decide what fleet automation covers.

1. **One list.** One tested function in `scripts/lib/` will return the repositories that fleet automation
   reads. The retry, the breaker, the review sweep and the soak script will use it. It leaves out archived
   repositories and temporary security-advisory ones, and nothing else, so the repositories that `combsmith/.github` lists as
   not served stay in, as they are today. If the listing fails, it returns an error and never an empty list.
2. **The stub is the opt-in.** Being listed means being read and counted. Dev-lead acts only where a
   reviewed pull request has added `dev-lead.yml`.
3. **Only adopted forks live in this org.** A fork made to send changes upstream belongs on a personal
   account. The compliance audit will report any fork here that has no `dev-lead.yml`.
4. **"From a fork" means the head and base repositories differ.** Workflows will compare the two names.
   `head.repo.fork` only says whether the head repository is itself a fork. For pull requests from an
   adopted fork's own branches, it tells inside from outside, but for upstream-to-fork pull requests,
   it reflects the head repository's fork status, not necessarily the adopted fork's.
5. **Upstream code is untrusted until it has been read.** Before an upstream sync is pushed to a branch
   here, someone reads its changes to workflows, install and build scripts, and dependencies. Pushing the
   branch or opening its pull request can run that code with our secrets.

### Onboarding an adopted fork

`combsmith/.github` owns the new-repository guide, so these steps will go there:

1. Record the upstream, the licence and who maintains our line in the fork's `AGENTS.md`.
2. Read upstream's workflows before enabling Actions. Disable any that publish, deploy or commit.
3. Run the org bootstrap: settings, push protection, rulesets, labels, CodeQL and CODEOWNERS.
4. Add every stub in `repo-template`, or record why one is left out. Declare the fork's own required checks
   ([ADR-0015](0015-repo-declared-required-checks.md)).
5. Check that scheduled workflows run. GitHub disables the inherited ones when a public repository is
   forked.
6. Confirm that a scheduled retry, a breaker run and a review sweep each list the repository.

`prettypleaseprint` has most of steps 1 to 3. It lacks eight template stubs, and step 6 fails until the
filters go.

### Alternatives considered

| Option | Security | Cost and spending limit | Source of truth | When it goes wrong | Upstream sync | A second adopted fork |
|---|---|---|---|---|---|---|
| **Include all forks, opt in by stub** (chosen) | No new access; the stub is still needed | One more scan per run; refusals counted | One function | An unwanted fork is read, but dev-lead starts nothing there | Unchanged | No fleet change |
| Allow-list of adopted forks | Same access; adoption gets its own review | Same once listed | One file, plus the function | A forgotten entry is skipped, as today, unless an audit catches it | Unchanged | One more entry |
| Topic or custom property | A topic can be changed without a pull request; a property can be limited to org owners | Same once set | A GitHub setting outside git | A missing value skips the repository | Unchanged | One more setting |
| Leave the fork network | Same access; upstream can no longer open a pull request here directly | Same as any repository | The existing filters work as they are | Cannot be undone; issues, pull requests and comments are lost | By git only | Repeat the detachment |
| Leave it as is | Same access | No retry; the breaker misses its refusals | Three filters | Work stalls with no warning | Unchanged | The same gap again |

- **The allow-list is the closest alternative.** It suits an org that also holds forks it does not serve.
  We have none, and rule 3 keeps it that way. The list would repeat what the stub already says, and
  forgetting an entry would bring back this defect. If the org ever has to hold a fork it does not serve,
  we will revisit this choice.
- **Leaving the fork network** would fix every fork-flag problem at once, GitHub's code search included.
  It would also delete the record of the reviews already done here, and it cannot be reversed.

## Consequences

- The retry and the breaker will cover `prettypleaseprint`. A stuck pull request there gets further
  attempts. That does not mean an attempt will pass.
- Each retry run takes at least 30 seconds longer per fork, because the scan pauses between repositories.
  Retries there will spend model budget that is not spent today.
- The breaker sees refusals from the fork. It is disarmed today, so nothing changes until it is armed.
- All four callers get the same exclusions. The retry, the breaker and the review sweep stop reading archived
  repositories, and the breaker and the soak script stop reading security-advisory ones. The org has no
  archived repository today, and dev-lead does no work in the advisory ones.
- Any fork created in this org is scanned at once. We rely on rule 3 and the audit to keep unwanted ones
  out, not on a filter.
- Rule 5 depends on people. No check enforces it, and a sync pushed unread can expose the org's secrets.
  Limiting which repositories receive those secrets would be stronger, and needs its own decision.
- The soak script changes only after the current comparison ends, so its set of repositories does not
  change midway.
- GitHub still treats the repository as a fork. Code search needs `fork:true`, which
  `scripts/lib/symbol-context.sh` does not pass yet, so reviews there get no symbol context.
- This record changes no script. The work is listed in #3185.
