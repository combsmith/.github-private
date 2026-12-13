-- otel/grafana/sql/session-summary.sql: one session's totals.
-- Dashboard query (#2714). ${session} is the dashboard's session variable; reads the dashboard
-- range, to the event (the session table's link fits it to the session, a prompt link to the prompt; ${prompt} keeps only that prompt's events). Costs are list-price estimates.
SELECT
  max(raw_source) AS source, coalesce(max(persona), 'desk') AS persona, max(repository) AS repository,
  max(pr_number) AS pr, max(issue_number) AS issue, max(run_id) AS run_id,
  min(event_ts) AS started, date_diff('second', min(event_ts), max(event_ts)) AS duration_s,
  count_if(event_name = 'claude_code.user_prompt') AS prompts,
  count_if(event_name = 'claude_code.api_request') AS model_turns,
  count_if(event_name = 'claude_code.tool_result') AS tool_calls,
  count_if(event_name = 'claude_code.subagent_completed') AS subagent_runs,
  count_if(event_name = 'claude_code.compaction') AS compactions,
  round(100 * sum(CASE WHEN agent_name IS NOT NULL THEN cost_usd ELSE 0 END) / nullif(sum(cost_usd), 0), 0) AS subagent_cost_pct,
  round(100 * sum(CASE WHEN model LIKE '%opus%' THEN cost_usd ELSE 0 END) / nullif(sum(cost_usd), 0), 0) AS opus_cost_pct,
  round(sum(cost_usd), 2) AS cost
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND session_id = ${session:sqlstring}
  AND $__timeFilter(event_ts)
  AND (${prompt:sqlstring} = 'all' OR prompt_id = ${prompt:sqlstring})
