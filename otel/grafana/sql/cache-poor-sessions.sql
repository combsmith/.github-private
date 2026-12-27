-- otel/grafana/sql/cache-poor-sessions.sql: sessions that re-wrote their prompt cache the most:
-- the 50 with the most cache-write tokens after their first request, among sessions with at least
-- 5 model turns. cold_restarts counts later requests that read nothing from cache but wrote to
-- it (the prefix changed, or the cache expired); gaps_over_5m counts pauses of more than 5 minutes
-- between consecutive requests in one thread (the default cache lifetime is 5 minutes).
-- Dashboard query (#2703, prompt cache). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Token counts per API request from session_events.
-- hit_ratio = cache read / (input + cache read + cache write): the share of the prompt served
-- from cache. reuse = cache read / cache write: how many times each written token was read back.
WITH r AS (
  SELECT session_id, raw_source, coalesce(persona, 'desk') AS persona, repository, event_ts, cost_usd,
    coalesce(input_tokens, 0) AS inp, coalesce(cache_read_tokens, 0) AS rd, coalesce(cache_creation_tokens, 0) AS wr,
    row_number() OVER (PARTITION BY session_id, coalesce(agent_name, '') ORDER BY time_unix_nano, event_sequence) AS turn,
    (time_unix_nano - lag(time_unix_nano) OVER (PARTITION BY session_id, coalesce(agent_name, '') ORDER BY time_unix_nano, event_sequence)) / 1e9 AS gap_s
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND $__timeFilter(event_ts)
    AND raw_source IN (${source:singlequote})
    AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name = 'claude_code.api_request'
),
s AS (
  SELECT session_id, max(raw_source) AS source, max(persona) AS persona, max(repository) AS repository,
    min(event_ts) AS first_ts, max(event_ts) AS last_ts,
    count(*) AS model_turns,
    round(sum(cost_usd), 2) AS cost_usd,
    round(100.0 * sum(rd) / nullif(sum(inp + rd + wr), 0), 1) AS hit_ratio,
    round(1.0 * sum(rd) / nullif(sum(wr), 0), 1) AS reuse,
    sum(CASE WHEN turn > 1 THEN wr ELSE 0 END) AS rewrite_tokens,
    count_if(turn > 1 AND rd = 0 AND wr > 0) AS cold_restarts,
    count_if(gap_s > 300) AS gaps_over_5m
  FROM r
  GROUP BY session_id
  HAVING count(*) >= 5
)
SELECT session_id, source, persona, repository,
  first_ts, model_turns, cost_usd, hit_ratio, reuse, rewrite_tokens, cold_restarts, gaps_over_5m,
  CAST(to_unixtime(first_ts) * 1000 AS bigint) - 60000 AS from_ms,
  CAST(to_unixtime(last_ts) * 1000 AS bigint) + 60000 AS to_ms
FROM s
ORDER BY rewrite_tokens DESC
LIMIT 50
