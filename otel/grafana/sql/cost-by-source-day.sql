-- otel/grafana/sql/cost-by-source-day.sql: Claude cost per day per raw source
-- (ci, laptop), last 30 days, for the agent-cost dashboard (#2714). Factory
-- Runs are not OTel sessions; their cost is in factory-runs-per-day.sql.
SELECT
  date_parse(m.event_date, '%Y-%m-%d') AS time,
  m.raw_source AS source,
  round(sum(m.point_value), 2) AS cost_usd
FROM otel_agent.metrics m
WHERE m.event_date >= CAST(current_date - INTERVAL '30' DAY AS varchar)
  AND m.metric_name = 'claude_code.cost.usage'
  AND m.aggregation_temporality = 'delta'
GROUP BY 1, 2
ORDER BY 1, 2
