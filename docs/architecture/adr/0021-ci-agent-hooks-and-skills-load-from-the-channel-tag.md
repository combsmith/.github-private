# 0021. CI agent hooks are org-pinned and load from the channel tag

## Status

proposed

The record stays `proposed` until the maintainer accepts it, per ADR-0000. Acceptance is a
one-line edit of this Status from `proposed` to `accepted`, made as a commit in the pull request
that carries this record, or in a follow-up status-only pull request. Until that edit lands the
record is not immutable, and after it only supersession edits are allowed. The **Hooks** section is decided
([#2814](https://github.com/combsmith/.github-private/issues/2814)). The **Skills** section is a
pointer only; skills are decided in a separate ADR (#2796), because ADR-0000 makes an accepted ADR immutable and
forbids filling this section in place. [#2796](https://github.com/combsmith/.github-private/issues/2796)
will record its own decision in that ADR.

## Context

Every Claude hop of the engine runs through `scripts/engine.sh` with
`claude --print --setting-sources user`. Gemini and Copilot hops run other CLIs and do not read Claude settings. Some callers invoke `claude` directly, outside the engine
(`scripts/aw.sh`, which issue triage uses, and `scripts/stale-manager.sh`). Those direct calls do not
pass these flags and do not receive the hooks file. The working directory is often a pull-request checkout, so settings stored in a repository
(`.claude/settings*.json`, `.mcp.json`) must not configure the engine. Phase 2 of the hooks work wants
the engine to run hooks of its own:

- [#2817](https://github.com/combsmith/.github-private/issues/2817): load a repo-owned hooks settings
  file per ring;
- [#2818](https://github.com/combsmith/.github-private/issues/2818): a `StopFailure` breaker sensor;
- [#2819](https://github.com/combsmith/.github-private/issues/2819): a claim-correction `Stop` hook.

Hooks run shell commands on every Claude hop, so where they load from is the agent's trust
boundary. Discussion [#2809](https://github.com/combsmith/.github-private/discussions/2809) (section 4
of its research comment) listed options A to D. Two of them survived to the decision:

- **A, the managed layer.** The workflow writes `/etc/claude-code/managed-settings.json` on ephemeral
  GitHub-hosted runners, for always-on guards, with `allowManagedHooksOnly`.
- **B, `--settings <file>`.** `engine.sh` passes a hooks settings file to each hop, for sensors that
  roll out by ring.

Skills raise the same question, and #2796 asks it. This record states a rule for hooks and decides only hooks.
The record supersedes no ADR. It is bounded by ADR-0001 (thin caller and reusable, two tiers) and
ADR-0002 (channel tags and rings).

## Decision

We will deliver CI agent hooks by one rule: **org-pinned, delivered at the channel tag,
project sources off.** The [Hooks](#hooks) section below applies that rule to hooks. Skills raise the
same question, but this record does not decide it and does not bind the later skills ADR to this rule.
The [Skills](#skills) section points to that ADR.

### Hooks

#### Evidence: the loading spike

The probe merged in [#2840](https://github.com/combsmith/.github-private/pull/2840) (#2813, logic in
`scripts/lib/hooks-probe.sh`) first ran in
[run 49706644673](https://github.com/combsmith/.github-private/actions/runs/49706644673). Its results
are in the [`hooks-probe-results-49706644673` artifact](https://github.com/combsmith/.github-private/actions/runs/49706644673#artifacts) ([artifacts section](https://github.com/combsmith/.github-private/actions/runs/49706644673#artifacts)). Claude Code **2.1.348** ran it,
which meets the pilot minimum of 2.1.345.

| Question | Answer | What the probe saw |
| --- | --- | --- |
| (a) Do hooks in a `--settings <file>` load under `--setting-sources user` with `claude --print`? | **yes** | `SessionStart`, `UserPromptSubmit` and `Stop` all fired. |
| (b) Is `/etc/claude-code/managed-settings.json` read in `-p` mode? | **yes** | Its `SessionStart`, `UserPromptSubmit` and `Stop` hooks fired. |
| (c) Does `StopFailure` fire on an API failure, and with what error? | **yes** | A 429 gave `error=rate_limit`; a 529 gave `error=server_error`. `Stop` did not fire in either case. Tested against a loopback stub, not the real API. |
| (d) Copilot writer path | **skipped** | The Copilot input was off. Tracked in [#2810](https://github.com/combsmith/.github-private/issues/2810). |

Both loading options work. The probe tested (a) and (b) one at a time, never together.

#### Decision

We will load CI agent hooks through option **B only**, on these terms.

- **One hooks file, passed as `--settings`.** We will keep one hooks settings file in this repository.
  `scripts/engine.sh` will pass it to each Claude hop as `--settings <file>`. We will keep
  `--setting-sources user` exactly as it is, so a repository's own settings still never configure the
  engine.
- **A ring selects its file through the channel-tag checkout.** The reusable already checks out
  `.github-private` at `agent_ref`, the channel tag the caller stub pins (ADR-0002). That checkout
  carries the hooks file for its ring. We will not add a table that maps rings to files, in
  `engine.sh` or anywhere else. A hooks change reaches a ring when that ring's channel tag is promoted,
  and rolling it back means moving the tag back. This holds only for callers that pin a moving channel tag.
  A caller that omits `agent_ref` selects `main`, and one that pins an immutable release tag keeps that
  checkout when the channel moves. Such a caller gets a hooks change when `main` changes or when it
  re-pins, and rolls back by reverting on `main` or re-pinning to the earlier tag.
- **The managed layer is deferred.** We will not use `/etc/claude-code/managed-settings.json` or
  `allowManagedHooksOnly` in Phase 2. `allowManagedHooksOnly` is documented to block hooks that are not
  managed, so it would probably silence the B sensors. Before any later guard story adopts the managed
  layer, both of these must hold:
  1. a probe has tested the managed layer and `--settings` **together**, including
     `allowManagedHooksOnly`, and recorded the result;
  2. the write of the managed file is gated by `hooks_probe_host_check` (`scripts/lib/hooks-probe.sh`),
     run as a reusable step that fails closed, and never in `engine.sh`, which also runs on maintainer
     machines. Maintainer machines already own `managed-settings.json` for OTel
     (`otel-laptop-setup.sh`).

  Adopting the managed layer is a new ADR that supersedes this section.
- **`StopFailure` matches both errors.** A hook on `StopFailure`, such as the #2818 breaker sensor,
  will match both `rate_limit` (429) and `server_error` (529). It will not rely on `Stop`, which does
  not fire on either.

#### Trust note

The hooks file runs shell on every Claude hop, so it has the same trust as `engine.sh`: it lives in this
repository, changes only through a reviewed pull request, and reaches the fleet only by ring promotion
of the channel tag. **This trust applies when the caller pins a moving channel tag.** However, the caller can pass
an arbitrary `agent_ref` to `pr-review.yml`, including an unmerged agent-repository ref that has passed neither review nor
promotion. When an arbitrary `agent_ref` is passed, the hooks file comes from that ref and does **not** inherit
the same trust guarantees—it may contain unreviewed changes. A caller's pull request cannot modify it only when
the `agent_ref` it selects is independent of that pull request: the reusable reads the file from the
`agent_ref` checkout, not from the caller's tree. A same-repository pull request whose caller workflow sets `agent_ref`
to its own branch makes the reusable check out that branch, so the hooks file then comes from the pull request and carries no review trust.
(The standard stub `pr-review-trigger.yml` itself pins `pr-review` at a moving channel tag like `pr-review/v1-next`, but a custom caller in a pull request can pass a different `agent_ref`.) Project settings sources stay off, so a hook in the checked-out repository (`.claude/settings*.json`) does not load.

### Skills

Not decided here. [#2796](https://github.com/combsmith/.github-private/issues/2796) (Design: should
CI agents load skills, and from where?) will record its decision and its own trust note in a separate,
later ADR, which cites this record and decides for itself whether the hooks rule stated in
[Decision](#decision) applies to skills. That ADR does not edit this one.

## Consequences

- **One mechanism, already ring-shaped.** Hooks ride the existing channel-tag checkout, so they get
  ring promotion and rollback from ADR-0002 with no new release machinery and no ring table to keep in
  step.
- **No always-on guard in Phase 2.** Anything that can run hooks without `engine.sh` (a local
  session, a direct `claude` call in a workflow) does not get the hooks file. A guard that must hold
  everywhere waits for the managed layer and its two preconditions.
- **A hooks change takes a ring promotion.** A fix to a hook reaches stable only as fast as the
  channel tag moves. That lag is the cost of reviewed, ring-promoted changes.
- **Every Claude hop through `engine.sh` runs the hooks.** Direct `claude` calls (`scripts/aw.sh`, `scripts/stale-manager.sh`) and Gemini and Copilot hops do not. A broken hook affects every persona's `engine.sh` Claude hops on the rings that carry it. Ring
  promotion limits the blast radius but does not remove it.
- **Evidence is from one CLI version and a stub.** The answers hold for Claude Code 2.1.348, and (c)
  was tested against a loopback stub, not the real API. A CLI upgrade can change hook behaviour, so
  the probe should be rerun when the pilot minimum moves.
- **(d) is open.** The Copilot writer path stays off until #2810 lands. The probe input being off does
  not disable the writer: with `AI_ENGINES` unset or invalid the default chain includes Copilot
  (`scripts/lib/engine-chain.sh`). Deployments must exclude Copilot from `AI_ENGINES` until then.

## References

- [#2814](https://github.com/combsmith/.github-private/issues/2814): this decision, the spike evidence
  and the solution-architect advisory
- [#2796](https://github.com/combsmith/.github-private/issues/2796): the skills design, to be recorded
  in a separate ADR (see [Skills](#skills))
- [#2809](https://github.com/combsmith/.github-private/discussions/2809): the option list (A to D),
  section 4 of the research comment
- [#2813](https://github.com/combsmith/.github-private/issues/2813) and
  [#2840](https://github.com/combsmith/.github-private/pull/2840): the hooks loading spike
- [Run 49706644673](https://github.com/combsmith/.github-private/actions/runs/49706644673) and its
  `hooks-probe-results-49706644673` artifact
- #2817, #2818, #2819: the Phase 2 stories; #2810: the Copilot writer path
- `scripts/engine.sh` (`_claude_chain_invoke`), `scripts/lib/hooks-probe.sh` (`hooks_probe_host_check`)
- ADR-0000 (ADR process), ADR-0001 (thin caller and reusable, two tiers), ADR-0002 (channel tags and
  rings), ADR-0004 (pure logic plus bats)
