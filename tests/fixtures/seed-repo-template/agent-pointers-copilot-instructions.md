# Copilot Instructions

Read [`AGENTS.md`](../AGENTS.md) at the repository root before you start. It is the single
source of agent instructions for this repository: the stack, local commands, testing rules and
any repo-specific overrides. Follow the "read X before Y" pointers it gives into `docs/`.

Org-wide standards live in
[combsmith/.github — AGENTS.md](https://github.com/combsmith/.github/blob/main/AGENTS.md).

Any language rules in `.github/instructions/*.instructions.md` apply automatically to files
that match their `applyTo` glob.

Do not add rules to this file. Put them in `AGENTS.md` or `docs/` so that every agent harness
sees the same instructions.
