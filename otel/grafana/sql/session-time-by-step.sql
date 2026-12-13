-- otel/grafana/sql/session-time-by-step.sql: one session's time and count by tool.
-- Dashboard query (#2714). ${session} is the dashboard's session variable; reads the dashboard
-- range, to the event (the session table's link fits it to the session, a prompt link to the prompt; ${prompt} keeps only that prompt's events). Costs are list-price estimates.
SELECT
  CASE WHEN event_name = 'claude_code.api_request' THEN 'model turns'
       WHEN (tool_name = 'mcp_tool' OR starts_with(tool_name, 'mcp__')) THEN 'MCP' ELSE tool_name END AS step,
  count(*) AS calls,
  round(sum(duration_ms) / 1000.0, 1) AS seconds
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND session_id = ${session:sqlstring}
  AND $__timeFilter(event_ts)
  AND (${prompt:sqlstring} = 'all' OR prompt_id = ${prompt:sqlstring})
  AND event_name IN ('claude_code.api_request', 'claude_code.tool_result')
GROUP BY 1
ORDER BY 3 DESC
