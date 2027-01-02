# PR Review Agent

A scheduled GitHub Action that reviews open PRs on don-petry's behalf.
Runs hourly, classifies risk, auto-approves low/medium-risk PRs that pass all
quality gates, and escalates high-risk or gated PRs for human review.

Supports two LLM engines via the `REVIEW_ENGINE` repo variable: **Claude** (default)
and **Copilot**.

## How it works

1. **Cron** — `.github/workflows/pr-review.yml` runs at `:07` every hour
   (and on `workflow_dispatch`).
1a. **@mention** — comment `@donpetry-bot` on any PR to trigger an immediate
    review, bypassing the hourly schedule. See [Mention-triggered reviews](#mention-triggered-reviews).
2. **Enumerate** — `scripts/list-prs.sh` queries GitHub for open PRs across
   every repo the PAT can see (the bot's personal account plus `TARGET_ORG`),
   **excluding PRs authored by `BOT_USER`** (the workflow's authenticated
   identity, default `donpetry-bot`). GitHub's GraphQL API rejects
   self-approval unconditionally, so self-authored PRs are unreviewable and
   would otherwise starve the queue. Output: one URL per line.
3. **Per-PR review** — `scripts/review-one-pr.sh` runs a cascading review
   where each tier only fires if the previous one flagged concerns:

   ```
   Tier 1: Triage (~15s, no tools, pre-fetched context)
     └─ clean? → single confirmation → approve + auto-merge
     └─ concerns? ↓
   Tier 2: Deep review + Rubber duck (~2 min, parallel, cross-engine)
     └─ synthesize verdicts from both engines
     └─ clean? → approve + auto-merge
     └─ HIGH risk? ↓
   Tier 3: Security audit (~3 min, full agentic)
     └─ final decision → approve or escalate
     └─ would escalate to a human? ↓   (opt-in: PR_REVIEW_ADJUDICATE=true)
   Tier 4: Adjudicate (Fable, full agentic)
     └─ approve / request_changes → replaces the escalation
     └─ escalate (or any failure) → human escalation, as before
   ```

   ### Tier 4: adjudicate

   Tier 4 is opt-in, off by default (#2495). Turn it on with the repo variable
   `PR_REVIEW_ADJUDICATE=true`. Delete the variable, or set it to anything else, to
   turn it off. With the variable off, every path below behaves exactly as before.

   Tier 4 runs **only** when a PR is about to be handed to a human:

   - **Cascade escalation.** The verdict (cascade-action after tier 2 or 3, or the
     single review) is `escalate` and does not qualify for an automated fix-request:
     AI delegation is off, the cycle budget is spent, or the risk is HIGH.
   - **Cycle cap.** The PR reached `MAX_REVIEW_CYCLES` without converging.

   Fable (Claude engine only: with `REVIEW_ENGINE=copilot` the opt-in falls back to human escalation; resolved with `ai_model_for_family fable`, never hard-pinned) gets the PR
   diff and every prior tier's output from `prompts/adjudicate.md`. On a cascade
   escalation that means triage, deep review, the rubber duck, the synthesis, the
   security audit when it ran, and the final cascade verdict. At the cycle cap it
   means the cascade's verdicts since the last reset. Fable writes structured JSON to
   `$OUTPUT_FILE`: `decision` (`approve`, `request_changes` or `escalate`), `risk`,
   `summary` and `findings`. Its stdout and discussion are never parsed. Under the
   model sandbox (`PR_REVIEW_MODEL_USER`) too: there, and only for tier 4, Fable gets
   the `Write` tool with a single allow rule for one file in a directory private to
   the model user, under `--permission-mode dontAsk`, so every other write is
   refused. The script reads that file back as the model user, and only if it is a
   regular file, not a symlink, and at most 256 KiB
   (`model_sandbox_call_file` in `scripts/lib/model-sandbox.sh`). A JSON object
   quoted from the diff in Fable's message is never the verdict (#2522).

   - `approve` posts an approval built by the script with the usual
     `decision=approved` marker.
   - `request_changes` posts a fix-request comment, even where AI delegation is off,
     unless the PR is HIGH risk (see the guardrails).
     On a same-repository PR dev-lead authored, any fix-request comment starts dev-lead's
     `fix-reviews` pass by itself (`scripts/dev-lead-intent.sh`). If that run is
     lost, the `dev-lead-retry.sh` sweep dispatches it again, within its usual
     attempt limits.
   - `escalate` proceeds to today's human escalation.

   Guardrails:

   - **HIGH goes to a human.** Fable may neither approve nor `request_changes` a
     PR that the security audit, the escalating verdict or Fable itself rated HIGH
     (or gave a risk the guard cannot read); either still escalates to a human. At
     the cycle cap, where no audit runs, a prior verdict with `risk=HIGH` blocks
     both the same way. Delegating a HIGH-risk PR to the automated fixer is not
     allowed. It is the same "HIGH never delegates" rule the cascade applies
     without tier 4, and Fable's opinion does not lift it (#2522).
     `post-pr-review.sh` checks the verdict's risk again before posting a
     fix-request.
   - One completed adjudication per head SHA, recorded by the bot-authored marker
     `<!-- pr-review-agent adjudicate v1 sha=<SHA> trigger=… outcome=… decision=… overrode=… -->`.
     Only `outcome=ok` blocks a re-run at that SHA. A rate-limited or failed run
     still posts its marker, but tier 4 can run again at the same SHA, for example
     after a human removes the hold label (#2522). A marker pasted by anyone else is
     ignored. Tier 4 never re-runs itself: once it has run since the last reset (a
     human approval or a human escalation), a cycle cap reached later goes straight
     to a human.
   - A 25-minute watchdog (`ADJUDICATE_TIMEOUT_SECS`, default 1500) bounds tier 4.
     When it fires, it stops Fable's process and every descendant still linked to it
     by a parent-child relationship at that moment, and under the sandbox it
     kills every process the model user runs. A descendant whose parent already
     exited is reparented and is not reached outside the sandbox. All of this is
     done before `run_adjudication` returns. Each run writes its own output file, so a later PR
     in the same batch cannot read a stale `adjudicate.json` (#2522).
   - A rate limit, an error, or invalid JSON falls back to the human escalation. It
     never approves by default.
   - It never runs under `DRY_RUN` on the cap path, so diagnose mode stays model-free.
   - Mechanical and safety escalations still go straight to a human: a single-review
     failure after retries, a deep review that every model refused, a label-write
     failure, and the dev-lead guards.

   Observability: the run log prints
   `[tier4] adjudicate ran: model=<id> trigger=… outcome=… decision=… overrode=…`.
   The posted approval, fix-request or escalation comment carries the marker and a
   **Tier 4 (adjudicate)** line naming the resolved model, the decision, and whether
   it overrode the escalation. A verdict tier 4 decided records
   `FINAL_TIER=adjudicate`. Token records go to `TOKEN_LOG_FILE` under tier
   `adjudicate`.

   ### When the deep review model refuses

   A refusal (`stop_reason: "refusal"`) by the deep model tries the next model of the
   Claude deep chain. If the last model tried refuses too, the PR is escalated to a
   human with risk HIGH. It is never approved, tier 4 does not run, and the engine is
   not switched (#3000, [ADR-0024](../architecture/adr/0024-deep-review-refusal-next-model-then-a-person.md)).

   ### Cross-engine adversarial review (Rubber Duck)

   At tier 2, two reviewers analyze the PR **in parallel** using different
   model families. The primary engine runs the deep review; the **opposite**
   engine runs an adversarial "rubber duck" review. A synthesis step merges
   both verdicts before deciding whether to approve or escalate.

   This approach is inspired by [GitHub Copilot CLI's rubber duck feature](https://github.blog/ai-and-ml/github-copilot/github-copilot-cli-combines-model-families-for-a-second-opinion/),
   which shows cross-model review closes ~75% of the performance gap between
   model tiers. Different model families have different blind spots — running
   both catches issues that either alone would miss.

   The rubber duck is **always the opposite engine**: if `REVIEW_ENGINE=claude`,
   the duck is Copilot (GPT-5.4), and vice versa. No extra configuration needed.

   **Graceful degradation:** if the rubber duck fails (missing credentials,
   CLI not installed, timeout), the cascade continues with the primary deep
   review only. The duck is additive, never blocking.

   ### Engine model mapping

   | Tier | Claude primary | Copilot primary |
   |---|---|---|
   | Triage | Haiku 4.5 | GPT-5-mini |
   | Deep review | Sonnet 4.6 | GPT-5.2 |
   | Rubber duck | GPT-5.4 (cross) | Sonnet 4.6 (cross) |
   | Synthesis | Sonnet 4.6 | GPT-5.2 |
   | Security audit | Opus 4.6 | GPT-5.4 |
   | Action / single review | Sonnet 4.6 / Opus 4.6 | GPT-5.2 / GPT-5.4 |

   **Cost profile:**
   - ~80% of PRs: triage + single confirm (2 calls, ~30s)
   - ~15% of PRs: + deep + duck + synthesis (5 calls, ~3 min)
   - ~5% of PRs: + security audit (6 calls, ~6 min)

4. **Post-review actions** — after the review is posted, the action tier takes
   additional actions depending on the decision:
   - **If approved:** submits the approval only while the PR does not carry
     `needs-human-review` (#3158), and rebases the branch if it's behind base.
     An `@mention` run, or a rate-limit-only hold (#1550), first clears a hold
     that automation set, and puts it back if no approval lands. Any other
     hold, or labels that cannot be read, means no approval. A hold that lands
     during the write withdraws it. The PR remains open for manual merge
     by the author or maintainers.
   - **If escalated + AI delegation enabled:** posts a follow-up comment
     with specific fix instructions. An AI agent watches for these comments,
     pushes fixes → next cron tick detects new SHA → cascade re-reviews →
     approve when clean. This creates an autonomous fix loop.
   - **If escalated + no delegation (or max cycles reached):** labels
     `needs-human-review` and re-requests don-petry as reviewer. The escalation
     comment lists the verdict's findings, the most serious first, at most 20 (#3224).
   - **Cycle guard:** before running the cascade, `scripts/review-one-pr.sh`
     counts *non-converging* review cycles on the PR: non-approval review
     markers posted since the most recent reset event (the latest approval
     marker or the latest escalation comment). If the count is
     `>= MAX_REVIEW_CYCLES` (default 3), the cascade is skipped entirely;
     the script posts a single human-escalation comment marked
     `<!-- pr-review-agent escalation -->`, adds `needs-human-review`, and
     re-requests don-petry. Subsequent runs no-op while the
     `needs-human-review` label is present, whoever set it (#3158). This prevents
     infinite review loops on PRs that aren't converging, without punishing
     PRs that converge (approve) and then legitimately evolve (issue #467).
     Re-engagement paths: remove the `needs-human-review` label (cascade
     resumes on the next run with a fresh cycle budget), or mention the bot —
     mention-triggered runs (`FORCE_REVIEW=true`) bypass the escalation pause
     and the cap, and drop a label that automation set. A label a person set
     stays until a person removes it, and no approval is posted before then.

5. **Idempotency + iterative review cycles** — every posted review starts with
   an HTML marker on line 1:

   ```
   <!-- pr-review-agent v1 sha=<full-commit-sha> decision=... risk=... -->
   ```

   Before invoking the cascade, `scripts/review-one-pr.sh` fetches the PR's
   current head SHA and scans existing reviews/comments for the marker. If a
   marker matching the current head SHA exists, the script skips the PR
   without spending tokens. If a marker exists for an older SHA, the script
   knows the PR has new commits since the last review and runs the cascade
   again — handling iterative review cycles cleanly.

## Advisory reads

Between triage and the review model, models of two other families can read the PR:
Kimi on either path, Astra only on the deep path. Each reads a PR once, and again only after a
large change. They only suggest. The review model
checks each claim against the code and sets the severity of what it confirms. If a read
fails or is skipped, for example because the job has too little time left, the review goes
on without it.

- **Switch.** The repository variable `PR_REVIEW_ADVISORY_READS`: `off` (also when unset)
  asks nobody, `shadow` records the reads without telling the review model, and `on` gives
  them to it. It has been `on` in this repository since 2027-01-01. A repository that
  calls the reusable workflow sets its own.
- **Ceilings.** One per review and one per day, in
  [`config/advisory-readers.json`](../../config/advisory-readers.json). The repository
  variable `PR_REVIEW_ADVISORY_DAY_USD` replaces the day's without a release.
- **Secrets.** `ADVISORY_AZURE_KEY` and `ADVISORY_BEDROCK_KEY`. A reader without its key
  is not asked.

For the rest, including how to turn the reads off in a hurry, see
[Advisory reads](../engine-configuration.md#advisory-reads-other-model-families-opt-in)
in the engine configuration.

## Interaction contract

pr-review pairs a **Class 1 event fast-path** (the `pr-review-trigger.yml` caller stub) with a
**Class 2 backstop timer** (`pr-review-sweep.yml`) under the
[agentic interaction model](../agentic-interaction-model.md) (the normative standard). Its
triggers, timers, emits, and stop markers are declared as machine-readable, CI-verified
contracts rather than prose:

- **Runtime lens** — [`interaction-contracts/pr-review.yml`](../../interaction-contracts/pr-review.yml)
  (the deployed trigger/sweep `on:` blocks, the backstop timer's `stop_condition` +
  `event_fast_path`, emits, and budget).
- **Role lens** — [`personas/pr-review/interaction.yml`](../../personas/pr-review/interaction.yml)
  (the persona-manifest view of the same pattern).

When the trigger or sweep workflow's `on:` block changes, update those contracts and the
standard's §4 classification table in the same change.

## Setup

### Reviewer identity

The agent posts PR reviews and approvals using the `DON_PETRY_BOT_GH_PAT` secret. This
token **must belong to a different GitHub account than the PR author** —
GitHub blocks self-approval (a user cannot approve their own PR). If the
same account both opens PRs (via Claude automation) and tries to approve
them, every approval will silently fail.

The recommended pattern: create a dedicated **reviewer bot account**
(e.g. `donpetry-bot`) whose token is stored as `DON_PETRY_BOT_GH_PAT`. PRs are
authored by `don-petry`; the bot approves them.

### 1. Create the reviewer bot account

1. Sign out of GitHub (or use a private browser window).
2. Go to <https://github.com/signup> and create a new account.
   - **Username:** e.g. `donpetry-bot`
   - **Email:** a dedicated alias works well (e.g. `you+donpetry-bot@gmail.com`)
3. Verify the email address.
4. Sign back in as `don-petry`.
5. Go to **github.com/organizations/combsmith/settings/members** →
   **Invite member** → enter `donpetry-bot` → Role: **Member**.
6. Accept the invite from the bot account.

### 2. Create a PAT for the bot (classic or fine-grained)

You can use either a **classic** or **fine-grained** PAT. Classic PATs are the
safe default — see [bot-setup.md](bot-setup.md) for a known failure with
fine-grained tokens in some org configurations (`addPullRequestReview` blocked
at the org policy layer). Fine-grained tokens work when your org permits them
and follow the principle of least privilege.

#### Option A: Fine-grained PAT (recommended)

1. Sign in as the bot account (e.g. `donpetry-bot`) — sign out of `don-petry`
   first, or use a private window. The PAT must be created **from the bot's
   account**, not yours.
2. Go to **Settings → Developer settings → Personal access tokens →
   Fine-grained tokens** → **Generate new token**.
3. Settings:
   - **Token name:** `pr-review-agent`
   - **Expiration:** 90 days (set a calendar reminder to rotate — fine-grained PATs do not auto-rotate)
   - **Resource owner:** select your organization (e.g. `combsmith`)
   - **Repository access:** All repositories (or specific repos if preferred)
   - **Repository permissions:**
     - `contents:read` — read files and diffs for analysis
     - `pull_requests:write` — post reviews and comments
   - **Organization permissions:**
     - `members:read` — (optional) read org members for code owner routing at escalation time
4. Generate and copy the token immediately.
5. Sign back in as `don-petry` and store the token in the agent repo's secret
   (the secret name is `DON_PETRY_BOT_GH_PAT` in `combsmith/.github-private`).

#### Option B: Classic PAT (legacy)

If you prefer classic PATs or need broader scopes:

1. Sign in as the bot account, go to **Settings → Developer settings →
   Personal access tokens → Tokens (classic)** → **Generate new token (classic)**.
2. Settings:
   - **Note:** `pr-review-agent`
   - **Expiration:** 1 year
   - **Scopes:** ✅ `repo`, ✅ `workflow`, ✅ `read:org`
3. Generate and store as `DON_PETRY_BOT_GH_PAT` (same as above).

After saving either token type, trigger a workflow run and confirm the
`gh auth status` output reports the bot's login (not yours) and lists the
required scopes.

> **Branch protection / rulesets:** add `donpetry-bot` as an allowed
> approver on each protected repo. In the repo ruleset or branch protection
> settings, ensure the bot is not excluded from the reviewer pool.

### 3. Add your LLM engine auth token

#### Claude engine (default)

Routes the agent's usage through your Claude Max plan. Generate the token:

```
claude setup-token
```

Store as a repo secret:

```
gh secret set CLAUDE_CODE_OAUTH_TOKEN --repo combsmith/.github-private
```

#### Copilot engine

Create a GitHub PAT with Copilot scope. Store as a repo secret:

```
gh secret set COPILOT_GITHUB_TOKEN --repo combsmith/.github-private
```

### 4. Choose your engine

```
# Use Copilot (GPT models):
gh variable set REVIEW_ENGINE --body copilot --repo combsmith/.github-private

# Use Claude (default — no variable needed, or set explicitly):
gh variable set REVIEW_ENGINE --body claude --repo combsmith/.github-private
```

### 5. Test with a dry run

```
gh workflow run pr-review.yml --repo combsmith/.github-private -f dry_run=true
gh run watch --repo combsmith/.github-private
```

To review a single PR ad-hoc:

```
gh workflow run pr-review.yml --repo combsmith/.github-private \
  -f pr_url=https://github.com/owner/repo/pull/123 \
  -f dry_run=true
```

## Going live

The cron defaults to **dry-run mode** — it gathers context and prints decisions
but never posts reviews, comments, labels, or reviewer requests. To enable
live mode:

```
gh variable set LIVE_MODE --body true --repo combsmith/.github-private
```

To go back to dry-run:

```
gh variable delete LIVE_MODE --repo combsmith/.github-private
```

A specific run can always be forced either way via the `dry_run` workflow input:

```
gh workflow run pr-review.yml --repo combsmith/.github-private -f dry_run=false
```

## Tuning

- **Review engine** — `REVIEW_ENGINE` repo variable: `claude` (default) or
  `copilot`. Controls which CLI and model family is used.
- **Risk rules** — edit `prompts/shared.md` (taxonomy), or the per-tier
  prompts (`prompts/deep-review.md`, `prompts/security-audit.md`).
- **Cron frequency** — change the `cron:` line in the workflow file.
- **Scope** — edit `scripts/list-prs.sh` to add/remove queries (e.g. to include
  PRs from a specific org, or to exclude certain repos).
- **AI delegation** — set `DELEGATION_ORGS` to a comma-separated list of
  GitHub orgs where AI-assisted fix delegation is enabled:
  `gh variable set DELEGATION_ORGS --body "combsmith,don-petry" --repo combsmith/.github-private`
- **Max review cycles** — how many times the agent delegates to AI before
  escalating to human (default 3):
  `gh variable set MAX_REVIEW_CYCLES --body 5 --repo combsmith/.github-private`
- **Models** — change model IDs in `scripts/engine.sh`. The cascade tiers
  map to: triage → deep → audit → action.
- **Tier 4 adjudicate** — a Fable second opinion before any human escalation
  (off by default; see [Tier 4: adjudicate](#tier-4-adjudicate)):
  `gh variable set PR_REVIEW_ADJUDICATE --body true --repo combsmith/.github-private`
  (turn off: `gh variable delete PR_REVIEW_ADJUDICATE --repo combsmith/.github-private`).
  These commands cover this repository's own runs. A reusable-workflow call reads the
  **caller's** variables, so set `PR_REVIEW_ADJUDICATE` in each calling repository, or
  as an organization-level variable those repositories can read.
- **Max PRs per run** — defaults to 10 per cron tick to stay within the 90-min
  job timeout. Override:
  `gh variable set MAX_PRS --body 15 --repo combsmith/.github-private`
- **MCP review (opt-in, off by default)** — the deep and rubber-duck tiers can
  load [MCP](https://modelcontextprotocol.io) servers via `REVIEW_MCP_CONFIG`
  (path to an MCP-servers JSON config) and `REVIEW_MCP_ALLOWED_TOOLS`
  (comma-separated MCP tool names merged into `--allowed-tools`). The triage
  tier never receives MCP.

  Enablement is **committed-file-only** — no edit to the org-template-synced
  `pr-review.yml` is needed. `engine.sh` resolves `REVIEW_MCP_CONFIG` as:
  1. an explicit `REVIEW_MCP_CONFIG` env value (honored as-is, takes precedence), else
  2. the conventional committed path `.github/review-mcp.json` — but only if that
     file exists. If neither is present, MCP stays off and behavior is unchanged.

  To turn it on, copy the no-auth Context7 sample into place and allow its tools:
  ```bash
  cp .github/review-mcp.json.sample .github/review-mcp.json
  gh variable set REVIEW_MCP_ALLOWED_TOOLS --body 'mcp__context7__*' --repo combsmith/.github-private
  ```
  `.github/review-mcp.json.sample` is documentation-only and inert — the scripts
  only auto-discover the suffix-less `.github/review-mcp.json`. Context7 needs no
  auth; an MCP server that requires a secret would need that secret wired into the
  workflow's `env:` block as a documented per-repo exception (see AGENTS.md).

## Mention-triggered reviews

Comment `@donpetry-bot` on any PR to start an immediate, on-demand review
without waiting for the next scheduled run. The bot posts an acknowledgement
within seconds and the full cascade result appears in a few minutes.

**How it flows:**

```
PR comment "@donpetry-bot please review"
  → combsmith/.github: pr-review-mention.yml (listens org-wide)
      → validates commenter trust (OWNER/MEMBER/COLLABORATOR only)
      → posts ack comment "I'm on it..."
      → gh workflow run pr-review.yml --field pr_url=<url> --field force_review=true
          → combsmith/.github-private: pr-review.yml (per-PR concurrency slot)
              → scripts/review-one-pr.sh (FORCE_REVIEW=true bypasses idempotency)
                  → cascade as normal → posts review
```

**Key behaviors vs. scheduled runs:**
- `force_review=true` skips the "already reviewed at this SHA" no-op, so you
  always get a fresh analysis even if the head commit hasn't changed.
- Each mention-triggered run uses its own concurrency group (`pr-review-mention-<url>`)
  so it doesn't queue behind hourly batch runs or other mentions.
- Commenter trust is enforced — external contributors cannot trigger reviews.

**Setup (one-time):**

1. Copy [`templates/mention-listener.yml`](templates/mention-listener.yml) to
   `combsmith/.github` as `.github/workflows/pr-review-mention.yml`.

2. Ensure the `GH_PAT_WORKFLOWS` org-level secret is available to
   `combsmith/.github`. This secret is already present in the org; no
   additional secret setup is required. The workflow template references
   `GH_PAT_WORKFLOWS` throughout — use the same PAT created above in
   [step 2](#2-create-a-pat-for-the-bot-classic-or-fine-grained) if you need to
   rotate or recreate it.

3. Ensure `donpetry-bot` has at least **Read** collaborator access on
   `combsmith/.github-private`.

## Architecture

```
scripts/engine.sh         ← LLM abstraction (claude/copilot dispatch)
scripts/review-one-pr.sh  ← Cascade orchestrator (sources engine.sh)
scripts/list-prs.sh       ← PR enumeration

prompts/triage.md         ← Tier 1: fast risk triage (no tools)
prompts/deep-review.md    ← Tier 2: thorough review (agentic)
prompts/security-audit.md ← Tier 3: paranoid security check (agentic)
prompts/adjudicate.md     ← Tier 4: Fable second opinion before a human escalation (opt-in)
prompts/single-review.md  ← Fast path: small/incremental/triage-approved
prompts/cascade-action.md ← Post-review: post, merge, delegate
prompts/shared.md         ← Shared risk taxonomy and decision gates
```

## Cost

Uses the configured engine's billing:
- **Claude:** Max plan via OAuth token — no per-token API billing.
- **Copilot:** Included in GitHub Copilot subscription.

GitHub Actions cost is ~720 runs/month (hourly × 30 days). Runs with zero
candidate PRs finish in ~10s. Each PR reviewed costs ~2-5 min of runner time
depending on how many cascade tiers fire.
