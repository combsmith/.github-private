-- otel/grafana/sql/session-context.sql: one session's context size on every model turn
-- (input + cache read + cache write tokens), by main thread or subagent type. A sawtooth
-- is the context filling and being compacted; a high flat line is every turn re-reading it.
-- Dashboard query (#2703). ${session} is the dashboard's session variable; reads the dashboard
-- range, to the event (the session table's link fits it to the session, a prompt link to the prompt; ${prompt} keeps only that prompt's events). Costs are list-price estimates.
SELECT event_ts AS time,
  coalesce(agent_name, 'main thread') AS agent,
  coalesce(input_tokens, 0) + coalesce(cache_read_tokens, 0) + coalesce(cache_creation_tokens, 0) AS context_tokens
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND session_id = ${session:sqlstring}
  AND $__timeFilter(event_ts)
  AND (${prompt:sqlstring} = 'all' OR prompt_id = ${prompt:sqlstring})
  AND event_name = 'claude_code.api_request'
ORDER BY event_ts, event_sequence
