-- otel/grafana/sql/active-time-day.sql: active hours per day by persona (claude_code.active_time.total).
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT
  date_parse(event_date, '%Y-%m-%d') AS time,
  coalesce(persona, 'desk') AS persona,
  sum(point_value) / 3600.0 AS hours
FROM otel_agent.metrics
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(point_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND metric_name = 'claude_code.active_time.total'
  AND aggregation_temporality = 'delta'
GROUP BY 1, 2
ORDER BY 1, 2
