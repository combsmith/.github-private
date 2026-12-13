-- otel/grafana/sql/prompt-outliers.sql: the most expensive prompts in range across all sessions.
-- A prompt is one user message or background notification and everything it set off.
-- Dashboard query (#2703). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT session_id,
  coalesce(max(persona), 'desk') AS persona,
  date_format(min(event_ts), '%m-%d %H:%i') AS started,
  round(date_diff('millisecond', min(event_ts), max(event_ts)) / 60000.0, 1) AS minutes,
  count_if(event_name = 'claude_code.api_request') AS model_turns,
  count_if(event_name = 'claude_code.subagent_completed') AS subagent_runs,
  count_if(event_name = 'claude_code.compaction') AS compactions,
  count_if(event_name = 'claude_code.tool_result' AND success = false) AS tool_failures,
  max(CASE WHEN event_name = 'claude_code.api_request'
           THEN coalesce(input_tokens, 0) + coalesce(cache_read_tokens, 0) + coalesce(cache_creation_tokens, 0) END) AS max_context,
  round(sum(cost_usd), 2) AS cost,
  prompt_id,
  to_unixtime(min(event_ts)) * 1000 - 30000 AS from_ms,
  to_unixtime(max(event_ts)) * 1000 + 30000 AS to_ms
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND prompt_id IS NOT NULL
GROUP BY session_id, prompt_id
HAVING sum(cost_usd) > 0
ORDER BY sum(cost_usd) DESC
LIMIT 50
