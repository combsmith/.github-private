-- otel/grafana/sql/cost-per-item-kpis.sql: cost per PR and per issue: medians and totals for the KPI tiles.
-- Dashboard query (#2714). ${persona} is a dashboard variable; CI runs only; the time range prunes partitions. Costs are list-price estimates.
WITH run_cost AS (
  SELECT run_id, run_attempt, max(persona) AS persona, max(repository) AS repository,
         max(pr_number) AS pr_number, max(issue_number) AS issue_number,
         sum(point_value) AS cost
  FROM otel_agent.metrics
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND $__timeFilter(point_ts)
    AND raw_source = 'ci'
    AND metric_name = 'claude_code.cost.usage'
    AND aggregation_temporality = 'delta'
  GROUP BY run_id, run_attempt
),
outcome AS (
  SELECT run_id, run_attempt,
         max(conclusion) AS conclusion, bool_or(hold_applied) AS held, bool_or(fallback) AS fallback
  FROM otel_agent.run_outcomes
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND date_format(date_add('day', 1, date_parse($__rawTimeTo('yyyy-MM-dd'), '%Y-%m-%d')), '%Y-%m-%d')
  GROUP BY run_id, run_attempt
),
items AS (
  SELECT CASE WHEN pr_number IS NOT NULL THEN 'pr' ELSE 'issue' END AS kind,
         repository, coalesce(pr_number, issue_number) AS num, sum(cost) AS cost, count(*) AS passes
  FROM run_cost
  WHERE (pr_number IS NOT NULL OR issue_number IS NOT NULL)
    AND coalesce(persona, 'desk') IN (${persona:singlequote})
  GROUP BY 1, 2, 3
)
SELECT
  approx_percentile(cost, 0.5) FILTER (WHERE kind = 'pr') AS median_cost_per_pr,
  approx_percentile(cost, 0.5) FILTER (WHERE kind = 'issue') AS median_cost_per_issue,
  avg(passes) FILTER (WHERE kind = 'pr') AS avg_passes_per_pr,
  count(*) FILTER (WHERE kind = 'pr') AS prs_touched,
  count(*) FILTER (WHERE kind = 'issue') AS issues_touched
FROM items
