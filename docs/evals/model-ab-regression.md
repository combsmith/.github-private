# Model non-regression A/B (held-out gate)

Phase-1 evidence procedure for epic #1095 (canary rollout). Before a new engine
model — e.g. a `claude-sonnet-5-*` id — is wired into any default chain, it must
demonstrably **match or beat** the model it would replace (`claude-sonnet-4-6`)
on the **frozen, held-out** eval sets. The cost win never quietly ships a quality
regression.

This is a **model** A/B, not a skill A/B. The skill markdown under test is held
at its incumbent file; only the generator **model** varies between the two arms.

## What runs

[`scripts/evals/model-ab.sh`](../../scripts/evals/model-ab.sh) drives the existing
held-out scorer [`scripts/evals/run-eval.sh`](../../scripts/evals/run-eval.sh)
once per `(model, set)` arm, reads the two aggregate scores, and applies a `>=`
non-regression bar per set. It reuses the existing `evals/{triage,deep-review}/holdout`
sets — no new eval infrastructure and no change to the scorer.

```
scripts/evals/model-ab.sh <candidate_model> <incumbent_model> [skill ...]
```

Defaults: skills `triage deep-review`; fixed judge model `claude-sonnet-4-6`.

## The repeatable procedure

```bash
# Score the Sonnet 5 candidate against the Sonnet 4.6 incumbent on BOTH holdout
# sets. The generator model is pinned per arm via CLAUDE_TRIAGE_MODEL_CHAIN; the
# deep-review llm-judge model is held FIXED across both arms (AB_JUDGE_MODEL) so
# only the generator varies.
scripts/evals/model-ab.sh claude-sonnet-5-YYYYMMDD claude-sonnet-4-6 \
  | tee /tmp/model-ab-evidence.json

# Confirm the held-out artifacts are byte-unchanged (reward-hacking /
# held-out-immutability invariant). Expect NO output.
git status --porcelain -- evals/
```

The comparator itself also checksums the read-only artifacts (each set's
`holdout/cases.jsonl`, its `scorer.json`, and `evals/judge.md`) before and after
the run and hard-fails on any mutation — the `git status` check is the outer,
whole-tree confirmation.

## Reasoning effort per arm

Each arm can run at a chosen reasoning effort (`low`, `medium`, `high`, `xhigh`,
`max`). With none set, an arm runs at the CLI default.

```bash
# Triage effort arm: only the candidate's effort changes.
AB_CANDIDATE_EFFORT=low scripts/evals/model-ab.sh <candidate> <incumbent> triage

# Deep, audit and single run at --effort high in production, so set both arms.
AB_CANDIDATE_EFFORT=high AB_INCUMBENT_EFFORT=high \
  scripts/evals/model-ab.sh <candidate> <incumbent> deep-review
```

`model-ab.yml` exposes the same settings as the `candidate_effort` and
`incumbent_effort` inputs. The workflow bounds each call at 180 seconds, and a
call that overruns is `infra`, so a slow high-effort run shows up as un-scored
rather than as a regression.

The triage set has 5 cases, so do **not** pick an effort by best score. Among the
effort arms that pass non-regression, take the cheapest, then confirm it on shadow
traffic.

In production, triage opts in to an effort through `CLAUDE_TRIAGE_EFFORT`, which
`run_triage` passes to the claude CLI. Unset, the call is unchanged.

## How the two arms stay clean

- **Generator pinned per arm.** `CLAUDE_TRIAGE_MODEL_CHAIN=<arm_model>` (a
  single-id chain) is exported into the `run-eval.sh` subprocess, so `run_triage`
  routes to exactly that model. deep-review's generator also runs through
  `run_triage`, so pinning the triage chain pins the deep-review generator too.
- **Judge held fixed.** deep-review is `llm-judge` mode (`pass_threshold 0.7`), so
  its score depends on both the generator **and** the judge. The comparator wraps
  `EVAL_JUDGE_CMD` in a shim that re-pins the chain to `AB_JUDGE_MODEL` before
  delegating — so a generator swap never moves the judge and confounds the
  comparison. (triage is deterministic and never invokes the judge.)
