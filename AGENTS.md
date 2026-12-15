# AGENTS.md — .github-private

This repository follows the organization-wide development standards defined in
[`combsmith/.github/AGENTS.md`](https://github.com/combsmith/.github/blob/main/AGENTS.md).
Read that file before making changes that touch CI, agent configuration, repo settings, or labels.

---

## Repository Context

This is the `.github-private` org infrastructure repo for `combsmith`. It contains:

- **`agents/`** — Copilot custom agent profiles (org-wide, invocable from GitHub.com, VS Code, JetBrains)
- **`frameworks/`** — Agentic frameworks installed via `git subtree` (bmad-method, spec-kit, gsd)
- **`scripts/`** — Shell orchestration for GitHub Actions
- **`.github/workflows/`** — Scheduled automation (PR review, health checks)
- **`prompts/`** — Prompt libraries used by workflows
- **`docs/repo-standards/`** — Topic docs this file points to, read on demand

Despite the name, the repository is **public**, on purpose: an organization on the free plan only gets rulesets and the merge
queue on public repositories. Everything committed here, and every issue, pull request and comment, is
world-readable. Do not write credentials, key values, customer data or internal-only detail here. Secrets
belong in Actions secrets and are referred to by name only.

### Key Guidelines

- This repo contains shell scripts executed by GitHub Actions — test changes locally with `shellcheck`
- Some workflows are thin caller stubs (e.g., `claude.yml`, `agent-shield.yml`, `auto-rebase.yml`, `dependabot-automerge.yml`) — do not modify these beyond the allowed inputs noted in their headers and AGENTS.md; others contain org-private automation logic and are not thin callers
- SHAs for action pinning must be looked up via the GitHub API — never guessed

### Commands

- Lint shell scripts: `shellcheck scripts/*.sh`
- Run the bats suites (macOS or Linux): `scripts/test-local.sh [test paths...]`. On macOS install the
  GNU toolchain once with `brew bundle --file=Brewfile`; a bare `bats` run there fails for want of it.

## Topic docs — read X before Y

The detail behind this core lives in `docs/repo-standards/`, moved there word for word (#2838). Read
the doc a line names before doing the work it names.

- Read [`stack-and-commands.md`](docs/repo-standards/stack-and-commands.md) before relying on the stack, project layout, local lint/test commands or the token each workflow uses (moved from `.github/copilot-instructions.md`, #2852).
- Read [`operating-the-fleet.md`](docs/repo-standards/operating-the-fleet.md) before merging, steering dev-lead, clearing a `needs-human-review` hold, judging whether a fix is live, or calling a local test failure a regression.
- Read [`workflow-files.md`](docs/repo-standards/workflow-files.md) before editing anything under `.github/workflows/`, adding a required check, or adding a schedule.
- Read [`caller-stubs-and-template.md`](docs/repo-standards/caller-stubs-and-template.md) before touching a caller stub, a reusable's `workflow_call` inputs, `seed-repo-template.sh`, or stub-drift remediation.
- Read [`models-and-identity.md`](docs/repo-standards/models-and-identity.md) before naming a model or wiring the account and PAT a persona acts as.
- Read [`fleet-pause-and-budget-breaker.md`](docs/repo-standards/fleet-pause-and-budget-breaker.md) before adding a model-calling workflow or touching `AGENTS_PAUSED` or the budget breaker.
- Read [`gemini.md`](docs/repo-standards/gemini.md) before changing Gemini routing, quota metering or the tier report.
- Read [`release-channels.md`](docs/repo-standards/release-channels.md) before pinning a reusable, cutting or moving a release tag, or adding a `with:` forward to a channel-pinned stub.

## Project-Specific Standards

A section marked "Moved" keeps its heading here so a citation of it still lands; its text is in the topic doc.

### Workflow Files

Moved to [`docs/repo-standards/workflow-files.md`](docs/repo-standards/workflow-files.md#workflow-files).

### Template drift guard (`repo-template`)

Moved to [`docs/repo-standards/caller-stubs-and-template.md`](docs/repo-standards/caller-stubs-and-template.md#template-drift-guard-repo-template).

### Reusable caller-input contract (`validate-caller-inputs`)

Moved to [`docs/repo-standards/caller-stubs-and-template.md`](docs/repo-standards/caller-stubs-and-template.md#reusable-caller-input-contract-validate-caller-inputs).

### Ring-0 caller-stub freeze (`caller-stub-freeze`)

Moved to [`docs/repo-standards/caller-stubs-and-template.md`](docs/repo-standards/caller-stubs-and-template.md#ring-0-caller-stub-freeze-caller-stub-freeze).

### Agentic interaction model

Moved to [`docs/repo-standards/workflow-files.md`](docs/repo-standards/workflow-files.md#agentic-interaction-model).

### Scheduled workflows

Moved to [`docs/repo-standards/workflow-files.md`](docs/repo-standards/workflow-files.md#scheduled-workflows).

### Bats tests — a negated command must be able to fail

Bash exempts a `!`-negated command from `errexit`, and bats fails a test through `errexit`. So a
line like `! grep -q "pr comment" "$GH_LOG"` in the **middle** of a test runs, has its result thrown
away, and the test passes either way. It only counts as the **last** command of the test. By the time
this was caught (#2263), 113 such lines across 41 files were asserting nothing, and two of them were
hiding a test whose setup was wrong.

**Rule: write a negative assertion so it can fail.**

```bash
! grep -q "pr comment" "$GH_LOG" || false   # fails the test when grep matches
run ! grep -q "pr comment" "$GH_LOG"        # bats >= 1.5; overwrites $status and $output
```

`scripts/check-bats-negation.sh` enforces this in the `bats-negation` lint job. When a new negative
assertion is added for a fix, prove it: run the test against the unfixed code and watch it fail.

### Agent Profiles (`agents/*.md`)

- Every agent profile must have YAML frontmatter with `name`, `description`, and `tools`.
- Agent names must be kebab-case and match the filename.
- Profiles are org-wide — changes affect all `combsmith` repos.

### Framework Subtrees (`frameworks/`)

- The `frameworks/` directories are managed via `git subtree`. Do not edit them directly unless
  applying local overrides that cannot be upstreamed.
- To update a framework, use `git subtree pull` against the upstream remote.

### Scripts (`scripts/`)

- Scripts must be POSIX-compatible shell (`#!/usr/bin/env bash` with `set -euo pipefail`).
- No hardcoded tokens or secrets — use `$GITHUB_TOKEN` from the environment.
- **"Why isn't this PR approved?"** Run `bash scripts/pr-approval-diagnostic.sh <pr-url>`
  (profile: [`agents/why-not-approved.md`](./agents/why-not-approved.md)). It runs the real
  pr-review gate chain read-only (`PR_REVIEW_DIAGNOSE=true`) and reports the first gate holding
  the PR and what clears it. Do not reconstruct the gates by hand (#1894).

### Model selection — name a family, never pin a version

Moved to [`docs/repo-standards/models-and-identity.md`](docs/repo-standards/models-and-identity.md#model-selection--name-a-family-never-pin-a-version).

### Agent identity & credential secrets

Moved to [`docs/repo-standards/models-and-identity.md`](docs/repo-standards/models-and-identity.md#agent-identity--credential-secrets).

### Pausing the agent fleet (`AGENTS_PAUSED`)

Moved to [`docs/repo-standards/fleet-pause-and-budget-breaker.md`](docs/repo-standards/fleet-pause-and-budget-breaker.md#pausing-the-agent-fleet-agents_paused).

#### Setting a pause by hand: three calls, a wait, then a check (#2251)

Moved to [`docs/repo-standards/fleet-pause-and-budget-breaker.md`](docs/repo-standards/fleet-pause-and-budget-breaker.md#setting-a-pause-by-hand-three-calls-a-wait-then-a-check-2251).

#### Which workflows honour the pause (#2249)

Moved to [`docs/repo-standards/fleet-pause-and-budget-breaker.md`](docs/repo-standards/fleet-pause-and-budget-breaker.md#which-workflows-honour-the-pause-2249).

#### Budget breaker (`budget-breaker.yml`, #2153, slice 3b of #1565)

Moved to [`docs/repo-standards/fleet-pause-and-budget-breaker.md`](docs/repo-standards/fleet-pause-and-budget-breaker.md#budget-breaker-budget-breakeryml-2153-slice-3b-of-1565).

### Gemini availability per task tier (#2041)

Moved to [`docs/repo-standards/gemini.md`](docs/repo-standards/gemini.md#gemini-availability-per-task-tier-2041).

### Initiative Planner — blocking open-questions gate

`scripts/initiative-planner/apply-plan.sh` will **not** materialize an epic + sub-issue
DAG while the plan still has plan-blocking open questions (#682). If `open_questions`
contains any item shaped `{"question": "...", "blocking": true}`, the script creates
**zero** issues, posts the questions back to the source discussion with "not yet planned"
framing, and exits cleanly (DRY_RUN unchanged). Plain-string `open_questions` remain
advisory and do not gate. This is a hard, script-level gate (like the `initiative:auto`
invariant) and must not be worked around with direct `gh` calls. See
`scripts/initiative-planner/README.md`.

### Oversized PRs (> 300 changed files)

GitHub's unified-diff endpoint (`gh pr diff`) is hard-capped at 300 changed files and returns
HTTP 406 above that limit.

- **PR-size guideline:** PRs should stay under 300 changed files to receive a full automated review.
  PRs exceeding 300 files are reviewed with a truncated diff and should be split where practical.
  This guideline is advisory — no CI gate enforces it.
- **Agent behavior on 406:** When `gh pr diff` returns the 406 "diff exceeded the maximum number of
  files" error, the cascade falls back to the per-file REST API (`/pulls/{n}/files`), assembles a
  truncated diff up to the configured line limit, and continues the review with a note that the diff
  is partial. The agent **never** exits with a fatal error (code 1) on the 406 — it always produces
  an actionable review or comment.

### Review artifact contract & rubric registry

- The review automation binds "what is being reviewed" to "how it is reviewed" via an
  artifact contract `{artifact_type, content_ref, rubric, output_channel}` and a versioned
  rubric-registry manifest. See [`scripts/lib/README.md`](./scripts/lib/README.md) for the
  contract, the manifest format (`scripts/lib/review-registry.tsv`), and the sourced lookup
  helper (`scripts/lib/review-registry.sh`).
- The registry is an input-adapter layer **above** `engine.sh` — it selects the rubric and
  output channel for an `artifact_type` and must not change engine/model routing. Register a
  new artifact_type by adding a manifest row; do not fork the reviewer.

### Cost reporting

- **All surfaced USD amounts are rounded to 2 decimals (cents).** Render every
  dollar figure through a single formatter (`_fmt_usd` in `scripts/token_report.sh`,
  `printf "$%.2f"`) so reports, issue comments, and step summaries stay consistent.
  Sub-cent values round to `$0.00`; use Effective Tokens (ET, `_fmt_int`) as the
  fine-grained comparator when cent precision is too coarse.
- Prices are data, not code: keep per-model rates in `scripts/lib/model-pricing.tsv`
  (effective-dated) — never hardcode dollar rates in scripts.
- **Promotion:** this is currently a repo-local standard. To make it org-wide,
  lift it into [`combsmith/.github`](https://github.com/combsmith/.github/blob/main/AGENTS.md)
  (the org AGENTS.md / `standards/`) and have repos defer to it.

### Release channel tags & the mutable-ref exception

Moved to [`docs/repo-standards/release-channels.md`](docs/repo-standards/release-channels.md#release-channel-tags--the-mutable-ref-exception).

#### Release automation — who cuts and moves tags

Moved to [`docs/repo-standards/release-channels.md`](docs/repo-standards/release-channels.md#release-automation--who-cuts-and-moves-tags).

#### Caller-stub input forwarding across channel pins

Moved to [`docs/repo-standards/release-channels.md`](docs/repo-standards/release-channels.md#caller-stub-input-forwarding-across-channel-pins).
