# Caller stubs, the template drift guard and stub-drift remediation

Moved word for word from [`AGENTS.md`](../../AGENTS.md) to keep that file a short core (#2838).
Heading anchors are unchanged; headings sit one level higher than they did there.

## Template drift guard (`repo-template`)

`combsmith/repo-template` is a **distribution artifact** of the canonical `standards/` in the public
`combsmith/.github` repo: `scripts/seed-repo-template.sh` fetches each canonical workflow stub /
baseline file and ships it (caller stubs repinned to the published `@<name>/stable` channel, inline stubs +
baseline files verbatim). The `template-drift` job in `lint.yml` (#969, epic #964) guards that the files
**committed** in the template have not diverged from that standards-derived baseline — it re-derives the
expected content via `seed-repo-template.sh --emit-*`, compares its git blob SHA against the template repo's
committed blob SHA, and fails on any **DRIFTED** file, reusing the ALIGNED/DRIFTED/MISSING byte-identity
model from `scripts/fleet_stub_drift.sh` (pure logic + bats: `tests/template_stub_drift.bats`). It is a
PR-triggered check on the existing Lint workflow — **no new cron/scheduled workload**.

- **AHEAD is not DRIFTED — promote standards, do not re-seed (#1926).** The baseline is derived at the
  published `standards/v1-stable` channel, which lags standards `main` until someone promotes it. A
  template that already carries newer standards content therefore differs from the channel while being
  exactly what standards says it should be. A file matching neither N nor N-1 is compared once more,
  against the seed emission at the standards default-branch HEAD. A match is **AHEAD**, and its
  `::warning::` says to promote standards (`scripts/cut-standards-release.sh` in `combsmith/.github`)
  instead of re-seeding. Re-seeding from the channel would regress the template: on 2026-09-24 it would
  have stripped the `merge_group` trigger from `agent-shield.yml` and `dependency-audit.yml`.
  - **AHEAD warns; it does not fail the check.** This is deliberate. The committed bytes are
    byte-identical to a standards emission, so nothing here needs repair. The fix is a channel promotion
    in another repo, which no PR in this repo can make, so failing would only turn unrelated PRs red. It
    mirrors the N-1 rule (the same lag in the other direction), which is also accepted and flagged.
  - **Only a file that matches no standards emission is DRIFTED**, and that still fails.
  - **HEAD is compared only when it is newer (#2237).** A SHA that differs from HEAD does not prove HEAD
    is newer: an explicit `STANDARDS_REF` can name a standards branch that is not in `main`'s history. So
    the AHEAD comparison runs only when the baseline commit is an ancestor of the standards HEAD. This is
    read once per run from the compare API. A baseline that is ahead of HEAD or diverged from it never
    yields AHEAD; a `::notice::` says why.
  - **A comparison that cannot be made is said so.** If the standards HEAD commit, its relation to the
    baseline, or its emission cannot be read, the file stays DRIFTED and fails. The row is tagged
    `ahead-unchecked`, and the message tells you to re-run with `STANDARDS_REF=<standards main commit>`
    before re-seeding.
  - **A file may also match a commit between the channel and HEAD (#2237).** The comparison checks only
    the channel and HEAD, so a template synced from a standards commit between them is still DRIFTED.
    When HEAD is newer than the channel, the DRIFTED message does not give the bare "Re-seed it" remedy.
    It says an intermediate-commit sync is possible and how to check it: re-run with
    `STANDARDS_REF=<commit>` for the commits in that range that touched the file's source. If one reports
    ALIGNED, re-seed at standards HEAD and promote standards. Never re-seed from the channel.
    - **Decision: a message, not detection.** To match intermediate commits, the guard would need each
      file's standards source paths, which only `seed-repo-template.sh` knows. It would also need one
      commits-list call per DRIFTED file and one emission per commit in the range. That adds network
      cost to every PR's lint run. The message removes the wrong advice without that cost.

- **A red `template-drift` is never fixed from a PR here (#2220).** The check reads `repo-template`, never
  this repo's own stubs, so nothing in a PR here can clear it. It is not a fix-ci trigger: the reusable's
  `ci-relay` job does not relay it, and `dev-lead-fix-ci.sh` drops it (`FIX_CI_IGNORED_CHECKS`). Its
  annotations still carry a `file=` anchor, so GitHub pins them to the PR's own same-named file (dropping
  the anchor is tracked in #2215). That is how two passes (#2157, #1796) "fixed" the drift by repinning
  this repo's `dev-lead.yml` from `dev-lead/v139-ring0` to the stale `dev-lead/v1-stable`. As a backstop, `scripts/lib/channel-pin-guard.sh`
  refuses any dev-lead pass (fix-ci and every fix-reviews intent) that changes a first-party channel pin
  (`uses: combsmith/…@<channel>` or `agent_ref`) on a workflow file, and escalates the PR. Ending on the
  base branch's pin (a rebase, or restoring `main`'s pin) is allowed.

- **`seed-repo-template.sh` has one home: this repo (#1927).** `combsmith/.github` once carried a
  different, smaller script under the same name, and the two were mistaken for diverged copies. That
  script only prints one standard file from a local checkout and is now `scripts/emit-standard-file.sh`
  there; a CI guard in that repo fails if a `seed-repo-template.sh` reappears. Change the seeder here.

- **Seeding is an operator procedure with recorded provenance (#1925).** No workflow runs
  `seed-repo-template.sh`. An operator follows
  [`docs/release/seeding-repo-template.md`](../release/seeding-repo-template.md): dry run first, leave
  `STANDARDS_REF` unset so the published channel is used. If the channel cannot be resolved the script
  falls back to standards HEAD and reports `source head-fallback`; the operator stops there.
  - **Provenance.** Every seed PR body states the resolved standards ref, how it was chosen (channel,
    explicit, HEAD fallback or local) and the commit. Files are fetched at that commit, not through the
    ref name. A local `STANDARDS_DIR` has no commit, so the body records `unknown`. A reused PR's body is
    rewritten on each run.
  - **One seed PR.** An open `seed-scaffold/*` PR is updated in place (#2233). If several are open, the
    newest is kept and each older one is closed with a comment linking it. A PR that cannot be closed
    fails the run. If the open PRs cannot be listed, the run stops before it writes anything.
  - **No downgrades.** A file that differs from the run's emission but matches the emission at standards
    HEAD is **refused**, with "standards channel is behind the template — promote standards". This is the
    seed-side twin of the drift guard's AHEAD status and reuses its HEAD and ancestry reads. If every
    differing file is refused, no PR is opened. A local `STANDARDS_DIR` has no ref, so this check does
    not run there; do not use it for a real seed.
  - **Cannot check means stop.** If the HEAD commit, its relation to the resolved ref, or the HEAD emission
    cannot be read, the seed aborts instead of overwriting the file.

- **Reference rows — `agent-ingress.yml` (#1729, AC #12):** `.github/workflows/agent-ingress.yml` is
  enrolled in the drift manifest for **post-collapse byte-identity coverage**, but
  `seed-repo-template.sh` deliberately never seeds it (it lives in the `--emit-workflow`-only
  `REFERENCE_MANIFEST`, reachable for hashing but never written into the seeded set). Until the ADR-0007
  pilot repo collapse lands, the template has no such file, so it reports MISSING every run. A MISSING
  **reference row** therefore prints a distinct **non-actionable `::notice::`** — never the generic
  "re-seed via `seed-repo-template.sh`" remedy, which can never clear it and, if followed, would hand-copy
  a live executing ingress into every new repo ahead of the pilot. The reference set lives in
  `TEMPLATE_DRIFT_REFERENCE` in `scripts/template_stub_drift.sh`; when the pilot collapse lands, the
  template is seeded in the **same change** that retires the per-role stubs it replaces and the row stops
  being a reference row.

- **Allowlist exception — `ci.yml`:** `.github/workflows/ci.yml` is the **one** shipped stub that
  intentionally carries real per-stack build/test steps and is customized per consumer (see the template's
  `BOOTSTRAP.md` "Customize `ci.yml` for your stack" step). A byte-identity guard would false-positive on the
  template's richer `ci.yml` default, so it is **excluded** from the drift check via the documented allowlist
  in `scripts/template_stub_drift.sh` (`TEMPLATE_DRIFT_ALLOWLIST`). Add a path to that allowlist **only** with
  a recorded rationale, the same way the exceptions above are documented.

- **Dependabot must not bump the shipped artifacts (#1435).** Dependabot runs in `repo-template` off the
  seeded `.github/dependabot.yml`. If that config enables the `github-actions` ecosystem, Dependabot bumps
  action versions **inside the shipped workflow stubs** — each bump rewrites a committed blob, so the file no
  longer matches the standards-derived baseline and `template-drift` fails **in this repo for a change made in
  another repo**. Since #1549 `compute_ci_status` (`scripts/lib/ci-status.sh`) gates only on checks the
  rollup marks **required** (their `.isRequired` field), a non-required `template-drift` failure no longer
  halts pr-review here — but a Dependabot bump still rewrites the shipped blob and turns the check red for no
  useful reason (and the gate degrades to the old all-checks behavior whenever nothing is flagged required),
  so it must still be prevented at the source. **Mechanism:**
  `scripts/seed-repo-template.sh` scopes the `github-actions` package-ecosystem **out** of the shipped
  `.github/dependabot.yml` (`_dependabot_scope_out_actions`; tests in `tests/test_seed_repo_template.bats`).
  The template's workflows are a distribution artifact of `standards/` and their action versions stay current
  by **re-seeding** (`bump standards/` → re-run `seed-repo-template.sh`), not by Dependabot — the same
  edit-standards-not-the-copy contract as the drift guard itself. This also correctly stops Dependabot from
  bumping the first-party channel-tag pins in the caller stubs, which are the sanctioned mutable-ref exception
  (see "Release channel tags & the mutable-ref exception"). Other ecosystems (npm/gomod/pip/…) pass through
  unchanged, and a consumer that wants Dependabot-managed action updates for its **own** (non-artifact)
  workflows adds the `github-actions` ecosystem back when it customizes its stack per `BOOTSTRAP.md`.
  - **Why not the alternatives.** *Option 2 — keep Dependabot, automate a re-seed after each bump* — was
    rejected: it leaves a permanent drift window between the bump and the re-seed during which
    `template-drift` is red and review here is halted. *Option 3 — point Dependabot at
    `combsmith/.github` and let bumps flow to the template by re-seeding* — reaches the same
    end state but additionally requires a change in the public standards repo; the scope-out above is
    implementable entirely from this repo (which owns `seed-repo-template.sh`) and is a prerequisite for
    Option 3 anyway (the template still must not run its own `github-actions` Dependabot). If the standards
    repo later grows its own `github-actions` Dependabot + re-seed automation, this scope-out remains the
    correct template-side behavior.

## Reusable caller-input contract (`validate-caller-inputs`)

The `validate-caller-inputs` job in `lint.yml` (#1253, epic #1052; regression guard for #1034)
enforces that every reusable-workflow caller stub — `uses: <owner>/<repo>/.github/workflows/<wf>.yml@<ref>`
with a `with:` block — forwards only inputs that are **declared as `workflow_call` inputs at the
pinned `<ref>`**, and forwards every `required: true` input. `pull_request` CI runs the *base-branch*
stub, and GitHub validates a reusable's inputs only at startup against the **pinned** ref — so an
input-forwarding change to a channel-pinned caller stub is exercised by nothing in PR CI and only
breaks post-merge (the #1034 defect). This guard closes that gap.

- Logic lives in `scripts/validate-caller-inputs.sh` (pure parse/validate helpers + git resolution;
  tests: `tests/dev-lead/unit/test_validate_caller_inputs.bats`, fixtures under
  `tests/dev-lead/fixtures/caller-inputs/`, including a #1034 regression fixture).
- Same-repo channel tags (`dev-lead/*`, `pr-review/*`, `ci-failure-analyst/*`, …) are resolved by
  `git fetch`-ing the tag and reading the reusable at that ref. A ref that genuinely can't be resolved
  **soft-passes with a logged `::warning::` — never silently.** Cross-repo reusables (hosted in another
  repo, e.g. `combsmith/.github`) are treated as unresolved here unless `VCI_RESOLVE_CROSS_REPO=1`
  opts in; the warning keeps the skip visible. Extending resolution to cross-repo channel tags is the
  scope of the later #1052 parts.
- PR-triggered on the existing Lint workflow — **no new cron/scheduled workload.** It must not be
  removed by template syncs. If the org template gains an equivalent, remove this exception and defer.

## Ring-0 caller-stub freeze (`caller-stub-freeze`)

The `caller-stub-freeze` job in `lint.yml` (#1255, epic #1052 Part B) is the byte-identity **backstop** to
`validate-caller-inputs` for the specific **ring-0 / self-host** caller stubs — the ones whose reusable lives
in **this** repo and is pinned to a canary channel tag (`docs/initiatives/agentic-release-strategy.md` §5):
`dev-lead.yml` (`@dev-lead/v139-ring0`), `pr-review-trigger.yml` (`@pr-review/v1-next`), and
`ci-failure-analyst.lock.yml` (`@ci-failure-analyst/v1-stable`). A trigger/`with:` forwarding change to a
channel-pinned self-host stub is exercised by nothing in PR CI and only breaks post-merge (the #1034 defect
class), so each stub's `on:` trigger + `uses:`/`with:` forwarding block is frozen byte-for-byte against a
committed baseline (`tests/fixtures/caller-stub-freeze/*.block`).

- Any edit to a frozen block fails CI **unless** the baseline is intentionally regenerated in the same
  reviewed diff — an explicit, visible channel change rather than a silent post-merge break. Regenerate via
  `bash scripts/caller_stub_freeze.sh --update` and commit the changed `*.block` file(s).
- Logic lives in `scripts/caller_stub_freeze.sh`, reusing the ALIGNED/DRIFTED byte-identity model from
  `scripts/fleet_stub_drift.sh` (tests: `tests/caller_stub_freeze.bats`). To freeze another self-host caller
  stub, add a row to `CALLER_FREEZE_STUBS` and commit its baseline.
- PR-triggered on the existing Lint workflow — **no new cron/scheduled workload.** It must not be removed by
  template syncs. If the org template gains an equivalent, remove this exception and defer.

## Fleet stub-drift remediation loop

The Actions Fleet Monitor (`.github/workflows/actions-fleet-monitor.yml`) detects per-repo
thin-caller stub drift and writes `fleet_stub_drift.json` every run. Epic #1148 adds an **opt-in,
DRY_RUN-default remediation loop** that consumes that artifact on the *same cadence* — it proposes
(never direct-pushes) the canonical stub bytes back to a drifted consumer repo as one PR per repo.
The loop is deliberately hard to fire by accident; it is bounded by four controls:

- **DRY_RUN default (`scripts/fleet_stub_remediate.sh`).** `DRY_RUN` defaults to `true`. Every
  scheduled and `workflow_call` run logs the remediation *intent* and makes zero write API calls.
  Live remediation is only ever reached on an explicit `workflow_dispatch` with the `remediate=live`
  input — the human go decision. The gate is `scripts/fleet_remediate_gate.sh`
  (tests: `tests/fleet_remediate_gate.bats`): live requires `workflow_dispatch` + `remediate=live`
  **and** the cross-repo write credential (`GH_PAT_WORKFLOWS`) **and** a configured pilot repo;
  any missing precondition degrades to dry-run with a `::warning::` and never fails the monitor
  (mirroring `fleet_monitor.sh`'s token-degradation posture). The remediation step is also
  `continue-on-error: true`, so it is strictly non-blocking for the daily monitor.
- **Pilot gate (`REMEDIATE_PILOT_REPO` / `vars.FLEET_REMEDIATE_PILOT_REPO`).** Live remediation is
  fail-closed to an explicitly named pilot repo: with none set, the driver refuses to write and stays
  dry-run. Every DRIFTED repo outside the pilot scope is logged `would remediate (out of pilot scope)`
  and skipped without writes. This is the pilot-first blast-radius bound before widening fleet-wide.
- **Per-run cap (`REMEDIATE_MAX_REPOS` / `vars.FLEET_REMEDIATE_MAX_REPOS`, default `1`).** The maximum
  number of repos remediated live in a single run. Repos beyond the cap are logged as *deferred*
  (never silently truncated) and picked up on a later run.
- **Never-overwrite allowlist (`REMEDIATION_ALLOWLIST` in `scripts/fleet_stub_remediate.sh`).** Files a
  consumer repo has intentionally customized are never re-synced — an allowlisted `owner/repo` or
  `owner/repo|stub_file` never appears in the remediation plan. It is intentionally empty (every tracked
  fleet stub is a verbatim deployment and *is* remediable) until a first deliberate customization is
  recorded. Add an entry **only** with a recorded rationale, the same recorded-rationale rule the
  template `ci.yml` drift exception follows.

Each live remediation is verified byte-for-byte (pushed blob SHA == canonical blob SHA) before its PR
is opened, and the per-repo drift-closed verdicts are surfaced in the run log (and an optional summary
artifact). **The human go/no-go to enable live pilot remediation — and, later, to widen fleet-wide — is
recorded as a comment on the tracking issue/PR**, consistent with the repo's go/no-go pattern and the
initiative-planner inert-epic model: the loop stays inert (dry-run) until a human explicitly flips a
run to `remediate=live` for the configured pilot.
