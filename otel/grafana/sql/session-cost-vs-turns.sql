-- otel/grafana/sql/session-cost-vs-turns.sql: one point per session: model turns against cost (the cost driver, #2791).
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT
  count(*) AS turns,
  round(sum(cost_usd), 4) AS cost
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND event_name = 'claude_code.api_request'
GROUP BY session_id
HAVING sum(cost_usd) > 0
