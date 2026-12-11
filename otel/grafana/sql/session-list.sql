-- otel/grafana/sql/session-list.sql: the session picker: recent sessions, labelled by source, repo, run or PR, and cost.
-- Dashboard query (#2714). lists sessions in the dashboard range, under the Source and Persona filters. Costs are list-price estimates.
SELECT
  session_id AS value,
  date_format(min(event_ts), '%m-%d %H:%i') || '  ' || max(raw_source) || '  ' ||
    coalesce(max(persona), 'desk') || '  ' ||
    coalesce(regexp_replace(max(repository), '^[^/]+/', ''), '') ||
    coalesce(' PR#' || CAST(max(pr_number) AS varchar), ' issue#' || CAST(max(issue_number) AS varchar), '') ||
    '  $' || CAST(round(sum(cost_usd), 2) AS varchar) AS text
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND event_name = 'claude_code.api_request'
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
GROUP BY session_id
HAVING sum(cost_usd) > 0
ORDER BY min(event_ts) DESC
LIMIT 300
