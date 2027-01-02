# Release channel tags, release automation and caller-stub forwarding

Moved word for word from [`AGENTS.md`](../../AGENTS.md) to keep that file a short core (#2838).
Heading anchors are unchanged; headings sit one level higher than they did there.

## Release channel tags & the mutable-ref exception

First-party reusables are versioned via tags — see
[`docs/release/versioning.md`](../release/versioning.md). This began with the `pr-review` and
`dev-lead` agents and now covers every first-party reusable we own — the reusables in this repo
(`pr-review`, `dev-lead`, `ci-failure-analyst`) and the cross-repo reusables hosted in
`combsmith/.github` (`feature-ideation` and the six #482 reusables). **One convention applies to
all of them.** Two kinds of tag exist per reusable:

- **Immutable releases** `<name>/vX.Y.Z` — never moved or deleted; the audit trail and rollback targets.
- **Moving channel tags** `<name>/v<MAJOR>-<tier>` (major-scoped, #1184; tiers `stable`, and where live
  `next`/`ring0`/`ring1`) — the **canonical** form callers pin to; advanced on promotion by **moving** the tag.
  Examples: `@dev-lead/v1-stable`, `@pr-review/v1-next`, `@ci-failure-analyst/v1-stable`.
- **Legacy bare-tier channel** `<name>/<tier>` (e.g. `@pr-review/next`) — the pre-#1184 form, **DEPRECATED**.
  It is still the sanctioned mutable-ref exception (never flagged as an "unpinned action"), but it is being
  migrated to the major-scoped canonical form. The `reusable-pin-compliance` check
  (`tests/dev-lead/integration/test_reusable_pin_compliance.py`) reports a bare-tier pin as DEPRECATED with the
  major-scoped ref it should become. The migration window is closed: with every first-party pin repinned
  (#1493 AC #11), a bare-tier pin is now a **failure**, not a warning (#1493 AC #12).

**Scoped exception to the SHA-pin standard.** The org standard requires SHA-pinning actions to avoid
mutable-ref supply-chain risk. That rule targets **third-party** actions. The channel tags above are
intentionally **mutable** and are an accepted, documented exception because they reference
**first-party** reusable workflows we own. The exception is bounded by:

- The `release-channel-tags` repository **ruleset** restricts `update` and `deletion` on the
  first-party channel-tag namespaces (e.g. `pr-review/**`, `dev-lead/**`, `ci-failure-analyst/**`),
  with bypass limited to **OrganizationAdmin** and the automation **Integration** app. Net effect: the
  reusables' workflows (running as `GITHUB_TOKEN`) **cannot** move or delete release tags; only an admin
  or the promotion automation can. Extending the ruleset's target list to a newly-versioned reusable is
  an admin step that may lag the tooling/docs — the sanctioned-exception guidance below applies to a
  first-party channel tag regardless of whether its namespace has been added to the ruleset yet.
- Immutable `vX.Y.Z` tags are the real rollback targets; `scripts/cut-release.sh` refuses to overwrite
  an existing release tag.
- Routine channel-tag moves are made by the health-gated Release Manager automation (#501/#993,
  below), which is a ruleset bypass actor through the `combsmith-release-manager` GitHub App.
  The only other sanctioned path is a maintainer running `cut-release.sh` as an org admin or with
  that App's token.

### Release automation — who cuts and moves tags

Release tags on this repo's agents (`pr-review`, `dev-lead`, `ci-failure-analyst`) and on the
`combsmith/.github`-hosted reusables are cut and moved by the **Release Manager**. That is the
`Canary Rollout` workflow in **`combsmith/.github`**
(`.github/workflows/canary-rollout.yml` + `scripts/canary-rollout.sh`, relocated there from this
repo under #613), acting as the **`combsmith-release-manager[bot]`** GitHub App. Its registry
(each agent's host, reusable path, rings and gate knobs) is **`standards/canary-rings.json` in
`combsmith/.github`**, not in this repo. Each sweep (cron `33 */4 * * *`, every 4 hours;
GitHub may delay scheduled runs) runs `promote-all` → `autocut` → `sync-issues`
(promotion comes first so a new cut cannot restart the wait of a candidate that is ready to advance,
combsmith/.github#1066):

| Step | What it does | Armed by | Human control |
|---|---|---|---|
| **promote-all** (#1045; gate: `.github#548`) | Advances each agent **one ring per sweep** (`next` → `ring0` → `ring1` → `stable`) when its graduated gate returns PROMOTE (per-transition dwell and sample floors, e.g. 4h / 8h / 12h). BLOCKED or REGRESSION agents are left in place. | org variable `CANARY_AUTO_PROMOTE` (unset = read-only `evaluate-all`) | `require_confirmation: true` on a transition holds it in AWAITING_CONFIRMATION until someone dispatches `promote <agent> --confirm`. **Today only `dev-lead`'s `ring1 → stable` sets it**; every other agent reaches `stable` with no human step once armed. |
| **autocut** (#1069, #1019) | Cuts the immutable `<agent>/vX.Y.Z` at host `main` HEAD and moves `<agent>/v<MAJOR>-next` onto it. It fires when the reusable file **or** a watched path (`scripts/`, `prompts/`, `personas/` by default; overridable per agent via `agent_ref_paths`) differs from the current `next` candidate. The bump is detected from the change: breaking (`!`, `BREAKING CHANGE`, or a `workflow_call` interface break) → major, which seeds a new `v<M+1>-next`; `feat` → minor; anything else → patch. | org variable `CANARY_AUTO_CUT` | `autocut.bump` in `canary-rings.json` forces a level. Clearing the variable stops all auto-cuts. |
| **sync-issues** | Opens or updates one issue per blocked agent (`needs-human` on REGRESSION, `canary-confirm:<agent>` when awaiting confirmation) and auto-closes it once cleared. | runs every sweep | Read the issue; act with a dispatch. |

**What this means when you work here:**

- **Do not hand-cut after a routine merge.** Autocut will do it. A manual
  `cut-release.sh <agent> <ver> --channel next --push` that races the sweep fails with
  `release tag '<agent>/vX.Y.Z' already exists`. That is harmless, but a release tag existing does
  **not** prove `next` moved, because autocut creates the release first and moves the channel
  second. Check that `<agent>/v<M>-next` resolves to the release's commit:
  `git ls-remote --tags origin '<agent>/v<M>-next' '<agent>/vX.Y.Z^{}'`. If it doesn't, move it
  with `cut-release.sh <agent> <X.Y.Z> --promote --channel next --push` rather than cutting a
  new version. Always check the current tags before cutting by hand.
- **Hand-run `cut-release.sh` (as an org admin or with the release-manager App token) only when:** the fix cannot wait
  for the next sweep; the change sits outside autocut's watched paths; autocut is disarmed; or you
  are promoting or rolling back deliberately. Use `--promote --channel <tier>` to move a channel to
  an **existing** release, and never cut a new version just to move a channel.
- **Rollback** is a channel move back to an earlier immutable tag. Either dispatch the `Canary
  Rollout` workflow in `combsmith/.github` with `command=rollback agent=<agent> ring=<tier> to=vX.Y.Z`, or run
  `cut-release.sh <agent> <X.Y.Z> --promote --channel <tier> --push`.
- **A release that needs a human go/no-go must be configured *before* its candidate reaches the
  ring.** Examples are a model swap such as epic #1895 / #1899, or a behaviour change that needs
  canary metrics. Add `require_confirmation: true` to that agent's transition in
  `combsmith/.github` `standards/canary-rings.json`, or disarm `CANARY_AUTO_PROMOTE`, which is
  fleet-wide. An issue label such as `dev-lead:hands-off` stops dev-lead from acting on the issue,
  but **it does not stop the promotion gate**.
- **Who did what:** releases tagged by `combsmith-release-manager[bot]` came from the
  automation, and releases tagged by a person were cut by hand. The `Canary Rollout` run's job
  summary and the promotion Deployments record the gate evidence for every move.

Compliance audits must therefore **not** flag any first-party reusable channel tag (e.g.
`@pr-review/v1-stable`, `@dev-lead/v1-stable`, `@ci-failure-analyst/v0-stable`, or other `<name>/v<M>-<tier>`
channel tags) on first-party callers as "unpinned actions" — they are the sanctioned version-selection
mechanism (see the initiative analysis §5.1: `docs/initiatives/agentic-release-strategy.md`).

**feature-ideation (cross-repo).** The `feature-ideation` agent is released through the same model with
the channel set `{next, ring0, ring1, stable}`, so its `feature-ideation/v<MAJOR>-<tier>` pins (e.g., `feature-ideation/v1-stable`) are the **same
sanctioned mutable-ref exception** and must not be flagged as unpinned. Unlike `pr-review`/`dev-lead`
whose reusables live in this repo, `feature-ideation`'s reusable lives in **`combsmith/.github`**
(this repo holds only the thin caller stub), so its release/channel tags are cut against that public
repo — and the protective ruleset bounding `feature-ideation/**` channel tags is therefore created
**there**, not on this repo (an untracked prerequisite in the public repo). See
[`docs/release/versioning.md`](../release/versioning.md) "Cross-repo reusables".

### Caller-stub input forwarding across channel pins

A thin caller stub pins its first-party reusable at a **moving channel tag** (e.g.
`…/dev-lead-reusable.yml@dev-lead/v1-stable`). That channel resolves to a *specific commit*, and the
stub may only forward (`with:`) inputs that the reusable **at that commit** declares under
`workflow_call.inputs`. Forwarding an input the pinned channel's commit does not yet declare is a
**channel-skew defect** (#1052): the reusable call fails at runtime with an "unexpected input" error
even though every ref looks valid, because the stub is ahead of the channel it pins.

- **Rule.** Never add or modify a `with:` forward on a channel-pinned caller stub to pass an input the
  pinned channel does not yet declare. This is the mirror image of the mutable-ref exception above: the
  channel tag is *deliberately* allowed to lag the reusable's `main`, so the stub must forward against
  what the channel currently resolves to, not against what `main` will eventually ship.
- **Sequencing for a new `workflow_call` input (in order):**
  1. **Land it in the reusable** — add the input to `workflow_call.inputs` on `main` and merge.
  2. **Promote the pinned channel** to a commit that declares it. For `next` this happens on the
     next autocut sweep; later rings follow by gated promotion. Wait until
     `git ls-remote --tags origin '<agent>/v<M>-<name>'` resolves to a commit that declares the
     input. To force it as an org admin or with the release-manager App token, run
     `cut-release.sh <agent> <X.Y.Z> --promote --channel <name> --push` to move the channel to an
     **existing** release that declares the input. Only when no such release exists yet, run
     `cut-release.sh <agent> <new-version> --channel <name> --push`; without `--promote` it
     always cuts a new tag and fails if that version exists (see
     ["Release automation — who cuts and moves tags"](#release-automation--who-cuts-and-moves-tags)).
  3. **Only then teach the stub to forward it** — add the `with:` line to the caller stub, now that the
     pinned channel resolves to a commit that declares the input.

  Doing these out of order (forwarding first) is exactly the skew this rule prevents.
- **Same order for a new `client_payload` field from a dispatching sweep (#2050).** A sweep
  such as `scripts/dev-lead-retry.sh` sends `repository_dispatch` payloads to the harness at
  the pinned channel. A new field the sweep sends follows the same order: **(1)** the harness
  change that reads the field (e.g. `scripts/dev-lead-intent.sh`) merges and **reaches the
  pinned channel first**; **(2)** only then does the sweep change that sends it merge. Before
  the backstop below, the sweep ran from `main`, so a sweep change that merged ahead of the
  channel broke every dispatched run until the channel caught up (#2017: every
  fix-bot-comment retry failed against `v139-stable`), and the canary gate charged those
  failures to the next candidate. As a structural backstop, `dev-lead-retry.yml` now checks
  out `scripts/` at the channel `dev-lead.yml` pins (`agent_ref`), not `main`, so the sweep
  and the harness it dispatches to in this repo are the same release
  (`tests/dev-lead/unit/test_dev_lead_retry_channel.bats`). The order still matters for
  target repos that pin an older channel than this one (#2086).
  [`scripts/check-retry-payload-fields.sh`](../../scripts/check-retry-payload-fields.sh) (the
  `retry-payload-fields` job in `lint.yml`, #2081) enforces step (1) for every channel of the
  pinned major. It fails a PR whose sweep sends a top-level field that the intent parser at any
  `dev-lead/v<N>-{next,ring0,ring1,stable}` tag does not read.
- **Enforcement.** The dev-lead prompt guardrail (part C, #1254) stops the agent from introducing the
  skew at the source; the **Part A CI guard (#1253)** is the belt-and-braces check that fails a PR whose
  caller-stub `with:` forwards an input the pinned channel does not declare.
- **Promotion.** The canonical org-wide version of this rule is tracked for
  [`combsmith/.github`](https://github.com/combsmith/.github/blob/main/standards/ci-standards.md)
  (`standards/ci-standards.md`, "Reusable workflow versioning — the `stable` channel") in
  combsmith/.github#736; consumer repos defer to it once it lands.
