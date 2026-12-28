-- otel/grafana/sql/cache-kpis.sql: prompt-cache headline numbers for the range.
-- Dashboard query (#2703, prompt cache). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Token counts per API request from session_events.
-- hit_ratio = cache read / (input + cache read + cache write): the share of the prompt served
-- from cache. reuse = cache read / cache write: how many times each written token was read back.
-- saved_input_equiv: input tokens saved, net, priced as uncached input: cache read x (1 - read price / input
-- price, 0.9 when a read costs 0.1x input) less the write premium. A 5-minute cache write costs 1.25x input and a
-- 1-hour write 2x (Anthropic's multipliers), so the premium is 0.25x or 1.0x.
-- write_cost_share: what the cache writes cost (input price x (tokens + write premium)) as a share of cost_usd, over
-- requests with a cost and a known price (#3040).
-- The premium of a request comes from (#3039):
--   1. its reported split, cache_creation_5m_tokens and cache_creation_1h_tokens. Both are 0
--      when the API reported none, so 0 and 0 is not a split;
--   2. else its cost_usd: what is left after input, cache reads and output, over the write tokens
--      at the input price, is 1.25 or 2. Nearer 2 (1.625 or more) is a 1-hour write;
--   3. else (no cost or no known price) 0.25x.
-- It is an estimate: a request that wrote with both lifetimes counts as one of them in 2, and
-- fast mode is not modelled there.
-- The price list is filled in from scripts/lib/model-pricing.tsv by scripts/otel-grafana-apply.py,
-- best match first.
WITH p AS (
  SELECT CAST(${claude_prices} AS array(row(
    pattern varchar, effective_from varchar, over_tokens bigint, p_in double, p_read double, p_out double))) AS prices
),
e AS (
  SELECT model, event_date, cost_usd,
    coalesce(input_tokens, 0) AS inp, coalesce(output_tokens, 0) AS outp,
    coalesce(cache_read_tokens, 0) AS rd, coalesce(cache_creation_tokens, 0) AS wr,
    coalesce(cache_creation_5m_tokens, 0) AS w5m, coalesce(cache_creation_1h_tokens, 0) AS w1h
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND $__timeFilter(event_ts)
    AND raw_source IN (${source:singlequote})
    AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name = 'claude_code.api_request'
),
priced AS (
  SELECT e.*,
    element_at(filter(p.prices, x -> e.model LIKE x.pattern AND e.event_date >= x.effective_from
      AND e.inp + e.rd + e.wr > x.over_tokens), 1) AS price
  FROM e CROSS JOIN p
),
r AS (
  SELECT inp, rd, wr, price.p_in AS p_in, cost_usd,
    -- a read saves (1 - read price / input price) of the input price; 0.9 when the price is unknown
    rd * coalesce(1 - price.p_read / nullif(price.p_in, 0), 0.9) AS read_saving,
    CASE
      WHEN w5m + w1h > 0 THEN 0.25 * w5m + 1.0 * w1h
      WHEN (1e6 * cost_usd - price.p_in * inp - price.p_read * rd - price.p_out * outp)
        / nullif(price.p_in * nullif(wr, 0), 0) >= 1.625 THEN 1.0 * wr
      ELSE 0.25 * wr
    END AS write_premium
  FROM priced
)
SELECT
  count(*) AS requests,
  round(100.0 * sum(rd) / nullif(sum(inp + rd + wr), 0), 1) AS hit_ratio,
  round(100.0 * sum(wr) / nullif(sum(inp + rd + wr), 0), 1) AS write_share,
  round(1.0 * sum(rd) / nullif(sum(wr), 0), 1) AS reuse,
  CAST(round(sum(read_saving) - sum(write_premium)) AS bigint) AS saved_input_equiv,
  round(100.0 * sum(CASE WHEN cost_usd IS NOT NULL THEN p_in * (wr + write_premium) / 1e6 END)
    / nullif(sum(CASE WHEN p_in IS NOT NULL THEN cost_usd END), 0), 1) AS write_cost_share
FROM r
