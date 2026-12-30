# 0025. The watch after a promotion, and what its rollback does

## Status

accepted

The maintainer accepts this record in the pull request that carries it (#2129). It **extends**
[ADR-0022](0022-model-rollout-default-promotion-and-pause.md) and does not supersede it. The values it
names are data in [`config/model-rollout-policy.yml`](../../../config/model-rollout-policy.yml).

## Context

ADR-0022 decided that a promoted model is watched on the same metrics, and that a regression beyond
tolerance restores the previous default and pauses further rollouts. It did not say how often, for how
long, or how the channels go back. ADR-0023 made a chain a pair, so "the previous head" is now two models.

Three facts limit the design:

- The Release Manager in `combsmith/.github` owns the channel tags. Nothing here may move one.
- It cuts a new release whenever `main` differs from `next`. While `main` still has the new chains, a
  channel that was rolled back can get them again.
- Token records exist for calls that returned. A call that failed leaves none, and only `triage` and `deep`
  calls record a refusal.

## Decision

- **Pace and length are policy keys.** `post_promotion_watch.interval_hours` (24) is the time between two
  evaluations. `post_promotion_watch.days_after_stable` (14) is how long the watch goes on after the last
  channel. The watch starts at the merge. The job itself runs every 4 hours, so the interval cannot be
  shorter.
- **The baseline is the one the promotion recorded**: the previous default's calls before the change. All
  calls since the merge count, or since the last lifted pause.
  The last interval is judged first, so weeks of healthy calls cannot hide a new regression. Everything
  since the merge is judged when that interval has too few calls, so a task with little traffic is judged too.
- **The bars are those of the ring canary**, plus `refusal.*`. A single refused call never decides, and
  the bar relative to the previous default applies only when that had refusals itself.
- **INSUFFICIENT never rolls back.** Nor does a failed read, or a pause for a reason other than cost,
  latency, refusals or a spike.
- **A rollback restores both models** of every pair the promotion changed, by a pull request with normal
  review and auto-merge. A task that another change has moved on since is left alone. The catalog entry
  of the model stays.
- **The channels go back through the Release Manager's `rollback` command**, to the newest release
  without the change: all that run the model, `next` included, and the last channel first. The watch does not
  wait for the pull request, and looks again on every run until no channel has the model as the current one of these tasks.
  When that newest release cannot be used (no model config, or a retired model in it), a person picks another:
  each older one takes out more.
- **The family stops.** The record is paused and reopened. Every started rollout with a task in common is
  paused too. A person decides when newer models go on.
- **It ships switched off**, behind `MODEL_ONBOARDING_WATCH`. The kill switch stops it as well.

- **A person's decision to keep the model holds.** Lifting the pause before the rollback is finished accepts
  that measure for this promotion: the watch does not pause for it again. The other measures still count.
  When a later run cannot read whether that pull request was closed, it moves no channel and the next run retries.

## Consequences

- A wrong promotion is detected, and its rollback started without a person, within one interval once there are enough calls. Completing the rollback depends on the restore pull request's review and CI, which have no deadline, and a refused channel dispatch needs a person.
- A stream with little traffic can stay INSUFFICIENT for the whole watch. The model then stays.
- An error rate is not measured. The Release Manager's gate sees failed runs while a release moves through
  the rings; after `stable` nothing does. If the engine starts to record failed calls with an `outcome`,
  the watch judges them without a change.
- `initiative-planner`, `decision-brief` and `persona-runner` run from `main` and are in no traffic stream of
  the policy, so their calls are not judged. The same pull request restores them.
- Moving a channel back takes out everything released since the change, also fixes to the agent that have
  nothing to do with the model. No person approves that move. They come back with the first release after
  the restore pull request is merged, once it has gone through the rings.
- A measure a person accepted can get worse without a new pause. The spike cap still limits the cost of a day,
  unless that is what was accepted.
- A newer model promoted on the same tasks in the meantime can have the regressed one as its fallback. That
  chain is left alone, so rate limits can still send calls to the regressed model until a person changes it.
- When a model of the previous pair is retired by now, nothing is moved: the releases from before the change
  have the same pair. A person picks the models.
- The release a channel goes back to may never have been on that channel. Everything in it had already
  reached the channel with the later release.
- With the promotion on and the watch off, a regression after the merge only pauses. The two switches
  should be on together.
