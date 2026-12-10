-- otel/grafana/sql/session-state.sql: one session's steps as states over time, for the state timeline.
-- Dashboard query (#2714). ${session} is the dashboard's session variable; reads the last 30 days. Costs are list-price estimates.
SELECT event_ts AS time,
  CASE WHEN event_name = 'claude_code.api_request' THEN 'model'
       WHEN event_name = 'claude_code.user_prompt' THEN 'prompt'
       WHEN tool_name = 'mcp_tool' THEN 'MCP'
       ELSE coalesce(tool_name, regexp_replace(event_name, '^claude_code\.', '')) END AS step
FROM otel_agent.session_events
WHERE event_date >= CAST(current_date - INTERVAL '30' DAY AS varchar)
  AND session_id = '${session}'
  AND event_name IN ('claude_code.user_prompt', 'claude_code.api_request', 'claude_code.tool_result')
ORDER BY event_ts, event_sequence
