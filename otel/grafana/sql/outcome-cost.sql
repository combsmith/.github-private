-- otel/grafana/sql/outcome-cost.sql: CI cost by run outcome per persona: success, failure, held, engine fallback, no outcome record.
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
         max(persona) AS persona, min(event_ts) AS outcome_ts
  FROM otel_agent.run_outcomes
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND date_format(date_add('day', 1, date_parse($__rawTimeTo('yyyy-MM-dd'), '%Y-%m-%d')), '%Y-%m-%d')
    AND raw_source = 'ci'
  GROUP BY run_id, run_attempt
),
j AS (
  -- every attempt seen in the metrics or the outcome records; a full engine fallback has no cost metrics, so its cost stays NULL
  SELECT coalesce(c.persona, o.persona, 'desk') AS persona,
    CASE WHEN o.run_id IS NULL THEN 'no outcome record'
         WHEN o.held THEN 'held for a human'
         WHEN o.conclusion = 'failure' THEN 'failed'
         WHEN o.conclusion IS DISTINCT FROM 'success' THEN coalesce(o.conclusion, 'unknown')
         WHEN o.fallback THEN 'succeeded on fallback'
         ELSE 'succeeded' END AS outcome,
    c.cost
  FROM run_cost c FULL OUTER JOIN outcome o ON o.run_id = c.run_id AND o.run_attempt = c.run_attempt
  WHERE (c.run_id IS NOT NULL OR $__timeFilter(o.outcome_ts))
    AND coalesce(c.persona, o.persona, 'desk') IN (${persona:singlequote})
)
SELECT persona, outcome, count(*) AS runs, round(sum(cost), 2) AS cost, round(avg(cost), 2) AS avg_cost,
       CASE WHEN sum(count(*)) OVER (PARTITION BY persona) >= 20
            THEN round(100.0 * sum(cost) / sum(sum(cost)) OVER (PARTITION BY persona), 1) END AS cost_share_pct
FROM j
GROUP BY 1, 2
ORDER BY 1, 4 DESC
