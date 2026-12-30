-- otel/athena/queries/work-item-churn.sql: work items that take many agent
-- runs, per 7-day week (#3037, part of #2882, epic #2703).
--
-- One row per work item and week: the PR a CI run carries, else its issue,
-- within a repository. Every persona's runs on it count. A run that concludes
-- 'success' counts like any other: thirty clean passes on one PR are churn that
-- neither cost-per-outcome.sql nor a failure rate shows.
--
-- A run is one run-features.sql row, with its definitions of cost_usd,
-- model_turns and edit_calls (copied line for line; a test checks them). Its
-- week is the 7 days from Monday (UTC) that hold its first event. The query
-- covers the current week and the 4 before it.
--   no_edit_share    runs with no Edit or Write tool result / runs. A run can
--                    also edit through Bash, which the telemetry cannot see, so
--                    this is an upper bound on runs that changed nothing.
--   short_run_share  runs with 2 model turns or fewer / runs
-- Both are shares of every run on the item, not a sample, so they are shown
-- for any count, with the counts beside them.
--
-- unsettled: a run in the row has events inside the 7-day rewrite window, so
-- the row can still change.
--
-- The result names private repositories: give their rows only as counts in
-- anything public. Costs are Claude Code's list-price estimates, not billed
-- amounts. Every column is defined in otel/athena/README.md ("Work-item churn").
--
-- Partition pruning: events are read 2 days further back than the first week,
-- so a run that straddles its start keeps all of its events and is left out.
--
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
WITH run_events AS (
  SELECT
    e.repository, e.workflow, e.run_id, e.run_attempt,
    max(e.pr_number) AS pr_number,
    max(e.issue_number) AS issue_number,
    sum(e.cost_usd) AS cost_usd,
    count_if(e.event_name = 'claude_code.api_request') AS model_turns,
    count_if(e.event_name = 'claude_code.tool_result' AND e.tool_name IN ('Edit', 'Write')) AS edit_calls,
    min(e.event_ts) AS first_event_ts,
    max(e.event_date) AS last_event_date
  FROM otel_agent.session_events e
  WHERE e.event_date >= CAST(date_trunc('week', current_date) - INTERVAL '30' DAY AS varchar)
    AND e.raw_source = 'ci'
  GROUP BY e.repository, e.workflow, e.run_id, e.run_attempt
),
work_item_runs AS (
  SELECT
    CAST(date_trunc('week', r.first_event_ts) AS date) AS week_start,
    r.repository,
    CASE WHEN r.pr_number IS NOT NULL THEN 'pr' ELSE 'issue' END AS work_item_kind,
    coalesce(r.pr_number, r.issue_number) AS work_item_number,
    r.cost_usd,
    r.model_turns,
    r.edit_calls,
    r.last_event_date >= CAST(current_date - INTERVAL '7' DAY AS varchar) AS unsettled
  FROM run_events r
  WHERE coalesce(r.pr_number, r.issue_number) IS NOT NULL
    AND CAST(r.first_event_ts AS date) >= date_trunc('week', current_date) - INTERVAL '28' DAY
)
SELECT
  w.week_start,
  w.repository,
  w.work_item_kind,
  w.work_item_number,
  count(*) AS runs,
  round(sum(w.cost_usd), 2) AS cost_usd,
  count_if(w.edit_calls = 0) AS no_edit_runs,
  round(1.0 * count_if(w.edit_calls = 0) / count(*), 3) AS no_edit_share,
  count_if(w.model_turns <= 2) AS short_runs,
  round(1.0 * count_if(w.model_turns <= 2) / count(*), 3) AS short_run_share,
  bool_or(w.unsettled) AS unsettled
FROM work_item_runs w
GROUP BY w.week_start, w.repository, w.work_item_kind, w.work_item_number
ORDER BY w.week_start DESC, runs DESC, cost_usd DESC, w.repository, w.work_item_number
