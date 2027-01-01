# `evals/` — held-out eval sets for self-improving skills

This directory holds the evaluation cases that the self-improving-skills pipeline
(epic #581, Discussion #572) uses to decide whether a proposed change to a skill
is a real improvement. Its single job is **held-out hygiene**: keeping the cases
the gate scores against out of sight of the proposer that is trying to pass them.

This directory is **data, structure, and validation only**. No scorer, model
invocation, or proposer logic lives here (consistent with #582).

## The dev/holdout split

Every skill's cases are partitioned into two splits:

```
evals/
  <skill>/
    dev/cases.jsonl       # proposer-visible
    holdout/cases.jsonl   # CODEOWNER-gated; the gate scores against this
```

- **`dev/`** — the **proposer-visible** split. Any proposer prompt or context
  (Phase 3 proposer, #587) is constructed from the **dev split only**.
- **`holdout/`** — the **held-out** split. The scorer (#583) and the
  strict-improvement gate (#586) score against the **holdout split only**. The
  proposer must never tune a skill to these specific cases.

`cases.jsonl` is [JSON Lines](https://jsonlines.org/): one JSON object per line.
Blank lines are ignored. Every case **must** carry a non-empty string `id`.

## The case-shape contract (per-skill schema, #1651)

The case payload shape **is** governed — deliberately, per skill, not left
agnostic. Two layers:

- **The root schema, [`case.schema.json`](./case.schema.json), is the default
  contract.** It fixes the shared *envelope* — `id` (kebab-case, unique), the
  optional `description`/`tags`, and the pre-fetched `input` — and the triage
  `{escalate, risk}` decision shape. `triage` and `qa-lead` are governed by it
  directly.
- **A skill whose decision shape legitimately differs ships its own
  `evals/<skill>/case.schema.json`.** A persona that emits an ADR citation
  (`solution-architect`), a risk tier (`devops-lead`/`security-lead`/`sre-lead`),
  a readiness/decomposition/framing judgment (`dev-lead`/`scrum-master`/
  `business-analyst`), or a structured deep-review verdict
  (`deep-review`; `pr-review` carries both the triage and deep shapes) declares
  that shape explicitly. Every per-skill schema keeps the root envelope (same
  `id` pattern, `description`/`tags` constraints, `additionalProperties: false`
  at the root **and** on `expected`) and names its `expected` fields explicitly —
  it never merely widens `additionalProperties`, which would assert nothing.

`validate-cases.py --schema-tree` resolves each skill against its own
`case.schema.json` when present, else the root schema, and validates **every**
case in **every** split. There is no allowlist: per-case conformance is enforced
fleet-wide. This is the resolution of the earlier schema-vs-README contradiction,
where the schema hardcoded triage's shape while this file claimed payload shape
was ungoverned.

`spec-drift` is a special case: it is an offline structured detector, not an
advisory prompt, so its case carries a `(diff, acceptance_criteria, analysis,
expected.verdict)` shape and is **exempt from the `input` pre-fetched-context
contract** below. It is governed by its own `evals/spec-drift/case.schema.json`.

**A case with advisory claims (#3156).** A deep-tier case of `pr-review` or
`deep-review` may have `advisory_reads`: the claims file pr-review gives its review
model in the mode `on`, as `scripts/advisory/handover.py claims` writes it. The scorer
hands it over with the review's own function (`advisory_reads_with`): the shared block
after the prompt, and the path in `ADVISORY_READS_FILE`. `expected` may then name
`adopted_from` (readers to credit), `must_not_raise` (claims to leave out) and `severity`
(#3201: the level the first of `key_findings` must get by
`prompts/pr-review/severity-rubric.md`). The claims hold no severity, since the review model gets none. `model-ab.sh`
leaves these cases out.

`example-skill/` is a template: copy its `dev/` and `holdout/` layout — and, when
a new skill's decision shape differs from the root, its `case.schema.json` — when
adding a new skill's eval set.

**A plain deep-review case shows the change.** Its `input` has the title, the body, the list
of files with their line counts, the whole diff, and the state of CI and of the review
threads, as the cases `deep-*` do. Do not describe a diff, and do not state the
conclusion ("no security anti-patterns"): a careful reviewer cannot check either, and then
the case measures how a model handles missing evidence (#2132). A case that should be
approved must have no real defect, so run its code. A test in `tests/test_skill_evals.bats`
checks the line counts.

## The engine that scores a set

`engine` in `evals/<skill>/scorer.json` says how a case is run:

| `engine` | For | How |
|----------|-----|-----|
| `triage` (default) | `triage` | `run_triage`: one answer, no tools |
| `persona` | the persona advisories | `run_persona`: the persona's model, with Bash |
| `review` | `deep-review` | `run_review`: the live review's model, effort, sandbox rules and read-only tools. The case is in the file that the prompt's steps lead to |

A set must run with what its prompt tells the model to use. `EVAL_ATTEMPTS=3` lets the
majority of attempts decide each case; a model A/B accepts `AB_ATTEMPTS` values of 1, 3, or 5 (default 3).

## Scorer mode and judge conventions (#1651 AC #5/#6)

Every skill with a runnable scorer path declares its scorer mode explicitly in
`evals/<skill>/scorer.json`, rather than silently inheriting the `deterministic`
default (correct only for triage-shaped boolean decisions, wrong for prose
skills). See [`scripts/evals/run-eval.sh`](../scripts/evals/run-eval.sh) for the
`scorer.json` contract.

- `triage` declares `deterministic` explicitly; every prose-output persona
  declares `llm-judge`.
- **Judge convention: per-skill.** A prose-output persona ships its own
  `evals/<skill>/judge.md` (pointed at by `scorer.json`'s `judge_prompt`), because
  the shared `evals/judge.md` is written for deep-review's structured
  `decision`/`risk`/`key_findings` verdict and scores a prose advisory poorly.
  `deep-review` legitimately points at the shared `evals/judge.md` because it
  emits exactly that shape.
- `spec-drift` is scored by its **own** offline tooling
  (`evals/spec-drift/run-eval.sh`), not the shared `scripts/evals/run-eval.sh`
  deterministic comparator (which compares `escalate`/`risk`, a shape spec-drift
  does not use); it therefore carries no shared `scorer.json`.
- `example-skill` has **no runnable scorer path** — it is a copy-me template and
  is never scored.

## The no-overlap rule

**A case must never appear in both splits.** `id`s are unique within each split
*and* disjoint across the two splits (checked over their union). If the same case
lived in both, the proposer could see — and overfit to — a case the gate later
scores against, which defeats the entire held-out guarantee ("teaching to the
test").

`validate-cases.py` enforces this. Run it over the whole tree:

```bash
python3 evals/validate-cases.py                 # split hygiene over evals/ (this dir)
python3 evals/validate-cases.py <root>          # split hygiene over an alternate root
python3 evals/validate-cases.py --schema-tree evals  # + per-case schema conformance
```

It fails (non-zero) on malformed JSONL, a missing/empty `id`, a duplicate `id`
within a split, an `id` shared across splits, or a skill missing either split.
`--schema-tree` additionally validates every case against its resolved schema
(per-skill `case.schema.json` when present, else the root). The validator is
exercised by `tests/test_validate_cases.bats` and the `validate-eval-cases` job
in `.github/workflows/lint.yml`.

## The advisory context contract (#1686)

Persona advisory prompts (`prompts/<role>/advisory.md`) are written for the **live**
runtime: they read `SOURCE_REPO` / `ITEM_NUMBER` / `COMMENT_URL` / `REQUESTED_BY`
from the environment and shell out to `gh pr view` / `gh issue view` to gather the
work item. The eval harness supplies **none** of that — it scores a fixed held-out
case string, offline. Left unbridged, a persona given no item context wanders
off-task (the first qa-lead baseline scored a case by discussing this repo's
`CLAUDE.md` instead of the change under review).

The contract that closes that gap:

- **The harness inlines the case `input` under a `## Pre-fetched PR context`
  section** appended to the end of the skill prompt (see
  [`scripts/evals/run-eval.sh`](../scripts/evals/run-eval.sh)). This is the
  documented fixture shape that stands in for the live `gh`-fetched context.
- **The advisory prompt declares an offline / pre-fetched-context mode**: when that
  section is present, the persona must **not** run any `gh`/fetch calls or explore
  the harness repository — it assesses the pre-fetched item alone. `qa-lead`'s
  advisory carries this mode; every persona advisory scored by the harness must.
- **What a case author may assume:** the `input` is the *complete* item context the
  persona will see (title/body/diff excerpt, de-identified). A case must never rely
  on the persona fetching anything at score time — there is no network and no token.

This is why a persona eval scores the shipped persona rather than a weaker model
improvising against inputs its prompt was never written for.

## De-identification requirement (decision A3)

All cases — in **both** splits — must be **de-identified** before they are
committed. Do not paste real customer data, secrets, tokens, internal hostnames,
personal names, or any other PII into a case. Cases are synthetic or redacted
reconstructions of a behavior, not raw captured transcripts. Because the `dev/`
split is proposer-visible (and the whole repo is readable by other automation),
treat every committed case as world-readable within the org.

## The hard CI immutability gate (#692)

CODEOWNERS only **requests** review — it blocks a merge only when branch
protection's "require review from code owners" is enabled, an unstated
dependency. The actual immutability guarantee is a **CI gate** that fails any
proposer-authored PR touching a held-out path, independent of CODEOWNER review.

- **Workflow:** [`.github/workflows/holdout-guard.yml`](../.github/workflows/holdout-guard.yml)
  runs on every PR (no `paths:` filter, so it is a stable required check).
- **Decision logic:** [`scripts/lib/holdout-guard.sh`](../scripts/lib/holdout-guard.sh),
  keyed on **PR author + changed paths**:
  - author is **not** the proposer identity → **pass** (humans/CODEOWNERS, and
    the dev-lead bot authoring eval *stories*, edit `evals/` freely);
  - author **is** the proposer but changes only non-`evals/` paths (e.g.
    `prompts/triage.md`) → **pass**;
  - author **is** the proposer **and** changes any `evals/` path → **fail**.
- **Proposer identity:** the proposer runs as `GITHUB_TOKEN`, whose PR author
  login is `github-actions[bot]` (the resolved default). It is intentionally
  distinct from the dev-lead bot (`donpetry-bot`), which authors the eval
  stories themselves. Override the identity list (and guarded prefixes) via the
  `HOLDOUT_PROPOSER_IDENTITIES` / `HOLDOUT_GUARDED_PREFIXES` env vars when the
  Phase-3 proposer (#587) lands with its own bot account.
- **Coverage:** [`tests/test_holdout_guard.bats`](../tests/test_holdout_guard.bats),
  wired into the `bats` job in `.github/workflows/lint.yml`.

This **complements, does not replace, CODEOWNERS**: CODEOWNERS routes review;
this gate is the immutability guarantee. Land it before the Phase-3 proposer
(#587) activates so the proposer can never self-edit its own test set even if
branch protection is misconfigured.

## Why CODEOWNER-gating the holdout is sufficient (AC1/AC4)

The held-out guarantee rests on two independent controls:

1. **Tamper protection (enforced here, plus a CI check enforces it).** `holdout/`
   is CODEOWNER-gated in [`.github/CODEOWNERS`](../.github/CODEOWNERS) with an
   explicit rule, on top of the repo-wide default, **and** the CI gate above
   (#692) hard-fails any proposer-authored change to `evals/`. The proposer runs
   as `GITHUB_TOKEN` and therefore **cannot merge** any edit to a holdout file —
   it can neither rewrite the holdout to match a weak skill nor move cases
   between splits. The reward-hacking guard from #582 (CODEOWNERS over `evals/`)
   is what this rule specialises.

2. **Context isolation (enforced by the consumer).** The proposer prompt is built
   from `dev/` only; the gate reads `holdout/` only. This is a contract the
   Phase 3 proposer (#587) and the scorer/gate (#583/#586) implement at
   prompt-/context-assembly time — the directory split is the structural boundary
   they key off.

**Residual risk and future hardening.** Because this repo is a single git tree,
control (2) is a *contract*, not a hard wall: a proposer that read raw files under
`holdout/` instead of using the sanctioned dev-only context builder could still
see them. Directory split + CODEOWNERS removes the *tampering* and *accidental
inclusion* vectors and is sufficient for the current single-repo pipeline. Making
the holdout truly **unreadable** by the proposer's checkout (a separate
access-controlled store, an encrypted/rotating holdout, or fetching the holdout
only inside the gate's isolated job) is the stronger mechanism and is left as
follow-up hardening — tracked against the proposer/gate stories rather than this
structural deliverable.
