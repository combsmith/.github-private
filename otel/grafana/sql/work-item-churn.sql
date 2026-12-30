-- otel/grafana/sql/work-item-churn.sql: pull requests and issues ranked by agent runs (top 30), with the share of
-- runs that made no Edit or Write tool call and the share that took 2 model turns or fewer (#3037).
-- Dashboard query. ${persona} is a dashboard variable; CI runs only; the time range prunes partitions. A run with no
-- session event (a full engine fallback) is not counted. Costs are list-price estimates.
WITH run_events AS (
  SELECT repository, workflow, run_id, run_attempt,
         max(pr_number) AS pr_number, max(issue_number) AS issue_number,
         sum(cost_usd) AS cost,
         count_if(event_name = 'claude_code.api_request') AS model_turns,
         count_if(event_name = 'claude_code.tool_result' AND tool_name IN ('Edit', 'Write')) AS edit_calls
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND $__timeFilter(event_ts)
    AND raw_source = 'ci'
    AND coalesce(persona, 'desk') IN (${persona:singlequote})
  GROUP BY repository, workflow, run_id, run_attempt
)
SELECT
  r.repository,
  CASE WHEN r.pr_number IS NOT NULL THEN 'PR #' || CAST(r.pr_number AS varchar)
       ELSE 'issue #' || CAST(r.issue_number AS varchar) END AS item,
  count(*) AS runs,
  round(sum(r.cost), 2) AS cost,
  round(1.0 * count_if(r.edit_calls = 0) / count(*), 3) AS no_edit_share,
  round(1.0 * count_if(r.model_turns <= 2) / count(*), 3) AS short_run_share
FROM run_events r
WHERE r.pr_number IS NOT NULL OR r.issue_number IS NOT NULL
GROUP BY 1, 2
ORDER BY runs DESC, cost DESC
LIMIT 30
