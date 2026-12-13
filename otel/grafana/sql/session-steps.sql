-- otel/grafana/sql/session-steps.sql: one session's steps in order: the timeline.
-- Dashboard query (#2714). ${session} is the dashboard's session variable; reads the dashboard
-- range, to the event (the session table's link fits it to the session, a prompt link to the prompt; ${prompt} keeps only that prompt's events). Costs are list-price estimates.
SELECT event_ts AS time,
  CASE WHEN event_name = 'claude_code.tool_result' THEN coalesce(CASE WHEN (tool_name = 'mcp_tool' OR starts_with(tool_name, 'mcp__')) THEN 'MCP: ' || mcp_server_name END, tool_name)
       ELSE regexp_replace(event_name, '^claude_code\.', '') END AS step,
  duration_ms / 1000.0 AS seconds,
  success,
  model,
  round(cost_usd, 4) AS cost,
  output_tokens
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND session_id = ${session:sqlstring}
  AND $__timeFilter(event_ts)
  AND (${prompt:sqlstring} = 'all' OR prompt_id = ${prompt:sqlstring})
  AND event_name IN ('claude_code.user_prompt', 'claude_code.api_request', 'claude_code.tool_result',
                     'claude_code.subagent_completed', 'claude_code.compaction', 'claude_code.skill_activated')
ORDER BY event_ts, event_sequence
