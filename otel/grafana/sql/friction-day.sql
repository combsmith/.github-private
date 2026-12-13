-- otel/grafana/sql/friction-day.sql: friction signals per day: compactions, tool failures and
-- internal errors. A rise in any of them is worth a drill-down.
-- Dashboard query (#2703). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT date_parse(event_date, '%Y-%m-%d') AS time,
  CASE WHEN event_name = 'claude_code.compaction' THEN 'compactions'
       WHEN event_name = 'claude_code.internal_error' THEN 'internal errors'
       ELSE 'tool failures' END AS signal,
  count(*) AS events
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND (event_name IN ('claude_code.compaction', 'claude_code.internal_error')
       OR (event_name = 'claude_code.tool_result' AND success = false))
GROUP BY 1, 2
ORDER BY 1, 2