- **Effort reaches the generator only.** The judge shim drops the arm's effort, and
  an arm with none set ignores any `CLAUDE_TRIAGE_EFFORT` in the environment.
- **Don't compare across sets.** Scores are only comparable **within** a set,
  candidate-vs-incumbent. triage is deterministic (case passes on exact match);
  deep-review passes on judge score `>= 0.7`.

## Reading the verdict

The comparator emits one JSON evidence object and exits:

| Exit | `verdict` | Meaning |
|------|-----------|---------|
| 0 | `accept` | candidate `>=` incumbent on **every** set — no regression |
| 1 | `regression` | candidate scored **below** incumbent on a fully-scored set — **BLOCKING**, routes to the go/no-go |
| 2 | `infra` | at least one arm was **un-scored** (throttle / hard error) — **re-run**, never a regression |

Infra-vs-quality mirrors `run-eval.sh` (#920): a per-arm exit of `2` means the
model never answered (every model in the fallback chain throttled, or a hard
error), so that set is `infra` — re-run the throttled cycle rather than counting
it. Only exits `0`/`1` are scored results.

Each `sets[]` entry carries `candidate_score`, `incumbent_score`, both arms'
`*_rc` / `*_scored`, the `non_regression` flag, and the per-set `outcome`
(`pass` / `regression` / `infra`). The top level records `candidate_effort` and
`incumbent_effort` (`null` means the CLI default).

### Triage false-approves and false-escalates

Two arms can tie on score while one of them misses escalations. For the `triage`
set, `candidate_confusion` and `incumbent_confusion` therefore report:

| Field | Meaning |
|-------|---------|
| `false_approves` | expected escalate, predicted approve: a missed escalation |
| `false_escalates` | expected approve, predicted escalate: wasted review |
| `no_decision` | no parseable decision (garbled output or a failed call); read a low `false_approves` with care when this is not 0 |

Both are `null` for other sets and for an un-scored arm. The counts never change
the verdict or the exit code. The routing-tier rule in
[`config/model-rollout-policy.yml`](../../config/model-rollout-policy.yml) judges
them: a candidate's false-approves may not exceed the incumbent's.

## Candidate preflight

Before the A/B, `model-ab.yml` runs
[`scripts/model-preflight.sh`](../../scripts/model-preflight.sh) on the candidate. It
never changes the A/B verdict. The results are in the step summary and in the
`model-preflight-<run id>` artifact, whose `overall` is `pass`, `fail` or `inconclusive`.

| Check | What it shows |
|-------|---------------|
| `compatibility` | The model record supports what `engine.sh` sends for each tier. `MISMATCH` names the parameter and the tiers. The record does not report sampling parameters or prefill, so sending either is a mismatch; it does not report data retention either, and that is not one unless `config/model-rollout-policy.yml` lists a longer requirement or the liveness call is refused for it. |
| `liveness` | The candidate answers a short prompt. |
| `headroom` | The engine's `max_tokens: 1` request returns 2xx with `x-ratelimit-*-tokens` headers. `NO_HEADERS` is a 2xx without them; it does not hold a `pass` back. |
| `effort` | `low`, `medium` and `high` are each accepted. |
| `triage` | One prompt through `run_triage` parses as a triage decision, or is a `REFUSAL`. |

`INCONCLUSIVE` (throttle, timeout, 5xx, credential) and `NOT_RUN` say nothing about the
candidate: run it again. They are never a pass.

## Evidence for the go/no-go

Capture the per-set scores for **both** models and the `>=` verdict, alongside the
clean `git status -- evals/`, into the story/PR. That is the evidence input for
the Phase-3 human go/no-go — a regression on **either** set is a blocking result,
never silently accepted. The comparator reads the two aggregate scores directly
rather than using `gate.sh`'s strict `>` verdict, because the bar here is
model-replacement non-regression (`>=`), not strict skill improvement.

## Shadow report: the same question on real PRs

A 5-case held-out set cannot show a small rise in false approves. While
[shadow triage](../engine-configuration.md#shadow-triage-a-candidate-model-logged-only-opt-in)
is on, both models' decisions on real PRs are logged, and this report compares them:

```bash
# Collect the last 14 days across the organization (needs actions:read).
GH_TOKEN=<pat> bash scripts/triage_shadow_report.sh --days 14 --json /tmp/shadow.json

# Or read artifacts you already downloaded.
bash scripts/triage_shadow_report.sh --dir ./artifacts --json /tmp/shadow.json
```

Artifacts expire after 30 days, so run it soon after the window ends. The report prints
numbers and makes no promotion decision. The thresholds are on epic #2113 and in
`config/model-rollout-policy.yml`.

What to know when reading it, or when consuming the JSON:

- **Runs and PRs.** The matrix counts shadow runs. The candidate's refusal rate counts
  answered shadow-run calls. The incumbent's refusal rate counts answered triage calls
  associated with those shadow-run workflows — this may differ from the shadow run count.
  A PR reviewed again after a push is another run. For a minimum number of PRs, use
  `compared_prs`.
- **False approves.** `candidate_approve_incumbent_escalate` counts the shadow runs in which the candidate
  would have let a PR through; one PR reviewed twice counts twice. `deep_agreement.candidate_approve_deep_escalate` is the part
  (also in runs) the deep review also escalated. The deep tier only sees PRs the incumbent escalated, so
  the incumbent's own false approves are not measured here.
- **A null rate means "not measured".** An incumbent refusal rate counts only
  calls that recorded an `outcome`. Calls made before #2117 recorded none, so they are left
  out, and the rate is null when no call has one.
- **`input.complete: false`** means some reads from GitHub failed and runs may be missing.
  The warnings on stderr name each failed read, so check whether a shadowed repository is
  among them. `complete: true` is not organization-wide coverage: only repositories the
  token can list are read, and one it cannot see gives no failed read and no warning.
  `input.repository_coverage_verified` is always `false`; compare the repositories you
  expect to run shadow triage with the ones the token sees.
- **`--dir`** reads `*.jsonl` recursively, so a downloaded-artifacts tree works. Records
  that appear in more than one file are deduplicated per record, not per file: a shadow
  record is counted once, and an incumbent triage record counts as many times as its
  largest per-file count. A copy of a file, or a file that overlaps another in part, adds
  nothing.
- **Records from fork or Dependabot runs are ignored** and counted, because anyone could
  upload them.

## From a disagreement to a held-out case

A disagreement shows that two models differ. It does not show which one is right, so the
report never writes a case. A person adds one, in a separate PR:

1. **Pick** disagreements from the report, from both `candidate-approve` and
   `candidate-escalate`. Taking only one type biases the set.
2. **Label from the PR, not from the models.** Read the PR as it was at that run and apply
   `prompts/triage.md` yourself. Decide `escalate` and `risk` before you look at what either
   model or the deep review said. If the prompt does not settle it, leave the PR out.
3. **Write the case.** Reconstruct the PR context as a short, self-contained `input`, and
   [de-identify it](../../evals/README.md#de-identification-requirement-decision-a3). This
   repository is public, so never copy content from a private repository. Name the prompt
   criterion in `description`, and add a tag for the window, such as `shadow-2026-12`.
4. **Append only.** Add lines at the end of `evals/triage/holdout/cases.jsonl`. Never edit,
   reorder or remove an existing case, and do not copy a new one into `dev/`. Check both:

   ```bash
   # The second number (deleted lines) must be 0.
   git diff --numstat origin/main -- evals/triage/holdout/cases.jsonl
   python3 evals/validate-cases.py --schema-tree evals
   ```

5. **Open a PR with only this change.** In it, link the disagreement and say who labelled
   each case. A second person reviews the labels; CODEOWNERS routes the file to
   `org-leads`. No agent writes or labels these cases. `holdout-guard` blocks the
   skill-proposer bot only, so the reviewer has to check this.
6. **Check `quality_gate.holdout_cases_per_set`** in `config/model-rollout-policy.yml`. It
   records 5 cases per set, which stops being true for triage; correct it in a follow-up PR.

**A new case counts for later comparisons only.** It was chosen because these two models
disagreed on it, so it must not help decide between them. If that A/B has to be run again,
use the commit before the case was added.
