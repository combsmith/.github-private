-- otel/athena/queries/daily-surge.sql: runs and cost per day, persona,
-- repository and work item over the last 15 whole days, for the daily surge
-- check (#3042, part of #2882, epic #2703).
--
-- One row per (day, persona, repository, work item). A run is one
-- (repository, workflow, run_id, run_attempt), with the run-features.sql
-- definitions (#2883; copied line for line, a test checks them). Its day is the
-- event date of its last session event (UTC), as in persona-daily-series.sql.
-- A work item is the PR a run carries, else its issue; a run with neither has
-- NULL in both columns.
--
-- UNSETTLED on purpose: the newest day is yesterday, which the daily Parquet
-- conversion rewrites for 7 more days. Records that arrive late only add runs
-- and cost, so the newest day is a lower bound. Today is left out: it is not over.
--
-- The result names private repositories: give their rows only as counts in
-- anything public. Costs are Claude Code's list-price estimates, not billed
-- amounts. Every column is defined in otel/athena/README.md ("Daily surge
-- check"); scripts/otel/daily_surge.py reads the result.
--
-- Partition pruning: events are read 2 days further back than the first day, so
-- a run that straddles it keeps all of its events.
--
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
WITH run_events AS (
  SELECT
    e.repository, e.workflow, e.run_id, e.run_attempt,
    max(e.persona) AS persona,
    max(e.pr_number) AS pr_number,
    max(e.issue_number) AS issue_number,
    sum(e.cost_usd) AS cost_usd,
    max(e.event_date) AS last_event_date
  FROM otel_agent.session_events e
  WHERE e.event_date >= CAST(current_date - INTERVAL '17' DAY AS varchar)
    AND e.raw_source = 'ci'
  GROUP BY e.repository, e.workflow, e.run_id, e.run_attempt
),
item_runs AS (
  SELECT
    r.last_event_date AS day,
    r.persona,
    r.repository,
    CASE WHEN r.pr_number IS NOT NULL THEN 'pr' WHEN r.issue_number IS NOT NULL THEN 'issue' END AS work_item_kind,
    coalesce(r.pr_number, r.issue_number) AS work_item_number,
    r.cost_usd
  FROM run_events r
  WHERE r.last_event_date >= CAST(current_date - INTERVAL '15' DAY AS varchar)
    AND r.last_event_date < CAST(current_date AS varchar)
)
SELECT
  i.day,
  i.persona,
  i.repository,
  i.work_item_kind,
  i.work_item_number,
  count(*) AS runs,
  round(coalesce(sum(i.cost_usd), 0), 4) AS cost_usd
FROM item_runs i
GROUP BY i.day, i.persona, i.repository, i.work_item_kind, i.work_item_number
ORDER BY i.day DESC, runs DESC
