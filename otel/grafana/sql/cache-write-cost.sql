-- otel/grafana/sql/cache-write-cost.sql: the share of list-price cost that paid for cache writes.
-- Dashboard query (#3040, prompt cache). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Token counts per API request from session_events.
-- A 5-minute cache write costs 1.25x the input price and a 1-hour write 2x. The lifetime is the
-- split the event reports (kept by the collector from #3039 on; 0 and 0 is no split), else the
-- one cost_usd implies, as in otel/athena/queries/cache-efficiency.sql. A request with no known
-- price or cost is left out of both sides. The price list is filled in from
-- scripts/lib/model-pricing.tsv by scripts/otel-grafana-apply.py, best match first.
WITH p AS (
  SELECT CAST(${claude_prices} AS array(row(
    pattern varchar, effective_from varchar, over_tokens bigint, p_in double, p_read double, p_out double))) AS prices
),
e AS (
  SELECT model, event_date, cost_usd,
    coalesce(input_tokens, 0) AS inp, coalesce(output_tokens, 0) AS outp,
    coalesce(cache_read_tokens, 0) AS rd, coalesce(cache_creation_tokens, 0) AS wr,
    coalesce(try_cast(element_at(attributes, 'cache_creation_5m_tokens') AS double), 0) AS w5m,
    coalesce(try_cast(element_at(attributes, 'cache_creation_1h_tokens') AS double), 0) AS w1h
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
  SELECT cost_usd,
    CASE
      WHEN wr = 0 THEN 0 * price.p_in * cost_usd
      WHEN w5m + w1h > 0 THEN least(cost_usd, price.p_in * (1.25 * w5m + 2 * w1h) / 1e6)
      WHEN (1e6 * cost_usd - price.p_in * inp - price.p_read * rd - price.p_out * outp) / nullif(price.p_in * wr, 0) < 1.625
        THEN least(cost_usd, price.p_in * 1.25 * wr / 1e6)
      ELSE least(cost_usd, price.p_in * 2 * wr / 1e6)
    END AS write_usd
  FROM priced
)
SELECT
  round(100.0 * sum(write_usd) / nullif(sum(CASE WHEN write_usd IS NOT NULL THEN cost_usd END), 0), 1) AS write_usd_share
FROM r
