# 0020. Org-managed CodeQL with the security-extended suite and the channel-tag SARIF filter

## Status

proposed

The record becomes `accepted` only after the pilot in
[combsmith/broodminder-data#272](https://github.com/combsmith/broodminder-data/issues/272)
produces every item under [Evidence required before acceptance](#evidence-required-before-acceptance).
Until then it stays `proposed`, and step 3 of the plan
([combsmith/.github#1690](https://github.com/combsmith/.github/issues/1690), which rewrites the
standard) does not start.

## Context

**No recorded decision governs CodeQL.** The current rule is prose in
`combsmith/.github` `standards/ci-standards.md` §2, "CodeQL Analysis (GitHub-managed default setup)":
every repo uses GitHub's default setup with the `default` query suite, and a per-repo `codeql.yml`
counts as drift. That section gives three reasons for default setup over a workflow file:

1. **Automatic language detection.** Default setup picks up a newly added language on its next scan;
   a static workflow file misses it until someone edits it.
2. **Managed analyzer versions.** No Dependabot bumps, no SHA churn, no drift between repos.
3. **Less CI surface.** One fewer workflow file per repo to lint, audit and centralize.

The solution-architect advisory on
[combsmith/.github#1690](https://github.com/combsmith/.github/issues/1690) found no ADR covering
this, and asked for one before the standard changes, because the change:

- reverses those three reasons, which were recorded as the rationale;
- extends ADR-0001's thin-caller and reusable-workflow split, which covers *agentic* workflows,
  to a security scanner;
- makes ADR-0002's channel-tag exception to SHA pinning the basis for removing scanner findings.

**The `extended` suite flags every org channel pin.** The org pins its own reusable workflows to
moving channel tags on purpose (ADR-0002), for example
`uses: combsmith/.github/.github/workflows/dev-lead-reusable.yml@dev-lead/v1-stable`. CodeQL's
`security-extended` suite reports each such line as `actions/unpinned-tag`. The fix CodeQL suggests,
pinning a commit SHA, is exactly what ADR-0002 rules out for these refs, so the alerts cannot be
fixed. The 5 repos that run default setup with the `extended` suite show **54 open alerts, all of them
org-pin false positives**. The `code_scanning` rule in the `code-quality` ruleset blocks a pull request
on an alert of `medium` or higher in its diff, so these alerts also block real changes to the stubs.

**A merge-queue exception is already in use.** Default setup triggers only on `push` and
`pull_request` and cannot be given a `merge_group` trigger
([github/codeql-action#1537](https://github.com/github/codeql-action/issues/1537)), so it never
reports the required `CodeQL` context on a `gh-readonly-queue/*` ref. `ci-standards.md` §2 therefore
already lets a repo with a merge queue run an inline `codeql.yml`. This repo does
(`.github/workflows/codeql.yml`, #1871): it runs `security-extended`, analyzes with
`upload: failure-only`, passes the SARIF through `scripts/codeql-filter-org-pins.sh` from the base
branch, checks in the workflow that only org-ref `actions/unpinned-tag` results went missing, and then
uploads. It reports 0 org-pin alerts and keeps its 36 real findings. Two gaps in that inline version
matter for a fleet standard:

- **The filter is wider than ADR-0002.** `is_org_ref` exempts *any* `combsmith/*` ref, including
  `@main`, bare-tier pins (`<name>/<tier>`, which ADR-0002 makes a failure) and frozen release tags.
  ADR-0002 exempts only `<name>/v<MAJOR>-<tier>` channel tags.
- **The language matrix is hardcoded** (`[actions, python]`), so the inline workflow keeps none of
  default setup's automatic language detection.

The plan in combsmith/.github#1690 has three steps: build the org reusable workflow
([combsmith/.github#1689](https://github.com/combsmith/.github/issues/1689)), pilot it in
broodminder-data (#272), then make it the standard (#1690). This record covers the decision behind
all three. It supersedes no ADR.

### Alternatives considered

- **Use the `default` suite everywhere (PR
  [combsmith/.github#1623](https://github.com/combsmith/.github/pull/1623), on hold).** This resets the
  5 `extended` repos to `default`, which does not include `actions/unpinned-tag`, so the 54 alerts go
  away with no new code. **Rejected:** it removes every other `security-extended` query from those
  repos too, giving up real coverage to hide one known-false rule. It also leaves the merge-queue
  repos on the inline workflow, so the org would maintain both models anyway.
- **Keep default setup and `extended`, and dismiss the alerts.** No code change. **Rejected:** a
  dismissal is per alert and per location, so every new stub or moved `uses:` line creates a new alert
  that someone has to dismiss again. Each dismissal is a manual action made outside any pull request,
  so nobody reviews it. It does not unblock a pull request whose own diff adds a channel pin, because
  the `code_scanning` rule blocks the PR before anyone can dismiss the alert. It also does not solve the
  merge-queue problem.
- **Run `extended` only on application repos.** This limits the change to repos with app code.
  **Rejected:** every repo carries channel-pinned caller stubs, so app repos need the same filter
  anyway. Infrastructure repos are mostly workflows, which is exactly where the `actions` queries
  matter most. The org would also have two CodeQL standards to keep in step.

## Decision

We will replace GitHub-managed default setup with an org-managed CodeQL reusable workflow, on these
terms.

**Shape (extends ADR-0001 to a scanner).**

- We will put all CodeQL logic in one reusable workflow, `combsmith/.github`
  `.github/workflows/codeql-reusable.yml`, versioned with ADR-0002 releases and channel tags.
- We will give each repo a thin stub, `.github/workflows/codeql.yml`. It pins the reusable at its
  channel tag, triggers on `push` to the default branch, `pull_request`, `merge_group` and a weekly
  `schedule`, and carries no logic. The stub is identical in every repo apart from the channel pin and
  an optional `suite` input that repos may forward only if they opt down to `default`.
- We will keep the required context name `CodeQL`, produced by a final aggregation job in the stub
  that depends on all analysis jobs from the reusable and fails unless every one succeeded.
- We will set code-scanning default setup to `not-configured` in every repo that runs the stub.
  GitHub rejects advanced-setup uploads while default setup is on.

**Query suite.** We will run `security-extended`. A repo may opt down to `default` only with a written
reason in the change that sets it, through an input the reusable declares. Per ADR-0002, the input is
added to `workflow_call.inputs` and promoted on the channel before any stub forwards it.

**Filter scope (bounded by ADR-0002).** We will drop a SARIF result before upload **only** when all of
these hold:

1. its rule id is `actions/unpinned-tag`;
2. the flagged line, read from the checkout, is a `uses:` whose owner is `combsmith`;
3. the ref on that line is an ADR-0002 moving channel tag, `<name>/v<MAJOR>-<tier>`, where `<tier>`
   is one of the tiers ADR-0002 names (`stable`, `next`, `ring0`, `ring1`);
4. the result's message names that same `combsmith/` ref.

Every other result is kept and uploaded, including:

- `combsmith/*` refs at `@main` or any other branch;
- bare-tier pins (`<name>/<tier>`);
- frozen release tags (`<name>/vX.Y.Z`);
- third-party actions pinned by any tag.

A new channel tier becomes exempt only by changing ADR-0002 first; the filter follows that
record and never gets ahead of it. The filter fails closed: if it cannot read the input as a SARIF log,
it exits non-zero, nothing is uploaded, and `CodeQL` goes red. A check in the workflow, independent of
the script, confirms that the output equals the input minus deletions, and that every deleted result
meets the four conditions above. The script and that check ship inside the reusable at its pinned ref,
so a caller's pull request cannot change them.

**How each default-setup benefit is kept.**

- **Language detection.** We will have the reusable detect the repo's CodeQL languages on each run
  from the checked-out tree and build the analysis matrix from the result. `actions` is included
  whenever the repo has workflows. The stub lists no languages, so a newly added language is analyzed
  on the next run without editing any file in the repo. A repo that needs a manual build for a
  compiled language is the escape hatch `ci-standards.md` §2 already describes.
- **Managed analyzer versions.** We will pin `github/codeql-action` by full commit SHA in the
  reusable only. Dependabot's `github-actions` updates in `combsmith/.github` bump that pin, and ring
  promotion of the channel tag carries it to the fleet. No stub contains a `codeql-action` ref, so
  there is no per-repo SHA churn and no drift between repos on the same channel.
- **One workflow to maintain.** We will keep the single reusable as the only place CodeQL behavior
  changes. The compliance audit will check for the expected stub and for default setup
  `not-configured`, in place of flagging `codeql.yml` as drift.

This record implements nothing. The reusable workflow, the narrowed filter, the pilot and the
standards change are the work of combsmith/.github#1689, combsmith/broodminder-data#272 and
combsmith/.github#1690. Where their acceptance criteria differ from this record, this record governs.

### Evidence required before acceptance

The pilot (combsmith/broodminder-data#272) must record all of the following before this record moves
to `accepted`:

1. **Before/after alert diff by rule and location.** Compare the open alerts under default setup with
   the alerts after the first default-branch run of the stub, keyed by rule id, file and line. The only
   alerts removed are `actions/unpinned-tag` on `combsmith/` channel-tag refs, and the open org-pin
   count drops from 10 to 0. Every other alert is still present with the same rule and location.
2. **Negative control: a third-party pin.** A third-party action pinned by tag is still reported. If
   the repo has none, add one on the pilot branch and remove it afterwards.
3. **A merge-queue run.** `CodeQL` reports on an actual `gh-readonly-queue/*` run of the stub. If
   broodminder-data has no merge queue, state that and take the run from a repo that has one.
4. **Default setup is `not-configured`.** Show the reading from
   `GET /repos/combsmith/broodminder-data/code-scanning/default-setup`.
5. **Fail-closed on malformed SARIF.** A malformed SARIF given to the filter makes the `CodeQL` check
   fail, and nothing is uploaded.

If any item is missing or fails, the record stays `proposed` and the standard does not change.

## Consequences

- **The 54 org-pin false positives go away, and `security-extended` stays.** The org keeps the
  stronger suite and stops blocking stub changes on alerts nobody can fix.
- **The org now owns analyzer versions.** A new CodeQL bundle reaches a repo only after a Dependabot
  PR merges in `combsmith/.github` and the channel tag is promoted through the rings. Under default
  setup GitHub delivered it directly. New queries and analyzer fixes can therefore arrive later than
  they would have. That lag is the cost of reviewed, ring-promoted changes.
- **Language detection becomes org code, and org code can be wrong.** A bug in detection misses a
  language across the whole fleet, silently. Default setup put that risk on GitHub.
- **Every repo carries a workflow file again.** This reverses `ci-standards.md`'s "one fewer workflow
  file per repo". Because the stub is identical everywhere and has no logic, the cost is one file to
  sync, not one workflow to maintain.
- **ADR-0002 now governs suppression of security findings.** A change to the channel-tag grammar or
  tier set in ADR-0002 must be matched in the filter in the same release. Narrowing the filter to
  channel tags means a repo that pins a `combsmith/*` reusable at `@main`, a bare tier or a frozen
  release starts getting `actions/unpinned-tag` alerts. That is intended: ADR-0002 does not exempt
  those pins.
- **Repos moving from the `default` suite will see new alerts.** For example broodly, TalkTerm and
  google-app-scripts, which have JS/TS. The `code_scanning` rule blocks a pull request only on alerts in
  its own diff, so existing alerts are triaged rather than blocking unrelated work.
- **Turning off default setup needs an admin-scoped token.** If the token cannot do it, a person must
  do it by hand. A repo where default setup stays on rejects the stub's upload, and `CodeQL` goes red.
  The compliance audit has to catch that state.
- **`combsmith/.github` itself gets no ring shielding.** It calls the reusable by local path, as in
  ADR-0018.
- **`ci-standards.md` §2 must be rewritten.** The rewrite (step 3, combsmith/.github#1690) records why
  the old default-setup reasons are now met by the reusable. It is not done by this record.

## References

- [combsmith/.github#1690](https://github.com/combsmith/.github/issues/1690): step 3 (the standard)
  and the solution-architect advisory that called for this record
- [combsmith/.github#1689](https://github.com/combsmith/.github/issues/1689): step 1 (the reusable
  workflow)
- [combsmith/broodminder-data#272](https://github.com/combsmith/broodminder-data/issues/272): step 2
  (the pilot)
- [combsmith/.github#1623](https://github.com/combsmith/.github/pull/1623): the `default`-suite
  alternative, on hold
- `combsmith/.github` `standards/ci-standards.md` §2: the current default-setup standard and its
  merge-queue exception
- `.github/workflows/codeql.yml` and `scripts/codeql-filter-org-pins.sh`: this repo's inline
  advanced setup and filter
- ADR-0001 (thin caller and reusable, two tiers), ADR-0002 (channel tags and the exception to SHA
  pinning), ADR-0018 (no ring shielding for local-path callers)
