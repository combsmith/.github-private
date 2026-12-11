-- otel/grafana/sql/session-state.sql: one session's steps as intervals over time, for the state timeline.
-- Dashboard query (#2714). ${session} is the dashboard's session variable; reads the dashboard
-- range (the session table's link fits it to the session). Costs are list-price estimates.
-- A tool result or API request is logged when it completes, so a step runs from
-- event_ts - duration_ms to event_ts. Each step emits a start row and an 'idle' row at its
-- end; a prompt is a one-second marker. The state timeline shows each value until the next row.
WITH ev AS (
  SELECT event_ts, event_sequence, event_name,
    CASE WHEN event_name = 'claude_code.api_request' THEN 'model'
         WHEN event_name = 'claude_code.user_prompt' THEN 'prompt'
         WHEN (tool_name = 'mcp_tool' OR starts_with(tool_name, 'mcp__')) THEN 'MCP'
         ELSE coalesce(tool_name, regexp_replace(event_name, '^claude_code\.', '')) END AS step,
    CASE WHEN event_name = 'claude_code.user_prompt' THEN 1000
         ELSE greatest(coalesce(duration_ms, 0), 1) END AS span_ms
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND session_id = '${session}'
    AND event_name IN ('claude_code.user_prompt', 'claude_code.api_request', 'claude_code.tool_result')
),
rows AS (
  SELECT CASE WHEN event_name = 'claude_code.user_prompt' THEN event_ts
              ELSE event_ts - span_ms * INTERVAL '0.001' SECOND END AS time,
         step, event_sequence, 1 AS k
  FROM ev
  UNION ALL
  SELECT CASE WHEN event_name = 'claude_code.user_prompt' THEN event_ts + span_ms * INTERVAL '0.001' SECOND
              ELSE event_ts END AS time,
         'idle' AS step, event_sequence, 0 AS k
  FROM ev
)
SELECT time, step
FROM rows
ORDER BY time, k, event_sequence
