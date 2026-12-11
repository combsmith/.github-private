-- otel/grafana/sql/tokens-by-type-day.sql: tokens per day by type (input, output, cache read, cache write).
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT
  date_parse(event_date, '%Y-%m-%d') AS time,
  CASE attr_type WHEN 'cacheRead' THEN 'cache read' WHEN 'cacheCreation' THEN 'cache write' ELSE attr_type END AS type,
  sum(point_value) AS tokens
FROM otel_agent.metrics
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(point_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND metric_name = 'claude_code.token.usage'
  AND aggregation_temporality = 'delta'
GROUP BY 1, 2
ORDER BY 1, 2
