-- otel/grafana/sql/cache-kpis.sql: prompt-cache headline numbers for the range.
-- Dashboard query (#2703, prompt cache). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Token counts per API request from session_events.
-- hit_ratio = cache read / (input + cache read + cache write): the share of the prompt served
-- from cache. reuse = cache read / cache write: how many times each written token was read back.
-- saved_input_equiv: input tokens saved, net, priced as uncached input. A cache read costs 0.1x
-- input and a 5-minute cache write 1.25x (Anthropic's multipliers), so 0.9 x read - 0.25 x write.
-- It is an estimate: a 1-hour cache write costs 2x, and the events don't say which TTL was used.
WITH r AS (
  SELECT coalesce(input_tokens, 0) AS inp, coalesce(cache_read_tokens, 0) AS rd, coalesce(cache_creation_tokens, 0) AS wr
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND $__timeFilter(event_ts)
    AND raw_source IN (${source:singlequote})
    AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name = 'claude_code.api_request'
)
SELECT
  count(*) AS requests,
  round(100.0 * sum(rd) / nullif(sum(inp + rd + wr), 0), 1) AS hit_ratio,
  round(100.0 * sum(wr) / nullif(sum(inp + rd + wr), 0), 1) AS write_share,
  round(1.0 * sum(rd) / nullif(sum(wr), 0), 1) AS reuse,
  CAST(round(0.9 * sum(rd) - 0.25 * sum(wr)) AS bigint) AS saved_input_equiv
FROM r
