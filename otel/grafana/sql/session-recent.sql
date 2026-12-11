-- otel/grafana/sql/session-recent.sql: recent sessions with their start and end,
-- for the drill-down's clickable session table (#2714). ${source} and ${persona}
-- are dashboard variables; the time range prunes partitions. Costs are
-- list-price estimates. from_ms/to_ms are the session's full bounds, read up to
-- 7 days either side of the range, so a session that crosses a range or date
-- edge opens with all of its activity.
WITH picked AS (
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
  min(event_ts) AS first_ts
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
GROUP BY session_id
HAVING sum(cost_usd) > 0
ORDER BY min(event_ts) DESC
LIMIT 200
),
bounds AS (
  SELECT session_id, min(event_ts) AS start_ts, max(event_ts) AS end_ts
  FROM otel_agent.session_events
  WHERE event_date BETWEEN date_format(date_add('day', -7, date_parse($__rawTimeFrom('yyyy-MM-dd'), '%Y-%m-%d')), '%Y-%m-%d')
                       AND date_format(date_add('day', 7, date_parse($__rawTimeTo('yyyy-MM-dd'), '%Y-%m-%d')), '%Y-%m-%d')
    AND session_id IN (SELECT session_id FROM picked)
  GROUP BY session_id
)
SELECT p.session_id, date_format(b.start_ts, '%Y-%m-%d %H:%i') AS started, p.source, p.persona, p.repository, p.pr, p.issue, p.model_turns, p.cost,
  to_unixtime(b.start_ts) * 1000 - 60000 AS from_ms,
  to_unixtime(b.end_ts) * 1000 + 60000 AS to_ms
FROM picked p JOIN bounds b ON b.session_id = p.session_id
ORDER BY p.first_ts DESC
