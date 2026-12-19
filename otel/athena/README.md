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
| [`convert/*.sql`](./convert/) | One `INSERT INTO` per Parquet table. Each reads a window of `raw_otlp` and writes a window of event dates |
| [`queries/held-runs-skills-cost.sql`](./queries/held-runs-skills-cost.sql) | The saved query |
| [`queries/factory-runs-per-day.sql`](./queries/factory-runs-per-day.sql) | Factory Runs and cost per day, by status and release (#2755). A share is shown only for a status group of at least 20 Runs |
| [`queries/expensive-runs.sql`](./queries/expensive-runs.sql) | One row per CI run attempt with Claude cost (a full engine fallback has none), with its cost drivers: API requests, tool calls, Bash share, sessions, hold, and whether it is in the top decile of its persona's cost (#2791) |
| [`queries/persona-cost-by-day.sql`](./queries/persona-cost-by-day.sql) | CI cost per persona per day: runs, median, p90, top-decile share (only for at least 20 runs) and held-run average (#2791) |
| [`queries/run-features.sql`](./queries/run-features.sql) | One row per CI agent run attempt with the measures the anomaly analyses share: effort, context, time and outcome (#2883). See [Run features](#run-features) |
| [`queries/persona-daily-series.sql`](./queries/persona-daily-series.sql) | Per persona and day: runs, p50 and p90 cost, p90 model turns, hold, failure and fallback rates, and the Claude Code versions and rings seen (#2885). Input to [`scripts/otel/changepoints.py`](../../scripts/otel/changepoints.py). See [Change points](#change-points-per-persona-daily-series) |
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

   And the per-persona daily series the change-point script reads (#2885). It
   marks a day with any run in the 7-day rewrite window `settled = false`:

   ```sh
   aws athena create-named-query --work-group otel --database otel_agent \
     --name persona-daily-series \
     --description "Per persona and day: cost, turns, hold/failure/fallback rates (#2885)" \
     --query-string "$(scripts/otel-parquet.sh render otel/athena/queries/persona-daily-series.sql)"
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
| `persona` | The agent persona, as in run-features |
| `runs` | Run attempts that day; the day count of the cost and turns series |
| `outcome_runs` | Of those, runs with an outcome record (dev-lead only); the day count of the rate series |
| `p50_cost_usd` | approx_percentile 0.5 of the runs' `cost_usd`, rounded to cents |
| `p90_cost_usd` | approx_percentile 0.9 of the runs' `cost_usd`, rounded to cents |
| `p90_model_turns` | approx_percentile 0.9 of the runs' `model_turns`, to one decimal |
| `hold_rate` | Runs with `hold_applied` true / `outcome_runs`; NULL when `outcome_runs` is 0 |
| `failure_rate` | Runs whose `conclusion` is not `success` / `outcome_runs`; NULL when `outcome_runs` is 0 |
| `fallback_rate` | Runs with `fallback` true / `outcome_runs`; NULL when `outcome_runs` is 0 |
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

Standard library Python only. Each persona has six series: `p50_cost_usd`,
`p90_cost_usd` and `p90_model_turns` (day count `runs`), and `hold_rate`,
`failure_rate` and `fallback_rate` (day count `outcome_runs`). A series runs
from the persona's first day to its last day among the rows used (settled rows
unless `--include-unsettled`).

1. **Settled rows only.** Rows with `settled = false` are dropped first, unless
   `--include-unsettled`.
2. **Enough data.** A series with fewer than 14 days, or with any day under 20
   runs (a missing calendar day counts as 0 runs), is reported as `insufficient
   data` and is not tested. A day with enough runs but no value also makes it `insufficient
   data`. A rate series with no value on any day (every persona but dev-lead)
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
| `no change` | The series' `first..last` day | empty | empty |
| `insufficient data` | The affected days: `first..last` when the series is too short, else the days under 20 runs, comma-separated | empty | Why: `N days, fewer than 14` or `day under 20 runs` |

A version change reads as the day-to-day change in `service_versions`: a day
on which both versions ran shows as `2.1.40 -> 2.1.40;2.1.41`, then
`2.1.40;2.1.41 -> 2.1.41`. A change point with a version or ring change beside
it is a candidate cause, not a proof: check the runs of the days either side
in `run-features.sql`. A shift in several series of one persona on the same
day, or one that lines up with a release, is worth more than a lone change
point in a single series, which at the defaults is a false alarm about once in
60 series. The script exits 0 whether or not it finds a change point, and 2 on
a bad flag or a malformed file.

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
