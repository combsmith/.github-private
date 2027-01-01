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
sets.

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
`incumbent_effort` inputs. The workflow bounds each call at 180 seconds (240 for a
deep-review answer), and a call that overruns is `infra`, so a slow high-effort run shows up as un-scored
rather than as a regression.

The triage set has 5 cases, so do **not** pick an effort by best score. Among the
effort arms that pass non-regression, take the cheapest, then confirm it on shadow
traffic.

In production, triage opts in to an effort through `CLAUDE_TRIAGE_EFFORT`, which
`run_triage` passes to the claude CLI. Unset, the call is unchanged.

## How the two arms stay clean

- **Generator pinned per arm.** `CLAUDE_TRIAGE_MODEL_CHAIN=<arm_model>` (a
  single-id chain) is exported into the `run-eval.sh` subprocess, so `run_triage`
  routes to exactly that model. For a set with `engine: review`, `EVAL_REVIEW_MODEL`
  and `EVAL_REVIEW_EFFORT` do the same.
- **deep-review runs as the live review does.** Its set declares `engine: review`: the
  review sandbox's rules, the tools `Read`, `Grep` and `Glob`, and the pull request in a
  file, in a directory that holds nothing else. See
  [`evals/README.md`](../../evals/README.md#the-engine-that-scores-a-set).
- **The majority decides a case.** Each case is tried until two of three attempts agree
  (`AB_ATTEMPTS`, 3), in both arms. A single attempt let one unlucky answer decide a
  whole comparison. The bar itself is the same: `>=` on every set.
- **No cases with advisory claims.** They test how the reviewer handles the claims of
  other models, and would nearly triple the cost. `EVAL_ADVISORY_CASES=skip` leaves them
  out of both arms (#3156).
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
it. Only exits `0`/`1` are scored results. In a scored arm, a case whose calls failed
counts as failed. Where the verdict would change if such cases had passed, the set is
`infra` as well (`non_regression: null`).

Each `sets[]` entry carries `candidate_score`, `incumbent_score`, both arms'
`*_rc` / `*_scored`, the `non_regression` flag, and the per-set `outcome`
(`pass` / `regression` / `infra`). `candidate_cases` and `incumbent_cases` list
every case of a scored arm (`id`, `pass`, `score`, and `attempts`: each one as `true`,
`false`, or `null` for a failed call), and are `null` for an un-scored one. A failed case also has `why` (the
judge's reason, or what was expected and what came back) and `answer` (the start of the
model's answer), both redacted and cut to 400 characters. Read them before you act on a
regression: with few cases, one wrong answer of the model or of the judge decides it.
The top level records `attempts_per_case`, `candidate_effort` and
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

## Results from before the review tier (#2132)

Until January 2027 the deep-review set ran through `run_triage`, without tools, on cases
that mostly described a diff instead of showing it, and with one attempt per case. A
careful model then answered that it could not review the change. The two comparisons of
`claude-sonnet-5-6` with `claude-sonnet-5-5` (runs 53152456131 and 53169316972) ended that
way. Both models gave such answers, and the verdict turned on how often. Those scores stay
on record, but do not compare them, or any earlier deep-review score, with later ones: the
ids and the expected answers of the cases are the same, the inputs are not.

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

## The onboarding pipeline runs both gates

The `gate` job of `model-detection.yml` (`scripts/model-gates.sh`, #2127) does the above for every started
`model-onboarding` issue whose price is merged. It runs daily. The rules are in
`config/model-rollout-policy.yml`, and each result is a comment on the issue.

**It is off until the repository variable `MODEL_ONBOARDING_GATES` is `true`.** Once on, it spends money on
every open record, so first put the label `model-onboarding:paused` on any record you are handling by hand.

Switching it off, or setting the rollout kill switch, starts nothing more. The next run also ends a shadow window
the pipeline started. To stop one at once, delete the variable `TRIAGE_SHADOW_MODEL`. If the comments of an open
issue cannot be read, the run fails and the shadow stays on until a later run succeeds or its end date passes.

| Step | What happens |
|---|---|
| A/B | Dispatches `model-ab.yml` with the union of the target tasks' sets (`quality_gate.sets_by_task`), both arms at the tasks' own effort: `high` for deep, audit and single, the CLI default for the rest. Tasks at different efforts get one A/B each. |
| A/B result | Accept passes. A regression pauses. No verdict is run again up to `max_infra_retries` times, then pauses. The whole comparison runs again, sets that scored included, and the new result replaces the old one. A regression on a fully scored set is never retried. |
| Triage counts | For triage, the candidate also needs no more false approves than the incumbent. More of them than an incumbent that decided every case is a regression, also when the candidate skipped cases or another set was not scored: a retry cannot make that better. Otherwise a `no_decision` that is not 0 on either side, or missing counts, is "no verdict", never a pass. |
| Shadow (triage only) | Sets the `TRIAGE_SHADOW_*` variables for `shadow.window_cap_days`, at the effort the A/B passed at. The day after the window ends it judges the report. |
| Shadow result | Needs `min_prs` compared PRs and `min_escalate_agreement_pct` agreement, refusals within the trigger, and no confirmed false approve. Too few PRs is INSUFFICIENT and opens another window. |
| Failed calls | A rate limit, timeout or error says nothing about the model. The window is INSUFFICIENT only when more than `shadow.max_failed_calls_pct` of its calls failed. A PR whose only call failed is not a compared PR, so it does not count toward `min_prs`. Refusals and invalid JSON keep the limit in `refusal`. |
| Window limit | After `shadow.max_insufficient_windows` INSUFFICIENT windows the rollout pauses with `shadow_inconclusive_after_windows` and the reason of the last one. Evidence is kept for 30 days, so more windows do not add up in a repository with too few pull requests. Removing the pause label starts the count again. |
| Shadow nobody accounts for | Every daily run first ends a shadow the pipeline started that no open onboarding issue accounts for. See below. |
| Spend cap | Counts every priced record in the rollout's A/B token logs (candidate, incumbent and judge), plus the candidate's shadow calls. The model's other live calls do not count. The cap is the smallest `spend_cap_usd` among the target tasks. When it is reached, the shadow is switched off and the rollout pauses. |
| Unknown spend | An A/B that scored a set but left no token log it can price, or a shadow whose records cannot all be read (listing, download and run-lookup failures are retried via `COLLECT_ATTEMPTS`; extraction failures, malformed record files and unparseable provenance are counted as failed reads with no retry) or whose model lost its price, ends that step and pauses the rollout. The verdict of the A/B stands. The spend shown is then a minimum. |

### Gemini models

Gemini records take the same steps (#2131), with these differences:

- **The A/B** is dispatched with `provider: gemini`. By hand: `AB_PROVIDER=gemini scripts/evals/model-ab.sh
  <candidate> <incumbent> triage`. Both arms are pinned through `GEMINI_FLASH_MODEL_CHAIN` and take no effort. The
  judge stays the fixed Claude model.
- **The fleet's own caps come first.** When `scripts/lib/gemini-quota-caps.tsv` leaves the candidate or the
  incumbent no calls, the rollout pauses with `provider_cannot_be_evaluated`. Give the model a cap before you
  remove the label, or it pauses again.
- **There is no shadow.** Shadow triage runs Claude candidates only. When a target task is a routing tier, the
  rollout pauses with the same trigger after the A/B passes. Removing the label accepts the A/B alone.

### Reading a result

What to know when reading a result:

- **`dev-lead` and `security-lead` run without tools.** They are persona sets, which a manual dispatch refuses
  unless `toolless_persona_sets` is on. They run through `run_triage` with the arm's model pinned, so the
  two models are compared fairly, but the live persona is not scored. They also have only 2 and 4 cases. A pass
  there is weak evidence, and the comment says so.
- **A confirmed false approve** is a run where the candidate approved while the incumbent and the deep review
  both escalated. The incumbent has none on those PRs, so the bar is 0. A candidate approve with no deep result
  on record cannot be judged, and makes the window INSUFFICIENT.
- **The cap excludes** the incumbent's live triage, the two liveness probes, and an A/B that left neither a scored
  set nor a token log. Such an A/B may still have made paid calls. `max_infra_retries` limits how many of them
  can run, not what they cost. The cap is checked before each run and once a day during a shadow, so spend can
  pass it by one run or one day.
- **To resume a paused rollout,** remove the label `model-onboarding:paused`. The step that failed runs again.
  Earlier passes and all spend still count.
- **A result counts only against the incumbent it was measured with.** Each step records that model. When a
  retirement reopens an issue against another incumbent, the A/B and shadow run again. Earlier spend still counts.
- **Closing an issue ends its shadow** at the next daily run. The same run ends a shadow whose start was never
  recorded on the issue, because the job was killed in between. This also works with the gates off, the kill switch
  set or the fleet paused. The spend is written on the issue. When some of it cannot be read or priced, the comment
  says that the spend is not known, and the rollout pauses if it goes on. If the issue was deleted, only the log says so.
- **A shadow started by hand is left alone.** Before the pipeline switches a shadow on, it writes the issue, model,
  end date and start time to the variable `TRIAGE_SHADOW_OWNER`. A shadow whose model and end date do not match that
  record is a person's. The pipeline also waits for such a shadow to end before it starts its own, even for the same model.
  While an onboarding issue has an open window, a shadow of its model counts as that window.
- **A queued rollout is held like a paused one:** nothing new starts, and a shadow window it had open is ended.
- **The comments are the pipeline's memory.** Do not edit or delete the hidden first line of one.

## The pipeline promotes a model that passed

The `promote` job of `model-detection.yml` (`scripts/model-promote.sh`, #2128) takes a record from "every gate
passed" to `stable`. It runs daily after the gates, and alone every 4 hours to follow a promotion that is open or
merged. **It is off until the repository variable `MODEL_ONBOARDING_PROMOTION` is `true`.**

| Step | What happens |
|---|---|
| Decide | Combines pricing, preflight, the held-out A/B, shadow (triage only) and cost. Any failure is PAUSE. Anything missing or insufficient is WAIT. Only all passed is PROMOTE. |
| Cost before promotion | The incumbent's calls of the baseline window, priced under both models. More than `cost.max_increase_pct` in USD on any stream pauses. |
| Pull request | One change to `config/ai-engines.json`: `[candidate]` for tasks where no fallback qualifies (shown as "none (one-model task)" in the PR), or `[candidate, fallback]` from `mc_select_chains` for tasks where one does. It needs pr-review's approval and green CI like any other, and has auto-merge on. If no fallback qualifies for any target, the rollout pauses. |
| `next` | Each agent's `next` tag must hold the change within `rings.max_sweeps_to_next` sweeps of the Release Manager, or the rollout pauses. After a pause is lifted it gets that many further sweeps, counted from the first run after the lift. |
| Rings | The Release Manager moves the tags; this job only watches. At each move the model's real calls since the merge are compared with the incumbent's baseline: cost, p50 and p95 latency, and the spike cap. Too few calls (`rings.min_calls`) waits. |
| Finish | On `stable` for every agent, and judged there: a summary, and the issue is closed as completed. |
| Queue | Daily, and after a close: queued records are checked again against today's chains and model list. One starts when nothing on its tasks is in flight. Of one line only the newest starts. |

What to know when it runs:

- **`dev-lead` waits on `ring1`** until a maintainer confirms its move to `stable` in the Release Manager. The issue says so.
- **Pausing** (the label `model-onboarding:paused`), closing the issue or taking its label `model-onboarding` off, the kill switch, and switching the job off all hold an open
  promotion pull request: the next run, at most 4 hours later, takes auto-merge off, removes it from the merge queue
  and makes it a draft. To stop it at once, make it a draft yourself **and** do one of these: the job marks
  the draft of a record that is not on hold ready again.
- **After a hold ends,** the job marks the pull request ready and arms auto-merge. If it had been in the merge
  queue, a maintainer adds it back: auto-merge is not armed again on a commit that was removed from the queue.
- **After the merge** a pause cannot take the change back. The [watch](#the-pipeline-watches-a-promoted-model) does that
  when it is on.
- **A paused record holds its tasks,** also when it is closed: no queued model of those tasks starts until the label is removed.
- **The refusal rate** on real traffic is not judged here. That is part of the watch.

## The pipeline watches a promoted model

The `watch` job of `model-detection.yml` (`scripts/model-watch.sh`, #2129) goes on where the promotion ends. It runs
after the `promote` job, from the merge until `post_promotion_watch.days_after_stable` days after the last channel.
**It is off until the repository variable `MODEL_ONBOARDING_WATCH` is `true`.** Switch it on together with
`MODEL_ONBOARDING_PROMOTION`: without it, a regression after the merge only pauses.

| Step | What happens |
|---|---|
| Evaluate | Every `post_promotion_watch.interval_hours` hours, the model's real calls are compared with the previous model's recorded ones: cost, p50 and p95 latency, the spike cap and the refusal rate. The last interval counts first; with too few calls in it, all calls since the merge do. A late check starts where the previous one stopped, and a last check covers the calls up to the end of the watch. The result is one comment on the issue, which is edited each time. |
| INSUFFICIENT | Too few calls, or records that could not be read. It never rolls back. |
| Pause | On a regression: the label `model-onboarding:paused` and the reason. A closed issue is reopened. Other started rollouts with a task in common are paused too. |
| Restore | A pull request puts both models of every changed pair back. It needs pr-review's approval and green CI, and has auto-merge on. |
| Channels | The Release Manager is asked (`Canary Rollout`, `command=rollback`) to move every channel that runs the model back to the newest release without the change, one after the other. |
| Finish | When neither `main` nor a channel has it as the current model, the issue says so. It stays open and labelled for a person. |

What to know when it runs:

- **A pause by the promotion job** for cost, latency or a spike after the merge is rolled back in the same way. Any
  other pause is left to a person.
- **To keep the model,** close the restore pull request, then remove the label. Only calls from after the pause count then,
  and the watch does not act on that measure (cost, latency, spike or refusals) again for this promotion. It still acts on the others.
- **To let newer models start** after a rollback, remove the label and close the issue.
- **`next` can get the model back** while the pull request waits, because the Release Manager cuts releases from `main`.
  The next run, at most 4 hours later, rolls that back again.
- **If the Release Manager cannot be asked,** the issue lists the rollbacks a maintainer runs by hand, and the job fails
  until they are done.
- **An error rate is not measured:** a call that failed leaves no token record. Refusals are recorded for `triage` and
  `deep` only; for other tasks the comment says "unmeasured".
- **The kill switch** stops all of this, but does not hold a restore pull request that is already open.

The reasons are in [ADR-0025](../architecture/adr/0025-watch-after-promotion-and-rollback.md).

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
