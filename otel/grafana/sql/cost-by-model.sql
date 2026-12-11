-- otel/grafana/sql/cost-by-model.sql: cost by model.
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT coalesce(model, 'unknown') AS model, round(sum(point_value), 2) AS cost
FROM otel_agent.metrics
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(point_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND metric_name = 'claude_code.cost.usage'
  AND aggregation_temporality = 'delta'
GROUP BY 1
ORDER BY 2 DESC
