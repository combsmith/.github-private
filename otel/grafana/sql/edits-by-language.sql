-- otel/grafana/sql/edits-by-language.sql: code edits by language and decision (claude_code.code_edit_tool.decision).
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT
  coalesce(attributes['language'], 'unknown') AS language,
  count_if(attributes['decision'] = 'accept') AS accepted,
  count_if(attributes['decision'] = 'reject') AS rejected
FROM otel_agent.metrics
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, '(none)') IN (${persona:singlequote})
  AND metric_name = 'claude_code.code_edit_tool.decision'
GROUP BY 1
ORDER BY 2 + 3 DESC
