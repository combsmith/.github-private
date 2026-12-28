-- otel/athena/queries/cache-efficiency.sql: prompt-cache use per persona, and per
-- persona and model, over the weekly report's window (#3040, part of #2882).
--
-- Two kinds of row (grain): `persona_model` for the report's Prompt cache table, and
-- `persona` for its TTL recommendation. CI API requests dated TODAY-21 .. TODAY-8 (UTC),
-- the 14 newest days outside the 7-day rewrite window. One more day is read, so a
-- request just after the window's start still has the pause before it. Every column
-- is defined in otel/athena/README.md ("Prompt-cache efficiency").
--
-- What a cache write cost (write_usd): a 5-minute write is 1.25x the input price and a
-- 1-hour write 2x. The lifetime is the split the event reports (cache_creation_5m_tokens,
-- cache_creation_1h_tokens; kept by the collector from #3039 on, and 0 and 0 when the API
-- gave none), else the one cost_usd implies: what is left after input, reads and output,
-- over the write tokens at the input price, is nearer 1.25 or nearer 2. A request with no
-- known price or cost is left out of both sides of the share.
--
-- The TTL figures (main conversation only: the TTL variable covers nothing else) sort
-- every prompt token that went through the cache by the pause since the prefix was last
-- used: re-read within 5 minutes, re-read after 5 to 60 minutes, or fresh (new, or idle
-- for over an hour). They do not depend on the TTL in force: after a 5 to 60 minute pause
-- the reusable part is the earlier request's prefix, whether it was read or written
-- again. A session's first request can reuse only what the persona's sessions share (tools
-- and system prompt), taken as the median that first requests read from cache; its pause is
-- since the persona's last request on that model. Tokens are priced at the input price, so
-- models with different prices add up.
--
-- Partition pruning on event_date. Register it as an Athena saved (named) query: see
-- otel/athena/README.md.
WITH prices AS (
  SELECT CAST(${claude_prices} AS array(row(
    pattern varchar, effective_from varchar, over_tokens bigint, p_in double, p_read double, p_out double))) AS list
),
requests AS (
  SELECT
    coalesce(e.persona, '(no persona)') AS persona, coalesce(e.model, '(none)') AS model,
    concat(coalesce(e.repository, ''), ' ', coalesce(e.workflow, ''), ' ', coalesce(CAST(e.run_id AS varchar), ''), ' ', coalesce(CAST(e.run_attempt AS varchar), '')) AS run_key,
    e.session_id, e.event_date, e.time_unix_nano, e.event_sequence, e.cost_usd,
    e.agent_name IS NULL AS main,
    coalesce(e.input_tokens, 0) AS inp, coalesce(e.output_tokens, 0) AS outp,
    coalesce(e.cache_read_tokens, 0) AS rd, coalesce(e.cache_creation_tokens, 0) AS wr,
    coalesce(try_cast(element_at(e.attributes, 'cache_creation_5m_tokens') AS double), 0) AS w5m,
    coalesce(try_cast(element_at(e.attributes, 'cache_creation_1h_tokens') AS double), 0) AS w1h,
    element_at(filter(p.list, x -> e.model LIKE x.pattern AND e.event_date >= x.effective_from
      AND coalesce(e.input_tokens, 0) + coalesce(e.cache_read_tokens, 0) + coalesce(e.cache_creation_tokens, 0) > x.over_tokens), 1) AS price
  FROM otel_agent.session_events e CROSS JOIN prices p
  WHERE e.event_date BETWEEN CAST(current_date - INTERVAL '22' DAY AS varchar) AND CAST(current_date - INTERVAL '8' DAY AS varchar)
    AND e.raw_source = 'ci'
    AND e.event_name = 'claude_code.api_request'
),
lifetimes AS (
  SELECT r.*, r.price.p_in AS p_in,
    -- the lifetime of the request's writes, in seconds; 1 hour, Claude Code's
    -- subscription default, when nothing says
    CASE
      WHEN r.w5m + r.w1h > 0 THEN CASE WHEN r.w5m >= r.w1h THEN 300 ELSE 3600 END
      WHEN (1e6 * r.cost_usd - r.price.p_in * r.inp - r.price.p_read * r.rd - r.price.p_out * r.outp) / nullif(r.price.p_in * nullif(r.wr, 0), 0) < 1.625 THEN 300
      ELSE 3600
    END AS ttl_s
  FROM requests r
),
ordered AS (
  SELECT l.*,
    CASE
      WHEN l.wr = 0 THEN 0 * l.p_in * l.cost_usd
      WHEN l.w5m + l.w1h > 0 THEN least(l.cost_usd, l.p_in * (1.25 * l.w5m + 2 * l.w1h) / 1e6)
      ELSE least(l.cost_usd, l.p_in * (CASE WHEN l.ttl_s = 300 THEN 1.25 ELSE 2 END) * l.wr / 1e6)
    END AS write_usd,
    row_number() OVER (PARTITION BY l.session_id, l.main ORDER BY l.time_unix_nano, l.event_sequence) AS turn,
    lag(l.rd + l.wr) OVER (PARTITION BY l.session_id, l.main, l.model ORDER BY l.time_unix_nano, l.event_sequence) AS prev_cached,
    (l.time_unix_nano - lag(l.time_unix_nano) OVER (PARTITION BY l.session_id, l.main, l.model ORDER BY l.time_unix_nano, l.event_sequence)) / 1e9 AS thread_gap_s,
    (l.time_unix_nano - lag(l.time_unix_nano) OVER (PARTITION BY l.persona, l.main, l.model ORDER BY l.time_unix_nano, l.event_sequence)) / 1e9 AS persona_gap_s,
    -- the lifetime most of the thread's writes used
    CASE WHEN sum(CASE WHEN l.ttl_s = 300 THEN l.wr ELSE -l.wr END) OVER (PARTITION BY l.session_id, l.main, l.model) > 0
      THEN 300 ELSE 3600 END AS thread_ttl_s
  FROM lifetimes l
),
shared_prefix AS (
  SELECT o.persona, o.model,
    approx_percentile(CASE WHEN o.rd > 0 THEN o.rd END, 0.5) AS shared_tokens
  FROM ordered o
  WHERE o.main AND o.prev_cached IS NULL
  GROUP BY o.persona, o.model
),
gaps AS (
  SELECT o.*, coalesce(o.thread_gap_s, o.persona_gap_s) AS gap_s,
    greatest(o.rd, least(o.rd + o.wr, coalesce(o.prev_cached, s.shared_tokens, 0))) AS reusable
  FROM ordered o
  LEFT JOIN shared_prefix s ON s.persona = o.persona AND s.model = o.model
),
reuse AS (
  SELECT g.*,
    CASE WHEN g.gap_s <= 300 THEN g.rd ELSE 0 END AS reuse_5m,
    CASE WHEN g.gap_s > 300 AND g.gap_s <= 3600 THEN g.reusable ELSE 0 END AS reuse_60m
  FROM gaps g
  WHERE g.event_date >= CAST(current_date - INTERVAL '21' DAY AS varchar)
)
SELECT
  CASE WHEN grouping(u.model) = 1 THEN 'persona' ELSE 'persona_model' END AS grain,
  u.persona AS persona,
  u.model AS model,
  count(DISTINCT u.run_key) AS runs,
  count(DISTINCT u.session_id) AS sessions,
  count(*) AS requests,
  round(sum(u.cost_usd), 2) AS cost_usd,
  round(1.0 * sum(u.rd) / nullif(sum(u.inp + u.rd + u.wr), 0), 3) AS hit_ratio,
  round(sum(u.write_usd) / nullif(sum(CASE WHEN u.write_usd IS NOT NULL THEN u.cost_usd END), 0), 3) AS cache_write_usd_share,
  approx_percentile(CASE WHEN u.main AND u.turn = 1 THEN u.wr END, 0.5) AS turn1_write_tokens_p50,
  round(sum(CASE WHEN u.main AND u.turn = 1 THEN u.write_usd END), 4) AS turn1_write_usd,
  count_if(u.main AND u.thread_gap_s > u.thread_ttl_s AND u.wr > u.rd) AS rebuilds_over_ttl,
  CAST(sum(u.w5m) AS bigint) AS write_5m_tokens,
  CAST(sum(u.w1h) AS bigint) AS write_1h_tokens,
  count_if(u.main AND u.gap_s <= 300) AS gaps_under_5m,
  count_if(u.main AND u.gap_s > 300 AND u.gap_s <= 3600) AS gaps_5_60m,
  count_if(u.main AND coalesce(u.gap_s, 3601) > 3600) AS gaps_over_60m,
  round(sum(CASE WHEN u.main THEN u.p_in * u.reuse_5m / 1e6 END), 4) AS reuse_under_5m_usd,
  round(sum(CASE WHEN u.main THEN u.p_in * u.reuse_60m / 1e6 END), 4) AS reuse_5_60m_usd,
  round(sum(CASE WHEN u.main THEN u.p_in * (u.rd + u.wr - u.reuse_5m - u.reuse_60m) / 1e6 END), 4) AS fresh_usd
FROM reuse u
GROUP BY GROUPING SETS ((u.persona, u.model), (u.persona))
ORDER BY grain, cost_usd DESC
