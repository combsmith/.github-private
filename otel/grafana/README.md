# otel/grafana — private dashboards over the OTel store

Issue #2714 (epic #2703, [ADR-0019](../../docs/architecture/adr/0019-agent-session-observability-pipeline-on-aws.md)).
A private Amazon Managed Grafana workspace reads the `otel_agent` Athena tables.
Nothing here is public: there is no public dashboard, and no account ID,
workspace ID, URL or ARN is committed.

## Decision (2026-12-10)

- **Host: Amazon Managed Grafana**, private view only. About $9 per active
  editor per month after the 90-day trial; viewers $5.
- Managed Grafana signs users in through SAML or IAM Identity Center. We chose
  Identity Center, which works only with an **organization** instance, so the telemetry account is now the management account
  of an AWS Organization, with Identity Center enabled there.
- Rejected: Langfuse, Arize Phoenix, OpenLIT and SigNoz (trace-centric,
  always-on servers, and they keep per-session content); QuickSight (a public
  embed needs capacity pricing); CloudWatch dashboards (poor fit for Athena);
  a public static site (deferred: Don chose a private view only).

## What is where

| Piece | Where |
|---|---|
| Workspace and its role | An admin-deployed stack, [`../aws/grafana.yaml`](../aws/grafana.yaml), which also holds the deploy-on-merge role. The workspace uses `CUSTOMER_MANAGED` permissions with a role that can run queries in the `otel` workgroup, read `parquet/*`, `cost/*` (the AWS cost export, #3106), `raw/source=factory/*` (the `factory_runs` table reads the factory Run results in place, #2755: codes and counts only) and the `otel_agent` Glue catalog, and write `athena-results/*`. It cannot read the CI or laptop `raw/` prefixes or `state/`. The provisioner role gets no Identity Center permissions. |
| Data source | [`datasource.json`](datasource.json): Athena, workgroup `otel`, database `otel_agent`, the workspace IAM role. |
| Dashboards | [`dashboards/`](dashboards/). A panel target may name an `sqlFile` instead of `rawSQL`; the apply script inlines it, so the tables run exactly the saved queries in [`../athena/queries/`](../athena/queries/). Dashboard-only queries live in [`sql/`](sql/). |
| Apply | [`scripts/otel-grafana-apply.py`](../../scripts/otel-grafana-apply.py) upserts the data source and every dashboard. A query variable may name an `sqlFile` too. `${claude_prices}` in an `sqlFile` becomes the Claude rows of [`model-pricing.tsv`](../../scripts/lib/model-pricing.tsv), best match first (#3039). |
| Plugins | `grafana-athena-datasource` and `netsage-sankey-panel`, installed once per workspace (Administration, Plugins, or `POST /api/plugins/<id>/install`). |

## Dashboards

Seven dashboards, linked to each other by the `otel` tag. Laptop (desk) sessions have
no persona and show as `desk`; Agent KPIs splits desk cost by agent type.

| Dashboard (uid) | Time range | Panels |
|---|---|---|
| Agent KPIs (OTel) (`otel-agent-kpis`) | Time picker; `source` and `persona` variables | KPI tiles (cost, sessions, model turns, tool calls, cache hit ratio, p95 turn latency, tool success, lines added); output (lines removed, commits, PRs); cost per day by persona; cost by model (donut); tokens per day by type; turn latency p50/p95; a scatter of each session's turns against its cost (log axes); the session cost distribution; a weekday by hour heatmap table; desk cost by agent type; the model mix: cost per run, turns per run and output tokens per turn by persona, task tier, model and work-item kind, CI only (`sql/model-mix.sql`, #3044) |
| Tools, flows and external calls (OTel) (`otel-tools-flows`) | Time picker; same variables | A Sankey of turn paths (the first four distinct steps after each prompt; needs the `netsage-sankey-panel` plugin); per-tool calls, failure share, latency and result size; tool calls per day; web and MCP calls per day; subagents, skills, hooks, compactions and MCP connections per day (log scale); subagent runs by model |
| Outcomes and value (OTel) (`otel-outcomes`) | Time picker; same variables | Median cost per PR and per issue, passes per PR; CI cost by run outcome (succeeded, on fallback, held, failed, no outcome record); the most expensive PRs and issues; code edits by language, acceptance and auto-decided share; active hours per day; work items ranked by runs, with the share of runs that made no Edit or Write call and that took 2 turns or fewer (`sql/work-item-churn.sql`, #3037) |
| Session drill-down (OTel) (`otel-session`) | `session` variable (last 14 days) | A clickable recent-sessions table that opens a session with the time range fitted to it; summary (with subagent runs, compactions, subagent and Opus cost shares); cost per hour by main thread and subagent type; context size on every model turn; prompts, most expensive first, each opening its own window; a state timeline of model turns, tools and prompts; cumulative cost by elapsed seconds; time by step; every step in order |
| Edge cases and tuning (OTel) (`otel-edge-cases`) | Time picker (default 7 days); `source` and `persona` variables | Outlier sessions with the signals that usually explain them (cost share, cost per prompt, subagent and Opus shares, compactions per hour, median context, cache-write share, tool failures), each opening the drill-down; the most expensive prompts across sessions; cost by agent type and model; cost by context size; friction per day (compactions, tool failures, internal errors); where tools fail |
| Prompt cache (OTel) (`otel-prompt-cache`) | Time picker (default 7 days); `source` and `persona` variables | Cache hit ratio, cache-write share of tokens and of dollars, reads per written token and an estimate of input tokens saved; hit ratio per day by persona and by turn in the main thread; sessions by the time since the persona's previous one started, under 5, 5 to 60 or over 60 minutes (`sql/cache-session-gaps.sql`, #3040); cache use by persona, model and thread; the sessions whose main thread rebuilt its cache the most (rebuild tokens, cold restarts, pauses over the session's cache lifetime, 5 or 60 minutes, subagent writes), each opening the drill-down; what each session read and wrote on turn 1 by persona, ring, repository, Claude Code version and model (#3038) |
| Agent cost (OTel) (`otel-agent-cost`) | Fixed 30 days (time picker hidden) | CI cost per day by persona and by source, plus the `persona-cost-by-day`, `expensive-runs` and `factory-runs-per-day` saved queries. Then a row for what observability itself costs on AWS, per day and by service (`observability-cost`, last 35 days, #3106): billed cost before credits, not an estimate |
| Anomalies (OTel) (`otel-anomalies`) | The saved queries keep their own windows, 14 days for outliers and 30 for the rest; the time picker (default 90 days) selects the stored weekly results by `run_date`; `persona` variable | First, the runs whose last engine stage was cut short, by tier and reason, with their last interaction (`sql/anomaly-terminated-runs.sql`, #3151; follows the time picker). Then the #2882 saved queries as tables: `run-outliers-mad` flagged runs, and the persona or ring groups with too few runs to score; `tool-loops`, each session opening the drill-down; `cost-per-outcome`, one table per grain (persona, persona and repository, work item, work item with no success). Then the weekly report's stored results, `otel_agent.anomaly_results` (#2907): change points with the version or ring change beside them (`sql/anomaly-changepoints.sql`), and each persona's top Isolation Forest runs with their three most deviant features, each opening the run's first session in the drill-down (`sql/anomaly-iforest-runs.sql`). The persona filter runs in Grafana on the returned rows (the saved queries take no variables) and leaves out the work-item grains, which span personas |

Dashboard queries use the Athena plugin macros `$__rawTimeFrom('yyyy-MM-dd')`
and `$__rawTimeTo('yyyy-MM-dd')` against `event_date`, so the time picker also
prunes partitions. Money columns are shown with a `$` unit; column names carry
no currency suffix. Claude costs are list-price estimates, not billed amounts. A
share is empty for a group of fewer than 20, as in the saved queries. Web
fetch and search URLs are redacted at the collector, so external calls are
counted, not attributed to a destination. Factory panels stay in this private
view; publishing factory data anywhere needs the Factory Builder
Orchestrator's agreement first.

## Apply a change

Merge it. On a push to `main` that touches `otel/grafana/**`,
`otel/athena/queries/**` or `scripts/otel-grafana-apply.py`,
[`otel-grafana-apply.yml`](../../.github/workflows/otel-grafana-apply.yml)
(#2841) runs in the `otel-grafana` Environment (main only), assumes the
least-privilege `otel-grafana-deployer` role through GitHub OIDC, mints a 10-minute token for the apply service account, runs the apply
script (which ends with the [smoke test](#smoke-test-3003)), and always deletes the token. Re-run it by hand with
`gh workflow run otel-grafana-apply.yml --ref main`. Until an admin has done the
one-time setup in [`../aws/README.md`](../aws/README.md#deploy-on-merge-one-time-setup-2841),
the workflow skips with a notice.

### Smoke test (#3003)

Grafana saves a dashboard without running its queries, so `dashboard <uid>: ok`
says nothing about them. Once every dashboard is saved, the apply script runs
each panel's query against the `otel-athena` data source through
`POST /api/ds/query`, and a query that returns an error fails the job:

```text
smoke test otel-agent-kpis: panel "Cost by model": <the error>
```

- **Time range:** the last 24 hours, fixed at the start of the run. Saved queries
  with their own window keep it. An empty result is not an error.
- **Variables:** the stored default, else the first option. `All` becomes every
  option. A variable's own query runs only when a panel query uses the variable;
  if it fails, the log names the variable. With no options the value is empty.
- **Cost:** one query at a time, and panels with the same query share one run.
- **Time budget:** 420 seconds, inside the 10-minute token. A panel not reached by
  then is reported as `not checked` and fails the job.
- It only reads, and uses only the apply token. The log is public, so ARNs,
  account IDs, S3 locations and the workspace host are removed from the errors.

The dashboards are already saved when it fails: fix the query and merge again. It
checks queries only, so it does not notice a panel plugin (the Sankey) that fails
to load in the browser.

**Manual fallback.** If the workflow cannot run, mint a short-lived Admin token
for a workspace service account (run by an admin; the IDs come from the stack
outputs, never from this repository), then:

```sh
export GRAFANA_URL=https://<workspace-endpoint>
export GRAFANA_TOKEN=<service-account token>   # expires; never commit it
scripts/otel-grafana-apply.py                  # applies, then runs the smoke test
```

`scripts/otel-grafana-apply.py --render DIR` writes the rendered dashboards to
`DIR` without touching the network, to review the inlined SQL.

Users sign in through IAM Identity Center and are given a workspace role
(Admin, Editor or Viewer) with `aws grafana update-permissions`.
