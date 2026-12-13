-- otel/grafana/sql/session-prompts.sql: one session's prompts, most expensive first. A prompt
-- is everything one user message (or background notification) set off: its model turns,
-- subagent runs, compactions and tool calls. The link opens the drill-down on that window.
-- Dashboard query (#2703). ${session} is the dashboard's session variable; reads the dashboard
-- range, to the event (the session table's link fits it to the session, a prompt link to the prompt). Costs are list-price estimates.
SELECT
  date_format(min(event_ts), '%m-%d %H:%i:%s') AS started,
  round(date_diff('millisecond', min(event_ts), max(event_ts)) / 60000.0, 1) AS minutes,
  count_if(event_name = 'claude_code.api_request') AS model_turns,
  count_if(event_name = 'claude_code.api_request' AND agent_name IS NOT NULL) AS subagent_turns,
  count_if(event_name = 'claude_code.subagent_completed') AS subagent_runs,
  count_if(event_name = 'claude_code.compaction') AS compactions,
  count_if(event_name = 'claude_code.tool_result') AS tool_calls,
  count_if(event_name = 'claude_code.tool_result' AND success = false) AS tool_failures,
  max(CASE WHEN event_name = 'claude_code.api_request'
           THEN coalesce(input_tokens, 0) + coalesce(cache_read_tokens, 0) + coalesce(cache_creation_tokens, 0) END) AS max_context,
  round(sum(cost_usd), 2) AS cost,
  prompt_id,
  to_unixtime(min(event_ts)) * 1000 - 30000 AS from_ms,
  to_unixtime(max(event_ts)) * 1000 + 30000 AS to_ms
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND session_id = ${session:sqlstring}
  AND $__timeFilter(event_ts)
  AND prompt_id IS NOT NULL
GROUP BY prompt_id
HAVING sum(cost_usd) > 0
ORDER BY sum(cost_usd) DESC
LIMIT 300
