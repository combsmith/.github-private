# 0022. Model rollout: the default for a (family, tier), automated promotion, and the pause rules

## Status

accepted

The maintainer accepts this record in the pull request that carries it. Under ADR-0000 it is then
immutable; a change of direction is a new ADR that supersedes it. The values it decides are data in
[`config/model-rollout-policy.yml`](../../../config/model-rollout-policy.yml); changing a value there
does not need a new ADR, changing what a value means does.

## Context

Three model rollouts in a row (Opus 5.5 in #1893, Sonnet 5.5 in #1978, Opus 5.6 in #2944) repeated the
same steps by hand: price the model, prove non-regression on the held-out sets, check liveness, swap
the chain head, walk the rings. The rules lived in code comments, playbooks and one initiative record.
On discussion [#2095](https://github.com/combsmith/.github-private/discussions/2095) the maintainer
decided on 2026-10-09 that model onboarding becomes fully automated (epic #2113, Phases A–E). Every
pipeline story in that epic is downstream of this record, by maintainer instruction. The
solution-architect advisory on #2095 found no ADR covering how model tiers and fallback chains are
chosen.

The chains are data. Each `(tier, provider)` chain is `tasks.<tier>.<provider>` in
[`config/ai-engines.json`](../../../config/ai-engines.json), checked by
`scripts/validate-ai-engines.py`. `scripts/lib/engine-models.sh` resolves a chain with env overrides
first: the per-tier `CLAUDE_<TIER>_MODEL_CHAIN`, then `AI_MODELS_CLAUDE`, then that file.
`ai_model_for_family <family>` returns the first model of the resolved chain for the tier whose
primary is that family (`opus` → `deep`, `sonnet` → `action`, `haiku` → `triage`, `fable` → `fable`).

This record **supersedes the human-only promotion guardrail** in
[`docs/initiatives/sonnet-5-default-go-no-go.md`](../../initiatives/sonnet-5-default-go-no-go.md#guardrail-human-only-promotion),
which made the move to `stable` and the default swap human actions. That initiative record stays
as the history of the Sonnet 5 decision; it no longer governs later rollouts. This record does not
supersede an earlier ADR. ADR-0002 (channel-tag releases and rings) still governs how a change
reaches consumers, and ADR-0004 (pure logic plus bats) governs the policy validator.

What we reuse, unchanged:

- **Quality gate:** [`scripts/evals/model-ab.sh`](../../../scripts/evals/model-ab.sh), the held-out
  non-regression comparator (#1097). Generator pinned per arm, judge held fixed, `>=` bar per set,
  exit 0 accept, 1 regression, 2 infra.
- **Ring gates:** the `gate` knobs in [`release/registry.yml`](../../../release/registry.yml) and the
  ring dwell and sample rules in `standards/canary-rings.json` in
  [`combsmith/.github`](https://github.com/combsmith/.github/blob/main/standards/canary-rings.json).
- **Cost evidence method:** re-price the incumbent's records with `cost_usd` under the candidate
  model. Tail-fallback spend is not the default-swap signal (the lesson recorded in the Sonnet 5
  go/no-go record).

## Decision

### The default for a (family, tier)

We will define **the default for a (family, tier)** as the first model of that tier's chain,
`tasks.<tier>.<provider>`, in `config/ai-engines.json`. A promotion is a pull request that changes
**only the chain head**. Nothing else defines a default: not a pin in a script, not an Actions
variable (`AI_MODELS_<PROVIDER>` stays a break-glass override, to be removed once the file carries
the change).

We will keep the chain's **existing next hop** when a candidate becomes the head. We will **not**
insert the previous default behind the new head automatically. A fallback hop exists for when the
head is rate-limited; if the previous default shares the new head's rate limit, a throttled call
gains nothing from it. The Opus 5.6 swap (#2944) set the precedent: Opus 5.5 was dropped and Opus 4.8
stayed the next hop. (This replaces the wording on #2095 and in the first draft of #2116, which
kept the previous default as the next hop.)

### Fixed anchors

We will never change these as a side effect of a default change:

- `ET_BASELINE_MODEL` in `scripts/lib/model-pricing.sh`, so historical cost multipliers do not drift.
- **The eval judge.** It moves only by its own stage: the candidate has been the `stable` default for
  14 days, and a calibration run judging the same held-out outputs with both models shows at least
  95% verdict agreement and no systematic bias on borderline cases. Until then the judge stays
  pinned, so a model never marks its own work in the comparison that promotes it.
- **No version pins in code.** `scripts/check-model-pins.sh` stays enforced; code names a family and
  resolves it.

### What the maintainer decided on 2026-10-09

We will run onboarding with these decisions, and their values live in the policy file:

- The pipeline **may advance through every ring to `stable` with no human** on the happy path.
- **Pass means non-regression**, not proof of improvement. New models are assumed to be equal or
  better; the gates only need to catch problems.
- **New versions of an existing family or line are onboarded automatically.** A wholly new family needs
  the resolver and family metadata (`ai_model_for_family`) extended first.
- **No notifications.** The onboarding issue is the audit trail: every stage result and the decision
  are recorded on it.
- **A refusal at triage escalates the PR to deep review.** It does not fall back to the next hop and it
  does not fail the review.

### The policy file

We will keep every gate bar, tolerance, window, budget and pause rule in
**`config/model-rollout-policy.yml`**, the path #2095 proposed, beside `config/ai-engines.json`
whose chains it governs. `scripts/validate-model-rollout-policy.py` checks its keys and types and
fails on a missing key, an unknown key, a wrong type or a `TBD` value
(`tests/test_validate_model_rollout_policy.bats`). The decided values:

| Rule | Value |
|---|---|
| Quality gate | `model-ab.sh` exit 0, plus false-approves no higher than the incumbent's on routing tiers (`triage`) |
| Cost tolerance | no more than +10% per invocation, in USD, not tokens |
| Latency tolerance | p50 no more than +10%, p95 no more than +25%, against the incumbent |
| Spend cap per model (evaluation plus shadow) | $25 for `triage` and `action`; $100 for `deep`, `audit` and `single` |
| Shadow window cap | 14 days |
| Ring spike cap | 3×, the existing default in `canary-rings.json` |
| Refusal pause | refusal rate on real traffic above 2× the incumbent's, or above 1% absolute |
| Prompts over 100K tokens | reported, not gated |
| Eval-judge eligibility | 14 days as `stable` default, ≥ 95% calibration agreement, no systematic bias on borderline cases |
| Data retention | a candidate that needs up to 30 days of retention is accepted; a longer requirement pauses |
| Kill switch | repository variable `MODEL_ROLLOUT_PAUSED`; once the rollout pipeline (epic #2113, Phases B–E) reads it, `true` stops detection and promotion, and a paused pipeline cuts and merges nothing; nothing reads it yet |
| Concurrency | one rollout in flight per (family, tier); a newer model queues behind it |

We will **reference, not copy**, the ring dwell and sample rules. They stay in the `gate` knobs of
`release/registry.yml` (`reusables.dev-lead.gate`, which holds `soak_window_days` and `signals`) and in
`combsmith/.github:standards/canary-rings.json`, where the sample rule lives only; the policy file names those
sources under `rings.dwell_and_sample_from`. The spike cap appears in the policy file only because the maintainer
decided it for rollouts; it matches the `canary-rings.json` default.

**Data retention.** Some models require the provider to retain request data (Opus 5.6 needs 30 days).
The organization does not use zero data retention; the maintainer confirmed this on #2944. We will
accept a requirement of up to 30 days and pause on anything longer, or on a requirement the pipeline
cannot read, for a human to decide.

**The A/B is a floor, not proof.** The `triage` and `deep-review` held-out sets have 5 cases each. A
`model-ab.sh` pass rules out a gross regression; it cannot show that, say, a 1-in-20 rise in
false-approves is absent. The shadow run (routing tiers) and the canary on real traffic carry the rest
of the evidence, which is why both are gates and not reports.

### When the pipeline pauses

We will pause a rollout, record why on the onboarding issue, and label it for human analysis, **only**
on one of these triggers (#2095, plus the data-retention rule above):

1. a held-out regression (`model-ab.sh` exit 1), or a compatibility mismatch the pipeline cannot absorb;
2. a liveness or probe failure, or a refusal or error-rate spike on real traffic;
3. cost or latency worse than the incumbent beyond tolerance, or a ring spike-cap breach;
4. the evaluation budget exhausted, or an infra failure that survives its retries;
5. a price change between detection and promotion that invalidates the cost evidence, or no price for the
   model in the price source, so there is no cost evidence at all (added by #2126);
6. a data-retention requirement that is not acceptable.

The policy file lists them as `pause_triggers`. Everything else proceeds without anyone being asked.

**INSUFFICIENT data waits and never passes.** Too few samples, an `infra` outcome (`model-ab.sh` exit
2), or a dwell window not yet met means wait and retry. It is never recorded as a pass, and it is
never recorded as a regression.

After promotion the same metrics are watched. A regression beyond tolerance restores the previous
chain head and pauses further rollouts.

### Agents that run from `main`

`initiative-planner`, `decision-brief` and `persona-runner` run from `main`, not from a channel
tag, so a chain-head change reaches them **on merge, without the ring walk**. We will **accept**
this, under these protections:

- the chain-head PR merges only after the quality gate, liveness and (for routing tiers) shadow have
  passed, so these agents never get a candidate that has not been evaluated;
- their output is advisory or inert until a human or a later gate acts on it (an initiative is
  inert until `initiative:auto` is added; decision briefs and persona replies are comments);
- the post-promotion watch covers their traffic like any other, and a regression restores the
  previous head for them in the same revert;
- the kill switch stops further promotions.

If one of them gains a write path that acts without a later gate, this acceptance must be
revisited in a new ADR.

## Consequences

- One rule set judges Haiku 5.5 and every later model. A rollout cites this record and the policy
  file instead of rebuilding a playbook, and a value change is a reviewed edit to data.
- The happy path has no human in it. A wrong promotion is caught only by the gates and the watch; with
  5-case held-out sets that puts real weight on shadow and canary, and a defect neither can see
  reaches `stable`.
- The fixed anchors cost something: the eval judge lags the fleet by at least 14 days, and
  `ET_BASELINE_MODEL` stays on an older model, so ET is a relative measure, not the current price.
- Keeping the existing next hop means the previous default can leave the chain at promotion. Rollback
  is then a revert of the chain-head PR, not a fall-through to the old model.
- The agents that run from `main` get no canary. A bad model reaches them for as long as the watch takes
  to notice, which is the price of not putting them behind a channel tag.
- No notifications means a pause is visible only on the onboarding issue and its label. Someone has to
  look; nothing pings.
- The policy file and the ring rules live in different places (`release/registry.yml`,
  `combsmith/.github`). Not copying them avoids drift, but a reader has to follow the references.
- The validator checks shape and type, not meaning. A legal but unwise value (a 90% cost tolerance)
  passes; review of the edit is the guard.
