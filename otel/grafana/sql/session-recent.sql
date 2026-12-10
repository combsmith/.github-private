-- otel/grafana/sql/session-recent.sql: recent sessions with their start and end,
-- for the drill-down's clickable session table (#2714). ${source} and ${persona}
-- are dashboard variables; the time range prunes partitions. Costs are
-- list-price estimates.
SELECT
  session_id,
  date_format(min(event_ts), '%Y-%m-%d %H:%i') AS started,
  max(raw_source) AS source,
  coalesce(max(persona), 'desk') AS persona,
  max(repository) AS repository,
  max(pr_number) AS pr,
  max(issue_number) AS issue,
  count_if(event_name = 'claude_code.api_request') AS model_turns,
  round(sum(cost_usd), 2) AS cost,
  to_unixtime(min(event_ts)) * 1000 - 60000 AS from_ms,
  to_unixtime(max(event_ts)) * 1000 + 60000 AS to_ms
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
GROUP BY session_id
HAVING sum(cost_usd) > 0
ORDER BY min(event_ts) DESC
LIMIT 200
