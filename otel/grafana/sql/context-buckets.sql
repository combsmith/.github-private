-- otel/grafana/sql/context-buckets.sql: model turns and their cost by context size. Spend that
-- sits in the large buckets is spend that fresher, smaller contexts would cut.
-- Dashboard query (#2703). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT CASE WHEN ctx < 50000 THEN '1: under 50k'
            WHEN ctx < 100000 THEN '2: 50-100k'
            WHEN ctx < 150000 THEN '3: 100-150k'
            WHEN ctx < 200000 THEN '4: 150-200k'
            ELSE '5: 200k+' END AS context,
  count(*) AS model_turns,
  round(sum(cost_usd), 2) AS cost
FROM (
  SELECT cost_usd, coalesce(input_tokens, 0) + coalesce(cache_read_tokens, 0) + coalesce(cache_creation_tokens, 0) AS ctx
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name = 'claude_code.api_request'
)
GROUP BY 1
ORDER BY 1
