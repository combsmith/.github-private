-- otel/grafana/sql/cost-per-pr-issue.sql: CI cost per pull request or issue: every agent pass on it added up (top 30).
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
         max(conclusion) AS conclusion, bool_or(hold_applied) AS held, bool_or(fallback) AS fallback,
         max(persona) AS persona, max(repository) AS repository,
         max(pr_number) AS pr_number, max(issue_number) AS issue_number, min(event_ts) AS outcome_ts
  FROM otel_agent.run_outcomes
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND date_format(date_add('day', 1, date_parse($__rawTimeTo('yyyy-MM-dd'), '%Y-%m-%d')), '%Y-%m-%d')
    AND raw_source = 'ci'
  GROUP BY run_id, run_attempt
),
attempts AS (
  -- every attempt seen in the metrics or the outcome records; a full engine fallback has no cost metrics, so its cost stays NULL
  SELECT coalesce(c.run_id, o.run_id) AS run_id, coalesce(c.run_attempt, o.run_attempt) AS run_attempt,
         coalesce(c.persona, o.persona) AS persona, coalesce(c.repository, o.repository) AS repository,
         coalesce(c.pr_number, o.pr_number) AS pr_number, coalesce(c.issue_number, o.issue_number) AS issue_number,
         c.cost AS cost, o.conclusion AS conclusion, o.held AS held
  FROM run_cost c FULL OUTER JOIN outcome o ON o.run_id = c.run_id AND o.run_attempt = c.run_attempt
  WHERE c.run_id IS NOT NULL OR $__timeFilter(o.outcome_ts)
)
SELECT
  c.repository,
  CASE WHEN c.pr_number IS NOT NULL THEN 'PR #' || CAST(c.pr_number AS varchar)
       ELSE 'issue #' || CAST(c.issue_number AS varchar) END AS item,
  count(*) AS passes,
  count_if(c.held) AS held_passes,
  count_if(c.conclusion = 'failure') AS failed_passes,
  round(sum(c.cost), 2) AS cost,
  round(sum(c.cost) / count(c.cost), 2) AS cost_per_pass
FROM attempts c
WHERE (c.pr_number IS NOT NULL OR c.issue_number IS NOT NULL)
  AND coalesce(c.persona, 'desk') IN (${persona:singlequote})
GROUP BY 1, 2
ORDER BY 6 DESC
LIMIT 30
