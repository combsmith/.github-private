-- otel/grafana/sql/edit-acceptance.sql: edit acceptance ratio (empty under 20 decisions) and who decided.
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT
  CASE WHEN count(*) >= 20 THEN avg(CASE WHEN attributes['decision'] = 'accept' THEN 1.0 ELSE 0.0 END) END AS acceptance_ratio,
  count(*) AS decisions,
  count_if(attributes['source'] = 'config') AS auto_decided
FROM otel_agent.metrics
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, '(none)') IN (${persona:singlequote})
  AND metric_name = 'claude_code.code_edit_tool.decision'
