# Operating the fleet

Moved word for word from [`AGENTS.md`](../../AGENTS.md) to keep that file a short core (#2838).
Heading anchors are unchanged.

## Operating the fleet — delivery rules learned from epic #1643

These are hard-won rules for **driving delivery** in this repo, recorded so each session stops
re-deriving them by hitting the same walls. Every one cost real time or a stranded PR during the
qa-lead epic (#1643, 2026-09-13 → 2026-09-21). They complement — and cross-link, rather than
duplicate — the deeper standards in the sections below and in `docs/`.

### Merging to `main` does not activate agent code — say when it will reach each channel

**This is the single most expensive omission on this list — do not skip it.** Agents run their
scripts from a **channel tag**, not from `main`. `pr-review-trigger.yml` pins
`@pr-review/v1-next`; `persona-mention.yml` pins `@persona-mention/v1-next`; each caller stub pins
its reusable at a moving channel tag, never at `main`. A fix merged to `main` is **inert** until a
channel tag moves onto the commit. This bit twice in one week: #1795's CI-gate fix (merged, yet
still deadlocking every PR until `pr-review/v1.10.0` was cut) and #1875's approval read-back
(merged, yet still announcing phantom approvals until the channel caught up to the new commit).

**You normally do not cut that release yourself.** The Release Manager automation (see
["Release automation — who cuts and moves tags"](release-channels.md#release-automation--who-cuts-and-moves-tags))
**auto-cuts** a new `<agent>/vX.Y.Z` and moves `<agent>/v<MAJOR>-next` on its next 4-hourly sweep
once the change is on `main`. **Every ring beyond `next` moves only by gated promotion.** So the
lag is real but bounded: usually a few hours to reach `next`, and longer to reach `stable`.

**Rule: after merging any change under `scripts/`, `prompts/`, `personas/` or a `*-reusable.yml`,
state which channel(s) must carry it and when.** The normal answer is "rides the next autocut to
`<agent>/v<M>-next`; reaches `stable` via ring promotion". Hand-run `scripts/cut-release.sh` only
for the exceptions listed in that section. See
["Release channel tags & the mutable-ref exception"](release-channels.md#release-channel-tags--the-mutable-ref-exception)
for the tag model and `docs/release/versioning.md` for the scheme.

### Verify by execution, never by run status or diff

Agents report success for work they did not do. dev-lead once reported `completed/success` on a
rebase while pushing **zero commits** (it had silently deferred at the automation-PR cap below);
pr-review posted "approved on PARTIAL advisory evidence" on #1788 / #1858 / #1860 where the reviews
API held **no review object at all**. **Rule: confirm the artifact — a new head SHA, a review
object, a changed file — not the run conclusion.** Check out the branch and run the suite; run the
counterfactual to prove a new validator actually fails when it should. This is the delivery-time
face of the check-vs-intent failure mode ([`docs/agentic-interaction-model.md` §13](../agentic-interaction-model.md#13-the-check-vs-intent-failure-mode--the-agent-optimizes-the-check-not-the-intent-1468))
and is why dev-lead's own completion record is **post-push only** (Phase 6 of the dev-lead prompts
is deliberately provisional, keyed to a pushed PR number + head SHA).

### Required vs non-required checks

This repo gates `main` with a **ruleset**, not classic branch protection — so
`GET /repos/<owner>/<repo>/branches/<branch>/protection` **404s**; read the required contexts from
`GET /repos/<owner>/<repo>/rules/branches/<branch>` instead. The required set is exactly:
**SonarCloud, CodeQL, `agent-shield / AgentShield`, `dependency-audit / Audit gate`,
`nosonar-marker-gate / nosonar-marker-gate`, `duplicate-decl-gate`** (read 2026-12-27). The
inventory and its merge-queue rules are in
[`workflow-files.md`](workflow-files.md#required-check-workflows-must-trigger-on-merge_group). `template-drift` and superseded `dev-lead / *` jobs fail routinely and
**do not block merge**. `compute_ci_status` (`scripts/lib/ci-status.sh`, #1795) already gates only
on the ruleset's required contexts (unioned with any rollup entry whose `.isRequired == true`), so
a red **non-required** check must never be read as `ci-failing`.

### `needs-human-review` means different things to different agents

The pr-review sweep and dev-lead's hold-gate read the same label differently: the sweep classifies a
rate-limit-only hold as exempt and keeps retrying (#1550), while dev-lead's hold-gate stops
**unconditionally** and posts a hold notice. So a transient bot-applied hold silently disables
dev-lead on a PR indefinitely while pr-review keeps working. **Rule: check provenance before
clearing.** `github-actions[bot]` or `donpetry-bot` shortly after creation is automated (an
artifact, but only a rate-limit-only hold is safe to clear — see the kinds below); a human account
within seconds is deliberate and must be left alone.
`pr_hold_kind` (in `scripts/lib/pr-automation-budget.sh`) is the pure classifier, and it returns
exactly four kinds: **budget-exhaustion** (a real limiter — leave it), **cycle-cap** (a genuine
review-cycle escalation — leave it), **rate-limit-only** (the *only* auto-clearable artifact — safe
to clear), and **manual** (held with none of those markers). Only **rate-limit-only** is
auto-clearable; **budget-exhaustion** and **cycle-cap** remain blocked.
A failed-review hold carries no automation marker, so it classifies as **manual** — the same bucket
as a deliberate human `/hold`, and an undeterminable hold degrades to it fail-closed — so **leave it
alone**. Never treat "failed review" as auto-clearable: only `rate-limit-only` is. The hold-kind
taxonomy and the rate-limit-only exemption are specified in
[`docs/agentic-interaction-model.md` §6.2.3 / §6.4](../agentic-interaction-model.md#64-the-rate-limit-only-exemption-to-623-1550).

### Steering dev-lead

dev-lead reads the issue title, body, and trusted human comments (`ISSUE_TITLE` / `ISSUE_BODY` /
`ISSUE_COMMENTS`; see `prompts/dev-lead/fix-issue.md`). Trusted comments may supersede the body,
so an issue steered by comment is **not** idle — the prompt receives it. The one exception is a
comment whose body starts with `<!-- dev-lead` or `## Dev-Lead`: the renderer treats it as dev-lead's
own automation (`ic_noise_pattern` in `scripts/lib/issue-comments.sh`) and drops it with no log line.
To guarantee dev-lead sees a steering change, amend the body (it is never filtered). To re-steer:
**amend the body or add a comment**, then re-dispatch with
`gh api -X POST repos/<owner>/<repo>/dispatches -f event_type=dev-lead-issue-retry -F 'client_payload[issue_number]=<issue_number>'`
(the `dev-lead` label is the first dispatch). The retry exits before it reads the issue when an open
`dev-lead/issue-<N>-` PR already exists (`check_existing_pr` in `scripts/dev-lead-fix-issue.sh`), so
neither a comment nor a body amendment steers an existing PR this way: steer that PR through its own
review threads, or close it first and re-dispatch. **Always include a budget guard** in a multi-part
body: sequence the commits, say which one matters most, and give explicit permission to stop and
file a follow-up. #1734 timed out attempting two ACs and lost the work; #1647, #1651 and #1795
succeeded with a guard.

**After a timeout, re-dispatch before you split.** The timed-out pass saved its work on a
`dev-lead/issue-<N>-…` branch, and the next pass resumes from it when that is safe (#1706). Remove
`dev-lead:needs-human`, then re-apply `dev-lead`. Steer with a **comment**, not a body amendment:
editing the body makes the next pass start over. The issue comment it posts first says which it did
and why. The rules are in `docs/dev-lead/spec.md`.

### dev-lead auto-merges only into the default branch — stacked PRs stay open (#3012)

`gh pr merge --auto` on a PR whose base is a feature branch merges it **at once**: the base has no
ruleset, so GitHub has no review or check to wait for. #3004, #3005 and #3008 (stacked PRs, one of
them security-labelled redaction code) merged that way on 2026-12-27 with no approval. So dev-lead
enables auto-merge (`try_enable_auto_merge`), restores it after a hold (`restore_auto_merge`) and
`scripts/repair-pr-approvals.sh` arms it **only when the PR's base is the repository's default
branch**, read from the live PR (`.base.ref` against `.base.repo.default_branch`,
`auto_merge_base_gate` in `scripts/lib/pr-merge-gate.sh`). Any other base gets a `::notice::` and no
`gh pr merge` call, in the strict `enable-auto-merge` intent too. A base or default branch it cannot
read is never armed (fail closed; the strict intent fails its run). When the restore leaves off an
auto-merge that was on before the hold (the PR was retargeted, or armed by hand), dev-lead says so in
one PR comment (`<!-- dev-lead auto-merge-not-restored -->`). **Rule: stack PRs freely, but merge a
stacked PR yourself after review, or retarget it to the default branch once its base has merged;
auto-merge applies from then on.**

### Satisfying the maintainer-comment gate without dev-lead (#1910)

`maintainer-comment-gate.sh` withholds pr-review's approval while any non-agent PR issue comment
lacks a verified disposition — surfaced server-side as the comment being **minimized with classifier
`RESOLVED`**. Normally the *only* actor that performs that minimize is dev-lead, so a comment on a PR
where dev-lead is **suppressed, rate-limited, cancelled, or never dispatched** stays a permanent
blocker and no approval can stand. To unblock it yourself, once you have verified your own finding is
addressed, run `scripts/maintainer-resolve-comment.sh <comment-url-or-node-id>` (see its `--help`). It
minimizes **your own** comment `RESOLVED` — the exact signal the gate already honours, so the
`RESOLVED`-minimized requirement is preserved, not weakened. It acts only on a comment you authored
(a finding you did not author still requires dev-lead's verified-fix flow or the other person's own
action), is idempotent, and fails closed if it cannot confirm the comment's author or the invoking
viewer. An `@mention` (FORCE_REVIEW) is the alternative human-in-the-loop bypass.

### Bot status comments never deadlock approval, and the maintainer escape hatch for them (#1918)

The comments that actually strand the #1894 queue are posted by **bots** — chiefly SonarCloud's
`Quality Gate passed` status comment, which SonarCloud **re-posts on every push**, so dispositioning
the old one never helps. #1910's self-scope (above) meant a maintainer could not clear a bot's comment
at all (this was the deadlock reported in #1911). Two changes close this:

- **A clean bot status comment is auto-cleared, deterministically, with no LLM and no dev-lead.**
  `maintainer-comment-gate.sh` reads a data-driven classifier keyed off the reviewer-source registry
  (`scripts/lib/reviewer-sources.tsv`, new `info_status_pattern` column). A comment authored by a
  registered source whose body matches that source's pattern is treated as **addressed** and never
  blocks. For `sonarqubecloud` the pattern pins the `**Quality Gate passed**` headline **and** the
  `[0 New issues]` and `[0 Security Hotspots]` lines. A gate can pass while still reporting new issues
  or hotspots, and those are findings, so the headline alone never clears a comment. The patterns live in **data,
  not hard-coded logins** in the gate (`reviewer_sources_info_status_patterns`). It stays **fail
  closed**: a `Quality Gate failed` comment does not match and still blocks, as does any bot comment
  carrying findings, any comment from a bot with no pattern, and every human comment. An unreadable
  registry degrades to `{}` — i.e. **nothing is auto-cleared** — never to clearing something it cannot
  classify.
- **Maintainers can clear a *registered info-status bot's* comment when needed.**
  `scripts/maintainer-resolve-comment.sh` accepts a comment authored by a bot that declares an
  `info_status_pattern` in `reviewer-sources.tsv` (a clean-status re-poster like `sonarqubecloud`),
  in addition to your own, and only when the comment's body matches that pattern. A
  finding-producing reviewer's findings still require dev-lead's verified-fix flow, so this path
  cannot `--reason` them away: `graphite-app` declares no pattern, and `codeant-ai`'s matches only its
  "Review Status" progress table and promo, never a nitpick or PR Risk overview. The author must be a GitHub App actor (`__typename == Bot`), so a *person* whose login
  matches a registered bot's is refused like any other human. This path **requires `--reason`**, which
  is posted as a reply carrying a `<!-- maintainer-resolve … -->` marker (pinned to the original
  comment's node id, so the reply is not itself a new blocker and a retry does not post a duplicate)
  **before** the original is minimized `RESOLVED`. It **still refuses another *human's* comment** —
  that restriction is exactly why #1910 was self-scoped — and fails closed if it cannot read the
  registry, the comment's author, or the invoking viewer.
- **A notice never clears findings, and edits re-open a bot's comment (#2008).** CodeRabbit puts
  outputs that are throttled independently into ONE summary comment and edits it in place. A
  rate-limit block can sit beside a Security Architecture Review that reports real findings.
  - No `info_status_pattern`, maintainer-resolve bot path, or `informational` disposition clears a body
    with a finding-bearing section (`reviewer_sources_finding_section_pattern`).
  - A `RESOLVED` registered-bot comment edited after its latest covering disposition blocks again.
    Its `lastEditedAt` is compared with the disposition's `createdAt`, and an unreadable edit time
    fails closed. The comment stays blocked until a fresh disposition covers the current body. See
    `docs/pr-review-agent/maintainer-comment-gate.md`.

### The org automation-PR cap is real and near-silent

There is a hard ceiling of **50 concurrent open non-Dependabot automation PRs org-wide**
(`combsmith/.github` `standards/pr-limits.json`). At the cap dev-lead posts a
`dev-lead-issue-deferred` marker and opens **nothing** — yet the run still reports success (the same
"success while doing nothing" trap as the verify-by-execution rule above). Freeing slots and
re-dispatching works immediately.

### The recurring defect class: a failure read as "nothing to do"

Four separate instances in one week: a non-required red check became `ci-failing`; an empty brake
derivation **skipped** the brake check; a failed approval write announced success; an unreadable
managed file was overwritten (#1812 / PR #1868). **Rule: when an input cannot be resolved, fail
loudly and name which derivation failed — never let "cannot check" silently become "nothing to
check."** Fail **closed** on gates; fail **open** (with a `::warning::`) only on genuinely
indeterminate liveness probes (#1776, e.g. `scripts/persona-authz-preflight.sh`). This is the mirror
of the check-vs-intent failure mode ([`docs/agentic-interaction-model.md` §13](../agentic-interaction-model.md#13-the-check-vs-intent-failure-mode--the-agent-optimizes-the-check-not-the-intent-1468)).

### Local environment caveats

The scripts assume what `ubuntu-latest` has: bash 5, GNU coreutils, sed, grep, findutils, gawk,
`flock`, and a `python3` with jsonschema and PyYAML. macOS ships bash 3.2 and the BSD tools, and a
plain `bats` run there fails about 2,000 tests that pass in CI. **On macOS, run the suites with
`scripts/test-local.sh`** (first time: `brew bundle --file=Brewfile`). It puts the GNU tools and
bash 5 first on `PATH` for that run only, resolves `TMPDIR` (`/var` is a symlink to `/private/var`),
and builds a cached venv from `requirements/ci/`. With no arguments it runs every suite; pass test
paths or bats options (`-f <regex>`) to narrow it, and `--jobs N` to run files in parallel. A bare
`bats` run on macOS without that toolchain stops in `setup_suite` with one message naming what is
missing (`tests/dev-lead/unit/toolchain_preflight.bash`). System `python3` is 3.9 and too old for
the eval scripts — use `python3.12` or a venv. In zsh, `read -r path` clobbers `$PATH`. **Rule: when a local suite
fails, diff it against `main` before calling it a regression, and treat CI as authoritative.**
