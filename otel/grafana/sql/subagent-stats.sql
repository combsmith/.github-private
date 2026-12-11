-- otel/grafana/sql/subagent-stats.sql: subagent runs by model: count and duration.
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT
  coalesce(model, 'unknown') AS model,
  count(*) AS runs,
  approx_percentile(duration_ms, 0.5) / 1000.0 AS p50_seconds,
  approx_percentile(duration_ms, 0.95) / 1000.0 AS p95_seconds
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND event_name = 'claude_code.subagent_completed'
GROUP BY 1
ORDER BY 2 DESC
