-- otel/grafana/sql/session-cost-by-agent.sql: one session's cost per hour, split by who spent it:
-- the main thread or each subagent type (agent.name on the API request).
-- Dashboard query (#2703). ${session} is the dashboard's session variable; reads the dashboard
-- range, to the event (the session table's link fits it to the session, a prompt link to the prompt; ${prompt} keeps only that prompt's events). Costs are list-price estimates.
SELECT greatest(date_trunc('hour', event_ts), CAST(from_unixtime(${__from} / 1000e0) AS timestamp)) AS time,
  coalesce(agent_name, 'main thread') AS agent,
  round(sum(cost_usd), 4) AS cost
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND session_id = ${session:sqlstring}
  AND $__timeFilter(event_ts)
  AND (${prompt:sqlstring} = 'all' OR prompt_id = ${prompt:sqlstring})
  AND event_name = 'claude_code.api_request'
GROUP BY 1, 2
ORDER BY 1, 2
