-- otel/grafana/sql/session-state.sql: one session's steps as states over time, for the state timeline.
-- Dashboard query (#2714). ${session} is the dashboard's session variable; reads the dashboard
-- range (the session table's link fits it to the session). Costs are list-price estimates.
SELECT
  CASE WHEN event_name IN ('claude_code.user_prompt', 'claude_code.api_request') THEN event_ts
       ELSE event_ts - interval '1' millisecond * duration_ms END AS time_start,
  event_ts AS time_end,
  CASE WHEN event_name = 'claude_code.api_request' THEN 'model'
       WHEN event_name = 'claude_code.user_prompt' THEN 'prompt'
       WHEN (tool_name = 'mcp_tool' OR starts_with(tool_name, 'mcp__')) THEN 'MCP'
       ELSE coalesce(tool_name, regexp_replace(event_name, '^claude_code\.', '')) END AS step
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND session_id = '${session}'
  AND event_name IN ('claude_code.user_prompt', 'claude_code.api_request', 'claude_code.tool_result')
ORDER BY event_ts, event_sequence
