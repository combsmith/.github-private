-- otel/grafana/sql/session-recent.sql: recent sessions with their start and end,
-- for the drill-down's clickable session table (#2714). ${source} and ${persona}
-- are dashboard variables; the time range prunes partitions. Costs are
-- list-price estimates.
WITH filtered_sessions AS (
  SELECT DISTINCT session_id FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND $__timeFilter(event_ts)
    AND raw_source IN (${source:singlequote})
    AND coalesce(persona, 'desk') IN (${persona:singlequote})
),
full_bounds AS (
  SELECT
    s.session_id,
    min(e.event_ts) AS session_start,
    max(e.event_ts) AS session_end
  FROM filtered_sessions s
  JOIN otel_agent.session_events e ON e.session_id = s.session_id
  GROUP BY s.session_id
)
SELECT
  s.session_id,
  date_format(b.session_start, '%Y-%m-%d %H:%i') AS started,
  max(raw_source) AS source,
  coalesce(max(persona), 'desk') AS persona,
  max(repository) AS repository,
  max(pr_number) AS pr,
  max(issue_number) AS issue,
  count_if(event_name = 'claude_code.api_request') AS model_turns,
  round(sum(cost_usd), 2) AS cost,
  to_unixtime(b.session_start) * 1000 - 60000 AS from_ms,
  to_unixtime(b.session_end) * 1000 + 60000 AS to_ms
FROM filtered_sessions s
JOIN otel_agent.session_events e ON e.session_id = s.session_id
JOIN full_bounds b ON b.session_id = s.session_id
GROUP BY s.session_id, b.session_start, b.session_end
HAVING sum(e.cost_usd) > 0
ORDER BY b.session_start DESC
LIMIT 200
