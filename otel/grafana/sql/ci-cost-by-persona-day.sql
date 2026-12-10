-- otel/grafana/sql/ci-cost-by-persona-day.sql: CI Claude cost per day per
-- persona, last 30 days, for the agent-cost dashboard (#2714). Sums the
-- claude_code.cost.usage delta points; a list-price estimate, not billed.
SELECT
  date_parse(m.event_date, '%Y-%m-%d') AS time,
  coalesce(m.persona, 'unknown') AS persona,
  round(sum(m.point_value), 2) AS cost_usd
FROM otel_agent.metrics m
WHERE m.event_date >= CAST(current_date - INTERVAL '30' DAY AS varchar)
  AND m.raw_source = 'ci'
  AND m.metric_name = 'claude_code.cost.usage'
  AND m.aggregation_temporality = 'delta'
GROUP BY 1, 2
ORDER BY 1, 2
