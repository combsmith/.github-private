-- otel/grafana/sql/session-prompt-ids.sql: the Prompt variable's options: 'all' first, then the
-- selected session's prompt IDs. Because the options follow ${session}, choosing another session
-- drops a stale prompt ID and Grafana falls back to 'all'.
-- Dashboard query (#2703). Reads the dashboard's date partitions, not the exact window, so a
-- prompt link's own ID is always an option.
SELECT v FROM (
  SELECT 'all' AS v, 0 AS o
  UNION ALL
  SELECT DISTINCT prompt_id AS v, 1 AS o
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND session_id = ${session:sqlstring}
    AND prompt_id IS NOT NULL
)
ORDER BY o, v
