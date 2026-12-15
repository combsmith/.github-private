# Stack, project structure, commands and environment

Moved word for word from `.github/copilot-instructions.md` (#2852), which is now the org
pointer to [`AGENTS.md`](../../AGENTS.md). Only the relative link to the language instruction file
changed, to resolve from this directory.

## Tech Stack

- **Runtime:** Bash (scripts) · GitHub-hosted runners (Actions)
- **Framework:** GitHub Actions (YAML) · BMad Method (via `frameworks/` git subtrees)
- **Testing:** ShellCheck (scripts) · `gh aw compile` (agentic workflow YAML linting — CI-gated in `lint.yml`)
- **Linting:** ShellCheck (zero warnings) · markdownlint (agent profiles + docs) · `gh aw compile` (`.github/workflows/*.md` / `*.lock.yml`)
- **Key tools:** `gh` CLI · `gh aw` (agentic workflow compiler)

## Project Structure

```text
agents/                 # Copilot custom agent profiles (org-wide effect)
  agentic-workflows.md
  compliance-auditor.md
  feature-ideator.md
  pr-reviewer.md
.github/
  workflows/
    dev-lead.yml            # Primary AI automation for this repo (inline steps)
    dev-lead-reusable.yml   # Cross-org reusable workflow (edit to affect all repos)
    pr-review.yml           # Automated PR review
    lint.yml                # ShellCheck + markdownlint + gh-aw-compile (repo-specific gate)
    standards-sync.yml      # Standards propagation across org repos
    ci-failure-analyst.*    # CI failure triage automation
    stale-manager.*         # Stale PR/issue management
    ...
  aw/                   # Compiler metadata only (actions-lock.json); workflow sources are in workflows/*.md
  rulesets/             # Branch protection ruleset JSON
scripts/                # Shell orchestration for GitHub Actions
docs/                   # Workflow documentation
prompts/                # Agent prompt library
```

## Local Dev Commands

- Lint scripts:         `find scripts -name "*.sh" -exec shellcheck --severity=warning -x {} +`
- Lint agentic flows:   `gh aw compile --no-emit`
- Run tests:            `bats tests/fleet_report.bats`

## Required Environment Variables

- `GH_TOKEN`: Secret used varies by workflow — `release-notes.yml` and `stale-manager.yml` use `DON_PETRY_BOT_GH_PAT` (no fallback); `pr-review.yml` prefers `DON_PETRY_BOT_GH_PAT_CLASSIC` and falls back to `DON_PETRY_BOT_GH_PAT`; orchestration workflows (`dev-lead-reusable.yml`, `actions-fleet-monitor.yml`) use `GH_PAT_WORKFLOWS`; CI jobs use `GITHUB_TOKEN`
- `COPILOT_GITHUB_TOKEN`: Copilot-invoking workflows differ in source — `dev-lead-reusable.yml` reads `GH_PAT_DON_PETRY_COPILOT`; `pr-review.yml` uses `GH_PAT_DON_PETRY || COPILOT_GITHUB_TOKEN || GH_PAT`; required for `gh copilot` commands
- `CLAUDE_CODE_OAUTH_TOKEN`: Used by dev-lead and pr-review workflows (stored as Actions secret)

## Testing Framework

- Runner: `gh aw compile` (agentic workflow YAML compilation — required CI gate in `lint.yml`)
- Shell: ShellCheck (required CI gate)
- Coverage: N/A
- Mutation testing: N/A

## Language-specific instructions

**Language-specific instructions** (applied automatically by Copilot when you open matching file types):

- [Shell](../../.github/instructions/shell.instructions.md) — safety flags, ShellCheck, quoting, error handling, Makefile standards
