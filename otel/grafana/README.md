# otel/grafana — private dashboards over the OTel store

Issue #2714 (epic #2703, [ADR-0019](../../docs/architecture/adr/0019-agent-session-observability-pipeline-on-aws.md)).
A private Amazon Managed Grafana workspace reads the `otel_agent` Athena tables.
Nothing here is public: there is no public dashboard, and no account ID,
workspace ID, URL or ARN is committed.

## Decision (2026-12-10)

- **Host: Amazon Managed Grafana**, private view only. About $9 per active
  editor per month after the 90-day trial; viewers $5.
- Managed Grafana signs users in only through an **organization** instance of
  IAM Identity Center, so the telemetry account is now the management account
  of an AWS Organization, with Identity Center enabled there.
- Rejected: Langfuse, Arize Phoenix, OpenLIT and SigNoz (trace-centric,
  always-on servers, and they keep per-session content); QuickSight (a public
  embed needs capacity pricing); CloudWatch dashboards (poor fit for Athena);
  a public static site (deferred: Don chose a private view only).

## What is where

| Piece | Where |
|---|---|
| Workspace and its role | An admin-deployed stack outside this repository, like the provisioner bootstrap. The workspace uses `CUSTOMER_MANAGED` permissions with a role that can run queries in the `otel` workgroup, read `parquet/*`, `raw/source=factory/*` (the `factory_runs` table reads the factory Run results in place, #2755: codes and counts only) and the `otel_agent` Glue catalog, and write `athena-results/*`. It cannot read the CI or laptop `raw/` prefixes or `state/`. The provisioner role gets no Identity Center permissions. |
| Data source | [`datasource.json`](datasource.json): Athena, workgroup `otel`, database `otel_agent`, the workspace IAM role. |
| Dashboards | [`dashboards/`](dashboards/). A panel target may name an `sqlFile` instead of `rawSQL`; the apply script inlines it, so the tables run exactly the saved queries in [`../athena/queries/`](../athena/queries/). Dashboard-only queries live in [`sql/`](sql/). |
| Apply | [`scripts/otel-grafana-apply.py`](../../scripts/otel-grafana-apply.py) upserts the data source and every dashboard. |

## Dashboards

`Agent cost (OTel)`, uid `otel-agent-cost`. Every query has a fixed 30-day window
(it prunes partitions on `event_date`), so the dashboard hides the time picker
rather than offer ranges the queries ignore:

1. CI cost per day by persona (stacked bars).
2. Claude cost per day by source, `ci` vs `laptop`.
3. Persona cost by day: the `persona-cost-by-day` saved query.
4. Expensive runs: the `expensive-runs` saved query.
5. Factory Runs per day: the `factory-runs-per-day` saved query.

All costs are list-price estimates, not billed amounts. A share is NULL for a
group of fewer than 20, as in the saved queries. Factory panels stay in this
private view; publishing factory data anywhere needs the Factory Builder
Orchestrator's agreement first.

## Apply a change

Mint a short-lived Admin token for a workspace service account (run by an
admin; the IDs come from the stack outputs, never from this repository), then:

```sh
export GRAFANA_URL=https://<workspace-endpoint>
export GRAFANA_TOKEN=<service-account token>   # expires; never commit it
scripts/otel-grafana-apply.py
```

`scripts/otel-grafana-apply.py --render DIR` writes the rendered dashboards to
`DIR` without touching the network, to review the inlined SQL.

Users sign in through IAM Identity Center and are given a workspace role
(Admin, Editor or Viewer) with `aws grafana update-permissions`.
