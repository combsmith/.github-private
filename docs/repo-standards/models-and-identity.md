# Model selection and agent identity

Moved word for word from [`AGENTS.md`](../../AGENTS.md) to keep that file a short core (#2838).
Heading anchors are unchanged; headings sit one level higher than they did there.

## Model selection — name a family, never pin a version

Name a model **family** — `opus`, `sonnet`, `haiku`, or `fable` — and resolve it to the
current concrete id at run time; do **not** hard-pin `claude-<family>-<version>`
ids across the tree (#1979, companion
[`combsmith/.github#1199`](https://github.com/combsmith/.github/issues/1199)).
A model swap should be one edit to the chains in
[`scripts/lib/engine-models.sh`](../../scripts/lib/engine-models.sh), not a hunt for
scattered ids.

- **Resolve with `ai_model_for_family <family>`** (`scripts/lib/engine-models.sh`):
  it returns the current id for the family, honouring `CLAUDE_<TIER>_MODEL_CHAIN`
  then `AI_MODELS_CLAUDE` then the built-in default. A shell caller sources the lib
  and calls the function; a workflow adds a resolve step that writes the id to a
  step output. In gh-aw front-matter, `engine:` names the runner engine (e.g.
  `claude`) and the model family is named in `models:` (e.g.
  `models: { claude: [sonnet] }`) — the family does not go in `engine:`.
- **An operator-supplied concrete `claude-*` id is still honoured** — workflow
  `model` inputs default to a family but pass a full id through unchanged.
- **Token records keep the resolved id**: families resolve before the engine runs,
  so `TOKEN_LOG_FILE` records the concrete model, not the family name.
- **`scripts/check-model-pins.sh`** (the `check-model-pins` job in `lint.yml`) fails
  when a concrete id appears under `.github/`, `scripts/`, `prompts/`, `agents/`, or
  `personas/`. When a concrete id is genuinely required (eval judge held fixed, ET
  baseline anchor, last-resort fallback), mark that line `# model-pin-ok: <reason>`;
  the resolver and `model-pricing.tsv` are allow-listed.

See [`docs/engine-configuration.md`](../engine-configuration.md) §"Model
selection" for the family→tier→id table.

## Agent identity & credential secrets

Every persona/agent declares the GitHub account it **acts as** — the login it
commits, pushes, reviews, or comments as — in its manifest under
`runtime.identity` (`personas/<id>/persona.yml`): an `account` and the `credential`
secret holding that account's PAT. The runtime resolves `BOT_USER` from
`account` via `scripts/lib/resolve-persona-identity.sh`; **never** derive a
write persona's identity from a shared `vars.BOT_USER` — that coupling let
dev-lead regress to committing as the review-only machine user `donpetry-bot`
([#1316](https://github.com/combsmith/.github-private/issues/1316)).

- **dev-lead** acts as `don-petry` (the owner); **pr-review** acts as the
  review-only machine user `donpetry-bot`. They are deliberately different accounts.
- PAT secrets follow **`GH_PAT_<ACCOUNT>[_<QUALIFIER>]`** (login upper-snake-cased),
  e.g. `GH_PAT_DON_PETRY`. Pre-existing account-named secrets (`DON_PETRY_BOT_GH_PAT`)
  are grandfathered.
- `lint.yml`'s `verify-persona-identity` job enforces the manifest↔workflow
  wiring; `validate-personas.py` makes `runtime.identity` mandatory. See
  `standards/persona-standards.md` §5.1 and
  `docs/pr-review-agent/machine-user-setup.md`.
