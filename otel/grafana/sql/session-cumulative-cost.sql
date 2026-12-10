-- otel/grafana/sql/session-cumulative-cost.sql: one session's cost as it builds up, by elapsed seconds.
-- Dashboard query (#2714). ${session} is the dashboard's session variable; reads the last 30 days. Costs are list-price estimates.
SELECT date_diff('millisecond', min(event_ts) OVER (), event_ts) / 1000.0 AS elapsed_s,
  sum(cost_usd) OVER (ORDER BY event_ts, event_sequence ROWS UNBOUNDED PRECEDING) AS cost
FROM otel_agent.session_events
WHERE event_date >= CAST(current_date - INTERVAL '30' DAY AS varchar)
  AND session_id = '${session}'
  AND event_name = 'claude_code.api_request'
ORDER BY 1
