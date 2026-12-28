-- otel/grafana/sql/cache-by-group.sql: prompt-cache use by persona, model and thread (main or
-- the subagent type), largest token volume first.
-- Dashboard query (#2703, prompt cache). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Token counts per API request from session_events.
-- hit_ratio = cache read / (input + cache read + cache write): the share of the prompt served
-- from cache. reuse = cache read / cache write: how many times each written token was read back.
-- saved_input_equiv: 0.9 x cache read - 0.25 x cache write, an estimate that prices every write at
-- the 5-minute rate. cache-kpis.sql uses the real lifetime, so its total is lower.
WITH r AS (
  SELECT coalesce(persona, 'desk') AS persona, coalesce(model, '(none)') AS model,
    coalesce(agent_name, 'main') AS thread, cost_usd,
    coalesce(input_tokens, 0) AS inp, coalesce(cache_read_tokens, 0) AS rd, coalesce(cache_creation_tokens, 0) AS wr
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND $__timeFilter(event_ts)
    AND raw_source IN (${source:singlequote})
    AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name = 'claude_code.api_request'
)
SELECT persona, model, thread,
  count(*) AS requests,
  round(100.0 * sum(rd) / nullif(sum(inp + rd + wr), 0), 1) AS hit_ratio,
  round(100.0 * sum(wr) / nullif(sum(inp + rd + wr), 0), 1) AS write_share,
  round(1.0 * sum(rd) / nullif(sum(wr), 0), 1) AS reuse,
  CAST(round(0.9 * sum(rd) - 0.25 * sum(wr)) AS bigint) AS saved_input_equiv,
  round(sum(cost_usd), 2) AS cost_usd
FROM r
GROUP BY 1, 2, 3
ORDER BY sum(inp + rd + wr) DESC
LIMIT 50
