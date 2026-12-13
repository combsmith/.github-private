-- otel/grafana/sql/tool-failures.sql: where tools fail: per tool, calls, known failures, the
-- failure share (known outcomes only; NULL under 20 of them) and the sessions affected.
-- Dashboard query (#2703). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT CASE WHEN (tool_name = 'mcp_tool' OR starts_with(tool_name, 'mcp__')) THEN 'mcp:' || coalesce(mcp_server_name, '?') ELSE tool_name END AS tool,
  count(*) AS calls,
  count_if(success = false) AS failures,
  CASE WHEN count_if(success IS NOT NULL) >= 20
       THEN round(100.0 * count_if(success = false) / count_if(success IS NOT NULL), 1) END AS failure_pct,
  count(DISTINCT CASE WHEN success = false THEN session_id END) AS sessions_with_failures,
  round(sum(CASE WHEN success = false THEN duration_ms END) / 60000.0, 1) AS minutes_in_failed_calls
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND event_name = 'claude_code.tool_result'
GROUP BY 1
HAVING count_if(success = false) > 0
ORDER BY failures DESC
LIMIT 30
