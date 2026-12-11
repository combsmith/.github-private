-- otel/grafana/sql/desk-cost-by-agent.sql: desk (laptop) cost by agent type:
-- the main session versus each kind of subagent it spawned (agent.name on
-- claude_code.api_request) (#2714). ${source} and ${persona} are dashboard
-- variables; the time range prunes partitions. Costs are list-price estimates.
SELECT
  coalesce(agent_name, 'main session') AS agent,
  count(DISTINCT session_id) AS sessions,
  count(*) AS model_turns,
  round(sum(cost_usd), 2) AS cost
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source = 'laptop'
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND event_name = 'claude_code.api_request'
GROUP BY 1
ORDER BY 4 DESC
