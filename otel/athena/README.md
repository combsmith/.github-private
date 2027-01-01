# otel/athena: Parquet conversion, Athena tables and the saved queries

Story #2710 of epic #2703, built to
[ADR-0019](../../docs/architecture/adr/0019-agent-session-observability-pipeline-on-aws.md)
decisions 3, 5 and 10. The shipper ([`../README.md`](../README.md#central-shipper-story-2728))
writes redacted OTLP/JSON to `raw/` in S3. Once a day, a scheduled Athena
`INSERT INTO` rewrites it into date-partitioned Parquet tables. A saved query
answers the epic's question: *which skills did dev-lead use on runs that ended in
a held PR, and what did they cost?*

This repository is public. No bucket name, account ID or ARN appears here. The
SQL uses the placeholder `${OTEL_S3_BUCKET}`, which
[`scripts/otel-parquet.sh`](../../scripts/otel-parquet.sh) fills in at run time
from the Environment secret of the same name.

| Path | What it is |
|---|---|
| [`ddl/00-database.sql`](./ddl/00-database.sql) | `otel_agent` database (also created by the CloudFormation stack) |
| [`ddl/10-raw_otlp.sql`](./ddl/10-raw_otlp.sql) | `raw_otlp`: one text row per raw OTLP/JSON line. Partition projection on `source` (`ci`, `laptop`) and `dt` (the date the data reached S3) |
| [`ddl/20-session_events.sql`](./ddl/20-session_events.sql) | `session_events`: Claude Code events, Parquet, `PARTITIONED BY (event_date string)` |
| [`ddl/30-metrics.sql`](./ddl/30-metrics.sql) | `metrics`: metric data points (`claude_code.cost.usage`, `claude_code.token.usage`, ...), Parquet, by `event_date` |
| [`ddl/40-run_outcomes.sql`](./ddl/40-run_outcomes.sql) | `run_outcomes`: the dev-lead job-end outcome records (#2709), Parquet, by `event_date` |
| [`ddl/50-factory_runs.sql`](./ddl/50-factory_runs.sql) | `factory_runs`: one software-factory Run result per row (#2755), read in place from the shipper's JSON lines under `raw/source=factory/`. Partition projection on `dt`; no Parquet copy |
| [`ddl/60-anomaly_results.sql`](./ddl/60-anomaly_results.sql) | `anomaly_results`: the weekly report's change points and Isolation Forest runs, kept over time (#2907). One CSV per `run_date` under `parquet/anomaly_results/`, written by the [weekly anomaly report](#weekly-anomaly-report). Partition projection on `run_date` |
| [`ddl/70-aws_cost.sql`](./ddl/70-aws_cost.sql) | `aws_cost`: the AWS cost export (CUR 2.0) that AWS Data Exports writes under `cost/` (#3106), read in place. Partition projection on `billing_period`. See [Observability cost](#observability-cost) |
| [`convert/*.sql`](./convert/) | One `INSERT INTO` per Parquet table. Each reads a window of `raw_otlp` and writes a window of event dates |
| [`queries/held-runs-skills-cost.sql`](./queries/held-runs-skills-cost.sql) | The saved query |
| [`queries/factory-runs-per-day.sql`](./queries/factory-runs-per-day.sql) | Factory Runs and cost per day, by status and release (#2755). A share is shown only for a status group of at least 20 Runs |
| [`queries/expensive-runs.sql`](./queries/expensive-runs.sql) | One row per CI run attempt with Claude cost (a full engine fallback has none), with its cost drivers: API requests, tool calls, Bash share, sessions, hold, and whether it is in the top decile of its persona's cost (#2791) |
| [`queries/persona-cost-by-day.sql`](./queries/persona-cost-by-day.sql) | CI cost per persona per day: runs, median, p90, top-decile share (only for at least 20 runs) and held-run average (#2791) |
| [`queries/run-features.sql`](./queries/run-features.sql) | One row per CI agent run attempt with the measures the anomaly analyses share: effort, context, time and outcome (#2883). See [Run features](#run-features) |
| [`queries/run-outliers-mad.sql`](./queries/run-outliers-mad.sql) | Runs far from their own persona's normal range: robust z-scores from the median and MAD of six run features on a log scale, `ln(1 + x)` (#2914), per persona and per persona and ring, each split by run kind (PR, issue or none; #2935), flagged at `\|z\| ≥ 5.0`, over a trailing 14-day window (#2884). See [Run outliers (median and MAD)](#run-outliers-median-and-mad) |
| [`queries/persona-daily-series.sql`](./queries/persona-daily-series.sql) | Per persona and day: runs, p50 and p90 cost, p90 model turns, hold, failure and fallback rates, the cache-write share of spend, the median turn-1 cache write (#3040), and the Claude Code versions and rings seen (#2885). Input to [`scripts/otel/changepoints.py`](../../scripts/otel/changepoints.py). See [Change points](#change-points-per-persona-daily-series) |
| [`queries/cost-per-outcome.sql`](./queries/cost-per-outcome.sql) | Cost per successful outcome (`conclusion` success, no hold) by persona, by persona and repository, and by work item, with the cost to each work item's first success; no ratio under 20 attempts, private repositories as one `private` row (#2887). See [Cost per successful outcome](#cost-per-successful-outcome) |
| [`queries/tool-loops.sql`](./queries/tool-loops.sql) | Sessions that loop, from `session_events` alone: the longest same-tool run, the longest failure streak and the retries after a failure, ordered by `event_sequence`, with cost and model turns. A session is listed when a measure reaches both its floor (defaults 8, 4, 6, in the `params` CTE) and its persona's p99 (#2886, #2914). See [Tool loops](#tool-loops) and [what it cannot see](#what-tool-loopssql-cannot-see) |
| [`queries/work-item-churn.sql`](./queries/work-item-churn.sql) | Per work item (PR or issue) and 7-day week: agent runs, cost, and the share of runs with no Edit or Write tool result and with 2 turns or fewer (#3037). See [Work-item churn](#work-item-churn) |
| [`queries/prompt-cache.sql`](./queries/prompt-cache.sql) | Prompt-cache efficiency per persona and model, and per persona the request gaps a TTL recommendation needs, over the weekly report's window (#3040). See [Prompt cache](#prompt-cache) |
| [`queries/model-mix.sql`](./queries/model-mix.sql) | Cost per run, turns per run and output tokens per turn by persona, task tier, model and work-item kind, over the weekly report's window (#3044). See [Model mix](#model-mix) |
| [`queries/daily-surge.sql`](./queries/daily-surge.sql) | Runs and cost per day, persona, repository and work item over the last 15 whole days, unsettled ones included (#3042). Input to the [daily surge check](#daily-surge-check) |
| [`queries/laptop-sessions.sql`](./queries/laptop-sessions.sql) | Laptop sessions' requests and cost per settled week, session (as a hash) and agent type, over the weekly report's window and a 4-week baseline (#3043). See [Laptop sessions](#laptop-sessions) |
| [`queries/observability-cost.sql`](./queries/observability-cost.sql) | What this pipeline costs on AWS per day and service, over the last 35 whole days (#3106). See [Observability cost](#observability-cost) |
| [`queries/hooks-soak.sql`](./queries/hooks-soak.sql) | The hook measures of the #2820 go/no-go, per ring and overall: self-correction rate, continuations per blocked pass, structured rate-limit coverage and p95 hook overhead per hook event (#3172), over a window set by two dates (#3131). See [Hooks soak](#hooks-soak) |
| [`pricing.tsv`](./pricing.tsv) | The Athena scan rate the script prices runs with (prices are data, AGENTS.md#cost-reporting) |

The tables are also read by private Grafana dashboards (#2714): the workspace and
its read-only role are in [`../aws/grafana.yaml`](../aws/grafana.yaml) (see
[`../aws/README.md`](../aws/README.md#grafana-workspace-grafanayaml-2714)), and the
dashboards are defined in `otel/grafana/`. They query through the same `otel`
workgroup, so its 10 GiB scan limit and the 7-day expiry of `athena-results/`
apply to every panel.

## How the conversion runs

[`.github/workflows/otel-parquet.yml`](../../.github/workflows/otel-parquet.yml)
runs daily at 04:41 UTC (`workflow_dispatch` also works, with `dry_run` or one
`event_date`). It runs `scripts/otel-parquet.sh convert`. For each of
`session_events`, `metrics` and `run_outcomes`, in order:

1. `ALTER TABLE ... DROP IF EXISTS PARTITION` for each event date in the window.
2. `aws s3 rm parquet/<table>/event_date=<date>/ --recursive` for each date.
3. `INSERT INTO` from `convert/<table>.sql`, which adds the partitions back.

Each partition is **replaced** from `raw/`, never appended to, so a re-run is
idempotent. The window follows ADR-0019 decision 10:

- **Daily:** the previous 7 event dates (`TODAY-7 .. TODAY-1`). A record that
  arrives up to 7 days late is picked up by a later run in the window. The last
  automatic pickup for event date E is the 04:41 UTC run on E+7, which reads
  `raw/` up to that day's `dt`. A record that reaches S3 after that run (even
  less than 7 days after the event) is not picked up, unless someone rewrites its
  date by hand with a larger `late_days`.
- **Raw read:** `dt` from one day before the first event date to 7 days after the
  last. That is about 9 days of `raw/` for a daily run. The projection stops at
  today.
- **By hand:** dispatch with `event_date=YYYY-MM-DD` to rewrite that one partition.
  The raw read stops 7 days after that date; to pick up a record that arrived
  later, also set `late_days` (0..31, the `PARQUET_LATE_DAYS` of the script).

If a step fails, the table's later steps are skipped, so a partition is
never doubled. The other tables still run, and the job fails. A failed `INSERT`
leaves its window empty or partly written: Athena can leave readable Parquet files
from work done before the failure. Do not trust that table's results for the window
until a replay succeeds. The next daily run refills only the dates still in its
window, so the oldest date of the failed window is not refilled by it. Replay
every failed date by hand (dispatch with `event_date`), the oldest first in
line to age out; waiting for the next scheduled run does not restore the
complete window.

A cancelled or timed-out job stops the statement it was waiting on and waits for
it to end before exiting, so the next run never overlaps a statement still
writing.

The job declares its own `otel-parquet` Environment (main only), so its OIDC
subject differs from the shipper's and neither role can be assumed from the
other's Environment. There is no trust customization. It assumes its
own role, `otel-parquet` (`ParquetRole` in
[`../aws/foundation.yaml`](../aws/foundation.yaml)). That role reads `raw/`,
writes only `parquet/` and `athena-results/`, and adds and drops partitions in
`otel_agent`. It cannot write `raw/`, the shipper's state or the table
definitions. The workflow makes no model call, so `AGENTS_PAUSED` does not gate
it. The budget response disables it together with the shipper
([`../aws/README.md`](../aws/README.md#response-when-the-budget-alert-fires)).

Parquet objects sit in the same bucket, so the 13-month expiry applies to them
too.

## Apply (maintainer, once)

dev-lead has no AWS access. A maintainer applies the definitions and posts
confirmation on #2710:

0. Prerequisite: the `desk-otel-boundary` permissions boundary, which lives in
   the admin-only bootstrap stack outside this repo, must allow what the
   conversion needs: Athena query actions on workgroup `otel*`; Glue `Get*` plus
   `CreatePartition`, `BatchCreatePartition`, `UpdatePartition`,
   `DeletePartition` and `BatchDeletePartition` on the otel catalog objects; S3
   `Get`/`Put`/`List` on the bucket, and `s3:DeleteObject` on `parquet/*` only.
1. Redeploy the foundation stack
   ([`../aws/README.md`](../aws/README.md#deploy)). It adds `ParquetRole`,
   `GlueDatabase` and `AthenaWorkGroup` (`otel`). The `desk-otel-boundary`
   permissions boundary must allow the Athena, Glue and S3 actions in
   `ParquetRole`, or the role can do nothing.
2. Create the tables, with credentials that can create Glue tables (not the
   conversion role):

   ```sh
   OTEL_S3_BUCKET=<bucket> PARQUET_DRY_RUN=false AWS_PROFILE=<profile> \
     scripts/otel-parquet.sh ddl
   ```

   Run the same command again whenever a DDL file gains a column (last: #3151, four
   `run_outcomes` columns). It adds the columns an existing table lacks; rows written
   earlier read NULL. It is safe to run before the change is merged: the older insert
   names its columns. Until it is run, the daily conversion fails for that table without
   dropping any partition, and a dashboard query that uses a new column fails.

   For #3114 the statement it runs is equivalent to:

   ```sql
   ALTER TABLE otel_agent.run_outcomes ADD COLUMNS (
     intent string, cc_blocks int, cc_verdict string, rate_limit_source string)
   ```

3. Register the saved query:

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name held-dev-lead-runs-skills-cost \
     --description "Held dev-lead runs: skills in order and cost (#2710)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/held-runs-skills-cost.sql)"
   ```

   The query's `settled` column is false for rows in the 7-day rewrite window,
   whose partitions can still change. Cost checks use settled rows only.

   And the factory Runs query (#2755):

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name factory-runs-per-day \
     --description "Factory Runs and cost per day by status and release (#2755)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/factory-runs-per-day.sql)"
   ```

   And the two cost-tail queries (#2791). Both mark rows in the 7-day rewrite
   window `settled = false`:

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name expensive-runs \
     --description "CI run attempts by cost, with their cost drivers (#2791)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/expensive-runs.sql)"
   aws athena create-named-query --work-group otel --database otel_agent \
     --name persona-cost-by-day \
     --description "CI cost per persona per day: median, p90, top-decile share (#2791)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/persona-cost-by-day.sql)"
   ```

   And the run-features query (#2883). It marks rows in the 7-day rewrite
   window `unsettled = true`:

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name run-features \
     --description "One row per CI agent run attempt with shared measures (#2883)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/run-features.sql)"
   ```

   And the run-outliers query (#2884), built on run-features:

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name run-outliers-mad \
     --description "CI runs far from their persona's median, by MAD (#2884)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/run-outliers-mad.sql)"
   ```

   And the per-persona daily series the change-point script reads (#2885). It
   marks a day with any run in the 7-day rewrite window `settled = false`:

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name persona-daily-series \
     --description "Per persona and day: cost, turns, hold/failure/fallback rates (#2885)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/persona-daily-series.sql)"
   ```

   And the cost-per-outcome query (#2887). Check its `public_repositories` list
   first (see [Cost per successful outcome](#cost-per-successful-outcome)):

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name cost-per-outcome \
     --description "Cost per successful outcome by persona, repository and work item (#2887)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/cost-per-outcome.sql)"
   ```

   And the tool-loop query (#2886). To change a floor or the 20-session rule,
   edit the one row of its `params` CTE before you register it, or in the console:

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name tool-loops \
     --description "Sessions with tool loops, failure streaks or retry storms (#2886)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/tool-loops.sql)"
   ```

   And the work-item churn query (#3037):

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name work-item-churn \
     --description "Agent runs and cost per work item per 7-day week (#3037)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/work-item-churn.sql)"
   ```

   And the prompt-cache query (#3040). It and `persona-daily-series` hold the
   model prices of the day they were rendered: update both saved copies after a
   change to `scripts/lib/model-pricing.tsv`. The weekly report renders its own.

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name prompt-cache \
     --description "Prompt-cache efficiency and request gaps per persona (#3040)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/prompt-cache.sql)"
   ```

   And the model-mix query (#3044):

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name model-mix \
     --description "Cost, turns and output per run by persona, tier and model (#3044)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/model-mix.sql)"
   ```

   And the daily surge query (#3042). The daily check renders it from this
   repository, so the saved copy is only for looking at a day by hand:

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name daily-surge \
     --description "Runs and cost per day, persona, repository and work item (#3042)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/daily-surge.sql)"
   ```

   And the laptop-sessions query (#3043):

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name laptop-sessions \
     --description "Laptop session cost and subagent fan-out per week (#3043)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/laptop-sessions.sql)"
   ```

   And the observability-cost query (#3106):

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name observability-cost \
     --description "AWS cost of the observability pipeline per day and service (#3106)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/observability-cost.sql)"
   ```

   And the hooks-soak query (#3131). Set its window dates first. The end date
   appears twice in the query, in the `event_date BETWEEN` and in the `settled` test
   near the end: change both.

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name hooks-soak \
     --description "Hook measures for the soak go/no-go, per ring (#3131)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/hooks-soak.sql)"
   ```

4. On the `otel-parquet` Environment (main only), add the secrets
   `OTEL_PARQUET_ROLE_ARN` (the stack output `ParquetRoleArn`) and `OTEL_S3_BUCKET`,
   and the variable `OTEL_AWS_REGION`.
5. Check that `raw_otlp` sees the files. They sit one folder below each
   partition (`signal=` for CI, `hour=` for laptops), and the table relies on
   Athena reading those subfolders:

   ```sql
   SELECT source, dt, count(*) AS lines FROM otel_agent.raw_otlp
   WHERE dt >= CAST(current_date - INTERVAL '3' DAY AS varchar) GROUP BY 1, 2 ORDER BY 2
   ```

   It should report lines for every recent shipped day. If it reports none, the
   location template needs the extra folder level.
6. Dispatch **OTel Parquet** once with `dry_run`, then once live, and check the
   step summary.

To try any file in the console, `scripts/otel-parquet.sh render <file>` prints it
with the comments removed and the placeholders filled in.

## Hook timing

Claude Code logs one `claude_code.hook_execution_complete` event each time the hooks of
one hook event finish. The conversion keeps its two timing fields (#3172) in the
`attributes` map of `session_events`, so no table column was added and no `ddl` run is
needed:

| Field | Read it with |
|---|---|
| The hook event, for example `Stop` | `element_at(attributes, 'hook_event')` |
| How long its hooks took, in ms | `try_cast(element_at(attributes, 'total_duration_ms') AS bigint)` |

Both are NULL on events collected before the collector kept them, so filter on
`total_duration_ms` being present before counting events for a percentile.

## The saved query

`queries/held-runs-skills-cost.sql` returns one row per held dev-lead run attempt
in the last 30 days:

- **Held** means `run_outcomes.hold_applied = true`. A run that handed off to the
  push job has `hold_applied` NULL (#2709) and is not counted.
- `skills_in_order` lists the `claude_code.skill_activated` skill names. Sessions
  are ordered by their first skill. Events within a session are ordered by
  `time_unix_nano`, then `event_sequence` (events, not traces: ADR-0019
  decision 5). Skill names are real only because `OTEL_LOG_TOOL_DETAILS=1` is
  set. Otherwise they read `custom_skill`.
- `cost_usd` is the run's `claude_code.cost.usage` delta points, summed and
  rounded to cents. It is NULL, not 0, when the run had no Claude session (a full
  engine fallback: see `conclusion`, `fallback` and `fallback_reason`; `engines_used` lists a
  failed or rate-limited call too, so `claude` there does not mean a session ran). `scripts/lib/token-metrics.sh`
  is still the source of truth for cost (ADR-0019 decision 7).
- Joined on `run_id` and `run_attempt`, with LEFT JOINs, so fallback runs stay in
  the result.

## Run features

`queries/run-features.sql` (#2883, part of #2882) returns one row per CI run
attempt, keyed by (`repository`, `workflow`, `run_id`, `run_attempt`), whose last
session event is in the last 30 days. Every anomaly analysis in #2882 reads these
definitions rather than its own. It is built from `session_events`
(`raw_source = 'ci'`) with a LEFT JOIN to `run_outcomes` on all four keys: a run
with no outcome record keeps NULL outcome columns, and a run with no session
event (a full engine fallback) is not listed. Token and cost sums are NULL, not
0, when no event carried the field.

| Column | Definition |
|---|---|
| `persona` | The agent persona from the run's resource attributes (`scripts/lib/otel-attrs.sh`) |
| `ring` | The release ring of the reusable that ran the session |
| `service_version` | The Claude Code version that emitted the events |
| `repository` | The repository the run belongs to (`GITHUB_REPOSITORY`) |
| `workflow` | The workflow name (`GITHUB_WORKFLOW`), not its file or ref |
| `run_id` | The GitHub Actions run ID |
| `run_attempt` | The attempt number; a re-run attempt is its own row |
| `pr_number` | The pull request the run worked on, if any |
| `issue_number` | The issue the run worked on, if any |
| `cost_usd` | Sum of the events' `cost_usd`, rounded to cents; a list-price estimate, not a billed amount |
| `model_turns` | Count of `claude_code.api_request` events: one per model turn |
| `tool_calls` | Count of `claude_code.tool_result` events: one per finished tool call |
| `tool_failures` | `claude_code.tool_result` events with `success = false` |
| `distinct_tools` | Number of different tool names among the tool calls |
| `bash_share` | Bash tool calls / `tool_calls`, a fraction from 0 to 1; NULL for a run with no tool call |
| `subagent_runs` | Count of `claude_code.subagent_completed` events |
| `compactions` | Count of `claude_code.compaction` events |
| `sessions` | Distinct Claude session IDs on the events; a retried or resumed engine call adds one |
| `max_context` | Largest single-turn context: input + cache-read + cache-creation tokens of one `api_request`, as in `otel/grafana/sql/prompt-outliers.sql` |
| `input_tokens` | Sum of uncached input tokens over the `api_request` events |
| `output_tokens` | Sum of output tokens over the `api_request` events |
| `cache_read_tokens` | Sum of cache-read input tokens over the `api_request` events |
| `duration_min` | Minutes from the run's first to its last session event, to one decimal |
| `first_event_ts` | Timestamp of the run's first session event (UTC) |
| `conclusion` | The dev-lead outcome record's conclusion (#2709); the latest record's if there are several |
| `hold_applied` | True when the outcome record applied a hold; NULL with no record or on a push-job handoff |
| `fallback` | True when the outcome record says the run fell back to another engine |
| `unsettled` | True while the run's newest partition (events, or the outcome, assumed the day after the last event if none yet) is inside the 7-day rewrite window (ADR-0019 decision 10); its values can still change |
| `edit_calls` | `claude_code.tool_result` events of the Edit and Write tools (#3037); an edit made through Bash is not seen |
| `termination` | How the run's last engine stage ended (#3151), from the outcome record: see [How a run ended](#how-a-run-ended) |
| `stage_tier` | The tier whose time budget bounded that stage, e.g. `action` |
| `stage_budget_sec` | That budget, in seconds |
| `stage_elapsed_sec` | How long that stage ran, in seconds |

### How a run ended

`run_outcomes` and run features carry four columns for the **last** engine stage of a
dev-lead run (#3151): `termination`, `stage_tier`, `stage_budget_sec` and
`stage_elapsed_sec`. They are NULL for other personas, for a run that called no engine, and for runs
from before #3151. Do not use `conclusion` for this: a stage that times out is
escalated gracefully, and the job reports `success`.

| `termination` | Meaning |
|---|---|
| `completed` | The agent exited 0 |
| `timeout` | The stage ran out of its budget: exit 124, or 137 once the budget was spent (the SIGKILL that follows an ignored SIGTERM) |
| `killed` | Ended by any other signal (137, 143, ...), or its shell was killed before it could log an exit, for example when the run was cancelled |
| `error` | Any other non-zero exit, a rate limit included |
| `job_timeout` | The job reached its `timeout-minutes` before the stage ended |

**Limits.** Only dev-lead's action-tier writer path (`run_writer_with_fallback`) logs
stages, so other personas, and dev-lead's triage, deep and audit calls, are never
classified. Run features start from session events, so a run with an outcome record but
no Claude session event (a Gemini- or Copilot-only run) is not in them, and the
`terminated` detector does not see it.

## Run outliers (median and MAD)

`queries/run-outliers-mad.sql` (#2884, part of #2882) flags a CI run when it is
far from its own persona's normal range, even when it would look ordinary for
another persona. It is built on [Run features](#run-features): that query is
copied into it word for word (Athena has no include), and a test fails if the
copy drifts. It keeps the runs whose first event is in the last `window_days`
days (the `params` CTE at the top; default 14, at most 28).

Each run is scored against two baselines: its persona and run kind, and its
persona, ring and run kind. The run kind is `pr` when the run has a
`pr_number`, `issue` when it has only an `issue_number`, and `none` otherwise;
the query derives it, so run-features is unchanged. For each group and each of
`cost_usd`, `model_turns`, `tool_calls`,
`tool_failures`, `duration_min` and `max_context`, the query takes the median
and the median absolute deviation (MAD, the median of `|value - median|`), on
the log scale `ln(1 + x)`. A metric's robust z-score is
`0.6745 × (ln(1 + value) − log_median) / log_mad`; a run is flagged when any
metric has `|z| ≥ 5.0`. The threshold is `z_threshold` in the `params` CTE
(default 5.0, #2935); the weekly report uses the same value. The raw-scale
median and MAD are output too, for reading; the z-score is never computed from
them.

**Why the log scale (#2914).** All six metrics are heavily right-skewed. On raw
values the MAD stays small while the tail runs far out, so a robust z of 3.5
flagged a fifth of the runs in the first weekly report (#2913), almost all of
them ordinary dev-lead runs. `ln(1 + x)` pulls the tail in, so a flag marks a
run that is far out on a multiplicative scale (several times its persona's
typical run), not merely in the long tail. The `+ 1` keeps a 0 (no tool
failures) finite. The Isolation Forest (#2888) uses the same `log1p` scale.

**Why split by run kind, and why 5.0 (#2935).** On the log scale the MAD
baselines still flagged 100 of 915 runs (10.9%) in the 2026-12-22 report
rerun, against a target of at most 5%. Almost every flag was a dev-lead
`duration_min` or `cost_usd` on the high side: the dev-lead persona mixes two
populations (last 21 days):

| dev-lead runs | Runs | Median duration (min) | p90 duration | Median cost | p90 cost | Median turns |
|---|---:|---:|---:|---:|---:|---:|
| PR runs (`pr_number` set) | 1200 | 0.43 | 2.4 | $0.16 | $0.36 | 5 |
| Issue runs (`issue_number` only) | 243 | 1.3 | 20.1 | $0.35 | $2.33 | 10 |

The persona's median (0.5 min, $0.18) comes from the short PR runs, so an
ordinary issue implementation run (9 min, $1.14) scored as an outlier. Low-side
flags were 0 for every metric. Measured share of runs flagged (this query, 21-day
window, 1510 runs):

| Grouping | `\|z\|` threshold | Runs flagged | Share |
|---|---:|---:|---:|
| persona (before #2935) | 3.5 | 158 | 10.5% |
| persona (before #2935) | 5.0 | 107 | 7.1% |
| persona + run kind | 3.5 | 125 | 8.3% |
| persona + run kind | 4.5 | 72 | 4.8% |
| **persona + run kind** | **5.0** | **57** | **3.8%** |

So both baselines are split by run kind, and the threshold is 5.0.

**Why MAD, not mean and standard deviation.** Run cost is heavily skewed: in #2791
the top 10% of runs carried 49% of the cost. A few very expensive runs pull the mean up and inflate the standard deviation, so a z-score built on
them hides the very runs it should flag. The median and the MAD barely move
when the tail grows, so the baseline stays where the typical run is. 0.6745
scales the MAD to match a standard deviation on normal data. 3.5 is the usual
cut-off for this score (Iglewicz and Hoaglin); this query uses 5.0 because run
metrics are far from normal even on the log scale (see above).

Guards:

- **Fewer than 20 runs** (the #2882 rule): a group (persona and run kind, or
  persona, ring and run kind) with fewer than 20 runs in the window gets no
  z-score and flags nothing. It gets one `too_few_runs` row
  with its run count only. A metric with fewer than 20 values in a group (a
  NULL cost or context) gets no z-score either.
- **MAD of 0:** when more than half of a group's runs share one value (often
  `tool_failures` = 0), the log MAD is 0. The query gives no z-score and does
  not divide, so such a metric flags nothing in that group.

The median and MAD are `approx_percentile` values, as in the other saved
queries. One row per flagged metric of a flagged run, per baseline:

| Column | Definition |
|---|---|
| `row_type` | `flagged` for a flagged run's metric; `too_few_runs` for a group under 20 runs, which has only its key (`baseline`, `persona`, `ring`, `run_kind`) and `group_runs` |
| `baseline` | `persona` (the run against every run of its persona and run kind) or `persona_ring` (against its persona's runs of the same run kind in the same ring) |
| `persona` | The persona the baseline is for |
| `ring` | The ring of a `persona_ring` baseline; NULL for a `persona` baseline |
| `run_kind` | The run kind the baseline is for: `pr` when the run has a `pr_number`, `issue` when it has only an `issue_number`, `none` otherwise (#2935) |
| `group_runs` | Runs in the baseline group in the window |
| `repository` | The run's repository, from run-features |
| `workflow` | The run's workflow name, from run-features |
| `run_id` | The GitHub Actions run ID |
| `run_attempt` | The attempt number; a re-run attempt is scored as its own run |
| `pr_number` | The pull request the run worked on, if any |
| `first_event_ts` | Timestamp of the run's first session event (UTC) |
| `flagged_metrics` | Every metric flagged for this run in this baseline, comma-separated |
| `metric` | The flagged metric this row is about |
| `value` | The run's value of `metric`, as run-features defines it (`cost_usd` is a list-price estimate, not a billed amount) |
| `median` | The group's median of `metric`, to two decimals |
| `mad` | The group's median absolute deviation of `metric` on the raw scale, to two decimals; for reading, not used in `z_score` |
| `log_median` | The group's median of `ln(1 + metric)`, to three decimals |
| `log_mad` | The group's median of `\|ln(1 + value) − log_median\|` over its runs, to three decimals; on a flagged row it is positive before rounding (the z-score guard requires `log_mad > 0`), but a value under 0.0005 rounds to and displays as `0.000` |
| `z_score` | The robust z-score on the log scale, `0.6745 × (ln(1 + value) − log_median) / log_mad`, to two decimals; at least `z_threshold` (default 5.0) in absolute value on a flagged row |
| `conclusion` | The run's outcome conclusion, from run-features |
| `hold_applied` | Whether the run's outcome applied a hold, from run-features |
| `unsettled` | From run-features: true while the run is in the 7-day rewrite window; its values and the baseline can still change |

## Multivariate outlier runs

[`scripts/otel/run_anomalies.py`](../../scripts/otel/run_anomalies.py) (#2888,
part of #2882) flags runs that are unusual in combination, even when no single
measure is extreme: an average cost, say, with an odd mix of turns, tools and
context. It reads the [run-features](#run-features) CSV (download the query's
result from the console) and uses settled rows only (`unsettled = false`).

```sh
pip install --require-hashes --only-binary ":all:" -r requirements/ci/otel-anomaly.txt
python3 scripts/otel/run_anomalies.py --top 10 run-features.csv
```

- **Per persona, at least 200 settled runs.** A persona with fewer is listed as
  `skipped: n runs` and not modelled.
- **The model.** A scikit-learn `IsolationForest` with a fixed `random_state`,
  so the same CSV gives the same list. Its features are the log (`log1p`) of
  `cost_usd`, `model_turns`, `tool_calls`, `tool_failures`, `duration_min` and
  `max_context`, plus `bash_share`, `distinct_tools`, `subagent_runs` and
  `compactions` as they are. An empty value is filled with the persona's median.
- **The output.** For each persona, the top N runs (`--top`, default 10) by
  anomaly score: higher is more unusual; about 0.5 is ordinary. `est_cost_usd`
  is the list-price estimate from the query, not a billed amount. Each run
  names its three most deviant features, as robust z-scores against the
  persona's medians, (x − median) / (1.4826 × MAD), on the same log scale the
  model sees. When more than half of a persona's runs share one value (MAD = 0,
  common for `compactions`), 1.2533 × the mean absolute deviation is used
  instead. These say why a run stands out without SHAP. They do not explain the
  forest, and the features named need not be the ones it split on.

**When to trust it.** Only alongside the per-persona MAD baselines (#2884), and
only as a candidate list for a person to triage. It always returns N runs, even
when nothing is wrong, and its score has no threshold that means "anomalous". A
run it lists that the baselines do not flag is worth a look; it is not a finding
until a person has read the run and named a cause. It learns from the window it
is given, so a fault common enough to be normal in that window is not flagged.

The output names repositories and run IDs. Some repositories are private
(#2882): when copying rows into an issue, which is public, give a private
repository's runs only as a count.

## Change points (per-persona daily series)

`queries/persona-daily-series.sql` and
[`scripts/otel/changepoints.py`](../../scripts/otel/changepoints.py) (#2885, part
of #2882) answer: *did a persona's cost or behaviour shift and stay shifted, and
which Claude Code version or ring change does the shift line up with?*

### The query

One row per (`day`, `persona`) over the last 30 days. Runs are the run-features
runs ([Run features](#run-features)), with the same definitions; a run's day is
the event date of its last session event (UTC).

| Column | Definition |
|---|---|
| `day` | The event date (UTC) of the runs' last session event |
| `persona` | The agent persona, as in run-features; `(no persona)` when it has none, as in prompt-cache.sql and the issue keys |
| `runs` | Run attempts that day; the day count of the cost and turns series |
| `outcome_runs` | Of those, runs with an outcome record (dev-lead only); the day count of the rate series |
| `p50_cost_usd` | approx_percentile 0.5 of the runs' `cost_usd`, rounded to cents |
| `p90_cost_usd` | approx_percentile 0.9 of the runs' `cost_usd`, rounded to cents |
| `p90_model_turns` | approx_percentile 0.9 of the runs' `model_turns`, to one decimal |
| `hold_rate` | Runs with `hold_applied` true / `outcome_runs`; NULL when `outcome_runs` is 0 |
| `failure_rate` | Runs whose `conclusion` is not `success` / `outcome_runs`; NULL when `outcome_runs` is 0 |
| `fallback_rate` | Runs with `fallback` true / `outcome_runs`; NULL when `outcome_runs` is 0 |
| `cache_sessions` | Sessions whose first main-thread API request is in one of the day's runs; the day count of `p50_turn1_write_tokens` (#3040) |
| `cache_write_cost_share` | What the day's cache writes cost / the runs' cost, over requests with a cost and a known price, as in [Prompt cache](#prompt-cache); a fraction |
| `p50_turn1_write_tokens` | approx_percentile 0.5 of the cache-write tokens of those sessions' first main-thread request |
| `service_versions` | The distinct Claude Code versions of the day's runs, sorted, `;`-separated |
| `rings` | The distinct release rings of the day's runs, sorted, `;`-separated |
| `settled` | False when any of the day's runs is `unsettled` in run-features: its values can still change |

Run it in the console (or as the saved query), download the result as CSV, and
pass the file to the script.

### The method

```sh
scripts/otel/changepoints.py [--threshold H] [--drift K] [--baseline-days B] \
  [--include-unsettled] persona-daily-series.csv     # or - for standard input
```

Standard library Python only. Each persona has eight series: `p50_cost_usd`,
`p90_cost_usd`, `p90_model_turns` and `cache_write_cost_share` (day count
`runs`); `hold_rate`, `failure_rate` and `fallback_rate` (day count
`outcome_runs`); and `p50_turn1_write_tokens` (day count `cache_sessions`). A series runs
from the persona's first day to its last day among the rows used (settled rows
unless `--include-unsettled`).

1. **Settled rows only.** Rows with `settled = false` are dropped first, unless
   `--include-unsettled`.
2. **Enough data.** A day under 20 runs (a missing calendar day counts as 0
   runs) is left out, and the series is tested over the days that remain
   (#3030). Before #3030, one thin day blanked the whole series: dev-lead's
   first day of ingest had 16 runs, so the detector never tested anything. A
   series is reported as `insufficient data` and is not tested when it has
   fewer than 14 days, when fewer than 14 days remain, or when more than a
   quarter of its days are under 20 runs. A day with enough runs but no value
   also makes it `insufficient data`. A rate series with no value on any day (every persona but dev-lead)
   is not a series and is not reported at all; a cost or turns series with
   none is reported as `insufficient data`.
3. **Noise.** sigma is the median absolute day-to-day difference / 0.954. A step
   in the level is one large difference among many, so it barely moves sigma.
4. **Two-sided CUSUM, self-starting.** From the segment's day B on, each day is
   compared with the mean of every earlier day of the segment:
   `z = (x - mean) / (sigma * sqrt(1 + 1/n))`, `S+ = max(0, S+ + z - K)`,
   `S- = max(0, S- - z - K)`. A shift is found when either sum passes H.
5. **Date.** The change point is the first day of the new level: the split of
   the segment, up to the alarm day, into two levels that leaves the least
   squared error. The next segment starts there; repeat until the end.

| Flag | Default | Effect |
|---|---|---|
| `--threshold H` | 5 | Decision threshold, in sigmas. Higher: fewer false alarms, slower detection |
| `--drift K` | 1 | Slack per day, in sigmas: about half the smallest shift worth catching (1 targets a shift of 2 sigma). Lower catches smaller shifts, with more false alarms |
| `--baseline-days B` | 7 | Days a segment has before its first test day. A change in the first B days of the series, or of B days after another change point, is not found |
| `--include-unsettled` | off | Also use the days still inside the 7-day rewrite window |

At the defaults, on simulated normal noise over 23 days, about 1 series in 60
raises a false alarm, and a 3-sigma shift with 8 days after it is found about
9 times in 10, dated within a day about 85% of the time. With
`--drift 0.5` the false-alarm rate is about 1 series in 14.

### Reading a result

The output is tab-separated, one line per series, or one per change point:
`result  persona  series  date  before  after  nearby`.

| `result` | `date` | `before`, `after` | `nearby` |
|---|---|---|---|
| `change` | First day of the new level | Mean of the series over the segment before and after the change point (cost in dollars to cents, turns to one decimal, rates as a fraction) | Every `service_version` or `ring` change within 2 days of the date, as `service_version A -> B on DAY`; empty when there is none |
| `no change` | The series' `first..last` day (days under 20 runs inside it were left out) | empty | empty |
| `insufficient data` | The affected days: `first..last` when the series is too short, else the days under 20 runs or with no value, comma-separated | empty | Why: `N days, fewer than 14`, `N of M days under 20 runs`, or `no value on DAYS` |

A version change reads as the day-to-day change in `service_versions`: a day
on which both versions ran shows as `2.1.40 -> 2.1.40;2.1.41`, then
`2.1.40;2.1.41 -> 2.1.41`. A change point with a version or ring change beside
it is a candidate cause, not a proof: check the runs of the days either side
in `run-features.sql`. A shift in several series of one persona on the same
day, or one that lines up with a release, is worth more than a lone change
point in a single series, which at the defaults is a false alarm about once in
60 series. The script exits 0 whether or not it finds a change point, and 2 on
a bad flag or a malformed file.

## Cost per successful outcome

`queries/cost-per-outcome.sql` (#2887, part of #2882) shows where spend does not
turn into a clean result. It is built on [run features](#run-features): its
`run_events` and `outcomes` CTEs are that query's, line for line, trimmed to the
columns it needs, over the same 30 days and with the same `unsettled` rule. An
attempt is one run-features row, so a full engine fallback (no session event) is
not counted. A run with no outcome record (every persona but dev-lead) is an
attempt that is never successful, held or failed. Costs are Claude Code's
list-price estimates, not billed amounts.

One result, four grains:

- `persona`: one row per persona.
- `persona_repository`: one row per persona and repository.
- `work_item`: one row per work item with a successful attempt in range. A work
  item is the PR the run carries, else its issue, within a repository; every
  persona's attempts on it count. Attempts before the window are not seen.
- `work_item_no_success`: the same, for work items with no successful attempt in
  range, reported apart.

**No ratio under 20 attempts** (the #2882 rule): `cost_per_success_usd` is NULL
for a smaller group; read its counts and sums only.

**Private repositories never appear by name.** The tables carry no visibility,
so the query lists the org's public repositories in its `public_repositories`
CTE and fails closed: any other repository, a NULL one, and every `*-ghsa-*`
advisory fork read `private`. A private work item loses its kind and number, so
all of them fold into one `private` row per grain (and one per persona in
`persona_repository`). When a repository is made private, take it off the list
before the next run; a new public repository shows as `private` until it is
added. The registered saved query holds a rendered copy of that list, so editing
the file does not change it. After any change to `public_repositories`, update the
saved copy (do not run `create-named-query` again: that makes a second query that
keeps the old list):

```sh
id=$(aws athena list-named-queries --work-group otel \
  --query 'NamedQueryIds' --output text | tr '\t' '\n' | while read -r q; do
    n=$(aws athena get-named-query --named-query-id "$q" --query 'NamedQuery.Name' --output text)
    [ "$n" = cost-per-outcome ] && echo "$q"
  done)
aws athena update-named-query --named-query-id "$id" --name cost-per-outcome \
  --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/cost-per-outcome.sql)"
```

Until it is updated, the saved copy can still name a repository that is now private.

| Column | Definition |
|---|---|
| `grain` | `persona`, `persona_repository`, `work_item` or `work_item_no_success` |
| `persona` | The agent persona; NULL on the work-item grains, which count every persona |
| `repository` | The repository, or `private` for any repository not in `public_repositories`; NULL on the `persona` grain |
| `work_item_kind` | `pr` or `issue`, on the work-item grains; NULL for the `private` row |
| `work_item_number` | The PR or issue number, on the work-item grains; NULL for the `private` row |
| `work_items` | Work items in the row: 1 for a public work item, the count for the `private` row; NULL on the persona grains |
| `attempts` | Run attempts in the group |
| `successful_attempts` | Attempts whose outcome `conclusion` is `success` and whose `hold_applied` is false; a NULL hold (push-job handoff) is unknown and not counted |
| `held_attempts` | Attempts with `hold_applied` true, a held success included |
| `failed_attempts` | Attempts whose outcome `conclusion` is not `success` (`failure` or `cancelled`) |
| `fallback_attempts` | Attempts whose outcome record says the run fell back to another engine |
| `cost_usd` | Total cost of the attempts, rounded to cents; a list-price estimate, not a billed amount |
| `successful_cost_usd` | Cost of the successful attempts, rounded to cents |
| `cost_per_success_usd` | `cost_usd` / `successful_attempts`, for a group of at least 20 attempts; NULL below that or with no success |
| `cost_to_first_success_usd` | On the `work_item` grain: cost of the work item's attempts up to and including its first successful one, in the order they ran; NULL elsewhere |
| `unsettled` | True when any attempt in the row is unsettled (see [Run features](#run-features)); its values can still change |

## Tool loops

`queries/tool-loops.sql` (#2886, part of #2882) measures three things per
Claude session, from `session_events` alone, ordered by `time_unix_nano` with
`event_sequence` as the tie-breaker: the longest run of results from the same
tool, the longest streak of failed tool results, and the model turns that retry
a tool that just failed. The query's header defines each.

**Thresholds relative to the persona (#2914).** A measure trips when it is at
or above **both** its fixed floor and its persona's p99:

- the floors are the `params` CTE: `min_same_tool_run` 8,
  `min_failure_streak` 4, `min_retries_after_failure` 6;
- the p99 is `approx_percentile(…, 0.99)` of the measure over the
  substantive sessions (at least `min_same_tool_run` tool results, flagged or
  not) of that persona, ingest source (`raw_source`) and run kind (`pr`,
  `issue` or `other`) in the 30-day window, so laptop sessions never move a CI
  persona's p99 (#3026);
- a run kind with fewer than 20 such sessions (`min_persona_sessions`, the
  #2882 rule) uses the persona's p99 over all its substantive sessions; a
  persona under 20 has no p99 and uses the floor only.

A session is listed when any measure trips. One fixed floor alone flagged a
fifth of the runs in #2913: dev-lead runs Bash many times in a row by design,
so 8 same-tool results is normal for it. The p99 moves the bar to where that
persona's own sessions become unusual; the floor stops a quiet persona from
flagging a run of 3. The weekly report applies the same rule per measure.

**Why substantive sessions, per run kind (#3026).** Over every session,
dev-lead's same-tool p99 was 26: half its sessions make a handful of tool
calls and pulled it down. Issue runs implement and chain Bash much longer than
PR runs (p99 50 against 25 over sessions with at least 8 tool results), so one
bar flagged ordinary implementation runs. With the split, the flagged dev-lead
CI sessions over 30 days fell from 29 ($84) to 10 ($22).

| Column | Definition |
|---|---|
| `raw_source` .. `issue_number` | The run identity (`raw_source`, `repository`, `workflow`, `persona`, `run_id`, `run_attempt`, `pr_number`, `issue_number`); NULL `run_id` for a laptop session |
| `session_id` | The Claude session |
| `longest_same_tool_run` | Longest run of consecutive tool results from one tool |
| `longest_same_tool_run_p99` | The baseline p99 of `longest_same_tool_run` (run kind, else persona); NULL under 20 sessions |
| `longest_failure_streak` | Longest run of consecutive failed tool results, of any tool |
| `longest_failure_streak_p99` | The baseline p99 of `longest_failure_streak` (run kind, else persona); NULL under 20 sessions |
| `retries_after_failure` | Model turns whose next tool call repeats a tool that failed 1 to 3 events before |
| `retries_after_failure_p99` | The baseline p99 of `retries_after_failure` (run kind, else persona); NULL under 20 sessions |
| `persona_sessions` | Substantive sessions of the persona and source in the window, the persona p99's sample |
| `run_kind` | `pr`, `issue` or `other`: the run kind the baseline is split by |
| `tool_results` | The session's tool results; at least `min_same_tool_run` makes it part of the baseline |
| `cost_usd` | The session's cost, to cents; a list-price estimate, not a billed amount |
| `model_turns` | The session's `api_request` events |
| `loop_tool_names`, `failure_streak_tool_names`, `retry_tool_names` | The tools behind each measure, sorted; empty when it is 0 |

## What tool-loops.sql cannot see

`queries/tool-loops.sql` sees which tool ran, whether it succeeded, and in what
order and when. It does not see what the tool was asked to do. The collector's
allowlist ([`../collector.yaml`](../collector.yaml)) deletes Bash command text
and tool inputs (`full_command`, `bash_command`, `tool_parameters`,
`tool_input`) before anything leaves the runner. They can hold secrets, file
contents and private paths, and the redacted data is treated as public while it
exists (ADR-0019). So the query can show eight `Bash`
results in a row, or four failures, but it cannot tell a test re-run from eight
different commands, or say which command failed. To find out, open the run's
log. Do not add a key to the allowlist for this (#2886).

## Work-item churn

`queries/work-item-churn.sql` (#3037, part of #2882) shows which PRs and issues
keep being picked up. The other analyses count a run as a success when its job
concludes `success` with no hold, which is 98% of dev-lead runs, so a PR that
takes 30 successful passes trips none of them. In the week of 2026-12-20 to
2026-12-26, 37 of the 204 PRs dev-lead worked on had 10 or more runs: 612 runs
and $149, about a third of its spend (list-price estimate).

One row per work item (the PR the run carries, else its issue, within a
repository) and 7-day week, for the current week and the 4 before it. A run is
a [run-features](#run-features) row and belongs to the week of its first event;
every persona's runs count, whatever they concluded. The result names private
repositories, so give their rows only as counts in anything public.

| Column | Definition |
|---|---|
| `week_start` | The Monday (UTC) the 7 days start on |
| `repository` | The repository the work item is in |
| `work_item_kind` | `pr` or `issue` |
| `work_item_number` | The PR or issue number |
| `runs` | Run attempts on the work item whose first event is in the week |
| `cost_usd` | Their total cost, rounded to cents; a list-price estimate, not a billed amount |
| `no_edit_runs` | Runs with no Edit or Write tool result (`edit_calls` = 0) |
| `no_edit_share` | `no_edit_runs` / `runs`, a fraction from 0 to 1. An upper bound on runs that changed nothing: a run can also edit through Bash, which the telemetry cannot see |
| `short_runs` | Runs with 2 model turns or fewer |
| `short_run_share` | `short_runs` / `runs`, a fraction from 0 to 1 |
| `unsettled` | True when any run in the row has events inside the 7-day rewrite window; its values can still change |

The two shares are over every run on the item, not a sample, so the 20-run
minimum of #2882 does not apply; the counts are beside them.

The [weekly report](#weekly-anomaly-report) and the `churn`
[investigation issue](#investigation-issues) take the same measures from the
run features they already hold, not from this query, so the job runs no extra
query. The report's table covers its 14 settled days; the investigation issue
also counts the runs since, up to the day of the report (#3103).

## Prompt cache

`queries/prompt-cache.sql` and
[`scripts/otel/prompt_cache.py`](../../scripts/otel/prompt_cache.py) (#3040, part
of #2882) answer: *how well does each persona reuse the prompt cache, and which
cache TTL do its request gaps call for?* The [weekly report](#weekly-anomaly-report)
prints both. Tests: `tests/otel_prompt_cache.bats`.

The query reads CI API requests whose event date is in the report's window
(today − 21 .. today − 8). Main thread means no `agent_name`: the TTL setting
covers only that. `grain` is `persona_model` or `persona`; a column that does not
apply to the row is NULL.

| Column | Grain | Definition |
|---|---|---|
| `grain`, `persona`, `model` | both | What the row is about; `model` is NULL in a `persona` row. A NULL persona is `(no persona)` |
| `requests`, `sessions` | both | API requests and distinct sessions; main thread only in a `persona` row |
| `hit_ratio` | `persona_model` | Cache reads / (input + cache reads + cache writes), a fraction |
| `cost_usd` | `persona_model` | The requests' cost, a list-price estimate |
| `write_cost_usd` | `persona_model` | What the cache writes cost: 1.25x the input price for a 5-minute write, 2x for a 1-hour one. The lifetime is the reported split, else what `cost_usd` implies. Fast mode is not modelled |
| `write_cost_share` | `persona_model` | `write_cost_usd` / the cost of the requests with a known price, a fraction |
| `turn1_sessions` | both | Sessions whose first main-thread request is in the row |
| `p50_turn1_write_tokens` | both | The median tokens those requests wrote; NULL under 20 sessions |
| `rebuilds_over_ttl` | `persona_model` | Main-thread requests after a pause longer than the session's cache lifetime (5 or 60 minutes, the one most of its writes used) that wrote to the cache and read less than the request before had cached |
| `write_tokens` | `persona_model` | Cache-write tokens |
| `write_5m_tokens`, `write_1h_tokens` | `persona_model` | Of those, the ones reported with each lifetime (#3039). Both 0: not reported |
| `gaps_under_5m`, `gaps_5_60m`, `gaps_over_60m` | `persona` | Requests by the time since the session's previous request on the same model; for a session's first, since the persona's previous request on that model in the same repository. None before it counts as over 60 minutes |
| `cacheable_tokens` | `persona` | Cache reads plus cache writes |
| `reread_under_5m_tokens`, `reread_5_60m_tokens` | `persona` | Of those, the prefix that was cached before a gap of that length, so that a long enough TTL would have re-read it. For a session's first request, the prefix is estimated as the median turn-1 read of the persona's sessions that read any, capped at that request's own turn-1 prefix (read plus written) |
| `input_usd_per_mtok` | `persona` | The input price, averaged over the cacheable tokens |
| `read_price_ratio` | both | The cache-read price over the input price, from `scripts/lib/model-pricing.tsv`, weighted by the input price of the cacheable tokens: 0.1 on most models, 0.05 on Opus and Sonnet 5.5/5.6. NULL when no price is known |

**Cross-session reuse.** A session's first request has no earlier request of its
own, so its gap is measured from the persona's previous request on the same model
**in the same repository**, and it is credited the shared prefix (the median
turn-1 read) **capped at its own turn-1 prefix** (`least(rd + wr, prefix)`, what it
read plus what it wrote). The repository partition guards against crediting reads that
could not have happened: dev-lead runs in many repositories at once, and each has its own
prefix (CLAUDE.md, tools), so a session in one repository does not warm the cache for
another. The cap counts writes as well as reads on purpose: under a 5-minute TTL a
session that starts 10 minutes after the last one finds the cache expired and reads
nothing, and capping at the read would hide exactly the reuse a 1-hour TTL would buy.

**The TTL recommendation** is the cheapest of `none`, `5m` and `1h` for those
tokens, with reads priced at `read_price_ratio` (0.1 where it is NULL, and the
report says so), by the break-even rule in
[`docs/prompt-cache-ttl.md`](../../docs/prompt-cache-ttl.md#break-even-rule). It
needs `cachettl`.`min_sessions` sessions.

## Model mix

`queries/model-mix.sql` and
[`scripts/otel/model_mix.py`](../../scripts/otel/model_mix.py) (#3044, part
of #2882) answer: *does each task tier use the right model for its work?* The
[weekly report](#weekly-anomaly-report) lists the models that stand out, and the
Agent KPIs dashboard shows the whole table for any time range
([`../grafana/sql/model-mix.sql`](../grafana/sql/model-mix.sql)). Tests:
`tests/otel_model_mix.bats`.

The query reads the API requests of CI runs whose first request is in the report's
window (today − 21 .. today − 8). `grain` is `persona_tier_model`, or
`persona_model` for the same over every tier.

| Column | Definition |
|---|---|
| `grain`, `persona`, `model` | What the row is about. A NULL persona is `(no persona)` |
| `tier` | The engine's task tier: `triage`, `deep`, `audit`, `action`, `single`, `duck` or `adjudicate`. `(not recorded)` for events from before #3044 and calls outside a tier; NULL in a `persona_model` row |
| `work_item_kind` | `pr` when the run carries a PR number, else `issue` when it carries an issue number, else `none` |
| `runs` | Run attempts in which the model answered at least once in the row's tier. A run with two models counts in both rows |
| `model_turns` | API requests |
| `cost_usd` | Their cost, a list-price estimate |
| `cost_per_run_usd` | `cost_usd` / `runs`: what the model costs in a run that uses it |
| `turns_per_run` | `model_turns` / `runs` |
| `p50_output_tokens`, `p95_output_tokens`, `p99_output_tokens` | Percentiles of the output tokens of one request |
| `persona_runs` | The persona's runs on that kind of work item, on any model |
| `persona_median_run_cost_usd` | The median cost of those runs, each on all its models |
| `cost_ratio` | Cost per run / that median, from unrounded costs |

A rate, percentile, median or ratio is NULL under 20 runs.

**The rule.** The report lists each `persona_model` row whose `cost_ratio` is more
than 3, with its run count. Models with no ratio are named with their run count
and not judged. A listed model is a candidate to look at, not a verdict: a tier
can get the harder work.

**Where the tier comes from.** `scripts/engine.sh` adds `tier` to
`OTEL_RESOURCE_ATTRIBUTES` for each Claude call, and the persona runner sets it for
its one call. The conversion keeps it in the `attributes` map, so no table column
was added and no `ddl` run is needed.

**Haiku 5.5 costs 5x more above 100,000 input tokens.** The step depends on the size of
each request (input, cache reads and cache writes together) and applies to all of its
tokens: input goes from $0.10 to $0.50 per million and output from $0.50 to $2.50
([`model-pricing.tsv`](../../scripts/lib/model-pricing.tsv)). About 5% of the current
Haiku requests exceed 107K input tokens (CI, 2026-12-20 to 26), so an estimate of the
swap from Haiku 4.5 (#2113) at the base price alone is too low.

## Laptop sessions

`queries/laptop-sessions.sql` and
[`scripts/otel/laptop_sessions.py`](../../scripts/otel/laptop_sessions.py) (#3043,
part of #2882) answer: *what do laptop sessions and the subagents they start
cost, and is this week unusual?* Every other analysis here reads CI only. The
[weekly report](#weekly-anomaly-report) prints the answer. Tests:
`tests/otel_laptop_sessions.bats`.

The query reads laptop API requests over the 35 newest settled event dates
(today − 42 .. today − 8), one row per week, session and agent type:

| Column | Definition |
|---|---|
| `weeks_ago` | The 7-day week: 0 is the newest settled one (today − 14 .. today − 8). 0 and 1 are the report's window; 1 to 4 are the baseline |
| `session_hash` | The first 10 hex digits of the SHA-256 of the session ID. To find a session in the store: `substr(lower(to_hex(sha256(to_utf8(session_id)))), 1, 10)` |
| `agent_type` | The subagent type (`agent_name`), or `main` for the main thread |
| `first_day` | The first event date in the row |
| `requests` | API requests |
| `cost_usd` | Their cost, a list-price estimate |

The section holds a row per agent type (sessions, requests and cost in the
window; the newest week's cost and the 4-week median), and the 10 costliest
sessions with their **fan-out ratio**: subagent requests over main requests, `n/a`
when the session made no main request in the window.

**The detection** judges the newest settled week. An agent type is compared with
its own median weekly cost over the 4 weeks before, where a week without the type
counts as $0, so a type that is new or rare is judged by the dollar floor alone. A
session has no history of its own, so it is compared with the median cost of one
laptop session in one week over the same 4 weeks. A session that runs into a
second week is judged on each week's cost.

**Turning it on.** It ships off (`laptop`.`enabled`). While it is off, the section
lists what it would have filed. After a week of that has been reviewed, adjust the
thresholds if needed and set `enabled` to `true` in
[`otel/anomaly-thresholds.json`](../anomaly-thresholds.json).

**Privacy.** The report is a public issue. The query reads no persona (a desk
persona is `desk:<repository>`), repository or user field, and returns a session
only as a hash; do not add one. Subagent type names **are** printed, like any
agent name: do not name a subagent after a private repository, a customer or a
person. A name with anything but letters, digits and `_.:-` is folded into
`(other)`.

## Observability cost

`queries/observability-cost.sql` and
[`scripts/otel/observability_cost.py`](../../scripts/otel/observability_cost.py)
(#3106) answer: *what does watching the agents cost?* The Agent cost dashboard shows
the AWS part per day. The [weekly report](#weekly-anomaly-report) gives all three parts
for its window. Tests: `tests/otel_observability_cost.bats`.

| Part | Source | What it is |
|---|---|---|
| AWS | `otel_agent.aws_cost`, the AWS cost export | Billed cost before credits, refunds and tax |
| Runner time | The Actions API | Minutes from start to last update of every finished run of this repository's `otel-*` workflows created in the window, waiting for a runner included. $0.00: GitHub's standard runners are free for a public repository |
| Agents acting on telemetry | The report's [run features](#run-features), matched with issues and PRs from the GitHub API | Cost and tokens of the settled CI runs, of any persona, on an issue labelled `otel-anomaly`, `otel-anomaly-report` or `otel-surge`, or on a PR whose branch dev-lead named after one (`dev-lead/issue-<number>-...`). A list-price estimate. The tokens are input, output and cache reads; run features carry no cache writes |

A part the report could not read says so; it is never shown as 0. The dashboard has
the AWS part only: no table says how long the workflows ran or which issues are about
telemetry.

The query's columns, one row per day, service and attribution:

| Column | Definition |
|---|---|
| `day` | The day (UTC) of the usage, one of the last 35 whole days. AWS can still correct a recent day |
| `service` | The AWS service: Amazon S3, Amazon Athena, AWS Glue, Amazon Managed Grafana, or the product code of any other tagged one |
| `attribution` | `tag`: the line item carries `workload=agent-observability`. `account`: a Glue or Managed Grafana line item without it, in the pipeline's account. A Glue database cannot be tagged, so that is all of the account's Glue, an upper bound |
| `cost_usd` | Billed cost in dollars before credits and refunds, to 6 decimals: a day of S3 is a fraction of a cent, so round only the sum |
| `credit_usd` | Credits and refunds applied to the same rows, in dollars, to 6 decimals; negative or zero. Kept apart so the gross cost shows what observability uses even while a credit pays for it |

Setup, by a maintainer: [`../aws/README.md`](../aws/README.md#observability-cost-3106).

## Hooks soak

`queries/hooks-soak.sql` (#3131) computes the hook measures that the soak decision
(#2820) asks for, from the four `run_outcomes` columns #3114 added, and the hook
overhead from `session_events` (see [Hook timing](#hook-timing)). Tests:
`tests/otel_parquet.bats`.

Set the window by editing the two dates in both of the query's `event_date BETWEEN`s (both included, UTC), and the same end date in the settled test (a test fails if any differ). They are literals so Athena prunes partitions. A ring
has data only from the day its channel tag got #3114, so start on the first full
day after that. The query returns one row per ring and one overall row, each followed by
one row per hook event that ran there. On those rows only `hook_executions`,
`hook_p95_ms` and `settled` are filled in: the other measures belong to the ring, so
they are NULL. They are also NULL for a ring with hook events but no outcome record.

| Column | Definition |
|---|---|
| `ring` | The release ring that ran the pass; `(all)` for the overall row, `(none)` for records with no ring |
| `hook_event` | The hook event the row's two hook columns cover, for example `Stop`; `(all)` for every one, `(none)` for timed events whose name the collector did not know |
| `fix_reviews_passes` | Run attempts with `intent = 'fix-reviews'`. A handoff's two records are one |
| `unknown_block_passes` | Those with a NULL `cc_blocks`: the hook left no heartbeat, so whether it blocked is unknown, not 0 |
| `blocked_passes` | Those with `cc_blocks >= 1` |
| `self_corrected_passes` | Blocked passes whose `cc_verdict` is `applied`. `partial`, or no verdict, is not |
| `self_correction_rate` | `self_corrected_passes` / `blocked_passes`. #2820: go at 0.40 or more, drop below 0.15 |
| `continuations_per_blocked_pass` | The mean of `cc_blocks` over blocked passes. #2820: below 1.2 |
| `rate_limited_runs` | Run attempts of any intent with a `rate_limit_source` |
| `structured_only_runs` | Those the StopFailure hook alone classified (`structured`) |
| `both_runs` | Those the hook and the output regex both classified (`both`) |
| `regex_only_runs` | Those the regex alone classified (`regex`) |
| `structured_share` | (`structured_only_runs` + `both_runs`) / `rate_limited_runs`. #2820: 0.95 or more |
| `hook_executions` | `claude_code.hook_execution_complete` events with a duration. Events collected before #3172 reached the ring have none and are not counted |
| `hook_p95_ms` | The p95 of `total_duration_ms` over them, in ms (`approx_percentile`): how long all the hooks of one hook event took together. #2820: below 2000. Judge each hook event's own row: in `(all)`, a frequent fast hook hides a rare slow one |
| `settled` | False until the window's last date is outside the 7-day rewrite window; the same for every row, since later window days can still add or rewrite a quiet ring's records |

The rate, the mean, the share and the p95 are NULL when their denominator is under 20.

## Weekly anomaly report

[`.github/workflows/otel-anomaly-report.yml`](../../.github/workflows/otel-anomaly-report.yml)
(#2889, part of #2882) runs the five analyses above once a week (Mondays, and on
dispatch) and opens one issue, `OTel anomaly report YYYY-MM-DD`, labelled
`otel-anomaly-report`. The date is the Monday of the week the run falls in;
a second run in the same week updates that issue, even a closed one, and never
opens another. A detection that crosses its threshold opens its own
investigation issue for dev-lead (#2910, see [Investigation issues](#investigation-issues));
the report ends with a checklist for the person triaging the rest.

Logic: [`scripts/otel-anomaly-report.sh`](../../scripts/otel-anomaly-report.sh)
(queries, the two scripts, the issue) and
[`scripts/otel/anomaly_report.py`](../../scripts/otel/anomaly_report.py) (the
report). Tests: `tests/otel_anomaly_report.bats`.

**The window.** The 14 newest settled days: runs whose first event is in
today − 21 .. today − 8 and whose `unsettled` is false. Each analysis keeps
only flags on those runs. The `churn` [investigation issues](#investigation-issues)
are the exception: they also count the runs since, up to today (#3103).

| Analysis | How the report runs it | A run is flagged when |
|---|---|---|
| [Run outliers (median and MAD)](#run-outliers-median-and-mad) | `window_days` raised from 14 to 21, so it covers the window; the baseline then also holds the newest, unsettled week | any metric has `\|z\| ≥ 5.0` (`z_threshold`) on the `ln(1 + x)` scale, against its persona and run kind or persona, ring and run kind; the report also drops a flagged row under 5.0, from a saved query registered before #2935 |
| [Multivariate outlier runs](#multivariate-outlier-runs) | `run_anomalies.py --top 5` over the windowed run features | it is in its persona's top 5 (a candidate list, not a threshold) |
| [Change points](#change-points-per-persona-daily-series) | `changepoints.py` at its defaults over the settled days | a change point dated in the window is listed, not counted as a run |
| [Tool loops](#tool-loops) | as saved; CI sessions only | any of its three measures reaches both its floor and its persona's p99 |
| [Cost per successful outcome](#cost-per-successful-outcome) | as saved | its work item had no successful attempt and 2 or more failed or held attempts |

**Layout.** A summary table (runs analysed, runs flagged by each method,
personas skipped for low volume), then clusters, then change points with the
Claude Code version or ring change beside them, then **Prompt cache** (#3040, see
[Prompt cache](#prompt-cache)): a row per persona and model, and the recommended
TTL per persona, then **Model mix** (#3044, see [Model mix](#model-mix)): the models that
cost over 3x their persona's median run, then **Churn** (#3037): the 10
work items with the most runs in the window (at least 2), with their cost, no-edit
share, share of runs with 2 turns or fewer and state on GitHub (`open`, `merged` or
`closed`, or `unknown` when it could not be read; #3103); private ones only as a count. Then
**Laptop sessions** (#3043, see [Laptop sessions](#laptop-sessions)) and
**Observability cost** (#3106, see [Observability cost](#observability-cost)).
Then single flags (folded) and the checklist. A **cluster** joins runs that share persona, flagged metric and
tool (the metric of an Isolation Forest flag is its most deviant feature; only
tool loops carry a tool). One is listed when it has two or more runs, or one run
flagged by two or more methods. Its one-line hypothesis is a rule of thumb from
the methods and metrics, not a diagnosis. A week with no flag is one line, plus the Prompt cache and Model mix sections, and the Churn section when
any work item had 2 or more runs.

the methods and metrics, not a diagnosis. A week with no flag is one line, plus the Prompt cache section, the Churn section when
any work item had 2 or more runs, and the Laptop sessions section when there was one.

**Privacy.** The issue is public. A repository is named only when it is on the
`public_repositories` list of `queries/cost-per-outcome.sql` and is not a
`*-ghsa-*` fork; any other repository's runs, PRs and work items are given only
as counts. Every line is scrubbed of ARNs, `s3://` URIs, the bucket name and
12-digit numbers. The raw query results stay on the runner; only the report
leaves it.

**Identity.** The job assumes its own read-only role, `otel-anomaly-report`, in
its own workgroup, `otel-report`, whose results go to
`athena-results/anomaly-report/`. Its only other write is its results table,
`parquet/anomaly_results/` ([`../aws/README.md`](../aws/README.md#weekly-anomaly-report-one-time-setup-2889)).
Until that role is deployed and its secret set, the workflow runs dry-run: it
prints the window and the queries, makes no AWS call and opens no issue.

**Stored results (#2907).** Each live run also writes the week's change points
and Isolation Forest runs to `otel_agent.anomaly_results`
([`ddl/60-anomaly_results.sql`](./ddl/60-anomaly_results.sql)), shown on the
Anomalies dashboard beside the SQL analyses. It writes one row per change point
dated in the window, per flagged run (its rank, score and three most deviant
features), and per "insufficient data" series or "skipped" persona, as one CSV:
`parquet/anomaly_results/run_date=<the run's UTC date>/anomaly_results.csv`. The
upload goes to that fixed key, then every other object in the partition is
deleted, so a rerun on the same day replaces the partition and never appends.
A failed upload deletes nothing. A run in which either script did not run
stores nothing, so the day's earlier results stay. The bucket is taken from the
workgroup's enforced result location and is never printed. The table holds
repository names as they are: it is in the private store, read only by the
private Grafana workspace, and never published. Add the table once with
`scripts/otel-parquet.sh ddl` (see [Apply](#apply-maintainer-once): `CREATE ...
IF NOT EXISTS`, so the other tables are left alone). A live or offline build also
leaves the rows in `<dir>/anomaly-results.csv` when both analyses ran; if either did
not run, nothing is left locally. A dry-run build writes no file, and an offline or
dry-run build stores nothing.

To build the report by hand from CSVs downloaded from the console (named after
their query, for example `run-features.csv`):

```sh
ANOMALY_INPUT_DIR=<dir with the nine CSVs> scripts/otel-anomaly-report.sh build /tmp/report
```

An offline build asks GitHub nothing, so the churning items' states are `unknown`
unless the directory also holds `work-item-states.tsv` (repository, `pr` or `issue`,
number, state) and `run-triggers.tsv` (repository, run ID, attempt, event, reason),
tab-separated. For the same reason, runner time and the agents acting on telemetry
are "not read" without `observability-runs.tsv` (workflow, runs, minutes) and
`observability-items.tsv` (repository, `pr` or `issue`, number).

**Refresh saved queries after a detector change.** Neither the Grafana apply
nor the weekly report updates an Athena named query: a saved copy keeps the SQL
it was registered with. After a change to `run-features.sql`,
`run-outliers-mad.sql` or `tool-loops.sql` (for example #2914's log scale and p99
columns, #2935's run kind and 5.0 threshold, or #3037's `edit_calls`), update each
saved copy as shown for `cost-per-outcome` above (`update-named-query`), then
re-export the CSVs. A CSV from before the change carries raw-scale MAD flags
and no `*_p99` columns; the report counts those as supplied and falls back to
the fixed loop floors, so it will not say they are legacy. A `run-features.csv`
with no `edit_calls` column shows its no-edit shares as `n/a`. A
`persona-daily-series.csv` without the three cache columns (#3040) is refused: the
report says the change points were not run. Check that
`run-outliers-mad.csv` has `log_mad` and `run_kind` columns and `tool-loops.csv` a
`longest_same_tool_run_p99` column before trusting an offline build.

Cost: nine queries a week, each billed at the 10 MB minimum at the measured
volume, about $0.00 a week; each live run prints its scan cost in its summary.

## Investigation issues

The weekly report job (#2910, part of #2882) turns a detection that crosses a
threshold into an investigation issue for dev-lead, so an anomaly is looked at
without waiting for a person to read the report.

Logic: [`scripts/otel/anomaly_issues.py`](../../scripts/otel/anomaly_issues.py)
(`anomaly_report.py detect` and `plan`) and the publish step of
[`scripts/otel-anomaly-report.sh`](../../scripts/otel-anomaly-report.sh).
Tests: `tests/otel_anomaly_issues.bats`.

**How it runs.** The `analyse` job evaluates each detection against the config
and writes `candidates.json` beside the report: one candidate per dedup key,
its estimated weekly cost impact and its evidence, already scrubbed and with
private repositories as counts. It travels to the `publish` job with the
report. `publish` reads the `otel-anomaly` issues (open and closed), last week's
report and the open PRs, then:

| Case | What happens |
|---|---|
| New key | An issue titled `OTel anomaly: ...`, labelled `otel-anomaly`, with the hidden marker `<!-- otel-anomaly key=... -->`, made a sub-issue of `parent_issue` through the sub-issues API. It is created **without** `dev-lead`; `dev-lead` is added in a separate call (a label added at creation with others races and can be cancelled). |
| An open issue has the key | Its body is rewritten: the evidence section is replaced and a dated line is added to its flag history. No comment from the job: the evidence lives in the body (dev-lead may read eligible human comments, but nothing depends on them). |
| A closed issue has the key, closed less than `closed_cooldown_days` ago | Nothing. |
| A closed issue has the key, closed longer ago | A new issue, linking the old one. |
| An open key not flagged for `auto_close_after_quiet_weeks` weeks, and no open PR references it | Closed with `otel-anomaly:not-seen-again` and a one-line reason. A key whose analysis did not run this week is not counted as quiet. Nor is a key that could not be evaluated: a change point series with insufficient data, a MAD persona with under 20 settled runs in the report window, or a cost-per-outcome key with no cost per success or under `min_attempts` attempts. Quiet weeks are carried in last week's report marker. Without that marker, only the weeks since the last flag that have a weekly report count, plus this one. If the close fails, the outcome label is taken off again. A re-flagged open issue that still carries the label loses it (#2937). |

At most `max_new_issues_per_week` new issues are opened per reporting week
(issues already opened since the week's Monday, closed or not, use up slots),
largest estimated weekly cost impact first; the rest are listed in the report under
"Over the cap" with their keys. Updating an open issue does not count against
the cap.

**Routing to dev-lead.** The `dev-lead` label is added with dev-lead's own
credential, `GH_PAT_DON_PETRY`, passed as `DEV_LEAD_TOKEN`: a label added with
`GITHUB_TOKEN` starts no workflow ([agentic interaction model §5](../../docs/agentic-interaction-model.md#5-the-github_token-event-boundary-rule-and-sanctioned-bridges),
Bridge A). Every other call uses the job's `github.token`. The job then waits
up to 15 minutes for a `dev-lead.yml` run on each new issue; for any with none,
it removes and re-adds the label once. Without `DEV_LEAD_TOKEN` the report is
still published, but the plan is only printed and no investigation issue is
opened, updated or closed. While the fleet is paused (`AGENTS_PAUSED`), dev-lead
skips the label event, as it does for any issue labelled during a pause.

**The issue body is self-contained**, because dev-lead has no Athena access and
no run should depend on an evidence comment (eligible human comments may be read, but an auto-close posts a one-line reason): the detection and the threshold it crossed; the numbers
(values, baselines, z-scores, or levels before and after); the public runs, PRs
and sessions involved, with links; any Isolation Forest corroboration; the
Claude Code versions and rings of the runs and any version or ring change a
change point lines up with; a one-paragraph hypothesis; and the Anomalies
dashboard (`otel-anomalies`). It tells dev-lead the expected outcome: find the
cause in this repository's prompts, scripts or workflows, and either open a fix
PR, or write its findings into the PR or issue and close the issue with an
outcome label.

**Outcome labels**, created by the job when missing:

| Label | Meaning |
|---|---|
| `otel-anomaly:fixed` | A fix was merged. |
| `otel-anomaly:wont-fix` | Real, but not worth a change. |
| `otel-anomaly:false-positive` | Not a real anomaly. |
| `otel-anomaly:not-seen-again` | Closed by the job after the quiet weeks. |
| `otel-anomaly:duplicate` | Closed by the job as a second open issue for the same key (#3041). Not an outcome: the precision table does not count it. |

The weekly report gains a precision table per detection type over the last
`precision_weeks` weeks: issues filed, how many are open, and how many carry
each outcome label. Precision is fixed plus won't-fix over every issue with an
outcome label. Use it to tune the config.

**Dry run.** `ANOMALY_ISSUES_DRY_RUN=true`, the dispatch input
`issues_dry_run`, or any `pull_request*` event prints the issues it would open
and the bodies it would update, and writes nothing: no label, no issue, no body
and no report.

**Privacy.** As for the report: a private repository appears only as a count,
never by name, PR or run link; a private cost-per-outcome row is keyed
`private`. No account ID, bucket name or ARN appears; every body is scrubbed.
Every cost is a list-price estimate. The Grafana workspace URL is not written
into an issue (its ID is kept as a secret).

### The config: `otel/anomaly-thresholds.json`

Every investigation-issue threshold lives in [`otel/anomaly-thresholds.json`](../anomaly-thresholds.json);
the upstream detector cutoffs (the MAD z threshold and the fixed tool-loop floors) stay in the saved queries and
`scripts/otel/anomaly_report.py`, and the config's thresholds apply on top of them. A missing or malformed key stops `detect` and `plan` with exit 2.

| Key | Default | Meaning |
|---|---|---|
| `max_new_issues_per_week` | 5 | New issues opened per reporting week at most, ranked by estimated weekly cost impact. |
| `auto_close_after_quiet_weeks` | 3 | Weeks since an open key was last flagged before it is closed as `otel-anomaly:not-seen-again`. |
| `closed_cooldown_days` | 14 | A key whose issue closed fewer days ago than this files nothing. |
| `precision_weeks` | 8 | The precision table's look-back, by issue creation date. |
| `parent_issue` | 2882 | Every new issue is made a sub-issue of this issue. |
| `max_flag_share` | 0.05 | Flag-rate guard. A run-based detection (MAD, tool loops) that flags more than this share of the window's settled runs files no issues that week; the weekly report lists it under "Needs tuning" with the measured share. Only flags on a key whose flags together reach the detection's impact floor (`mad`.`min_impact_usd` a week, `loop`.`min_cost_usd`) count: cheaper ones would not file anyway (#3041). |
| `daily_surge` | | The [daily surge check](#daily-surge-check), whose section defines its keys. The weekly report does not read it. |
| `detections` | | One object per detection, below. |
| `changepoint` | | Change points (#2885). Key `changepoint:<persona>:<series>`. |
| `changepoint`.`series` | `p90_cost_usd`, `hold_rate`, `failure_rate`, `fallback_rate`, `cache_write_cost_share`, `p50_turn1_write_tokens` | The series that can file. |
| `changepoint`.`min_relative_increase` | 0.25 | Upward shift, after over before, at least this much (25%). A downward shift never files. |
| `changepoint`.`min_absolute_increase` | `fallback_rate`: 0.05, `cache_write_cost_share`: 0.05 | Per series, the upward shift must also be at least this much in the series' own unit (0.05 is 5 points of a rate). A series not named here has no such minimum. |
| `changepoint`.`min_sustained_days` | 5 | Days the new level holds: to the next change point of the series, or to the window's last day. |
| `mad` | | Median/MAD outliers (#2884). Key `mad:<persona>:<metric>`. |
| `mad`.`min_runs` | 3 | Runs of one persona flagged on the same metric ... |
| `mad`.`within_days` | 7 | ... within this many calendar days. |
| `mad`.`single_run_metric` | `cost_usd` | ... or one run on this metric ... |
| `mad`.`single_run_min_z` | 6 | ... with z at least this. |
| `mad`.`min_impact_usd` | 5 | ... and only when the key's estimated weekly cost impact (below) is at least this (#3026). A dev-lead PR run that waits 10 minutes on CI at $0.24 is a duration outlier, not a problem. |
| `loop` | | Tool loops (#2886). Key `loop:<persona>:<tool>:<pattern>`, pattern `same-tool`, `failure-streak` or `retries` (the tool-loops.sql measure). |
| `loop`.`min_sessions` | 3 | CI sessions over any loop threshold with the same tool ... |
| `loop`.`within_days` | 7 | ... within this many calendar days ... |
| `loop`.`min_cost_usd` | 5 | ... together costing at least this (list-price estimate). |
| `cpo` | | Cost per outcome (#2887). Key `cpo:<persona>:<repository>`, `private` for the private aggregate. |
| `cpo`.`min_ratio_to_persona` | 2 | Cost per success at least this multiple of the persona's org-wide figure ... |
| `cpo`.`min_attempts` | 20 | ... over at least this many attempts ... |
| `cpo`.`consecutive_runs` | 2 | ... in this many consecutive weekly runs. Each report carries a hidden `otel-anomaly-streaks` marker; the next week's run reads it. |
| `nosuccess` | | Work items with no success (#2887). One issue per work item, key `nosuccess:<repository>:<kind>-<number>`, kind `pr` or `issue`. The key names no week, because the items span 30 days: a later week updates the item's open issue, and a closed issue's cooldown holds back only that item (#3041). An issue filed under the older weekly roll-up keys (`nosuccess:<YYYY-Www>`) stands for each work item it links to. Only settled public work items; the query folds private ones into one aggregate, which is not evaluated. |
| `nosuccess`.`min_cost_usd` | 5 | Total spend of a work item with no successful attempt at least this. |
| `churn` | | Work-item churn (#3037). Key `churn:<repository>:<pr or issue>-<number>`, so a later week updates the same issue. Runs of every persona, whatever they concluded, in the report's window and since it, up to the day of the report: a run counts from its first event, so the current, unsettled week is included and the issue says so (#3103). The issue also says whether the item is open, merged or closed. A closed issue's key files again only with `min_runs` runs after the day it closed. Public work items only: a private one is counted in the report's Churn section and never files. The flag-rate guard does not apply, because churning items hold a large share of all runs by nature (about half in the #3037 data). |
| `churn`.`min_runs` | 10 | Runs on one PR or issue ... |
| `churn`.`within_days` | 7 | ... whose first events are within this many calendar days ... |
| `churn`.`min_cost_usd` | 5 | ... together costing at least this (list-price estimate). In the #3037 week, the 37 PRs with 10 or more runs averaged 16.5 runs and $4.03, so this keeps the ones above the average cost. |
| `churn`.`trigger_min_no_edit_share` | 0.8 | With at least this share of runs without an Edit or Write result, the issue lists what triggered the runs: the workflow run's event, and the reason dev-lead logged for it (#3103). Read from GitHub for the 25 newest runs of an item and at most 125 runs a week. |
| `terminated` | | Terminated runs (#3151). Key `terminated:<persona>:<tier>`: settled runs whose [`termination`](#how-a-run-ended) is `timeout`, `killed` or `job_timeout`, whatever they concluded. The issue gives runs and cost per reason, with the run links. The flag-rate guard does not apply: a wave of these is what it should report. |
| `terminated`.`min_runs` | 3 | At least this many such runs of one persona and tier ... |
| `terminated`.`within_days` | 7 | ... within this many calendar days. |
| `cachettl` | | Prompt-cache TTL (#3040). Key `cachettl:<persona>:<recommended TTL>`: the [recommended TTL](#prompt-cache) is not the configured one ... |
| `cachettl`.`consecutive_runs` | 2 | ... in this many consecutive weekly runs, counted as for `cpo`. The TTL is in the key, so the weeks must recommend the same TTL: `none` then `1h` is not a streak. |
| `cachettl`.`min_impact_usd` | 5 | The weekly saving of the recommended TTL over the configured one, list price, below which nothing is flagged: a persona near break-even saves too little to investigate. |
| `cachettl`.`min_sessions` | 20 | Sessions a persona needs in the window for a recommendation. |
| `cachettl`.`configured_ttl` | `default`: `1h`, `dev-lead`: `5m`, `qa-lead`: `5m` | The TTL each persona runs with: `none`, `5m` or `1h`. `default` is every other persona: `1h`, the main-conversation default on a subscription, which CI uses because it runs Claude Code with an OAuth token. The 5m/1h write split, once collected (#3039), will confirm it. `dev-lead` is its PR passes' value: its issue runs use `1h` (#3140), and the query does not split by intent. Change it together with the policy in [`docs/prompt-cache-ttl.md`](../../docs/prompt-cache-ttl.md). |
| `laptop` | | [Laptop sessions](#laptop-sessions) (#3043). Key `laptop:agent:<type>` or `laptop:session:<hash>`: an agent type or a session whose newest settled week ... |
| `laptop`.`enabled` | false | Off until a week of report-only data has been reviewed. While off, nothing is filed and the report lists what would have been; an open issue is not counted as quiet. |
| `laptop`.`min_cost_usd` | 200 | ... cost at least this (list-price estimate) ... |
| `laptop`.`min_ratio_to_median` | 3 | ... and at least this multiple of its 4-week median. |
| `laptop`.`min_baseline_weeks` | 3 | Of the 4 baseline weeks, how many need a laptop session before an agent type is judged. |
| `laptop`.`min_baseline_sessions` | 20 | Baseline sessions, each counted once per week it ran in, needed before a session is judged. |
| `iforest` | | Isolation Forest (#2888). |
| `iforest`.`files_issues` | false | Must be false: Isolation Forest never files on its own. A run it flags that belongs to another detection's issue is listed there as corroborating evidence. |

**Estimated weekly cost impact** (for ranking only; list-price estimates): a
change point in a cost series, the relative increase (capped at 10x) times the
persona's weekly spend in the window; in `p50_turn1_write_tokens`, the extra tokens
times the persona's sessions a week at its cache-write price (as a cost series when
the prompt-cache query did not run); and in a rate series or `cache_write_cost_share`, the absolute
increase times that spend (1% to 3% is 0.02 of it, and a rise from 0 is
finite); a MAD key, the excess over the median for `cost_usd`, else
the cost of the runs involved; a tool loop, the cost of the sessions; cost per
outcome, the excess cost per success times the successes, per week of the
query's 30 days; no success, the items' spend per week of the 30 days; churn, the
cost of the item's runs, per week of `within_days`, or 0 for a merged or closed item
with no run in the 7 dates ending on the build date, which so ranks last (#3103; an unknown state counts in full); terminated runs, their
cost per week of `within_days`; a TTL, what the configured one
costs over the recommended one; a laptop session or agent type, the week's cost over
the median.

To try it by hand over a build directory:

```sh
python3 scripts/otel/anomaly_report.py detect --dir /tmp/report \
  --start 2026-11-30 --end 2026-12-13 --week 2026-12-21
```

## Daily surge check

[`.github/workflows/otel-daily-surge.yml`](../../.github/workflows/otel-daily-surge.yml)
(#3042, part of #2882) looks at the newest day the [Parquet conversion](#how-the-conversion-runs)
has written, at most **yesterday** (UTC), so a surge shows up the next day. The
weekly report reads settled runs only, about a week later.

**When it runs.** On `workflow_run`, when a **scheduled** `OTel Parquet` run
completes with success on the default branch: that conversion is cron'd at 04:41
UTC but has often started hours later, so a fixed early time would find no rows
for yesterday. A dispatched conversion (a backfill) or a failed one does not
trigger it. A cron at 15:37 UTC is the late fallback for a day the conversion did
not trigger it. A second run for the same day is harmless: the day's line in an
issue replaces itself, an issue whose body would not change is not written, and
no issue is reopened or opened twice.

**The day.** The day before the triggering conversion started (that run wrote
event dates up to then), and never later than TODAY-1; on the cron or a dispatch,
TODAY-1. TODAY is the UTC clock, or `ANOMALY_TODAY`. The script writes that day
into the query in place of `(current_date - INTERVAL '1' DAY)`, so Athena's own
clock never decides the window: a run that starts after midnight UTC still checks
the day the conversion wrote.

Logic: [`scripts/otel-daily-surge.sh`](../../scripts/otel-daily-surge.sh) and
[`scripts/otel/daily_surge.py`](../../scripts/otel/daily_surge.py). Tests:
`tests/otel_daily_surge.bats`.

**The data is unsettled.** The day checked is the newest day the conversion has
written, and it is rewritten for 7 more days. Late records can change both
the checked day and its baseline (the trailing days are unsettled too), so the
check can miss a surge, and an alert raised on unsettled data can turn out to be
a false positive. If the
conversion has not written the day yet, the run warns that no persona was checked.

**Runs and spend.** One query, [`queries/daily-surge.sql`](./queries/daily-surge.sql).
Each persona's runs and list-price cost that day are compared with their medians
over the 14 days before it. It files when either is at least `surge_ratio` times
its median **and** the day cost more than `min_cost_usd`. A day the persona did
not run counts as 0, so a new persona files on its first costly day. A day with no
row for any persona is a gap in the store and is left out.

| Column | Definition |
|---|---|
| `day` | Event date (UTC) of the run's last session event. |
| `persona` | The run's persona. |
| `repository` | The repository the run worked on. The result names private ones. |
| `work_item_kind` | `pr` when the run carries a PR number, else `issue`; NULL with neither. |
| `work_item_number` | That PR or issue number. |
| `runs` | Run attempts, as in [Run features](#run-features). |
| `cost_usd` | Their summed list-price cost estimate. |

**Runner queue time.** The median and p90 of the minutes a job waited, from its
creation to its start, over a sample of the day's jobs from the Actions API: in
each hour, up to 4 runs spread over the newest 100, and all of their jobs (at most
120 calls). It files when the p90 is over `max_p90_minutes`. Only this repository
is sampled. GitHub-hosted runners are limited per organization, so a queue here
delays every repository, and the job needs no organization token. Runs that ended
skipped or cancelled are not sampled, and a job that never got a runner is left
out, as are runs and jobs still pending or waiting (held by a `concurrency` group
or an Environment). A job still queued counts at its wait so far.

**Limitation:** the wait is `started_at - created_at`. For a job that did start,
that also counts any time it was held by a `concurrency` group or waited for an
Environment approval: the jobs API does not tell these apart from waiting for a
runner. The figures can therefore be higher than the runner queue alone. The
issue says so too.

**The issue.** One per persona per week, and one for the queue, titled
`OTel surge: ..., week of <Monday>`, labelled `otel-surge` and made a sub-issue of
`parent_issue` (the OTel anomaly parent). It has its own label so that the weekly
job, which lists `otel-anomaly` 500 issues deep for its cooldown and duplicate
checks, never counts it. A later day over
the threshold rewrites the evidence and adds a line to the week's table, even when
the issue is closed; it is not reopened, and no second one is opened. The evidence
lists the top 10 repositories and work items by runs. A repository is named only
when the organization lists it as public at that moment (the committed
`public_repositories` list when that call fails) and it is not a `*-ghsa-*` fork;
other runs are only counted.

It is **not** labelled `dev-lead`: a surge can be legitimate, so a person decides.
It carries an `otel-surge` marker instead of the weekly job's `otel-anomaly` one,
and the weekly job also skips that marker, so even an issue with both labels is
not routed, capped, auto-closed or counted for precision.

**Identity and pause.** It uses the weekly report's Environment and read-only role
([`../aws/README.md`](../aws/README.md#weekly-anomaly-report-one-time-setup-2889)),
so there is nothing to deploy. Without them, only the queue is checked. It makes
no model call but is paused with the fleet (`AGENTS_PAUSED`): a paused fleet
cannot surge.

Thresholds, under `daily_surge` in [`otel/anomaly-thresholds.json`](../anomaly-thresholds.json):

| Key | Default | Meaning |
|---|---|---|
| `surge_ratio` | 2 | Runs or cost at least this many times the median. |
| `min_cost_usd` | 20 | The day must also cost more than this (list-price estimate). |
| `min_baseline_days` | 7 | With fewer days of history than this, no persona is checked. |
| `queue`.`max_p90_minutes` | 10 | A p90 queue time over this files. |
| `queue`.`min_jobs` | 20 | With fewer sampled jobs than this, the queue is not checked. |

To see a day without filing anything, run it by hand with a `gh` login (the
persona check also needs AWS credentials and `SURGE_ATHENA_LIVE=true`):

```sh
GITHUB_REPOSITORY=combsmith/.github-private SURGE_DRY_RUN=false scripts/otel-daily-surge.sh build /tmp/surge
```

## Cost against the ADR-0019 ceiling ($50/month)

**Estimated, not yet measured.** Nothing is applied in AWS yet. Each live run
prints the bytes it scanned and the resulting cost in its step summary. The
first week of runs gives the measured figure, posted on #2710.

Inputs: the measured 79,233 bytes of OTLP/JSON per session (ADR-0019), and list
prices: Athena $5.00 per TB scanned, 10 MB minimum per query; S3 Standard
$0.023 per GB-month, $0.0004 per 1,000 GET and $0.005 per 1,000 PUT. The upper
bound is the ADR's 20,000 sessions a month, about 1.6 GB of raw data a month or
53 MB a day. One shipped run writes 2 objects.

| Item | At 20,000 sessions/month (upper bound) | At 1,000 sessions/month |
|---|---|---|
| Conversion scans: 3 `INSERT`s a day × about 9 days of `raw/` (0.47 GB each at the upper bound) | 43 GB/month: **$0.21** | 3 × 10 MB minimum a day: **$0.00** |
| S3 GETs by those scans: about 12,000 raw objects × 3 a day | 1.1 M/month: **$0.43** | 54,000/month: **$0.02** |
| Parquet PUTs: about 21 partitions × a few files a day | about 3,000/month: **$0.02** | **$0.00** |
| Parquet storage (about 20% of raw), grows to the 13-month steady state | about 4 GB held: **$0.09** | **$0.00** |
| Glue catalog: about 1,200 partitions, a few thousand requests a month | free tier: **$0.00** | **$0.00** |
| Saved query: a few MB of Parquet columns, billed at the 10 MB minimum | **$0.00** per run | **$0.00** per run |
| **Total** | **$0.75/month** (1.5% of the ceiling) | **$0.02/month** |

The largest item at volume is GET requests, from the many small raw objects,
not the bytes scanned. Even a tenfold rise stays under $10 a month. Sampling or
shorter retention are the levers if volume grows by two orders of magnitude
(ADR-0019, Consequences). The
workgroup also cancels any single query that would scan more than 10 GiB
(about $0.05).
