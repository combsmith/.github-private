-- otel/grafana/sql/session-cumulative-cost.sql: one session's cost as it builds up, by seconds since its first event.
-- Dashboard query (#2714). ${session} is the dashboard's session variable; reads the dashboard
-- range, to the event (the session table's link fits it to the session, a prompt link to the prompt). Costs are list-price estimates.
WITH t0 AS (
  SELECT min(event_ts) AS start
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND session_id = ${session:sqlstring}
    AND $__timeFilter(event_ts)
)
SELECT date_diff('millisecond', (SELECT start FROM t0), event_ts) / 1000.0 AS elapsed_s,
  sum(cost_usd) OVER (ORDER BY event_ts, event_sequence ROWS UNBOUNDED PRECEDING) AS cost
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND session_id = ${session:sqlstring}
  AND $__timeFilter(event_ts)
  AND event_name = 'claude_code.api_request'
ORDER BY 1
