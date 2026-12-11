-- otel/grafana/sql/edit-acceptance.sql: edit acceptance ratio (empty under 20 decisions) and who decided.
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT
  CASE WHEN sum(point_value) >= 20
       THEN sum(CASE WHEN element_at(attributes, 'decision') = 'accept' THEN point_value ELSE 0 END) / sum(point_value) END AS acceptance_ratio,
  sum(point_value) AS decisions,
  sum(CASE WHEN element_at(attributes, 'source') = 'config' THEN point_value ELSE 0 END) AS auto_decided
FROM otel_agent.metrics
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(point_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND metric_name = 'claude_code.code_edit_tool.decision'
