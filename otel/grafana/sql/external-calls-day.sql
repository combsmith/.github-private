-- otel/grafana/sql/external-calls-day.sql: external calls per day: web fetch, web search and MCP tools.
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT
  date_parse(event_date, '%Y-%m-%d') AS time,
  CASE WHEN (tool_name = 'mcp_tool' OR starts_with(tool_name, 'mcp__')) THEN 'MCP: ' || coalesce(mcp_server_name, '?') ELSE tool_name END AS kind,
  count(*) AS calls
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND event_name = 'claude_code.tool_result'
  AND (tool_name IN ('WebFetch', 'WebSearch', 'mcp_tool') OR starts_with(tool_name, 'mcp__'))
GROUP BY 1, 2
ORDER BY 1, 2
