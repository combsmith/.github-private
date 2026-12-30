-- otel/athena/queries/prompt-cache.sql: prompt-cache efficiency for the weekly
-- report's "Prompt cache" section and its TTL recommendation (#3040, part of
-- #2882). Read by scripts/otel/prompt_cache.py. Every column is defined in
-- otel/athena/README.md ("Prompt cache").
--
-- Two grains over CI API requests in the report's window, the 14 newest settled
-- event dates (today - 21 .. today - 8):
--   persona_model  hit ratio, cache-write dollars and their share of spend, the
--                  median turn-1 write, rebuilds after a gap over the TTL, and
--                  the reported 5-minute and 1-hour writes
--   persona        main-thread requests, and the prefix tokens they could
--                  re-read, by the gap before them: what docs/prompt-cache-ttl.md's
--                  break-even rule needs
--
-- Main thread means agent_name IS NULL: the TTL setting covers only that, and the
-- events carry no subagent invocation ID. Reads start 2 days before the window,
-- so a session or a gap that crosses its first day is measured in full.
--
-- A write is priced at 1.25x input (5 minutes) or 2x (1 hour): those two
-- multipliers are constants, because model-pricing.tsv holds only the 5-minute
-- write rate. Its lifetime is the reported split; without one, what cost_usd
-- implies, as in otel/grafana/sql/cache-kpis.sql. A read is priced from the
-- price list (read_price_ratio). Costs are list-price estimates.
--
-- The price list is filled in from scripts/lib/model-pricing.tsv by
-- scripts/otel-parquet.sh render.
WITH p AS (
  SELECT CAST(${claude_prices} AS array(row(
    pattern varchar, effective_from varchar, over_tokens bigint, p_in double, p_read double, p_out double))) AS prices
),
e AS (
  -- '(no persona)' is what anomaly_issues.persona_of and persona-daily-series.sql call a NULL persona
  SELECT coalesce(persona, '(no persona)') AS persona, coalesce(model, '(none)') AS model,
    coalesce(repository, '') AS repository, session_id, event_date,
    time_unix_nano, event_sequence, cost_usd, agent_name IS NULL AS is_main,
    coalesce(input_tokens, 0) AS inp, coalesce(output_tokens, 0) AS outp,
    coalesce(cache_read_tokens, 0) AS rd, coalesce(cache_creation_tokens, 0) AS wr,
    coalesce(cache_creation_5m_tokens, 0) AS w5m, coalesce(cache_creation_1h_tokens, 0) AS w1h
  FROM otel_agent.session_events
  WHERE event_date >= CAST(current_date - INTERVAL '23' DAY AS varchar)
    AND event_date <= CAST(current_date - INTERVAL '8' DAY AS varchar)
    AND raw_source = 'ci'
    AND event_name = 'claude_code.api_request'
),
priced AS (
  SELECT e.*,
    element_at(filter(p.prices, x -> e.model LIKE x.pattern AND e.event_date >= x.effective_from
      AND e.inp + e.rd + e.wr > x.over_tokens), 1) AS price
  FROM e CROSS JOIN p
),
r AS (
  SELECT persona, model, repository, session_id, event_date, time_unix_nano, event_sequence, cost_usd, is_main,
    inp, rd, wr, w5m, w1h, price.p_in AS p_in, price.p_read AS p_read,
    CASE
      WHEN w5m + w1h > 0 THEN w1h
      WHEN (1e6 * cost_usd - price.p_in * inp - price.p_read * rd - price.p_out * outp)
        / nullif(price.p_in * nullif(wr, 0), 0) >= 1.625 THEN wr
      ELSE 0
    END AS wr_1h
  FROM priced
),
n AS (
  SELECT r.*,
    CASE WHEN cost_usd IS NOT NULL THEN p_in * (1.25 * wr + 0.75 * wr_1h) / 1e6 END AS write_usd,
    row_number() OVER (PARTITION BY session_id, is_main ORDER BY time_unix_nano, event_sequence) AS turn,
    -- the cache is per model, so a gap and the prefix before it are too
    lag(rd + wr) OVER (PARTITION BY session_id, is_main, model ORDER BY time_unix_nano, event_sequence) AS prev_cached,
    lag(time_unix_nano) OVER (PARTITION BY session_id, is_main, model ORDER BY time_unix_nano, event_sequence) AS prev_ns,
    -- another session can have warmed only its own repository's prefix: dev-lead runs in
    -- many repositories at once, each with its own CLAUDE.md and tools
    lag(time_unix_nano) OVER (PARTITION BY persona, is_main, model, repository ORDER BY time_unix_nano, event_sequence) AS prev_any_ns,
    -- the lifetime most of the session's main-thread writes used
    CASE WHEN 2 * sum(wr_1h) OVER (PARTITION BY session_id, is_main) > sum(wr) OVER (PARTITION BY session_id, is_main)
      THEN 3600 ELSE 300 END AS ttl_s
  FROM r
),
w AS (
  SELECT n.*, is_main AND turn = 1 AS is_first,
    (time_unix_nano - prev_ns) / 1e9 AS session_gap_s,
    -- a session's first request can re-read only what another session wrote
    (time_unix_nano - coalesce(prev_ns, prev_any_ns)) / 1e9 AS gap_s
  FROM n
  WHERE event_date >= CAST(current_date - INTERVAL '21' DAY AS varchar)
),
shared AS (
  -- the prefix sessions share: the median turn-1 read of those that read any
  SELECT persona, model, approx_percentile(rd, 0.5) AS prefix
  FROM w
  WHERE is_first AND rd > 0
  GROUP BY persona, model
),
g AS (
  -- a session's first request is credited the shared prefix, but never more than its own
  -- turn-1 prefix (read plus written): a session with a shorter prefix shares less. Not capped
  -- at the read alone: under a short TTL an expired cache reads nothing, and capping there
  -- would hide exactly the reuse a longer TTL would have bought.
  SELECT w.*, CASE WHEN prev_cached IS NOT NULL THEN least(rd + wr, prev_cached)
    ELSE least(rd + wr, coalesce(shared.prefix, 0)) END AS reusable
  FROM w LEFT JOIN shared ON shared.persona = w.persona AND shared.model = w.model
  WHERE is_main
)
SELECT
  'persona_model' AS grain,
  w.persona AS persona,
  w.model AS model,
  count(*) AS requests,
  count(DISTINCT w.session_id) AS sessions,
  round(1.0 * sum(rd) / nullif(sum(inp + rd + wr), 0), 3) AS hit_ratio,
  round(sum(cost_usd), 2) AS cost_usd,
  round(sum(write_usd), 2) AS write_cost_usd,
  round(sum(write_usd) / nullif(sum(CASE WHEN p_in IS NOT NULL THEN cost_usd END), 0), 3) AS write_cost_share,
  count_if(is_first) AS turn1_sessions,
  CASE WHEN count_if(is_first) >= 20 THEN approx_percentile(CASE WHEN is_first THEN wr END, 0.5) END AS p50_turn1_write_tokens,
  count_if(is_main AND session_gap_s > ttl_s AND wr > 0 AND rd < prev_cached) AS rebuilds_over_ttl,
  sum(wr) AS write_tokens,
  sum(w5m) AS write_5m_tokens,
  sum(w1h) AS write_1h_tokens,
  NULL AS gaps_under_5m,
  NULL AS gaps_5_60m,
  NULL AS gaps_over_60m,
  NULL AS cacheable_tokens,
  NULL AS reread_under_5m_tokens,
  NULL AS reread_5_60m_tokens,
  NULL AS input_usd_per_mtok,
  round(sum(p_read * (rd + wr)) / nullif(sum(CASE WHEN p_read IS NOT NULL THEN p_in * (rd + wr) END), 0), 4) AS read_price_ratio
FROM w
GROUP BY w.persona, w.model
UNION ALL
SELECT
  'persona', g.persona, NULL,
  count(*),
  count(DISTINCT g.session_id),
  NULL, NULL, NULL, NULL,
  count_if(is_first),
  CASE WHEN count_if(is_first) >= 20 THEN approx_percentile(CASE WHEN is_first THEN wr END, 0.5) END,
  NULL, NULL, NULL, NULL,
  count_if(gap_s < 300),
  count_if(gap_s >= 300 AND gap_s <= 3600),
  count_if(gap_s IS NULL OR gap_s > 3600),
  sum(rd + wr),
  sum(CASE WHEN gap_s < 300 THEN reusable ELSE 0 END),
  sum(CASE WHEN gap_s >= 300 AND gap_s <= 3600 THEN reusable ELSE 0 END),
  round(sum(p_in * (rd + wr)) / nullif(sum(CASE WHEN p_in IS NOT NULL THEN rd + wr END), 0), 4),
  round(sum(p_read * (rd + wr)) / nullif(sum(CASE WHEN p_read IS NOT NULL THEN p_in * (rd + wr) END), 0), 4)
FROM g
GROUP BY g.persona
ORDER BY 1, 2, 3
