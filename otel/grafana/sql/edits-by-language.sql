-- otel/grafana/sql/edits-by-language.sql: code edits by language and decision (claude_code.code_edit_tool.decision).
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT
  coalesce(element_at(attributes, 'language'), 'unknown') AS language,
  sum(CASE WHEN element_at(attributes, 'decision') = 'accept' THEN point_value ELSE 0 END) AS accepted,
  sum(CASE WHEN element_at(attributes, 'decision') = 'reject' THEN point_value ELSE 0 END) AS rejected
FROM otel_agent.metrics
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(point_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND metric_name = 'claude_code.code_edit_tool.decision'
GROUP BY 1
ORDER BY accepted + rejected DESC
