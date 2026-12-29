# Prompt-cache TTL per agent

Claude Code can keep a cached prompt prefix for 5 minutes or for 1 hour. The
hour costs more to write. This page says which agent uses which, and why
(#3036, #3140, epic #2703).

## Policy

| Agent | TTL | Where it is set | Why |
|---|---|---|---|
| dev-lead issue runs (CI) | `1h` | `prompt_cache_ttl_for_intent` in `scripts/engine.sh` | Test suites run for more than 5 minutes inside the agent loop |
| dev-lead PR passes (CI) | `5m` | Same function | Short and chatty: almost no request follows a gap of more than 5 minutes |
| qa-lead (CI) | `5m` | Advisory step env in `persona-runner-reusable.yml` | One short headless call per run |
| Other personas (CI) | Claude Code default | Not set | Not measured yet |
| pr-review (CI) | Undecided, Claude Code default | Not set | Decide from its own data once #2713 lands |
| Laptop and desk sessions | `1h` (the subscription default) | Not set | People leave a session idle and come back to it |

dev-lead's policy is per intent. `run_writer_with_fallback` sets the TTL for the
engine call it makes, because that is where the intent is known:

| TTL | Intents |
|---|---|
| `1h` | `fix-issue`, `fix-issue-resume` |
| `5m` | `fix-reviews`, `review-changes`, `fix-bot-comment`, `fix-ci`, `rebase`, `on-mention`, `human-pr` |
| Not set (Claude Code default) | Any other intent, until it is added to the function |

**A run with tool calls longer than 5 minutes must not use `5m`.** Each such call
outlives the cache, so the next turn writes the whole context again. Give a new
intent that runs a test suite in the agent loop `1h`.

## Break-even rule

**1h pays off only when a prefix is reused after a gap of 5 to 60 minutes.**
Reuse within 5 minutes is a cache hit under either TTL (each hit resets the
timer), and after 60 minutes both have expired.

Prices, as a multiple of the base input price:

| | 5m | 1h |
|---|---|---|
| Cache write | 1.25× | 2× |
| Cache read | r | r |

The read price r is per model, in `scripts/lib/model-pricing.tsv`: 0.1× on most
models, 0.05× on Opus 5.5/5.6 and Sonnet 5.5/5.6, which carry most CI spend. The
weekly report takes it from there (`read_price_ratio`); the two write multipliers
are fixed, because the price list holds only the 5-minute write rate.

So 1h adds 0.75× to every token written. It saves 1.25× − r (an r read instead of
a 1.25× rewrite) on every token that is read again after a 5 to 60 minute gap.
1h is cheaper only when:

```text
tokens re-read after a 5-60 minute gap > 0.75 / (1.25 − r) × tokens written under 1h
                                         (0.652 at r = 0.1×, 0.625 at r = 0.05×)
```

Caching itself pays off only when what it saves on reads (1 − r) covers the
0.25× extra on 5-minute writes:

```text
tokens re-read within 5 minutes > 0.25 / (1 − r) × tokens written under 5m
                                  (0.278 at r = 0.1×, 0.263 at r = 0.05×)
```

A session's first request can re-read only what an earlier session wrote. The
report measures it from the persona's previous request in the same repository
(dev-lead runs in many at once, each with its own prefix), and credits it at most
its own turn-1 prefix (read plus written), so an expired cache still counts as reuse
a longer TTL would have bought.

The weekly OTel report applies both rules to each persona's request gaps and
recommends `none`, `5m` or `1h` (#3040, [how it is measured](../otel/athena/README.md#prompt-cache)).
When it recommends the same TTL, not the configured one, two weeks in a row and
switching would save at least `detections.cachettl.min_impact_usd` ($5) a week, it
opens an issue. It reads the configured TTL from
`detections.cachettl.configured_ttl` in `otel/anomaly-thresholds.json`: change that
together with the policy table above. It holds one value per persona and the report
does not split by intent, so `dev-lead` is its PR passes' `5m`: a `1h`
recommendation for dev-lead can come from its issue runs alone, which already use
it. Check the gaps by work-item kind before changing anything.

The `default` in that setting, `1h`, is the main-conversation default on a
subscription, which applies because CI runs Claude Code with an OAuth token. Once
the 5m/1h write split is collected (#3039), check the default against it.

Evidence for CI, 2026-12-13 to 2026-12-26 (list-price estimates, from #3036):

- 94 of 19,053 dev-lead main-conversation requests followed a gap of more than
  5 minutes. None followed a gap of more than 60.
- 78.5% of dev-lead sessions start within 5 minutes of the previous one, so the
  shared prefix (tools and system prompt, about 16K tokens) mostly stays warm.
- The 1h premium costs about $70 to $107 a week. Rebuilding the shared prefix
  after 5 to 60 minute gaps would cost about $15 to $40. The net saving is about
  $50 to $90 a week. Under OAuth this is plan quota, not dollars.

### Why issue runs differ (#3140)

The break-even is on the gaps inside a run, not on an agent's average. The evidence
above pooled all dev-lead runs, so the many short PR passes hid the issue runs. With
`5m` on every run, ring0's cost per run more than doubled (dev-lead main thread, CI;
before is 2026-12-21 to 2026-12-28 14:14Z, after is from then on):

| | ring0 before (1h) | ring0 after (5m) | stable after (1h) |
|---|---|---|---|
| Cost per run | $0.40 | $0.96 | $0.25 |
| Cache write tokens per request | 5,701 | 18,223 | 6,965 |
| Hit ratio | 92.8% | 82.7% | 87.4% |

The requests that came 5 to 60 minutes after the session's previous one carry the
difference:

| ring0, gap of 5 to 60 minutes | Before (1h) | After (5m) |
|---|---|---|
| Requests | 119 | 47 |
| Average cache read (tokens) | 168,470 | 19,269 |
| Average cache write (tokens) | 2,348 | 149,029 |
| Cost | $7.67 | $35.74 |

Nearly all of them are in issue runs (ring0, after):

| | Runs | Requests after a gap of 5 minutes or more | Their cost | Cost of all the runs |
|---|---|---|---|---|
| Issue runs | 22 | 46 (average gap 555 s) | $35.60 | $69.93 |
| PR runs | 61 | 1 | $0.14 | $9.50 |

44 Bash tool results took 5 minutes or longer.

## The Claude Code controls

| Variable | Covers |
|---|---|
| `CLAUDE_CODE_PROMPT_CACHE_TTL` | The main conversation, including `-p` runs |
| `CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL` | Everything else: subagents, compaction, session titles |
| `FORCE_PROMPT_CACHING_5M=1` | Both, and it wins over the two above |

- The first two take `5m` or `1h` and need Claude Code v2.1.242 or later. Any
  other value, including an empty one, is ignored. CI installs the latest version
  unless `vars.CLAUDE_CODE_VERSION` pins one; a pin below v2.1.242 turns this
  policy off without an error.
- We set only the main-conversation variable. The rest already defaults to 5
  minutes, except a small set of helper requests that Anthropic controls, which
  get 1 hour on a subscription. If those show up as 1h writes in the data, set
  `CLAUDE_CODE_SUBAGENT_PROMPT_CACHE_TTL=5m` too.

Source: [Claude Code prompt caching](https://code.claude.com/docs/en/prompt-caching#choose-the-ttl-yourself).

## Rollout and rollback

- **dev-lead** follows the release rings. The value is in `scripts/engine.sh`, which
  a run checks out at its channel tag, so each ring gets it when that tag moves,
  ring0 before stable. See [release channels](repo-standards/release-channels.md).
  To undo it on a ring, roll that ring back.
- **qa-lead** has no rings
  ([ADR-0006](architecture/adr/0006-shared-runtime-personas-are-not-ring-registered.md)).
  It changes when the pull request merges. To undo it, revert the line.

## Measuring a change

Compare at least 3 days before and 3 days after, on ring0, for one persona at a
time, and split dev-lead into issue runs and PR passes. Record the result and the
decision on the issue.

1. Cache-write cost per run.
2. The read/write split on turn 1. This shows whether the shared prefix is still
   warm across sessions (`otel/grafana/sql/cache-by-turn.sql`).
3. Cache hit ratio (`otel/grafana/sql/cache-hit-ratio-day.sql`).
4. Once #3039 lands, `cache_creation_1h_tokens`. For dev-lead it should be
   0 on PR passes and carry the writes on issue runs.

Until #3039 lands the events do not say which TTL a write used. To check one
session by hand, run `claude -p "hello" --output-format json` with the variable
set and read `usage.cache_creation`: 5-minute writes are under
`ephemeral_5m_input_tokens`, 1-hour writes under `ephemeral_1h_input_tokens`.
