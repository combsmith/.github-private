# 0023. Two-model chains: one current and one fallback model per task and provider

## Status

accepted

The maintainer accepts this record in the pull request that carries it (#2948).

## Context

A chain is `tasks.<task>.<provider>` in [`config/ai-engines.json`](../../../config/ai-engines.json).
Nothing limited its length, so each rollout could leave an older model behind: before this record
`audit` and `single` listed Opus 5.6, 4.8 and 4.7. Two costs followed. Old models piled up and needed a
cleanup job, and a hop could be useless without anyone seeing it: Opus 4.7 shares its rate limit with
Opus 4.8, so a throttled 4.8 gained nothing from it.

ADR-0022 decided that a promotion changes only the chain head and keeps the existing next hop. That
says nothing about a third hop, and it never lets a good previous model become the fallback.

ADR-0022 also pauses a rollout on a data-retention requirement "the pipeline cannot read". Providers
do not report the requirement in a form the pipeline can read, so that rule would pause every rollout.

This record **amends ADR-0022** in those two places, listed under Decision. It does not supersede it:
the rest of ADR-0022 stands and its status stays `accepted` (ADR-0000 has no `amended-by` status).

## Decision

We will keep every chain in `config/ai-engines.json` at exactly two models, **`[current, fallback]`**.
The exceptions hold one model, because the code keeps only the first there: `duck`, `fable` and every
Copilot chain. `scripts/validate-ai-engines.py` enforces this in CI.

We will require the two models to be in **different rate-limit groups**. The group is data:
`rate_limit_group` on the model in the catalog, taken from
[Anthropic's rate-limits page](https://platform.claude.com/docs/en/api/rate-limits). The table is in
[`docs/engine-configuration.md`](../../engine-configuration.md#the-two-model-rule-current-and-fallback).
A model without a group is unknown and cannot be in a two-model chain.

We will choose the fallback at a promotion as the first of these that qualifies:

1. the previous current model;
2. the existing fallback;
3. the current model of another task of the same provider.

A model qualifies when it is `active` in the catalog, has no announced retirement date, and is in a
different rate-limit group from the new current model. **If nothing qualifies, the promotion stops for
a human.** It never writes a one-model chain.

Step 3 needs an order, so we will ask `action`, `deep`, `audit`, `single`, `duck`, then `triage`.
Triage comes last because its light model is the weakest stand-in for the other tasks. `fable` is not
asked: it is a family key, not a task an engine runs. A task that the same promotion is changing is not
asked either.

We will keep one implementation, `mc_select_chains` in
[`scripts/lib/model-chain.sh`](../../../scripts/lib/model-chain.sh). It is pure logic with bats
(ADR-0004). The onboarding pipeline calls it and does not repeat the rule.

We will mark a model `retired` in the catalog when no chain, pin, eval judge, A/B default or baseline
uses it, and keep its price rows so old records can still be priced.

`AI_MODELS_*` overrides are not limited to two models. They are the break-glass path, and an operator
may need a longer chain.

### What changes in ADR-0022

- **A promotion replaces the pair, not only the head.** This replaces "changes only the chain head"
  and "we will keep the chain's existing next hop". The previous current model is now the first
  choice of fallback, but only when it has its own rate limit. For the Opus 5.6 swap (#2944) the new
  rule gives the same result: Opus 5.5 shares the limit, so Opus 4.8 stays. `default.fallback_order`
  in the policy file names the new order.
- **A data-retention requirement the provider does not report is accepted, not a pause.** A
  requirement that is reported and longer than `data_retention.max_required_days` still pauses.

The fixed anchors of ADR-0022 do not change: `ET_BASELINE_MODEL`, the eval judge, and the last-resort
pin in `scripts/engine.sh`.

## Consequences

- A chain says plainly what runs and what backs it up. A promotion leaves nothing to clean up, so no
  cleanup job is needed.
- If both Claude models of a task are throttled, work moves to Gemini one step sooner. In `audit` and
  `single` that loses little, because Opus 4.7 shared its limit with 4.8. In `triage`, `deep` and
  `action` it removes a hop that had its own limit.
- `action` no longer falls back from Sonnet to Opus inside Claude.
- Rollback is a revert of the promotion's pull request. The previous model may not be in the chain.
- A new model needs its rate-limit group in the catalog before it can be promoted. Someone, or the
  pipeline, has to read it from the provider's page; until then the promotion stops.
- The groups are the best published guide, not a guarantee. The agents may authenticate with a
  subscription token, whose limits may be shared more widely than the API groups. The Gemini and
  Copilot fallback stays the backstop.
- A `preview` model may sit in a chain, but the function never chooses it as a fallback, since only
  `active` models qualify. Today that affects Gemini 3.1 Pro.
- Accepting an unreported retention requirement means a long one could go unnoticed. The organization
  does not use zero data retention, so the maintainer accepts that.
