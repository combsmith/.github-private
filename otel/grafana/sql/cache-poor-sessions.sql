-- otel/grafana/sql/cache-poor-sessions.sql: sessions whose main thread rebuilt its prompt cache
-- the most: the 50 with the most rebuild_tokens (cache writes on main-thread requests after turn 1
-- that read nothing from cache, so the whole prefix was written again), among sessions with at
-- least 5 model turns in range. later_write_tokens is every main-thread write after turn 1; most of
-- it is normal incremental caching of new conversation turns, so it is context, not the ranking. Main thread only, because the events carry the subagent type
-- but no invocation ID; subagent_write_tokens shows the subagents' writes, each subagent run
-- starting cold by design.
-- cold_restarts: main-thread requests after turn 1 that read nothing from cache but wrote to it
-- (the prefix changed, or the cache expired). gaps_over_ttl: main-thread pauses between
-- consecutive requests longer than the session's cache lifetime, cache_ttl_min (5 or 60 minutes):
-- a shorter pause does not expire the cache. The lifetime is the one most of the main thread's
-- cache writes used, from the event's cache_creation_5m_tokens and cache_creation_1h_tokens. They
-- are missing until the collector keeps them (#3039), and 0 when the API did not report them; the
-- session then counts as 60 minutes, Claude Code's default for a subscription's main conversation,
-- which CI uses. So a session set to 5 minutes (#3036) without the split is under-counted.
-- hit_ratio and reuse are the main thread's too; model_turns and cost_usd count the whole session.
-- Dashboard query (#2703, prompt cache). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Token counts per API request from session_events.
-- hit_ratio = cache read / (input + cache read + cache write): the share of the prompt served
-- from cache. reuse = cache read / cache write: how many times each written token was read back.
WITH n AS (
  SELECT session_id, raw_source, coalesce(persona, 'desk') AS persona, repository, event_ts, cost_usd,
    agent_name IS NULL AS main,
    coalesce(input_tokens, 0) AS inp, coalesce(cache_read_tokens, 0) AS rd, coalesce(cache_creation_tokens, 0) AS wr,
    coalesce(try_cast(element_at(attributes, 'cache_creation_5m_tokens') AS double), 0) AS wr_5m,
    coalesce(try_cast(element_at(attributes, 'cache_creation_1h_tokens') AS double), 0) AS wr_1h,
    row_number() OVER (PARTITION BY session_id, agent_name IS NULL ORDER BY time_unix_nano, event_sequence) AS turn,
    (time_unix_nano - lag(time_unix_nano) OVER (PARTITION BY session_id, agent_name IS NULL ORDER BY time_unix_nano, event_sequence)) / 1e9 AS gap_s
  FROM otel_agent.session_events
  -- Read from 7 days before the range, so a session that started earlier keeps its real turn
  -- numbers; the range filter applies after numbering.
  WHERE event_date BETWEEN date_format(date_add('day', -7, date_parse($__rawTimeFrom('yyyy-MM-dd'), '%Y-%m-%d')), '%Y-%m-%d')
                       AND $__rawTimeTo('yyyy-MM-dd')
    AND raw_source IN (${source:singlequote})
    AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name = 'claude_code.api_request'
),
s AS (
  SELECT session_id, max(raw_source) AS source, max(persona) AS persona, max(repository) AS repository,
    min(event_ts) AS first_ts, max(event_ts) AS last_ts,
    count(*) AS model_turns,
    round(sum(cost_usd), 2) AS cost_usd,
    round(100.0 * sum(CASE WHEN main THEN rd ELSE 0 END) / nullif(sum(CASE WHEN main THEN inp + rd + wr ELSE 0 END), 0), 1) AS hit_ratio,
    round(1.0 * sum(CASE WHEN main THEN rd ELSE 0 END) / nullif(sum(CASE WHEN main THEN wr ELSE 0 END), 0), 1) AS reuse,
    sum(CASE WHEN main AND turn > 1 AND rd = 0 THEN wr ELSE 0 END) AS rebuild_tokens,
    sum(CASE WHEN main AND turn > 1 THEN wr ELSE 0 END) AS later_write_tokens,
    count_if(main AND turn > 1 AND rd = 0 AND wr > 0) AS cold_restarts,
    CASE WHEN sum(CASE WHEN main THEN wr_5m - wr_1h ELSE 0 END) > 0 THEN 5 ELSE 60 END AS cache_ttl_min,
    count_if(main AND gap_s > 300) AS gaps_5m,
    count_if(main AND gap_s > 3600) AS gaps_60m,
    sum(CASE WHEN NOT main THEN wr ELSE 0 END) AS subagent_write_tokens
  FROM n
  WHERE $__timeFilter(event_ts)
  GROUP BY session_id
  HAVING count(*) >= 5
)
SELECT session_id, source, persona, repository,
  first_ts, model_turns, cost_usd, hit_ratio, reuse, rebuild_tokens, cold_restarts, later_write_tokens,
  cache_ttl_min, CASE WHEN cache_ttl_min = 5 THEN gaps_5m ELSE gaps_60m END AS gaps_over_ttl, subagent_write_tokens,
  CAST(to_unixtime(first_ts) * 1000 AS bigint) - 60000 AS from_ms,
  CAST(to_unixtime(last_ts) * 1000 AS bigint) + 60000 AS to_ms
FROM s
ORDER BY rebuild_tokens DESC, later_write_tokens DESC
LIMIT 50
