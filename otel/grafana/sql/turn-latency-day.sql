-- otel/grafana/sql/turn-latency-day.sql: model-turn latency per day, p50 and p95 seconds.
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT
  date_parse(event_date, '%Y-%m-%d') AS time,
  approx_percentile(duration_ms, 0.5) / 1000.0 AS p50,
  approx_percentile(duration_ms, 0.95) / 1000.0 AS p95
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND event_name = 'claude_code.api_request'
GROUP BY 1
ORDER BY 1
