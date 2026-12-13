-- otel/grafana/sql/agent-model-mix.sql: who spends, on which model: the main thread and each
-- subagent type, with turns, cost per turn, typical context and cache-write share. The place
-- to look for a subagent that could run on a smaller model or with less context.
-- Dashboard query (#2703). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT coalesce(agent_name, 'main thread') AS agent, model,
  count(*) AS model_turns,
  round(sum(cost_usd), 2) AS cost,
  round(sum(cost_usd) / count(*), 3) AS cost_per_turn,
  approx_percentile(coalesce(input_tokens, 0) + coalesce(cache_read_tokens, 0) + coalesce(cache_creation_tokens, 0), 0.5) AS p50_context,
  round(100.0 * coalesce(sum(cache_creation_tokens), 0) / nullif(coalesce(sum(cache_creation_tokens), 0) + coalesce(sum(cache_read_tokens), 0), 0), 1) AS cache_write_pct,
  round(avg(output_tokens)) AS avg_output_tokens,
  count(DISTINCT session_id) AS sessions
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND event_name = 'claude_code.api_request'
GROUP BY 1, 2
ORDER BY cost DESC
LIMIT 40
