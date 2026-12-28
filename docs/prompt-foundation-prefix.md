# Prompt foundation prefix

Every session of an agent should start with the same bytes: tools, then system
prompt, then the persona's stable instructions. What belongs to one run comes
after them. Sessions that start within the cache lifetime of each other then
read that foundation instead of writing it again (#3038, epic #2703).

## The rule for a persona

1. **Stable text goes in the system prompt.** Pass it with
   `--append-system-prompt-file`. It must be byte-identical on every run: no
   repository, number, SHA, date, path or variable value.
2. **Run context goes in the user message.** That covers the work item, diffs, logs,
   comments and the values the stable text refers to.
3. **Untrusted text never goes in the system prompt.** Split the template first
   and substitute values afterwards, so an issue body cannot add to it.
4. **Pass `--exclude-dynamic-system-prompt-sections`.** Without it the system
   prompt holds the auto-memory path, which differs per checkout, ahead of the
   appended text.
5. **Turn the git snapshot off** with `CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS=1`,
   if the persona's own instructions say what to do about commits and pushes. The
   variable removes Claude Code's built-in commit and PR instructions too.
6. **Keep tools, model and effort the same** across a persona's runs where the
   work allows. Each model has its own cache, on most models so does each effort
   level, and a different set of tool definitions is a different prefix.

### Append, do not replace

`--system-prompt-file` replaces Claude Code's default prompt, and with it the
tool guidance and safety instructions. It also makes Claude Code ignore
`--exclude-dynamic-system-prompt-sections`. The
`__SYSTEM_PROMPT_DYNAMIC_BOUNDARY__` line is documented for replacement prompts
only. An appended file that holds nothing run-specific does not need it.

Sources: [system prompt flags](https://code.claude.com/docs/en/cli-reference#system-prompt-flags),
[prompt caching across machines](https://code.claude.com/docs/en/agent-sdk/modifying-system-prompts#improve-prompt-caching-across-users-and-machines),
[environment variables](https://code.claude.com/docs/en/env-vars).

## How dev-lead does it

Two marker lines in a template enclose each stable block:

```text
<!-- FOUNDATION:BEGIN -->
<!-- FOUNDATION:END -->
```

[`scripts/lib/foundation-prompt.sh`](../scripts/lib/foundation-prompt.sh)
renders the template to three files:

| File | Content | Used by |
|---|---|---|
| `<prompt>` | The complete prompt, without the marker lines | Gemini, Copilot, and Claude when there is no split |
| `<prompt>.system` | The stable blocks, with placeholders such as `${REPO}` left as they are | Claude, appended to the system prompt |
| `<prompt>.run` | The rest, plus a "Run values" list for those placeholders | Claude, as the user message |

`run_writer` in [`scripts/engine.sh`](../scripts/engine.sh) picks the files and
adds the flag and the variable. The review tiers do not use any of this yet.

| Template | Split | Note |
|---|---|---|
| `fix-issue`, `fix-ci`, `fix-reviews`, `review-changes` | Yes | |
| `fix-bot-comment` | Partly | The sections that put the comment's node ID in single-quoted shell stay in the run message with the value filled in |
| `on-mention`, `rebase` | No | Short, or mostly run values |

Each template is its own foundation: a `fix-issue` session shares the appended
text with other `fix-issue` sessions, and only the part before it with the rest.

### Editing a template

- Inside a block, use only short single-line values. "Run values" repeats each one.
- Do not cut a code fence with a marker.
- Put a new section that holds JSON, logs or a body outside the blocks.

`tests/dev-lead/unit/test_foundation_prompt.bats` checks these.

## Rollout, comparison and rollback

The change is in `scripts/` and `prompts/`, so each ring gets it when its channel
tag moves, ring0 before stable. See
[release channels](repo-standards/release-channels.md). To undo it on a ring,
roll that ring back.

Before promoting to stable, compare ring0 with stable over at least 3 days, on
the panel "Turn 1: foundation read and written per session" of the prompt-cache
dashboard ([`cache-turn1-foundation.sql`](../otel/grafana/sql/cache-turn1-foundation.sql)):

- Compare rows with the same repository, Claude Code version and model.
- `read_p50` should rise and `write_p50` fall by a similar amount.
- Record both numbers, the dates and the session counts on #3038.

The baseline for 2026-12-13 to 2026-12-26, all rings: dev-lead read a median of
15.5K tokens and wrote 24.9K on turn 1 (2,112 sessions). qa-lead read 13.8K and
wrote 14.1K.

A `vars.CLAUDE_CODE_VERSION` pin must name a version that has both system prompt
flags. An older CLI rejects an unknown flag, and the run fails.

pr-review's prompt chain gets the same treatment once its telemetry lands
(#2713).
