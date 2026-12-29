# Pausing the agent fleet and the budget breaker

Moved word for word from [`AGENTS.md`](../../AGENTS.md) to keep that file a short core (#2838).
Heading anchors are unchanged; headings sit one level higher than they did there.

## Pausing the agent fleet (`AGENTS_PAUSED`)

To take the agents offline deliberately (quota conservation, incident response),
set the Actions **variable** `AGENTS_PAUSED=true` (repo- or org-level) — do
**not** delete or withhold `CLAUDE_CODE_OAUTH_TOKEN`. With the variable set,
every model-calling workflow in this repository skips its model-calling jobs
cleanly (neutral, not red), **except** the ones the registry lists as not paused
because their model call lives in another repository. Today that is one:
`feature-ideation.yml`, which keeps running through a pause until
[combsmith/.github#1295](https://github.com/combsmith/.github/issues/1295)
lands. The full list is in
["Which workflows honour the pause"](#which-workflows-honour-the-pause-2249) below. Withholding the
secret instead presents as a fleet-wide outage of failing dispatch runs that
took real diagnosis time when it happened (2026-08-16, #1525). Resume by
deleting the variable or setting it to anything other than `true`. If the
secret is genuinely missing while unpaused, the reusable's "Engine token
preflight" step fails with a single actionable error naming the secret.

`AGENTS_PAUSED` is read as `vars.AGENTS_PAUSED` in the **calling** repository's context, so
only an **organisation** variable pauses every repository, and a repository variable of the
same name overrides the organisation's for that repository. GitHub compares the value without
regard to case, so `TRUE` pauses too.

### Setting a pause by hand: three calls, a wait, then a check (#2251)

A pause set by hand is one that carries no `AGENTS_PAUSE_SOURCE`. The budget breaker lifts only
a pause that carries its own source, so a hand pause is always **delete the source, set the
pause, delete the source again, wait for any breaker run already under way, then check**, in
that order, whether or not the breaker is armed:

```bash
gh api -X DELETE orgs/combsmith/actions/variables/AGENTS_PAUSE_SOURCE
```

```bash
gh api -X PATCH orgs/combsmith/actions/variables/AGENTS_PAUSED -f value=true -f visibility=all
```

```bash
gh api -X DELETE orgs/combsmith/actions/variables/AGENTS_PAUSE_SOURCE
```

Then wait until every Budget Breaker run that was already under way has finished. This
command waits for each run in progress now and says so only if the listing and every wait
worked (a run that starts later reads your pause and leaves it alone). Run it with your own
`gh` login: `gh run watch` does not accept a fine-grained token.

```bash
ok=1
ids=$(gh run list -R combsmith/.github-private --workflow budget-breaker.yml \
  --status in_progress --json databaseId --jq '.[].databaseId') || ok=0
while read -r id; do
  [ -n "$id" ] || continue
  gh run watch "$id" -R combsmith/.github-private >/dev/null 2>&1 </dev/null || ok=0
done <<< "$ids"
if [ "$ok" = 1 ]; then echo "no earlier breaker run is still in progress"; else echo "WAIT FAILED: do not check yet; run this again"; fi
```

Then read the state, one variable at a time (no list, so no page can be missed):

```bash
if v=$(gh api orgs/combsmith/actions/variables/AGENTS_PAUSE_SOURCE --jq .value 2>&1); then echo "AGENTS_PAUSE_SOURCE=$v"
elif grep -q 'HTTP 404' <<< "$v"; then echo "no AGENTS_PAUSE_SOURCE"; else echo "AGENTS_PAUSE_SOURCE could not be read"; fi
if p=$(gh api orgs/combsmith/actions/variables/AGENTS_PAUSED --jq '"\(.value) (\(.visibility))"' 2>/dev/null); then echo "AGENTS_PAUSED=$p"; else echo "AGENTS_PAUSED could not be read"; fi
```

Read the source first, as above: a resume sets `AGENTS_PAUSED=false` before it deletes the
source, so with this order a resume landing between the two reads cannot pass the check.

The answer must be exactly `AGENTS_PAUSED=true (all)` and `no AGENTS_PAUSE_SOURCE`; any other
answer, including "could not be read" for either variable, is a failed check (only a 404
counts as "no source"; a rate limit or an expired login does not). **If it
is anything else, run the three calls, the wait and the check again, until it is.** The wait
and the check are part of the procedure, not extras.

- A `DELETE` answers 404 when there is no source to delete. That is the normal case and it is
  fine; run the next call anyway.
- The `PATCH` answers 404 when the variable does not exist yet. Create it instead:
  `gh api -X POST orgs/combsmith/actions/variables -f name=AGENTS_PAUSED -f value=true -f visibility=all`.
- **Visibility must be `all`, and the `PATCH` sets it every time.** A variable with visibility
  `private` reaches only private repositories, and every repository in this organisation is
  public (14 of 14 on 2026-10-14), so it would pause nothing while reading `true`. A
  value-only `PATCH` would keep whatever visibility the variable already had. **Do not use
  `gh variable set --org` without `--visibility all`:** its default is `private`, and it sends
  that on an update as well as on a create.
- Why three calls. Ownership of a pause is the source and nothing else, and the breaker can
  run between any two of these calls.
  - The first delete removes a source left over from an earlier failed trip. Without it, a
    breaker run that lands just after the pause is set would read the pause as its own and,
    if the leftover end time has passed, lift it.
  - The last delete covers a trip in progress. A trip writes its source before its final
    check; if the pause is set in the one call between that check and the trip's own write
    of the pause, the trip's source is still there, and this delete removes it. If the pause
    is set any earlier, the trip's check sees it and the trip takes back what it wrote.
  - After the last delete the pause has no source, and the breaker never trips over or
    resumes a pause with no source.
- Why the check. The three calls do not cover a **resume** in progress. A breaker run that
  has made its last read of the state ("my pause, and its time is up") goes on to set
  `AGENTS_PAUSED=false`; if the first two calls land between that read and that write, the
  fleet ends up running and every call still looks successful. Nothing done from outside can stop a write the breaker has
  already decided on. What can be done is to look afterwards, once that run has finished:
  checking while it is still running can show a pause it is about to lift, which is why the
  wait comes first. After a resume its source is gone and it will not touch a hand pause.
  A different run can trip again in the meantime; the next round of three calls covers that,
  and the breaker's minimum hold (30 minutes by default, `BUDGET_BREAKER_MIN_HOLD_MIN`) stops
  it from lifting that new pause straight away, so one repeat is normally enough. Repeat
  until the check passes anyway.
- How this was checked: an exhaustive interleaving of these steps against the breaker's own
  read and write sequence (taken from `scripts/budget_breaker.sh` and
  `scripts/lib/budget-breaker-writer.sh`), with up to four breaker runs and every starting
  state, found no run that ends anything but paused with no source when the wait and one
  repeat are kept. Without the repeat the resume race leaves the fleet running; without the
  wait the check can pass just before a resume lands.
- This is why no drill of those races is required before arming. What it rests on is that a
  read of the variable list sees a write or a delete made just before it, which is one of the
  live checks under "Arming preconditions" and blocks arming until it has passed.
- To lift a hand pause, set `AGENTS_PAUSED` to `false` the same way (or delete the variable).

### Which workflows honour the pause (#2249)

Until #2249 only dev-lead read the variable, so a pause stopped one agent while pr-review, the
persona runner and every other model-calling workflow kept starting runs. Now each of them is
gated (with the one upstream exception above), and a test keeps it that way.

- **How a workflow is paused.** The model-calling job carries `vars.AGENTS_PAUSED != 'true'` as
  the **first term** of its job-level `if:`, followed only by `&&` terms (the job's existing event
  filter, unchanged), so nothing after it can bypass the pause and the condition is the old one
  whenever the variable is unset or `false`. A job skipped by `if:` cannot log, so most gated
  workflows also have a small `fleet-paused` job on the complementary condition
  (`vars.AGENTS_PAUSED == 'true'` and the same event filter). It prints one `::notice` line naming
  the workflow, the pause source (`vars.AGENTS_PAUSE_SOURCE`) and the until time
  (`vars.AGENTS_PAUSE_UNTIL`), each shown as "not set" when absent. A paused run of such a
  workflow ends **green** with the model job skipped; read the notice, not the conclusion.
- **Four gated workflows have no notice job**, so a paused run of them ends **skipped**:
  `dev-lead-reusable.yml`, `pr-review.yml`, `ci-failure-analyst-reusable.yml` and `spec-drift.yml`
  (reasons in the table). For the three reusables this is deliberate and load-bearing: the canary
  promotion gate (`scripts/canary-rollout.sh` in `combsmith/.github`) counts every run of an
  agent that ends `success` or `failure` as a health sample, so a run whose only work was the
  notice would count as a healthy sample of a release that did nothing. Do not add a
  `fleet-paused` job to a reusable the gate samples; the test fails a `job-gate-silent` workflow
  that has one.
- **How the monitors read a paused run (#2266).** The variable's value when a run started is not
  in the Actions API afterwards, so a monitor reads what the run recorded: the `fleet-paused` job
  concluded `success` (`scripts/lib/fleet-pause.sh`). The Fleet Monitor takes such runs out of
  every total, success count, failure rate and duration and lists them under "Fleet-paused
  runs"; it asks only about green runs of workflows that carry the notice job, 100 runs per
  request. The initiative-planner canary reports `PAUSED` instead of a pass. A run that ended
  `skipped` is **not** read as paused on that evidence alone, because an event filter ends a run
  the same way: the Fleet Monitor leaves the four workflows above as they were, and the pr-review
  canary reports `PAUSED` only when its dispatched run ended `skipped` **and** its own
  `vars.AGENTS_PAUSED` is `true`. `PAUSED` never raises a canary alert and is never announced as
  a pass.
- **The notice can never reach a model.** It runs while the fleet is paused, so the test requires
  every `fleet-paused` job and pause-notice step to hold no model credential, no AI CLI or
  action, no `secrets:` and no `secrets.*` or `github.token` reference, and to blank (`NAME: ''`)
  any credential it would inherit from a workflow-level or job-level `env:`. `permissions: {}`
  does not remove an inherited env value.
- **One registry.** `scripts/lib/fleet-pause-registry.tsv` records the decision for each workflow:
  gated (which jobs or steps), a thin caller of a gated reusable, exempt (with the reason),
  exempt although it holds a credential (with the reason it makes no model call), or
  not paused because the model call lives in another repository. The table below is generated
  from it: `python3 tests/dev-lead/integration/test_fleet_pause_coverage.py --markdown`.
- **The check.** `tests/dev-lead/integration/test_fleet_pause_coverage.py` (CI: the
  `agents-paused-preflight` job in `test-dev-lead.yml`) treats a workflow as **model-calling**
  when, outside comments, a job (1) names a model credential (`CLAUDE_CODE_OAUTH_TOKEN`,
  `ANTHROPIC_API_KEY`, `GOOGLE_API_KEY*`, `GEMINI_API_KEY`, `COPILOT_GITHUB_TOKEN`,
  `OPENAI_API_KEY`); (2) names an AI CLI or action (`@anthropic-ai/claude-code`,
  `@google/gemini-cli`, `anthropics/claude-code-action`), a model CLI call (`claude -p`,
  `gemini -p`, `gh copilot`, `gh models`) or a model API host; (3) runs a script under `scripts/`
  whose own text holds such a call or host; or (4) calls a reusable workflow and hands it any
  secret, by `secrets: inherit` or a `secrets:` mapping, whatever the secrets are called. It fails
  when such a workflow has no registry row; when a registered job or step has lost its
  condition; when a gated workflow gains a second model-calling job, or a step-gated job gains
  an ungated model-calling step; when the notice job is missing, runs on different events, or
  could reach a credential; and when a workflow listed as plain `exempt` starts to match the
  rule. `tests/test_fleet_pause_coverage.bats` holds the mutation cases and fails when this table
  and the registry differ.
- **Known limits of the check.** It reads workflow YAML and, one level deep, the scripts a `run:`
  step invokes. It does **not** see: a model call in a library that a script sources (the engine
  wrapper is reached this way; its callers are caught because the wrapper needs a credential
  only a workflow can hand over); a call that needs no listed credential and is made outside
  rules 2 and 3, such as GitHub Models reached with an ordinary GitHub token from a sourced
  library, a script fetched at run time, or a third-party action; and what a reusable in another
  repository does with the secrets it is given (rule 4 flags the call, and the row records what
  was checked there by hand, with the ref and date). When a new way to reach a model appears,
  add it to `SIGNALS` in the test in the same change.
- **Adding a model-calling workflow.** Copy the `if:` line and the `fleet-paused` job from any
  gated workflow, add a `job-gate` row to the registry, and regenerate this table. Use an `exempt`
  row only for a workflow that must run through a pause, and say why in the row; if the rule
  flags it, the row must be `exempt-credential`, name the flagged jobs, and say why they make no
  model call.

| Workflow | How it is paused | Jobs, steps or reusable | Note |
|---|---|---|---|
| `dev-lead-reusable.yml` | Job condition, no notice | `dispatch,ci-relay,resume` | The original gate (#1525). No notice job: a contract test requires every job of this reusable to carry the condition, and a notice job would start a runner for every event in every consumer repository during a pause. |
| `pr-review.yml` | Job condition, no notice | `review` | Reusable. A job condition, because the AGENTS_PAUSED branch of validate-engines.sh is not enough: with Claude as the primary engine, review-batch.sh carries on. No notice job: the canary promotion gate counts a green run as a health sample, so a paused run must end skipped. |
| `persona-runner-reusable.yml` | Job condition | `run` | Runs every persona advisory (qa-lead, the architects and the rest). The gate job makes no model call and carries the same condition; the post job needs run, so it is skipped with it. |
| `ci-failure-analyst-reusable.yml` | Job condition, no notice | `analyze` | Reusable. No notice job, for the same reason as pr-review.yml: the canary promotion gate samples its runs. |
| `gh-aw-cross-org.yml` | Job condition | `dispatch` |  |
| `issue-triage-runner.yml` | Job condition | `triage` | The apply job needs triage, so it is skipped with it. |
| `initiative-planner.yml` | Job condition | `plan` | The redispatch bridge makes no model call and still runs; the run it starts is the one that reports the pause. |
| `idea-triage.yml` | Job condition | `triage` |  |
| `decision-brief.yml` | Job condition | `brief` | The redispatch bridge and the queue sweep make no model call and still run; the brief run they start is the one that reports the pause. |
| `spec-drift.yml` | Job condition, no notice | `spec-drift` | Opt-in and off by default. No notice job: its contract test requires every job to hold issues: write and the workflow to cost nothing when it does not run. |
| `dependency-advisory.yml` | Job condition | `advisory` |  |
| `docs-health-check.yml` | Job condition | `health-check` |  |
| `readme-refresh.yml` | Job condition | `refresh` |  |
| `release-notes.yml` | Job condition | `release-notes` |  |
| `stale-manager.yml` | Job condition | `stale` |  |
| `skill-eval-report.yml` | Job condition | `eval-report` | The discover job makes no model call and still runs. |
| `model-ab.yml` | Job condition | `model-ab` | Dispatched by hand or by the model onboarding pipeline (#2127); paused like the rest, so resume the fleet to run an A/B. |
| `hooks-probe.yml` | Job condition | `probe` | Manual dispatch only; paused like the rest, so resume the fleet to run the probe. |
| `daily-pr-review-health.yml` | Step condition | `health-check:Run health check\|Assert MCP connectivity` | A monitor: the runaway, stall and merge-ready scans make no model call and keep running. The three CLI setup steps are skipped too. |
| `dev-lead-retry.yml` | Job condition | `retry` | No model call. Gated because a sweep records a retry attempt before it dispatches, and a paused dev-lead skips the run, so attempts would be spent on nothing. |
| `pr-review-sweep.yml` | Job condition | `sweep` | No model call. Gated because it would re-dispatch up to 20 reviews every 15 minutes into a paused pr-review. |
| `otel-daily-surge.yml` | Job condition | `analyse` | No model call. Gated because it looks for surges in agent runs, and a paused fleet cannot surge (#3042). The publish job needs analyse, so it is skipped with it. |
| `dev-lead.yml` | Through its reusable | `dev-lead-reusable.yml` |  |
| `pr-review-trigger.yml` | Through its reusable | `pr-review.yml` |  |
| `persona-runner.yml` | Through its reusable | `persona-runner-reusable.yml` |  |
| `ci-failure-analyst.lock.yml` | Through its reusable | `ci-failure-analyst-reusable.yml` |  |
| `feature-ideation.yml` | **Not paused** | `combsmith/.github/.github/workflows/feature-ideation-reusable.yml` | That reusable does not read AGENTS_PAUSED, and this file is a frozen caller stub, so the fix belongs there: combsmith/.github#1295. |
| `budget-breaker.yml` | Exempt |  | Control plane: it sets and lifts the pause, so it has to run while paused. No model call. |
| `budget-poller.yml` | Exempt, holds a credential | `poll` | Control plane. Holds the Claude credential only to read the usage windows (a dry run), and names the CLI package only to look up its version. No model call. |
| `actions-fleet-monitor.yml` | Exempt |  | Monitor. No model call. |
| `engine-token-liveness.yml` | Exempt |  | Monitor. No model call; it reads AGENTS_PAUSED itself to stay silent during a pause. |
| `model-detection.yml` | Exempt, holds a credential | `detect,promote` | Holds the Claude and Gemini API keys only to list the published models (#2125, #2131). No model call; its own switch is MODEL_ROLLOUT_PAUSED. Its gate job dispatches model-ab.yml, which is gated, and starts nothing during a pause (#2127). Its promote job only opens, watches and closes (#2128). Its watch job reads token records and rolls back (#2129). |
| `persona-mention.yml` | Exempt, holds a credential | `persona-mention` | Mention router: hands its secrets to a reusable in combsmith/.github that makes no model call (checked at persona-mention/v1-next, 2026-10-10). It dispatches persona-runner.yml, which is gated. |
| `auto-rebase.yml` | Exempt, holds a credential | `auto-rebase` | Hands its secrets to a reusable in combsmith/.github that makes no model call (checked at auto-rebase/v2-next, 2026-10-10); a conflict goes to dev-lead, which is gated. |
| `dependabot-automerge.yml` | Exempt, holds a credential | `dependabot-automerge` | Hands its secrets to a reusable in combsmith/.github that makes no model call (checked at dependabot-automerge/v2-next, 2026-10-10). |
| `pr-review-mention.yml` | Exempt, holds a credential | `pr-review-mention` | Passes two GitHub tokens to a reusable in combsmith/.github that makes no model call (checked at pr-review-mention/v2-next, 2026-10-10); it dispatches pr-review, which is gated. |
| `pr-auto-review.yml` | Exempt, holds a credential | `pr-auto-review` | Passes a GitHub token to a reusable in combsmith/.github that makes no model call (checked at pr-auto-review/v1-next, 2026-10-10); it dispatches pr-review, which is gated. |
| `dependabot-rebase.yml` | Exempt, holds a credential | `dependabot-rebase` | Passes a GitHub App identity to a reusable in combsmith/.github that makes no model call (checked at dependabot-rebase/v2-next, 2026-10-10). |
| `add-to-project.yml` | Exempt, holds a credential | `add-to-project` | Passes a GitHub App identity to a reusable in combsmith/.github that makes no model call (checked at add-to-project/v1-stable, 2026-10-10). |
| `pr-review-delayed-retry.yml` | Exempt |  | No model call: it re-dispatches through pr-review-sweep.yml, which is gated. |
| `auto-rebase-retry.yml` | Exempt |  | No model call: it re-runs failed Auto-rebase jobs or dispatches dev-lead's rebase intent, which is gated. |
| `initiative-driver.yml` | Exempt |  | No model call: it releases issues to dev-lead by label. Known gap: an issue it labels during a pause is not picked up, because dev-lead skips that event. |

Every workflow not listed makes no model call (the rule above finds nothing in it) and is not
affected by the pause: linters, tests, CodeQL, SonarCloud, reports and the canaries.

**What a pause does not do.**

- **It does not queue work.** An event that arrives during a pause is skipped, not replayed on
  resume. The two timers that re-dispatch work (`dev-lead-retry.yml`, `pr-review-sweep.yml`) are
  gated so they do not spend retry attempts or runner time on skipped runs, and they pick up
  again on their first tick after the pause lifts. An issue labelled `dev-lead` during a pause
  (by a person or by `initiative-driver.yml`) is not picked up afterwards: re-dispatch it as in
  ["Steering dev-lead"](operating-the-fleet.md#steering-dev-lead).
- **It does not pause `feature-ideation.yml`.** Its model call is in
  `combsmith/.github/.github/workflows/feature-ideation-reusable.yml`, which does not read
  the variable, and the file here is a frozen caller stub. The fix is tracked in
  [combsmith/.github#1295](https://github.com/combsmith/.github/issues/1295).
- **It is not live in a consumer repository until the channel tag it pins has moved** (see
  ["Merging to `main` does not activate agent code"](operating-the-fleet.md#merging-to-main-does-not-activate-agent-code--say-when-it-will-reach-each-channel)):

  | Reusable | Live in consumer repositories when |
  |---|---|
  | `pr-review.yml` | `pr-review/v1-next` moves (this repository's `pr-review-trigger.yml`), then `pr-review/v1-stable` by ring promotion (the standards stub). Repositories still pinning the legacy bare `pr-review/stable` tag need that tag moved too, or a repin |
  | `ci-failure-analyst-reusable.yml` | `ci-failure-analyst/v1-stable` moves (this repository's stub and `templates/ci-failure-analyst.yml` both pin it) |
  | `persona-runner-reusable.yml` | on merge: `persona-runner.yml` calls it by local path, and every persona advisory runs in this repository |
  | `dev-lead-reusable.yml` | unchanged by #2249 |

  Every other gated workflow runs from this repository's default branch and is live on merge.

### Budget breaker (`budget-breaker.yml`, #2153, slice 3b of #1565)

The same switch is flipped automatically by `.github/workflows/budget-breaker.yml`, which
**ships default off**. It is **reactive**: it pauses the fleet when the fleet itself reports
that the model provider is refusing work for quota, and lifts that pause at the reset time
those refusals report. It does not read the usage endpoint (the fleet's credential cannot,
see #2029), so the dry-run poller below is a separate, read-only report and is not its input.
It is not channel-pinned: it runs the default branch's code, so the disarmed runs start
as soon as the workflow is on `main`.

- **What a run does.** On every wake-up (see "When it runs"), `scripts/budget_breaker.sh` reads
  the pause state, collects the fleet's quota markers (`bb_collect`), decides (`bb_decide`,
  both in `scripts/lib/budget-breaker.sh`, #2221) and applies the decision through
  `scripts/lib/budget-breaker-writer.sh`, the only file that writes the variables:
  - **trip** (at least `BUDGET_BREAKER_MIN_ITEMS` distinct items, default 3, refused for
    quota in the last `BUDGET_BREAKER_WINDOW_MIN` minutes, default 30): sets
    `AGENTS_PAUSE_SOURCE=rate-limit-observed`, then `AGENTS_PAUSE_UNTIL=<ISO time>`, reads
    the state once more (see "A human pause is never touched"), then sets
    `AGENTS_PAUSED=true`.
  - **resume** (its own pause, `AGENTS_PAUSE_UNTIL` passed): sets `AGENTS_PAUSED=false`,
    then deletes `AGENTS_PAUSE_SOURCE` and `AGENTS_PAUSE_UNTIL`.
  - **hold** and **none**: writes nothing. There are two exceptions, both removals of the
    breaker's own values only: the roll-back of a stopped trip, and the removal of leftover
    ownership markers (both described below).

  The order means a failure between two writes never leaves a pause without its source. Only
  dev-lead's three quota markers count; pr-review's `rate-limited` marker (an advisory
  reviewer bot out of quota) never does, and the workflow cannot opt it in.
- **When it runs (#2259).** The workflow has exactly two triggers, and a test rejects any
  other:
  - `workflow_run`, type `completed`, for three workflows of **this repository**, matched by
    their `name:`: "Dev-Lead Agent" and "GitHub Agentic Workflows — Cross-Org Dispatcher"
    (the two that run the scripts that post a dev-lead quota marker), and "Dev-Lead Retry
    (rate-limited)" (it posts no quota marker; it is one more wake-up, every few hours,
    that does not depend on agent traffic). A rename would silently unhook the trigger, so
    a test requires every listed name to be the `name:` of a workflow file here.
    pr-review's workflows are not listed: its marker is not quota evidence.
  - `schedule`, every 10 minutes, as the backstop. GitHub delivers few of these ticks in
    this repository: after the workflow merged on 2026-10-11 at 01:55 UTC, two arrived in
    the first 13 hours (08:35 and 15:03 UTC, of about 79 slots).

  **Why `workflow_run` still runs only default-branch code.** GitHub's documentation
  ("Events that trigger workflows", read 2026-10-11) says of it: "This event will only
  trigger a workflow run if the workflow file exists on the default branch.", and lists
  `GITHUB_SHA` as "Last commit on default branch" and `GITHUB_REF` as "Default branch". The
  checkout has no `ref:`, so that commit is what it checks out. The same page says: "The
  workflow started by the `workflow_run` event is able to access secrets and write tokens,
  even if the previous workflow was not." So the property holds **only while the job never
  uses anything from the run that triggered it**. Anyone who can make a listed workflow's
  run complete here (a comment on an issue, a pull request from a fork, a pull request that
  adds a workflow carrying a listed name) chooses when the breaker runs and what the event
  payload says. They choose nothing else: the workflow file does not reference the event
  context anywhere, the checkout has no `ref:` and no `repository:`, no artifact is
  downloaded, and the script reads the event's name and nothing else of it. More runs
  cannot cause a pause (a trip needs quota markers from trusted authors) and cannot run in
  parallel (one concurrency group).

  **`workflow_run` sees this repository only.** An agent run in another repository of the
  organisation does not wake the breaker. Its quota markers are read by the next run,
  whatever woke it; if none comes within the 30 minute window they have aged out and are
  never acted on.

  **No filter on the triggering run's conclusion.** About half of the Dev-Lead Agent runs
  here end `cancelled` in their lane within seconds, and the breaker runs for those too.
  Skipping them with a job-level `if:` would need the event context, and it is not known
  to be safe: the concurrency group keeps one pending run and the newest arrival replaces
  it, and GitHub does not document whether a run whose only job is skipped still takes
  that place. If it does, a run that only skips replaces a waiting one that carries news.
  The cost is bounded instead by the group (one run at a time and at most one waiting; a
  replaced run loses nothing, because the run that replaced it starts later and reads the
  same state) and by the early exit below. Measured on 2026-10-11: 988 Dev-Lead Agent runs
  completed in 13.4 hours; replayed against the group that is about 630 breaker runs (47
  an hour), each a job of 8 to 10 seconds.

  **The early exit.** A run woken by `workflow_run` on a fleet that is **not paused** exits
  before the organisation scan when both hold: an earlier run of this workflow that
  succeeded was created in the same clock slot of `BUDGET_BREAKER_MIN_INTERVAL_MIN` minutes
  (default 10; `0` switches the early exit off; a failed run covers nothing, because it may
  have ended before its scan), and this repository shows no quota marker created in that
  slot (one listing instead of one per repository). It is slots, not "the previous run
  finished less than N minutes ago", because a run that exits early is itself a previous
  run: under a steady stream of wake-ups that rule would exit early for ever, while the
  first run to look in a slot always decides. The earlier runs are listed with the read
  credential (the repository is public, so the workflow's `permissions:` are unchanged).
  The default was two minutes when the trigger was added and was raised to ten after the
  first 84 minutes of real runs (2026-10-11): 309 runs were created, 115 executed, and a slot
  of two minutes meant up to 30 organisation scans an hour on the maintainer login's shared
  API quota. With ten, event wake-ups cause at most 6. A scheduled run always scans, so each
  scheduled tick that is delivered adds one (up to 6 more an hour; two were delivered in the
  first 13 hours). A quota marker posted in this repository still
  makes the next run decide at once; one posted only in another repository is read by the
  first run of the next slot, so up to ten minutes later.
  The early exit never applies to a scheduled run, never while the fleet is paused by
  anyone (so it cannot delay a resume), and never when the earlier runs, the slot or this
  repository's markers could not be read: then the run decides. Its one cost: a marker
  posted in **another** repository in a slot that already had a run is read by the first
  run of a later slot.

  Every run logs `triggered by: schedule|workflow_run` and
  `previous run: finished <time> (<conclusion>), N min before this one`, and shows both in
  its summary, so poor delivery of either trigger is visible.
- **How fast it reacts, and how late it can resume (#2259).** All figures are from this
  repository on 2026-10-11 unless dated otherwise; none is a guarantee by GitHub.
  - **Trip, marker posted in this repository.** The run that posts the deciding marker
    ends seconds after posting it, with the conclusion `success` (run 37472943876 on
    2026-10-06: marker at 13:44:15 UTC, run completed at 13:44:24), and its completion wakes
    the breaker. From that completion:
    delivery of the event (1 to 3 seconds: the 8 `workflow_run` deliveries to "Auto-rebase
    retry" checked, 2026-09-19 to 2026-10-10), plus at most one breaker run already under
    way (a job of 8 to 10 seconds), plus the wait for a runner (3 seconds for run
    38125345031, 144 seconds for run 38149673170), plus the job itself. That is under a
    minute when a runner is free and a few minutes when the job cap is full. The early exit
    does not hide such a marker. The quota bursts this has to catch are short: on
    2026-10-06, nine pull requests were refused within 96 seconds (13:44 UTC) and fourteen
    within 98 seconds (15:18 UTC).
  - **Trip, markers only in other repositories, or no agent run completing here.** The next
    wake-up of any kind. With agent traffic here that is seconds to minutes (the gap
    between Dev-Lead Agent completions: median 8 seconds, 95th percentile 71 seconds), but
    the same 13.4 hours contain a gap of 2 hours 54 minutes. With no traffic it is the next
    delivered scheduled tick: the two delivered so far were 6.5 hours apart. **There is no
    upper bound**, and evidence older than the window is not acted on.
  - **Resume.** The breaker lifts its pause at its first run after `AGENTS_PAUSE_UNTIL`
    (and after the minimum hold). During a pause three things wake it. (1) Any event that
    starts Dev-Lead Agent here: the paused run ends `skipped` within seconds, and GitHub
    documents that "A workflow run is triggered regardless of the conclusion of the
    previous workflow." This has been seen here for `cancelled` runs, not yet for
    `skipped` ones (arming precondition 6). How often such events arrive during a pause
    is not measured: most of today's traffic is the fleet's own, which a pause stops.
    (2) A delivered tick of the retry sweep, whose run completes whether paused or not:
    over its last 100 scheduled runs the gap was 5.8 hours at the median and 8.9 hours at
    the longest. (3) A delivered tick of the breaker's own schedule (above). So the resume
    follows the end time by seconds to minutes while people or other tools are active in
    this repository, and **by hours when it is quiet: up to about 9 hours on these
    measurements, with no guaranteed bound.** To end a pause sooner, lift it by hand
    ("Overriding a breaker pause by hand").
- **Default off, twice.** Nothing is written unless the repository variable
  `BUDGET_BREAKER_ARMED` is **exactly** `true` (absent, `TRUE`, `1`, `yes` all mean off)
  **and** the secret `BUDGET_BREAKER_PAT` is set. Disarmed, every run still decides and logs
  `NOT WRITING (disarmed). Would have written: ...`, which is the dry-run evidence to review
  before arming. Armed without the secret, it logs
  `breaker armed but BUDGET_BREAKER_PAT is not configured` and exits green.
- **Only lowercase `true` arms (#2251).** The script compares the variable with the exact
  string `true`. `TRUE`, `True`, `true` with a space before or after it, `1`, `yes` and `on`
  do **not** arm it. The ordinary ways to be disarmed are the exact string `false`, an empty
  value, or no variable at all: none of them logs anything about the value. Any **other**
  value that is not exactly `true` (`TRUE`, `1`, `yes`, `False`, a padded `true` or `false`)
  keeps the breaker disarmed **and** logs one `::error::` line on every run
  (`BUDGET_BREAKER_ARMED is set to "...", which is neither the exact lowercase string true
  nor the exact lowercase string false`), in a run that still exits green. The reason this
  is an error and not a silent off: the workflow hands the write credential to the step
  with an Actions expression, and an expression compares strings without regard to case, so
  `TRUE` or `True` delivers the credential to a run that will not use it. That cannot be
  fixed in the expression. The script drops the credential unused and says so in the error;
  fix the variable (set it to `true` or to `false`) rather than leave the error standing.
- **A human pause is never touched.** The breaker sets and lifts only a pause that carries
  `AGENTS_PAUSE_SOURCE=rate-limit-observed`. `AGENTS_PAUSED=true` with no source, or with any
  other source, is left exactly as it is, by trip and by resume. A writing run also re-reads
  the state immediately before its first write and writes nothing if it changed.
- **A pause set by hand during a trip is not claimed (#2251).** A trip writes the source and
  the until, then reads the state a **second** time before it sets `AGENTS_PAUSED`. If the
  fleet is by then paused by anyone, or the state is in any other way not what the run left
  (for example someone deleted the source), the run does **not** set the pause, posts no
  notice, deletes the `AGENTS_PAUSE_SOURCE` and `AGENTS_PAUSE_UNTIL` it wrote (the source
  first), sets nothing else, and raises a `::warning::` in a green run. This roll-back is the
  only write a run makes outside its plan, and it removes only what the same run wrote and
  that still holds the value it wrote. Two limits to know:
  - The window is narrowed, not closed, by the breaker alone: a pause set by hand in the one
    API call between that second read and the write of `AGENTS_PAUSED` would still be
    claimed. The hand-pause procedure closes it from the other side: delete
    `AGENTS_PAUSE_SOURCE` before and after setting the pause, wait for any breaker run
    already under way, then check the state and repeat until it is as expected ("Setting a
    pause by hand: three calls, a wait, then a check").
  - If the roll-back itself fails, the run is red with one `::error::` that says what is
    left. A failed delete of the source leaves `AGENTS_PAUSE_SOURCE=rate-limit-observed`
    **and** `AGENTS_PAUSE_UNTIL` in place on purpose (a pause carrying the breaker's source
    with no end time would be lifted by the very next run; with its end time it stands at
    least until then): delete `AGENTS_PAUSE_SOURCE` by hand to keep the pause. A failed
    delete of the until leaves a human pause plus a leftover until, which has no effect.
- **Leftover ownership markers are removed (#2251).** `AGENTS_PAUSE_SOURCE=rate-limit-observed`
  on a fleet that is **not** paused is left over: from a trip that failed before it set the
  pause, or from a pause someone ended by hand without deleting the source. While it is
  there, a pause set by hand reads as the breaker's own and the breaker would lift it. An
  armed run that finds one deletes `AGENTS_PAUSE_SOURCE`, then `AGENTS_PAUSE_UNTIL` if there
  is one, straight after reading the state, raises one `::warning::` (`leftover ownership
  markers from an earlier run were removed`) and does nothing else: that is the run's one
  state change, so the same run neither scans the fleet nor trips, and the next run decides
  normally. Next to the roll-back above, this is the one further exception to "none writes
  nothing". It removes only the breaker's own value: a source with any other value, and an
  until with no source of the breaker's, are left alone, and so is everything on a fleet
  that is paused. A delete that fails is one `::error::` and a red run with no retry. A run
  that is not armed logs `Would have written: delete AGENTS_PAUSE_SOURCE; ...` and a
  `::warning::` asking for the markers to be deleted by hand. One window remains: a pause
  set by hand **while** the leftover source is still there, before the next armed run, is
  indistinguishable from the breaker's own; the removal shortens that to at most the gap
  between two runs.
- **The secret.** `BUDGET_BREAKER_PAT` is a **fine-grained personal access token** whose
  resource owner is the `combsmith` organisation, with the **organisation permission
  "Variables: read and write"** and nothing else (no repository permissions). It is an
  Actions secret of **this repository only**. It is referenced in `budget-breaker.yml` and
  nowhere else (a static test enforces that), is handed to the step only when armed, and is
  used only for the organisation-variable calls. Never add it to another workflow, and never
  widen `GH_PAT_DON_PETRY` to do this job.
- **Arming preconditions (#2251). Do not arm until every one of these holds.**
  1. "Budget breaker: close the gaps found in review before it is armed" (#2251) is closed.
  2. "AGENTS_PAUSED stops only dev-lead" (#2249) has landed: until then a pause set by the
     breaker stops dev-lead's dispatch, relay and resume jobs and nothing else.
  3. The six live checks below are recorded on "Auto-pause companion" (#1565), each with
     the date and what was observed. They are mocked in the tests and must be confirmed
     against the real API by the maintainer, with a **throwaway organisation variable**
     (for example `BUDGET_BREAKER_PROBE`), **never** with `AGENTS_PAUSED`,
     `AGENTS_PAUSE_SOURCE` or `AGENTS_PAUSE_UNTIL`:
     - a value-only `PATCH` of an organisation variable keeps its visibility;
     - a `PATCH` updates the variable's `updated_at` (the minimum hold is measured from it);
     - the variable list paginates as the code expects: `gh api --paginate` on
       `orgs/combsmith/actions/variables?per_page=30` with a `--jq` filter returns every
       variable when there are more than 30 (the filter runs once per page);
     - a read of the variable list sees a write, and a delete, made just before it. The pause
       guard and the hand-pause procedure both rest on this, and it replaces a drill of the
       hand-pause races (there is no test organisation to run one in). Twenty times, with the
       throwaway variable: create it, read the list as the breaker does (`gh api --paginate`
       on `orgs/combsmith/actions/variables?per_page=30`) and find it; `PATCH` a new value, read and find that value; delete it, read and find it
       gone. After each create, `PATCH` and delete, also read the variable itself
       (`gh api orgs/combsmith/actions/variables/BUDGET_BREAKER_PROBE`, which the hand-pause
       check uses) and require the same answer, a 404 after the delete. Make these reads with
       the maintainer's own `gh` login as well as with the write credential. Once the dedicated write credential exists, make the reads with it, since it is
       the breaker's reader. **Arming is blocked until this has passed. One stale read fails
       it, and arming then stays blocked until a drill has been run after all;**
     - the dedicated write credential can read, create, update and delete an organisation
       variable, and nothing else;
     - with the read credential the workflow uses, dev-lead's quota markers read as trusted:
       the run log and summary report `quota markers read: N trusted, M dropped as
       untrusted`; confirm a real marker is counted as trusted.
  4. A full weekly window of disarmed runs has been reviewed (#1565 criterion 9): the
     `Would have written` lines and the job summaries, with no `::error::` about the arming
     value.
  5. The secret `BUDGET_BREAKER_PAT` is set.
  6. The event trigger (#2259) has been seen working in disarmed runs, recorded on #1565
     with the run ids: a run with `triggered by: workflow_run` whose `previous run:` line
     shows a time (the read credential can list the workflow's runs); and a Budget Breaker
     run that starts within seconds of a Dev-Lead Agent run that ended `skipped`, which is
     what a resume relies on. The second is visible without a pause: Dev-Lead Agent runs
     end `skipped` every day (61 in 13.4 hours on 2026-10-11).
- **Arming.** With the preconditions met, set the repository variable
  `BUDGET_BREAKER_ARMED` to `true`, lowercase, with no space around it, and check that the
  next run logs `mode: armed` and no `::error::`. The first trip creates the three
  organisation variables with the visibility of `AI_ENGINES`, read from the API (an existing
  `AGENTS_PAUSED` is the reference instead, and is updated in place without touching its
  visibility). The breaker supports the visibilities `all` and `private` only: it does not
  copy a repository selection. If the reference is visible to selected repositories only, or
  none exists, the run fails with one error before writing anything; create `AGENTS_PAUSED`
  (value `false`) by hand, visible to all repositories.
- **Disarming.** Set the repository variable `BUDGET_BREAKER_ARMED` to `false`, or delete
  it. (Any other value that is not exactly `true` also disarms, but logs the `::error::`
  described above on every run.) This stops further writes; it does not lift a pause that
  is already set (see the next point).
- **Overriding a breaker pause by hand.** To **keep** the fleet paused past the breaker's
  time, follow "Setting a pause by hand: three calls, a wait, then a check": the pause then
  carries no source, and automation never lifts it. Deleting `AGENTS_PAUSE_SOURCE` on its own
  is not enough, because a resume the breaker has already decided on can still set
  `AGENTS_PAUSED=false` afterwards. To **end** a breaker pause early, set
  `AGENTS_PAUSED=false` **and delete `AGENTS_PAUSE_SOURCE`**; if the provider is still
  refusing work the next refusals trip it again, so disarm first if you want it to stay up.
  To hold the fleet paused regardless of the breaker, use the same procedure (the manual
  path: `AGENTS_PAUSED=true` **without** `AGENTS_PAUSE_SOURCE`). Ownership is the source and nothing else: a
  `AGENTS_PAUSE_SOURCE=rate-limit-observed` left behind on an unpaused fleet makes the next
  pause set by hand look like the breaker's, so the next armed run removes it (see "Leftover
  ownership markers are removed"); a run that is not armed raises a `::warning::` asking for
  it to be deleted by hand.
- **Anti-flap.** One decision and at most one state change per run; a variable that already
  holds the wanted value is not written again; a resume waits until the pause has stood for
  `BUDGET_BREAKER_MIN_HOLD_MIN` minutes (default 30). The hold is measured from the
  `updated_at` the API reports for `AGENTS_PAUSED`. If an armed run cannot use that time
  (missing, malformed, or later than now), it does not skip the hold: it raises a
  `::warning::` and measures the hold from the pause's own end time (`AGENTS_PAUSE_UNTIL`)
  instead, which is the latest moment the pause can have been set. A bad timestamp therefore
  delays a resume by at most the minimum hold after the end time (three scheduled ticks at
  the defaults) and can never block it; nothing is remembered between runs. If the end time
  cannot be read either, the resume goes ahead.
- **Fail open.** A collector that could not read, an unreadable state, or a decision that
  does not fit the state all mean no write. Missing data never pauses the fleet.
- **Failure is loud once.** A refused credential (401, 403 or 404 on the state read) or any
  failed write is **one** `::error::` naming the token and the permission, a red run, and no
  retry. The message lists what was written before the failure. After such a run, check the
  three variables: an `AGENTS_PAUSE_SOURCE=rate-limit-observed` left behind while the fleet
  is not paused is removed by the next armed run, but until that run a pause set by hand
  would look like the breaker's own and be lifted, so delete it by hand if you are about to
  pause by hand. A trip that failed part-way is therefore completed two runs later, not one:
  the next run removes the markers and the one after decides again.
- **Notification.** One comment when the breaker trips and one when it clears, on a single
  tracking issue in this repository ("Budget breaker: automatic fleet pauses (tracking)",
  created on first use, labelled `budget-breaker` and `dev-lead:hands-off`). If the comment
  cannot be posted the run fails, so a pause is never silent.
- **A pause notice that failed is posted late, once (#2251).** Every pause notice starts
  with a hidden marker carrying the pause's end time. A run that **holds** the breaker's own
  pause, while `AGENTS_PAUSED` was set less than 60 minutes ago (or when that time cannot be
  read), looks for a comment with that marker on the tracking issue and, if there is none,
  posts a "late notice" with the same marker. The next run finds it, so it is posted once.
  This writes no variable. If the look-up or the late notice fails, that run is red with one
  `::error::` too. After the first hour the breaker stops looking, so a pause whose notice
  never got through in that hour is announced only by those red runs. A failed **resume**
  notice is not posted late: the fleet is already running and the red run is the signal.
- **Which credential reads.** The collector trusts a marker only when its author reads as
  OWNER, MEMBER or COLLABORATOR, and GitHub reports that relative to the token doing the
  read. The scan therefore uses the fleet's read credential
  (`GH_PAT_DON_PETRY || GH_PAT_WORKFLOWS`, the same one the retry cron and the fleet monitor
  scan with), never the write secret and never this repository's workflow token. Each run
  logs `quota markers read: N trusted, M dropped as untrusted`; when every marker was
  dropped it raises a `::warning::`, because with that credential the breaker can never trip.
- **Token rotation.** The token has no expiry, so rotation is a manual policy: **every 90
  days**, and at once if it may have leaked. Steps: (1) create a new fine-grained token with
  the same resource owner and the same single permission; (2) update the `BUDGET_BREAKER_PAT`
  secret of this repository; (3) verify a read: `GET /orgs/combsmith/actions/variables`
  answers 200 with the new token (an armed run does exactly this, and logs
  `pause state from organisation API` with no `::error::`); (4) revoke the old token. Each
  run logs the secret's age (`age of BUDGET_BREAKER_PAT: last updated N day(s) ago`) and
  raises a `::warning::` once it is older than 90 days.
- **Tuning** (repository variables, all optional): `BUDGET_BREAKER_MIN_ITEMS`,
  `BUDGET_BREAKER_WINDOW_MIN`, `BUDGET_BREAKER_PROBE_HOURS` (the pause length when no reset
  time is known, default 2), `BUDGET_BREAKER_MIN_HOLD_MIN` and
  `BUDGET_BREAKER_MIN_INTERVAL_MIN` (the early exit's slot, default 10, `0` for off). Keep
  the minimum hold at or above the window: otherwise the markers that caused a pause can
  still be inside the window when it lifts.
- **Guard rails for editors.** The workflow's triggers are `schedule` and `workflow_run`
  and nothing else, on purpose: do not add `workflow_dispatch`, `pull_request`, `push` or
  any other trigger (a manual or event run can execute branch code, and the job holds a
  credential that can pause every repository). Do not make it read the run that triggered
  it: no reference to the event context anywhere in the file, no `ref:` or `repository:`
  on the checkout, no artifact download, no `actions/github-script` (see "When it runs").
  Do not widen its `permissions:` (`contents: read`, plus `issues: write` for the notice).
  Tests: `tests/dev-lead/unit/test_budget_breaker_writer.bats`.

The telemetry adapter (`scripts/lib/usage-telemetry.sh`) and the dry-run poller described
below still ship; the poller writes nothing and has no access to the breaker's secret.
