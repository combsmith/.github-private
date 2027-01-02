# Engine configuration (AI_ENGINES)

pr-review and dev-lead can run on three LLM engines: **Claude**, **Gemini** and
**Copilot**. The defaults (which providers are enabled, their fallback order and
each task's model chain) live in one versioned file,
[`config/ai-engines.json`](#the-engine-configuration-file-configai-enginesjson).
It ships with the code, so a default change is reviewed and canaried like code.
GitHub Actions **variables** (org or repo level) override the file in an
emergency. The next run picks up a variable change, with no code change and no
release. See [Precedence](#precedence) and
[The emergency path](#the-emergency-path-break-glass).

The provider parsing lives in
[`scripts/lib/engine-chain.sh`](../scripts/lib/engine-chain.sh), and the model
lists in [`scripts/lib/engine-models.sh`](../scripts/lib/engine-models.sh).

## Variables

| Variable | Default | Meaning |
|---|---|---|
| `AI_ENGINES` | the file's enabled providers, in `fallback_order` (today `claude,gemini,copilot`) | Kill switch and order. Ordered list of **enabled** engines. An engine that is not listed is never used, not even as a fallback. The order is the fallback order, and the **first** entry is the primary engine. It cannot enable a provider the file disables. |
| `AI_DUCK_ENGINE` | automatic | Ordered list of engines for pr-review's rubber-duck second opinion, e.g. `gemini,claude`. Each entry is `claude`, `gemini` or `copilot`. If an engine returns no verdict, the next one runs. `none` alone turns the duck off. |
| `AI_DUCK_MODEL` | engine default | Model id for the duck. Used only on the **first** engine in `AI_DUCK_ENGINE`. |
| `AI_MODELS_CLAUDE` | unset (the file) | **Break-glass** override of Claude's model list: one chain per task. |
| `AI_MODELS_GEMINI` | unset (the file) | **Break-glass** override of Gemini's model list, with the same keys. |
| `AI_MODELS_COPILOT` | unset (the file) | **Break-glass** override of Copilot's model list, with the same keys (one model per key). |
| `GEMINI_FLASH_MODEL` | unset | **Deprecated.** Replaces only the first model of the Gemini `triage` and `action` chains. Use `AI_MODELS_GEMINI`. |
| `GEMINI_PRO_MODEL` | unset | **Deprecated.** Replaces only the first model of the Gemini `deep`, `audit` and `single` chains. Use `AI_MODELS_GEMINI`. |
| `REVIEW_ENGINE` | unset | **Legacy** primary override for pr-review. When set, it wins over the first `AI_ENGINES` entry, as long as `AI_ENGINES` enables it. Delete it to let `AI_ENGINES` decide. |
| `DEV_LEAD_ENGINE` | unset | **Legacy** primary override for dev-lead; same rule as `REVIEW_ENGINE`. |
| `DEV_LEAD_ENGINES` | unset | **Legacy** name for `AI_ENGINES` (dev-lead, #1546). Read only when `AI_ENGINES` is unset. |

`AI_ENGINES` is comma- or space-separated and case-insensitive, for example
`claude,gemini`. Start the value with an engine name (no leading space): the
workflows read the primary from the start of the value.

The prompt-cache lifetime of each agent's Claude sessions is set in the
workflows, not by a variable: see [Prompt-cache TTL per agent](prompt-cache-ttl.md).
What a session shares with other sessions is covered in
[Prompt foundation prefix](prompt-foundation-prefix.md).

## Model lists (AI_MODELS_*)

Each provider's default chains come from `config/ai-engines.json`. One variable
per provider overrides them in an emergency, so a model that breaks today can be
replaced before a release lands the change in the file. The parsing is in
[`scripts/lib/engine-models.sh`](../scripts/lib/engine-models.sh).

Each entry is `<key>=<model>[,<fallback>,…]`. Separate entries with `;` or new
lines. Keys are case-insensitive and spaces around names are ignored. A key you
leave out keeps its default. An override may list any number of models: the
[two-model rule](#the-two-model-rule-current-and-fallback) is for the file only. A chain is
walked left to right on a rate limit, before the next engine in `AI_ENGINES` is
tried.

Every provider takes the same six keys, one per task:

| Key | Used for |
|---|---|
| `triage` | classify the PR |
| `deep` | agentic review |
| `audit` | security audit |
| `action` | dev-lead writer |
| `single` | single-reviewer mode |
| `duck` | the model used when this provider is the rubber duck (one model) |

`AI_MODELS_CLAUDE` also takes `fable`, the model `ai_model_for_family fable`
returns (one model). No engine task runs it; see
[Model selection](#model-selection--name-a-family-never-pin-a-version).

`duck` takes one model on every provider. Copilot takes one model for every key,
because its GitHub Models client has no chain. A key limited to one model that is
given several warns and uses the first.

Defaults (the `tasks` section of `config/ai-engines.json`; the file wins if
this table falls behind):

| Key | `AI_MODELS_CLAUDE` | `AI_MODELS_GEMINI` | `AI_MODELS_COPILOT` |
|---|---|---|---|
| `triage` | `claude-haiku-4-5-20251001,claude-sonnet-5-5` | `gemini-3.8-flash,gemini-3.1-pro-preview` | `openai/o4-mini` |
| `deep` | `claude-opus-5-6,claude-opus-4-8` | `gemini-3.1-pro-preview,gemini-3.8-flash` | `openai/o4-mini` |
| `audit` | `claude-opus-5-6,claude-opus-4-8` | `gemini-3.1-pro-preview,gemini-3.8-flash` | `openai/o4-mini` |
| `action` | `claude-sonnet-5-5,claude-sonnet-5` | `gemini-3.8-flash,gemini-3.1-pro-preview` | `openai/o4-mini` |
| `single` | `claude-opus-5-6,claude-opus-4-8` | `gemini-3.1-pro-preview,gemini-3.8-flash` | `openai/o4-mini` |
| `duck` | `claude-sonnet-5-5` | the first `triage` model | the `triage` model |
| `fable` | `claude-fable-5-2` | — | — |

Example, Claude with two tasks changed (the others keep their defaults):

```text
AI_MODELS_CLAUDE = deep=claude-opus-4-8,claude-sonnet-5; triage=claude-sonnet-5
```

Example, Gemini's security audit with no flash fallback (the other tasks keep
their defaults):

```text
AI_MODELS_GEMINI = audit=gemini-3.1-pro-preview
```

Example, Copilot with a stronger model for deep review and a separate duck:

```text
AI_MODELS_COPILOT = deep=openai/gpt-5; duck=openai/gpt-5-mini
```

A more specific variable still wins over `AI_MODELS_*` (see
[Precedence](#precedence)). These variables are internal or deprecated: they
stay for the tests and the model A/B runner, and operators should not set them.

An unknown key, an entry without `=`, or a malformed model id is ignored, and
that tier keeps the file's chain. Each problem is logged once per run as a
`::warning::`. The run log's `engine:` line shows the chains in use, for
example `deep: opus 5.6 [opus 4.8]`.

## The engine configuration file (config/ai-engines.json)

[`config/ai-engines.json`](../config/ai-engines.json) holds the providers, the
model catalog and each task's default chains in one versioned file (#1973). It
is the only place the defaults live:

- `ai_models_default` in `engine-models.sh` reads each chain from `tasks` with
  `jq`.
- `engine-chain.sh` takes the default provider order from the enabled providers
  in `providers.fallback_order`.

The libs find the file relative to themselves (`config/` at the root of the
checkout that holds `scripts/lib/`), not relative to the working directory. A
sparse checkout of this repository must include `config/` next to `scripts/`;
`dev-lead-reusable.yml` does.

If the file is missing, unreadable, empty or malformed, or `jq` is not
installed, the lib prints an `::error::` and returns non-zero. Malformed
includes what the schema rejects and the lib would otherwise read as "no chain"
or "disabled": a task that is not an object, an empty chain, a model id outside
the schema's pattern, or a provider whose `enabled` is not `true` or `false`.
There are no built-in model defaults to fall back to. An `AI_MODELS_*` entry
still answers the keys it sets, but every other key fails.

The fail-fast guarantee is `engine.sh`'s: it reads the file when it is sourced,
so the step fails before any model runs. `engine-chain.sh` on its own (for
example the engine pre-flight in `validate-engines.sh`) does not fail: it
prints the reader's `::error::` and uses `AI_ENGINES` as set, or its built-in
provider order (`claude gemini copilot`) when `AI_ENGINES` is unset; any model
call that follows goes through `engine.sh` and fails there.

The file has three sections:

| Section | Holds |
|---|---|
| `models` | One entry per model id: `provider` (`claude`, `gemini` or `copilot`), `status` (`active`, `preview` or `retired`), and optional `rate_limit_group`, `retirement_date` and `notes`. |
| `providers` | `enabled` for each of `claude`, `gemini` and `copilot`, plus `fallback_order`, the default order across providers (today's `AI_ENGINES` default). |
| `tasks` | `triage`, `deep`, `audit`, `action`, `single` and `duck`, plus Claude's `fable` family key. Each gives a chain per provider: `[current, fallback]`, except Copilot chains, `duck` and `fable`, which hold one model. A provider left out has no default for that task. For `duck`, a provider left out uses its first `triage` model. |

A task may also carry `prefer`, a list of providers. The schema accepts it so
that per-task provider preference can be added later, but nothing reads it.

[`config/ai-engines.schema.json`](../config/ai-engines.schema.json) (JSON
Schema draft 2020-12) defines the shape. The `validate-ai-engines` job in
`lint.yml` runs `scripts/validate-ai-engines.py`, which checks the file against
the schema. It also fails when:

- a task names a model that is missing from `models` or marked `retired`;
- a model appears in another provider's chain;
- a model of an enabled provider has no price row in effect in
  [`scripts/lib/model-pricing.tsv`](../scripts/lib/model-pricing.tsv). Rows are
  matched on the id without its vendor prefix, the way token records store it
  (`openai/o4-mini` is priced by the `o4-mini*` row);
- `duck`, `fable` or any Copilot chain lists more than one model;
- any other chain does not list exactly two models, the two share a
  `rate_limit_group`, or one of them has none.

To check a change locally, run `python3 scripts/validate-ai-engines.py` (it
needs `jsonschema`) and `bats tests/test_ai_engines_parity.bats
tests/dev-lead/unit/test_engine_models.bats`.

### The two-model rule: current and fallback

Every chain in the file is `[current, fallback]`
([ADR-0023](architecture/adr/0023-two-model-chains.md), #2948). `duck`, `fable`
and every Copilot chain hold the current model alone, because the code keeps only
the first one there. When both models of a chain are throttled, the next provider
in `AI_ENGINES` takes over.

A promotion replaces the pair. The fallback is the first of these that qualifies:

1. the previous current model;
2. the existing fallback;
3. the current model of another task of the same provider (`triage` is asked last,
   `fable` is not asked, and neither is a task promoted in the same run).

A model qualifies when it is `active`, has no `retirement_date`, and is in a
different `rate_limit_group` from the new current model. A model with no group does
not qualify. If nothing qualifies, the promotion stops for a human.
`mc_select_chains` in [`scripts/lib/model-chain.sh`](../scripts/lib/model-chain.sh)
implements this:

```bash
source scripts/lib/model-chain.sh
mc_select_chains config/ai-engines.json claude-opus-5-6 deep audit single
```

To roll back, revert the promotion's pull request. The old model does not need to
stay in the chain.

**Rate-limit groups.** Claude's groups are from
[Anthropic's rate-limits page](https://platform.claude.com/docs/en/api/rate-limits)
(read 2026-12-27). Use these names when you add a model:

| `rate_limit_group` | Models |
|---|---|
| `opus-5.5-5.6` | Opus 5.5, Opus 5.6 |
| `opus-4.x` | Opus 4.5, 4.6, 4.7, 4.8 |
| `sonnet-5.5-5.6` | Sonnet 5.5, Sonnet 5.6 |
| `sonnet-5` | Sonnet 5 |
| `sonnet-4.6` | Sonnet 4.6 |
| `haiku-5.5` | Haiku 5.5 |
| `haiku-4.5` | Haiku 4.5 |
| `fable-5.2` | Fable 5.2 |
| `fable-5-5.1` | Fable 5, Fable 5.1 |

Each Gemini model in the file has its own group, named after the model: Google limits each model on its own. The groups are the best published
guide, not a guarantee: the agents may sign in with a subscription token, whose
limits may be shared more widely.

**Retirement dates.** Set `retirement_date` when the provider announces one. A
"not sooner than" date on Anthropic's deprecations page is not an announcement. A shutdown date
on Google's page is: Google calls it the earliest possible one, so plan for it.
The pull request that replaces a retiring fallback sets it for you when the provider has given a date.
For a retiring current model, set it by hand. Without it, `mc_select_chains` can keep
that model as the fallback when its successor is promoted, and the next daily run then
opens a pull request to replace it.

### When a configured model is retiring

`model-detection.yml` checks every model in the Claude and Gemini chains each day
(#2130, #2131). A Claude model counts as retiring when Anthropic's model list no longer calls it
`active`, or gives it a `deprecated_at` or `retires_at` date. A Gemini model counts as retiring when
[Google's deprecations page](https://aistudio.google.com/docs/deprecations) gives it a shutdown date or
lists it as deprecated. That page is `retirement.source` in `config/model-rollout-policy.yml`.

| Retiring model | What happens |
|---|---|
| Current model, with a newer active model in its line | The `model-onboarding` issue of the newest one is opened. If it exists, it gets a comment (and is reopened if closed) when the models, date, tasks or pause are new to it. The issue carries the deadline. |
| Current model, no newer model in its line | An issue "Model retirement: … has no successor", labelled `model-onboarding:paused`. A person chooses. |
| Current model, fewer than `retirement.min_lead_days` days left | The onboarding issue is also labelled `model-onboarding:paused`. Remove the label to let the rollout go on; it is not paused again for the same date. If the provider moves the date far enough out, a comment says so and the label stays, because something else may have paused the rollout too. |
| Current model of one task, while the successor is also measured against another task's model | The issue is also labelled `model-onboarding:paused`, because the quality gates compare with one model only. Remove the label if that comparison is enough for every task. |
| Fallback | A pull request replaces it with the model `mc_select_chains` chooses. If none qualifies, the run fails until a person chooses one. While that pull request is open, the run warns when a fallback in it is retiring too. |

A Gemini chain model with no readable row on that page is reported as "not watched" in the run summary. It is
never reported as safe.

**Copilot models are neither detected nor watched.** No source lists the ids that the Copilot chains use, or
their retirement dates, in a form a program can read. The reasons are in `detection.disabled` and
`retirement.not_watched` in the policy file, and every daily run that is not paused prints them. Check GitHub's page of
[supported models](https://docs.github.com/en/copilot/reference/ai-models/supported-models) by hand.

**Retired models.** Mark a model `retired` when no chain, pin, eval judge, A/B
default or baseline uses it. Keep its price rows, so old token records can still be
priced.

## Precedence

For each model chain, highest first:

1. **The specific env vars (internal or deprecated).** They are kept for the
   tests and the model A/B runner (`scripts/evals/model-ab.sh`). Operators
   should use `AI_MODELS_*` instead.
   - `CLAUDE_<TIER>_MODEL_CHAIN` (`TRIAGE`, `DEEP`, `AUDIT`, `ACTION`,
     `SINGLE`, `FABLE`) replaces that Claude chain.
   - `GEMINI_FLASH_MODEL_CHAIN` replaces the Gemini `triage` and `action`
     chains, and `GEMINI_PRO_MODEL_CHAIN` replaces the `deep`, `audit` and
     `single` chains.
   - `GEMINI_FLASH_MODEL` / `GEMINI_PRO_MODEL` replace only the first model of
     those chains.
   - `COPILOT_API_MODEL` sets the Copilot model for every key.
2. **`AI_MODELS_CLAUDE` / `AI_MODELS_GEMINI` / `AI_MODELS_COPILOT`**, the
   break-glass override, per key.
3. **`config/ai-engines.json`**, the default.

For the providers:

- The file decides which providers **can** run (`providers.<name>.enabled`) and
  their default order (`providers.fallback_order`).
- `AI_ENGINES` is the kill switch. It can turn off and reorder the providers
  the file enables. It **cannot** turn on a provider the file disables: that
  provider is left out of the chain, and the run logs a `::warning::`. A value
  that names only disabled providers is treated like an invalid one: the file's
  chain is used, with a warning.
- `REVIEW_ENGINE` / `DEV_LEAD_ENGINE` only pick the primary from that chain.

## The emergency path (break-glass)

When a default model breaks (retired, renamed, throttled for days), or a
provider has to be turned off now:

1. **Now:** set the Actions variable at org or repo level. Use
   `AI_MODELS_<PROVIDER>` for a model, for example
   `AI_MODELS_GEMINI=deep=gemini-3.8-flash`, or `AI_ENGINES` to turn a provider
   off. The next run uses it on every channel at once (`next`, `ring0` and
   `stable`), with no canary.
2. **Then:** change `config/ai-engines.json` in a normal pull request. The
   `validate-ai-engines` job checks it, and it reaches `stable` through the
   usual channel promotion.
3. **Last:** once the file change is on every channel the fleet uses, delete
   the variable.

The daily PR-review health check (`scripts/pr_review_health.sh`, run by
`daily-pr-review-health.yml`) has an **Engine configuration overrides** section.
It lists every `AI_MODELS_*` key and any `AI_ENGINES` value that is set and
differs from the file, and it logs each one as a `::warning::`. A temporary
override is then visible until step 3. It also lists `AI_MODELS_*` entries that
are ignored as invalid. An override equal to the file is not listed.

## Model selection — name a family, never pin a version

The org standard (#1979, companion
[`combsmith/.github#1199`](https://github.com/combsmith/.github/issues/1199)):
callers name a model **family** — `opus`, `sonnet`, `haiku`, or `fable` — and let the
resolver return the current concrete id. A model swap is then one edit to the
chains above, not a hunt for hard-coded ids across the tree.

`ai_model_for_family <family>` in
[`scripts/lib/engine-models.sh`](../scripts/lib/engine-models.sh) maps each family
to the tier whose primary it is and returns that tier's chain **first** model, so
the chains stay the single source of truth:

| Family | Tier |
|---|---|
| `opus` | `deep` |
| `sonnet` | `action` |
| `haiku` | `triage` |
| `fable` | none — the `AI_MODELS_CLAUDE` key `fable` |

`fable` names no engine tier: no tier defaults to Fable (audit and single run
opus 5.6), so it runs only where a caller names the family. The one caller in
PR review is the opt-in tier 4 "adjudicate" (below). It resolves to
`CLAUDE_FABLE_MODEL_CHAIN`'s first model when set, else the `fable=` entry of
`AI_MODELS_CLAUDE` (one model), else the default `claude-fable-5-2` — Fable 5.2,
the preferred Fable. A chain that still names
`claude-fable-5` or `claude-fable-5-1` is honoured but warns once per run.

Overrides are honoured with the same precedence engine.sh uses: the per-tier
`CLAUDE_<TIER>_MODEL_CHAIN` env first, then `AI_MODELS_CLAUDE`, then
`config/ai-engines.json`. An operator who supplies a concrete `claude-*` id still has it honoured
verbatim. In gh-aw front-matter the model family is named in `models:` (e.g.
`models: { claude: [sonnet] }`), which accepts both a family and a full id;
`engine:` selects the runner engine (`claude`), not the model. Workflow `model`
inputs likewise accept a family or a full id.

Token records keep the **resolved** id: families resolve before the engine is
called, so `TOKEN_LOG_FILE` records the concrete model, not the family name.

`scripts/check-model-pins.sh` (run in `lint.yml`) fails CI when a concrete
`claude-<family>-<version>` id appears under `.github/`, `scripts/`, `prompts/`,
`agents/`, or `personas/`. When a concrete id is genuinely required — the eval
judge held fixed for confound control, the ET baseline anchor, a last-resort
fallback — mark that line `# model-pin-ok: <reason>`; the resolver and the price
table are allow-listed.

## Common switches

| Goal | Set |
|---|---|
| Turn Copilot off | `AI_ENGINES=claude,gemini` |
| Make Gemini primary, Claude the fallback | `AI_ENGINES=gemini,claude` |
| Claude only, no cross-provider fallback | `AI_ENGINES=claude` |
| Keep the duck on Claude (same vendor, different model) | `AI_DUCK_ENGINE=claude`, `AI_DUCK_MODEL=claude-sonnet-5` |
| Duck on Gemini, then Claude if Gemini is throttled | `AI_DUCK_ENGINE=gemini,claude` |
| Duck on Gemini only, no automatic fallback | `AI_DUCK_ENGINE=gemini,none` |
| Turn the duck off | `AI_DUCK_ENGINE=none` |
| Replace a retired Gemini deep-review model (until the file changes) | `AI_MODELS_GEMINI=deep=<new-model>,gemini-3.8-flash` |
| Pin Claude's deep review to Opus 4.8 | `AI_MODELS_CLAUDE=deep=claude-opus-4-8,claude-sonnet-5` |

## Behaviour

- **Unknown engine names.** A typo such as `claude,cluade` invalidates the
  whole value: the default chain is used and the run logs a `::warning::`, so a
  typo can never silently drop fallbacks.
- **Pre-flight probe.** `validate-engines.sh` checks each **enabled** engine
  before the first review. Disabled engines are reported with a notice and not
  probed. The primary is skipped when the probe finds it unusable, and a
  rate-limit fallback skips every unusable engine:
  - Gemini is usable while **any** of `GOOGLE_API_KEY`, `GOOGLE_API_KEY_2`,
    `GOOGLE_API_KEY_3` and `GOOGLE_API_KEY_4` has credits. The run warns, by key name, about any key
    that is depleted.
  - Copilot is unusable with a classic PAT (`ghp_`), which Copilot rejects.
- **Rate limits.** On a rate limit (exit 2), pr-review moves forward through
  `AI_ENGINES` from the current engine, and the switch sticks for the rest of
  the batch. If later engines are configured but none is usable, the PR is
  skipped with one notice and the batch continues. If the chain has no later
  engine at all, the session stops and retries on the next scheduled run.
- **Rubber duck.** The duck has its own fallback list. The engines in
  `AI_DUCK_ENGINE` come first, in order. Next is the built-in cross-engine
  default: Copilot when Claude is primary, Claude when Gemini is primary, and
  Gemini when Copilot is primary. Last are the other usable engines in
  `AI_ENGINES`. The primary engine is on the list only when `AI_DUCK_ENGINE`
  names it.
  - Disabled and unusable engines are left off the list. An unknown name is
    skipped with a `::warning::`.
  - An entry `none` ends the list, so `gemini,none` means Gemini or no duck.
  - If an engine returns no verdict, the next engine on the list runs. The cause
    can be a rate limit on every model and key, an auth or policy failure, or no
    JSON. The fallback works the way Gemini key rotation does, one level up.
  - A timeout ends the list, so a slow duck can't add a second timeout to the
    review.
  - The log names each engine tried. The duck's verdict line and the synthesis
    name the engine that answered. If no engine answers, the review continues
    without the duck and logs one notice.
- **Claude credentials.** Claude takes either of two secrets:
  `CLAUDE_CODE_OAUTH_TOKEN` (the subscription) and `ANTHROPIC_API_KEY` (an
  Anthropic API key, billed to its Console credit). With both set, every Claude
  call runs on the API key first. When a call fails because the key's credit is
  spent ("Credit balance is too low") or the API refuses the key (HTTP 401), the
  same model is retried at once on the OAuth token. The key is then marked spent
  for the rest of the job, so later calls and tiers go straight to the token, and
  the run logs one `::warning::`. Each call holds exactly one of the two, never
  both. With only one set, that one is used and there is no fallback; the
  preflight warns when the key is set without the token. The next job tries the
  key again, so a topped-up credit is picked up without a change.
- **Gemini key rotation.** Every Gemini call, the duck included, tries each
  configured key in turn for a model before moving to the next model. The log
  names each throttled key by its position ("API key 1 of 3"), never by its
  value.
- **Model chains inside a provider** (for example Claude's deep tier
  `claude-opus-5-6 → claude-opus-4-8 → claude-sonnet-5-5`) are walked before any
  cross-provider fallback. The file sets them, and `AI_MODELS_*` overrides
  them (above).

## Tier 4: adjudicate (Fable second opinion, opt-in)

PR review can ask Fable for a second opinion before it hands a PR to a human
(#2495). Tier 4 runs **only** when the cascade's verdict would escalate to a human
(`decision=escalate` that does not qualify for an automated fix-request) or the
review-cycle cap (`MAX_REVIEW_CYCLES`) is reached. Fable's `approve` or
`request_changes` replaces the escalation; only a confirmed `escalate` goes on to
`needs-human-review` and the CODEOWNERS request. Tier 4 is off by default.

| Goal | Set |
|---|---|
| Turn tier 4 on | repo variable `PR_REVIEW_ADJUDICATE=true` |
| Turn tier 4 off | delete the variable, or set it to anything but `true` |
| Run tier 4 on a different Fable | `AI_MODELS_CLAUDE=…; fable=<model>` (or `CLAUDE_FABLE_MODEL_CHAIN`) |

```bash
gh variable set PR_REVIEW_ADJUDICATE --body true --repo combsmith/.github-private   # on
gh variable delete PR_REVIEW_ADJUDICATE --repo combsmith/.github-private             # off
```

These commands set the variable for this repository's own runs only. `pr-review.yml`
can be called as a reusable workflow, and a called workflow reads `vars.*` from the
**caller's** repository. A calling repository that has not set `PR_REVIEW_ADJUDICATE`
keeps the `false` default only when neither a repository-level nor an applicable organization-level variable exists, so tier 4 does not run for its PRs, with no error. Set the
variable in each calling repository, or as an organization-level variable those
repositories can read.

- **Model.** `ai_model_for_family fable` resolves the model (default
  `claude-fable-5-2`). Tier 4 never hard-pins an id. It needs the claude engine. With
  any other engine it is skipped, and the PR escalates as before.
- **Cost and quota.** Fable runs on the shared subscription quota, so watch the
  quota, not dollars. Volume is the escalation rate: about 1–2 PRs a day across the
  org.
- **Token records.** Each run is recorded in `TOKEN_LOG_FILE` under tier
  `adjudicate`, with the resolved model id.
- **Failures.** A rate limit, an error, a 25-minute watchdog timeout, or output
  that is not the JSON contract falls back to today's human escalation. Tier 4
  never approves by default. Only a completed run (`outcome=ok`) rules out another
  run at the same head SHA.
- **HIGH risk.** A HIGH-risk PR never goes to the automated fixer through tier 4:
  Fable's `approve` or `request_changes` on it still escalates to a human.
- **Model sandbox.** Under `PR_REVIEW_MODEL_USER`, tier 4 is the one sandboxed call
  that may write a file: a single verdict file, which is the only place its verdict
  is read from (#2522).
- **Code.** The helpers are in `scripts/lib/adjudicate.sh` and the prompt is
  `prompts/adjudicate.md`. Guardrails and posting are described in
  [`docs/pr-review-agent/pr-review-agent.md`](pr-review-agent/pr-review-agent.md#tier-4-adjudicate).

## Shadow triage (a candidate model, logged only, opt-in)

Before a new model takes over triage, PR review can run it next to the incumbent on
real PRs (#2121). The candidate gets the same prompt after the incumbent has decided.
Its decision is logged and never used: only the incumbent's result drives the review.
Shadow triage is off by default.

| Goal | Set |
|---|---|
| Start a shadow | `TRIAGE_SHADOW_MODEL=<claude-* id>` **and** `TRIAGE_SHADOW_END_DATE=<YYYY-MM-DD>` |
| Stop it now | delete `TRIAGE_SHADOW_MODEL` at every scope where it is set (repository and/or organization) |

```bash
gh variable set TRIAGE_SHADOW_END_DATE --body "$(date -u -d '+14 days' +%Y-%m-%d 2>/dev/null || date -u -v+14d +%Y-%m-%d)" --repo combsmith/.github-private
gh variable set TRIAGE_SHADOW_MODEL --body <candidate-id> --repo combsmith/.github-private
```

As with tier 4, a called workflow reads the **caller's** variables, so set both in each
calling repository, or at the organization level.

- **The candidate's effort.** `TRIAGE_SHADOW_EFFORT` (optional: `low`, `medium`, `high`, `xhigh`, `max`)
  sets the reasoning effort of the candidate's call only (#2127). Unset, the candidate runs at the CLI
  default, even when `CLAUDE_TRIAGE_EFFORT` gives the incumbent another one. An unknown level means no
  shadow run. The report keeps runs at different efforts apart.
- **The onboarding pipeline sets these variables too**, in this repository, when it is switched on. See
  [the pipeline](evals/model-ab-regression.md#the-onboarding-pipeline-runs-both-gates). It records its own shadow in
  `TRIAGE_SHADOW_OWNER` and ends it when no open onboarding issue accounts for it. Never set that variable by hand:
  without a match there, a shadow is yours and the pipeline does not end it. To take over a shadow the pipeline
  started, delete `TRIAGE_SHADOW_OWNER` and close its issue.
- **It stops by itself.** The end date is the last UTC day the shadow runs. It is
  required, and may be at most `shadow.window_cap_days` (14, in
  `config/model-rollout-policy.yml`) ahead. With a missing, invalid or more distant
  date the shadow does not run, and the log says why.
- **One concrete Claude id.** A chain or a family name is refused, because the record
  must name the model that answered. The shadow is skipped while a fallback engine
  is reviewing.
- **It cannot change a review.** The call runs after the incumbent's result is
  validated and makes one attempt per credential, each stopped after 120 seconds
  (`TRIAGE_SHADOW_TIMEOUT_SEC`, plus a 30-second kill grace). When both Claude
  credentials are set and the API key is refused, the same model is retried on the
  OAuth token, so the total can reach about twice that. It does add its own running
  time to the job, and no deadline bounds it against the job's remaining time: a job
  already near the 90-minute `review` limit when the shadow starts can end before the
  review posts.
- **What is logged.** Each run adds a `kind: "triage_shadow"` record to
  `TOKEN_LOG_FILE`: `model`, `effort` (`null` = the CLI default), `outcome` (`ok`, `refusal`, `rate-limited`, `timeout`,
  `error` or `invalid-json`), `escalate` and `risk`, the same for the incumbent
  (`incumbent_*`), and `comparison` (`MATCH`, `DIVERGED` or `REGRESSION`, as in
  [shadow mode](release/shadow-mode.md)). A would-be false approve is
  `escalate: false` next to `incumbent_escalate: true`.
- **The deep-review result.** When a shadowed PR goes on to deep review, that tier's
  `decision` and `risk` are logged as a `kind: "triage_shadow_deep"` record (#2122).
- **The report.** `scripts/triage_shadow_report.sh` compares the two models from these
  records. See
  [Shadow report](evals/model-ab-regression.md#shadow-report-the-same-question-on-real-prs).
- **Cost.** A successful call also writes a token record under tier `triage-shadow`
  with the candidate's id, so the token report prices it on its own row. Failed calls
  write no token record, as on every tier.
- **Code.** `scripts/lib/triage-shadow.sh`.

## Advisory reads (other model families, opt-in)

Between triage and the review model, PR review can ask two other model families to read
the PR (#3083, [ADR-0026](architecture/adr/0026-advisory-reads-by-other-model-families.md)).
The readers, their prices and their limits are in `config/advisory-readers.json`. They are
not engines: `AI_ENGINES` and the model lists do not affect them.

| `PR_REVIEW_ADVISORY_READS` | What happens |
|---|---|
| unset, `off`, or any other value | nothing is asked |
| `shadow` | the reads run and are recorded; no prompt, verdict or posted text mentions them |
| `on` | the reads run, are recorded, and are given to the review model as claims to check |

As with shadow triage, a called workflow reads the **caller's** variables and secrets.

- **Turning them off.** `gh variable set PR_REVIEW_ADVISORY_READS --body off --repo combsmith/.github-private`,
  or `--body shadow` to keep recording (and paying for) the reads. It counts for runs that start
  afterwards; a run already going keeps the value it started with, for every PR it reviews. Reviews go on
  without the reads. `gh variable set PR_REVIEW_ADVISORY_DAY_USD --body 0 --repo combsmith/.github-private`
  stops the spending too, for runs that start afterwards: no reader is asked, and the reads are recorded as
  not made (`budget`). Delete that variable to get the config's ceiling back.
- **Keys.** `ADVISORY_AZURE_KEY` and `ADVISORY_BEDROCK_KEY`. A reader without its key is not asked.
- **Which readers, and how hard.** The path is the one triage chose. The effort is `critical` when
  triage says risk `HIGH` or type `security`, otherwise `elsewhere`.
- **Public repositories only.** Nothing is sent when the repository is not public or its visibility
  cannot be read.
- **At most so much a day.** Before anyone is asked, the review adds up every `advisory-reads`
  artifact created since 00:00 UTC in the repository the workflow runs in, and the reads made
  earlier in the same job. A read of unknown cost counts at its worst case. If that sum plus this
  review's worst case is over the ceiling, no reader is asked and each Result says `budget`. If the
  sum cannot be read in full, no reader is asked and each says `budget_unreadable`.
- **The day's ceiling** is `ceiling_usd_per_day` in `config/advisory-readers.json`. The repository
  variable `PR_REVIEW_ADVISORY_DAY_USD` replaces it without a release: a plain number from 0 to 500,
  such as `20` or `7.50`. With any other value no reader is asked, and the run has a warning. Reviews
  running at the same time do not see each other's spend, so a day can go over (ADR-0026).
- **A diff too long for one prompt is read in parts** (#3175). Over a reader's `prompt_characters` the diff is
  split, source and workflow files first, then tests, docs, and lock and generated files, and the reader is
  asked about each part in turn. One Result holds the findings and the summed usage of all of them. A part
  after the first is asked only if what is spent, the worst case of every ask in flight and its own fit
  the review's ceiling and what is left of the day's, and only while the reader has enough time left: as
  long as its longest part took, and a third of its `share`. Kimi on Azure takes over only the parts for
  which no ask of Kimi's can have been billed.
- **A partial read** is `incomplete`, with the reason of the first part not read, or `too_large` where a file
  cannot be split to fit. It keeps the findings of the parts that were read. The Result's `parts` holds how many
  parts there were (`count`), how many were read (`read`) and the paths not read whole (`not_read`). The review
  model gets the findings with a note, `partial`, that says so: the parts, the parts read, up to 50 of those
  paths, each truncated to 200 characters with an ellipsis if longer, and how many more there are.
- **What `on` gives the review model.** The completed and the partial Results go into one file, whose path is
  `ADVISORY_READS_FILE`, without control, bidirectional and zero-width characters. The single and
  deep prompts, specialists included, get `prompts/pr-review/advisory-claims.md` and `severity-rubric.md` appended; synthesis,
  audit and action get `advisory-adopted.md`, and not the file. With neither, every prompt
  is what it is with the reads off. The rubber duck and tier 4 are told nothing.
- **Who sets the severity (#3201).** The review model, not the reader. A reader is asked for no severity but for
  two short texts the rubric needs: `effect`, what goes wrong, and `condition`, everything that must happen for it (#3202).
  The file holds both. A `severity` in a Result stored before that is left out of it. After its own review the model puts all the claims it
  confirmed through `prompts/pr-review/severity-rubric.md` together: effect, conditions, and whether the change
  states or handles it. This is in the same call. It sets a finding's severity only; the risk
  taxonomy, the gates and the decision rules are unchanged. If the block or the rubric cannot be read, the
  review gets its unchanged prompt and no claims.
- **What `on` posts.** One line says which readers read the change, which read it in part (with the
  parts read, the parts there were and the count of files not read whole), and the reason code of each that
  did not. A finding the review model confirmed and took from a reader has `adopted_from`, and the post
  credits that reader. The name counts only if it is in the config and that read completed or was partial; any other is
  removed. A reader's title, or a sentence of any of its texts, copied as it stands is removed too, if it has 40 characters or
  more or mentions somebody (`@name`). A single word, such as a path or a variable, stays. When tier 4 replaces the verdict, the
  line stays and the credits go, since the findings are then tier 4's.
- **What an escalation to a human lists (#3224).** With the reads on or off, the human-escalation comment has a
  "Findings" list from the verdict (`scripts/lib/escalation-findings.sh`): level, file and line, message and the
  reader's credit, the most serious first, at most 20, then how many were left out. The texts are redacted, cut
  to a length and mention nobody. The line "First raised by an advisory reader" then names only the findings
  that the list does not credit.
- **A reader reads a PR once (#3240).** It reads again only when a third or more of the PR's code has changed
  since the last head it read: `read_again_share` in `config/advisory-readers.json`. pr-review's own models review
  every head. Each reader is decided by itself, so Astra still reads a PR that took the single path first; Kimi and
  its fallback count as one reader. A `completed` or a partial Result is a read, and one with no answer is not.
- **How the change is measured.** The PR's diff at the last head read (`compare/{base}...{head}`) is set against its
  diff now, so a rebase or a merge of the base is no change. The share is the added and removed lines that only one of
  the two has, over the lines of the larger. Tests, docs and Markdown are left out, prompts and agent
  profiles in Markdown too; a PR with nothing else is measured by all its files. Small pushes add up, because the
  base is the last head *read*.
- **Where it is remembered.** A job whose reads are of exactly one PR uploads them a second time, as
  `advisory-read-<owner>-<repo>-<number>` (30 days). `scripts/advisory/last_reads.py` reads those, newest first. If the
  list, an artifact or the old diff cannot be read (GitHub gives none of over 300 files), the reader is asked, and the
  ceilings bound that.
- **What a read not made again leaves.** A Result with the reason `already_read` and the head that was read,
  `head_read`, at no cost, and a log line with the share (`changed=4.2%`). The posted line says "Read before", and
  the report has a section of that name.
- **What that misses.** A new approach that changes less than a third of the code is not read again. Two jobs for one PR at
  the same time may both read it. A mention that forces a review does not force a read. Code that only moved or
  changed order counts as no change. A PR moved to another base with the same head is not read again.
- **Once per head commit in a run.** An engine fallback reviews the PR again but does not ask again.
- **It delays the review.** The review model waits for the reads, for at most about 30 minutes a PR.
  That time comes out of the `review` job's 90 minutes, which all PRs in the job share.
- **Not for a head that has moved (#3225).** The PR's head is checked just before the reads and again after
  them. If it has moved, the run ends with the verdict `skip` and the reason `head-moved-stale-context`; before
  the reads, that means no reader is asked. A head that cannot be read stops nothing.
- **Skipped when time is short.** No reader is asked unless the job has time left for the reads'
  limit (`ADVISORY_READS_TIMEOUT_SEC`, 1560 s), the review model's limit (`DEEP_TIMEOUT_SEC`, 2400 s
  on both paths) and a margin of 300 s. A job deadline that is missing or not a whole number skips
  the reads too. One `[advisory]` line in the log says which, and the review goes on. **With these
  defaults 71 minutes are needed, so in the 90-minute job a PR gets reads only when it is reached within about the first 19 minutes.** Until then, change one of the limits
  or the job's `timeout-minutes` (with `JOB_TIMEOUT_MINUTES` beside it).
- **What is recorded.** The Results and `cost.json` are in the artifact `advisory-reads` (30 days),
  under `<owner>/<repo>/<number>/<head sha>/`. Each read asked also writes a token record under tier
  `advisory`, with engine `azure` or `bedrock`. Its counts are 0 where the vendor gave none;
  `cost.json` then holds the worst case.
- **A badly formed answer.** Each finding is read by itself (`scripts/advisory/advice.py`). Repaired: an
  unknown `category` becomes `uncategorised`; a `line` that is not a whole number from 1 to 999999999
  becomes null; a title is cut to 200 characters, and an effect or a condition to 500, the last of them an ellipsis; a field that is
  not one of the seven, such as `severity`, is left out. Dropped: a finding with no message, effect, condition or title, a control
  or hidden character in its title, or a `file` that is neither a path nor null. The Result's `malformed`
  counts the findings that broke each rule, and one finding can break several.
- **An answer that is no read** is `unparsed`, and the Result's `fault` says why: `not_text` (the host's
  answer has no single text), `not_json` (this includes text before or after the object, and a second
  object), `key_twice`, `not_the_schema`, `too_many` (more than 100 findings) or `no_usable_finding`. The
  last means that a finding was dropped as badly formed and none was left to keep. The log line and the
  report show `fault` and `malformed`, which hold fixed codes and counts, never a reader's words.
- **The report.** `GH_TOKEN=<token> bash scripts/advisory-report.sh --days 7` (at most 30) prints, from
  this repository's artifacts, what each reader cost, how long it took, how many reads were partial, what it
  found and what was badly formed, the spend per day, and each finding with its condition and whether pr-review raised it too. A finding
  stored before #3202 has a severity and no condition: the report says "not recorded". That mark is a text
  match: pr-review's posted review of the same commit names the same file within 5 lines. Its
  human-escalation comment counts as a review of the commit it names. That comment is edited in place,
  so for an earlier commit the mark is "not known", with a note when the comment was rewritten. It holds
  a summary and at most 20 findings, so where it is the only post for the commit and does not name the place, the mark is
  "not known", not "no". It posts
  nothing. For a caller repository, set `GITHUB_REPOSITORY`.
- **Code.** `scripts/lib/advisory-reads.sh` and `scripts/advisory/` (`handover.py` for the mode `on`).

## Model isolation in PR review

`pr-review.yml` runs every review model as the unprivileged `pr-review-model` user
(`scripts/lib/model-sandbox.sh`). The orchestrator keeps the GitHub credentials. A
model call gets its own engine key, read-only file tools, and the context the
orchestrator pre-fetched. The orchestrator validates the verdict and adds the review
marker before anything is posted. `scripts/model-sandbox-setup.sh` runs a self-test
first, and a failed self-test fails the job.

Only Claude runs here for now, and the setup step overrides `AI_ENGINES`,
`AI_DUCK_ENGINE` and `REVIEW_ENGINE` to say so. Copilot authenticates with a user PAT,
which cannot be withheld from it. Gemini stays off until its tool limits are shown to
hold on a live run, with a control; `MODEL_SANDBOX_ALLOW_GEMINI=true` turns it back on.
