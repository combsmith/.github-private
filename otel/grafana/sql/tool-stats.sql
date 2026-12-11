-- otel/grafana/sql/tool-stats.sql: per tool: calls, failure share, latency and result size.
-- failure_pct counts known outcomes only (success NULL is unknown, not a success) and is NULL under 20 of them.
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT
  CASE WHEN (tool_name = 'mcp_tool' OR starts_with(tool_name, 'mcp__')) THEN 'mcp:' || coalesce(mcp_server_name, '?') ELSE tool_name END AS tool,
  count(*) AS calls,
  CASE WHEN count_if(success IS NOT NULL) >= 20
       THEN round(100.0 * count_if(NOT success) / count_if(success IS NOT NULL), 1) END AS failure_pct,
  approx_percentile(duration_ms, 0.5) / 1000.0 AS p50_seconds,
  approx_percentile(duration_ms, 0.95) / 1000.0 AS p95_seconds,
  round(avg(try_cast(element_at(attributes, 'tool_result_size_bytes') AS double)) / 1024, 1) AS avg_result_kb
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND event_name = 'claude_code.tool_result'
GROUP BY 1
ORDER BY 2 DESC
