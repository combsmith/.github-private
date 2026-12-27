# 0023. A deep-review refusal tries the next model, then goes to a person

## Status

accepted

The maintainer accepts this record in the pull request that carries it. Under ADR-0000 it is then
immutable. It **extends** [ADR-0022](0022-model-rollout-default-promotion-and-pause.md) and does not
supersede or edit it: ADR-0022 decides what a refusal at triage does, and that decision stands.

## Context

A model's safety classifier can decline a request. The Claude CLI reports that as a result envelope
with `stop_reason: "refusal"`, usually with exit code 1. ADR-0022 decided that a refusal at triage
sends the PR to deep review (#2117). It says nothing about a refusal by the deep model, and a diff that
one model refuses may be refused by the next one too. That is an assumption; it has not been measured.

Before this record a deep refusal had no defined outcome
([#3000](https://github.com/combsmith/.github-private/issues/3000)):

- it ended the claude chain, the other deep models were not tried, and the review failed with
  `cascade failed at tier 2`;
- the rate-limit pattern matches a standalone `429` anywhere in the output, so an envelope with
  `"duration_ms":429` was read as a rate limit and switched the review engine.

## Decision

We will treat a refusal by the deep model as follows. This covers the `deep` tier of the claude engine
only.

- **Try the next model.** A refused hop moves on to the next model of the resolved deep chain. Triage
  keeps ADR-0022's rule: a refusal there goes to deep review with no other hop. A refusal in any other
  tier still ends that tier's chain.
- **Then a person.** When the last model tried refused, we will hand the PR to a person through the
  existing escalation in `scripts/post-pr-review.sh`: verdict `escalate`, risk `HIGH`, the
  `needs-human-review` label, the escalation comment and the CODEOWNERS request. Risk `HIGH` keeps the PR
  away from the automated fixer, which would have no findings to act on.
- **Never an approval.** A verdict file written by a model that then refused is deleted. Tier 4
  (adjudicate) is skipped, because it can turn an escalation into an approval and there is no
  completed review for it to weigh. The rubber duck's verdict is not used on its own.
- **Never an engine switch.** We will test for a refusal before the rate-limit test, on the envelope's
  `stop_reason`, so numbers in its metadata cannot matter. A real rate limit still exits 2.
- **The last hop decides a mixed chain.** Refused then throttled is a rate limit and exits 2: an engine
  with headroom may still review the PR. Throttled then refused goes to a person. Refused then failed for
  another reason fails the review as before.
- **One token record per call.** Each deep record carries `outcome` (`ok` or `refusal`) and names the
  model that answered or refused, with that call's own tokens and duration.

## Consequences

- A refused PR is reviewed by another model or visibly waits for a person. It no longer fails silently.
- A refusal costs up to one extra call per remaining model, and the PR waits that much longer.
- A lower model in the chain can now be the only deep reviewer of a diff that a stronger one declined.
  Its verdict counts like any other fallback's; the token records show when it happened.
- A diff that every deep model refuses always costs a person's time, even with tier 4 on.
- After a throttled hop, a refusal by the last model goes to a person although the throttled model was
  never asked. We accept that: the alternative switches engines on a refusal.
- Detection needs the JSON envelope. With `ENGINE_USAGE_JSON=0` a deep refusal is an ordinary failure.
- A refusal by the single, audit, synthesis or action model is still undefined, and its envelope can still
  be misread as a rate limit. That needs its own decision.
