-- otel/grafana/sql/model-mix.sql: cost per run, turns per run and output tokens per turn, by
-- persona, task tier, model and kind of work item (#3044).
-- Dashboard query. ${persona} is a dashboard variable; CI runs only; the time range prunes
-- partitions. The columns are those of otel/athena/queries/model-mix.sql, over the picked range.
-- Rates and percentiles are empty under 20 runs. Costs are list-price estimates.
WITH e AS (
  SELECT
    coalesce(repository, '') || ' ' || coalesce(workflow, '') || ' ' || CAST(run_id AS varchar) || ' ' || CAST(coalesce(run_attempt, 1) AS varchar) AS run_key,
    coalesce(persona, 'desk') AS persona,
    coalesce(element_at(attributes, 'tier'), '(not recorded)') AS tier,
    coalesce(model, '(none)') AS model,
    pr_number, issue_number, cost_usd, output_tokens
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND $__timeFilter(event_ts)
    AND raw_source = 'ci'
    AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name = 'claude_code.api_request'
    AND run_id IS NOT NULL
),
runs AS (
  SELECT run_key,
    CASE WHEN max(pr_number) IS NOT NULL THEN 'pr' WHEN max(issue_number) IS NOT NULL THEN 'issue' ELSE 'none' END AS work_item_kind
  FROM e
  GROUP BY run_key
),
g AS (
  SELECT e.persona, e.tier, e.model, r.work_item_kind,
    count(DISTINCT e.run_key) AS runs, count(*) AS model_turns, sum(e.cost_usd) AS cost,
    approx_percentile(e.output_tokens, 0.5) AS p50, approx_percentile(e.output_tokens, 0.95) AS p95, approx_percentile(e.output_tokens, 0.99) AS p99
  FROM e JOIN runs r ON r.run_key = e.run_key
  GROUP BY e.persona, e.tier, e.model, r.work_item_kind
)
SELECT persona, tier, model, work_item_kind, runs,
  round(cost, 2) AS cost,
  CASE WHEN runs >= 20 THEN round(cost / runs, 2) END AS cost_per_run,
  CASE WHEN runs >= 20 THEN round(1.0 * model_turns / runs, 1) END AS turns_per_run,
  CASE WHEN runs >= 20 THEN p50 END AS p50_output_tokens,
  CASE WHEN runs >= 20 THEN p95 END AS p95_output_tokens,
  CASE WHEN runs >= 20 THEN p99 END AS p99_output_tokens
FROM g
ORDER BY g.cost DESC
LIMIT 100
