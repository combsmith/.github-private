-- otel/athena/queries/persona-daily-series.sql: per persona and day, the
-- series scripts/otel/changepoints.py tests for change points (#2885, part of
-- #2882, epic #2703).
--
-- One row per (day, persona) over the last 30 days, CI runs only. A run is one
-- (repository, workflow, run_id, run_attempt), with the run-features.sql
-- definitions (#2883); its day is the event date of its last session event
-- (UTC). Every column is defined in otel/athena/README.md ("Persona daily
-- series"). The rates are over the runs with an outcome record (outcome_runs),
-- and NULL on a day with none: only dev-lead writes one, so the rates of every
-- other persona are NULL.
--
-- The two cache series (#3040) come from the same runs' API requests:
-- cache_write_usd_share, the part of the day's list-price cost that paid for cache
-- writes, and turn1_write_tokens_p50, the median over sessions of what the main
-- thread's first request wrote. How a write is priced: cache-efficiency.sql.
--
-- Partition pruning: both tables are filtered on event_date, read two days
-- further back than the window, as in run-features.sql. To change the window,
-- edit the INTERVALs (keep the reads 2 days wider).
--
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
-- Download the result as CSV and pass it to scripts/otel/changepoints.py.
WITH prices AS (
  SELECT CAST(${claude_prices} AS array(row(
    pattern varchar, effective_from varchar, over_tokens bigint, p_in double, p_read double, p_out double))) AS list
),
requests AS (
  SELECT
    e.repository, e.workflow, e.run_id, e.run_attempt, e.session_id, e.time_unix_nano, e.cost_usd,
    e.agent_name IS NULL AS main,
    coalesce(e.input_tokens, 0) AS inp, coalesce(e.output_tokens, 0) AS outp,
    coalesce(e.cache_read_tokens, 0) AS rd, coalesce(e.cache_creation_tokens, 0) AS wr,
    coalesce(try_cast(element_at(e.attributes, 'cache_creation_5m_tokens') AS double), 0) AS w5m,
    coalesce(try_cast(element_at(e.attributes, 'cache_creation_1h_tokens') AS double), 0) AS w1h,
    element_at(filter(p.list, x -> e.model LIKE x.pattern AND e.event_date >= x.effective_from
      AND coalesce(e.input_tokens, 0) + coalesce(e.cache_read_tokens, 0) + coalesce(e.cache_creation_tokens, 0) > x.over_tokens), 1) AS price
  FROM otel_agent.session_events e CROSS JOIN prices p
  WHERE e.event_date >= CAST(current_date - INTERVAL '32' DAY AS varchar)
    AND e.raw_source = 'ci'
    AND e.event_name = 'claude_code.api_request'
),
costed AS (
  SELECT r.*,
    CASE
      WHEN r.wr = 0 THEN 0 * r.price.p_in * r.cost_usd
      WHEN r.w5m + r.w1h > 0 THEN least(r.cost_usd, r.price.p_in * (1.25 * r.w5m + 2 * r.w1h) / 1e6)
      WHEN (1e6 * r.cost_usd - r.price.p_in * r.inp - r.price.p_read * r.rd - r.price.p_out * r.outp) / nullif(r.price.p_in * r.wr, 0) < 1.625
        THEN least(r.cost_usd, r.price.p_in * 1.25 * r.wr / 1e6)
      ELSE least(r.cost_usd, r.price.p_in * 2 * r.wr / 1e6)
    END AS write_usd
  FROM requests r
),
sessions AS (
  SELECT
    c.repository, c.workflow, c.run_id, c.run_attempt, c.session_id,
    sum(c.write_usd) AS write_usd,
    sum(CASE WHEN c.write_usd IS NOT NULL THEN c.cost_usd END) AS priced_cost,
    min_by(c.wr, CASE WHEN c.main THEN c.time_unix_nano END) AS turn1_write
  FROM costed c
  GROUP BY c.repository, c.workflow, c.run_id, c.run_attempt, c.session_id
),
run_events AS (
  SELECT
    e.repository, e.workflow, e.run_id, e.run_attempt,
    max(e.persona) AS persona,
    max(e.ring) AS ring,
    max(e.service_version) AS service_version,
    sum(e.cost_usd) AS cost_usd,
    count_if(e.event_name = 'claude_code.api_request') AS model_turns,
    max(e.event_date) AS last_event_date
  FROM otel_agent.session_events e
  WHERE e.event_date >= CAST(current_date - INTERVAL '32' DAY AS varchar)
    AND e.raw_source = 'ci'
  GROUP BY e.repository, e.workflow, e.run_id, e.run_attempt
  HAVING max(e.event_date) >= CAST(current_date - INTERVAL '30' DAY AS varchar)
),
outcomes AS (
  SELECT
    o.repository, o.workflow, o.run_id, o.run_attempt,
    max_by(o.conclusion, o.time_unix_nano) AS conclusion,
    bool_or(o.hold_applied) AS hold_applied,
    bool_or(o.fallback) AS fallback,
    max(o.event_date) AS outcome_date
  FROM otel_agent.run_outcomes o
  WHERE o.event_date >= CAST(current_date - INTERVAL '32' DAY AS varchar)
    AND o.raw_source = 'ci'
  GROUP BY o.repository, o.workflow, o.run_id, o.run_attempt
),
runs AS (
  SELECT
    r.repository, r.workflow, r.run_id, r.run_attempt,
    r.last_event_date, r.persona, r.ring, r.service_version, r.cost_usd, r.model_turns,
    o.conclusion, o.hold_applied, o.fallback,
    -- as run-features.sql: with no outcome record yet, assume one lands the
    -- day after the last event
    greatest(r.last_event_date, coalesce(o.outcome_date, CAST(CAST(r.last_event_date AS date) + INTERVAL '1' DAY AS varchar)))
      >= CAST(current_date - INTERVAL '7' DAY AS varchar) AS unsettled
  FROM run_events r
  LEFT JOIN outcomes o ON o.repository = r.repository AND o.workflow = r.workflow AND o.run_id = r.run_id AND o.run_attempt = r.run_attempt
),
cache_days AS (
  SELECT
    k.last_event_date AS day, k.persona,
    round(sum(s.write_usd) / nullif(sum(s.priced_cost), 0), 3) AS cache_write_usd_share,
    approx_percentile(s.turn1_write, 0.5) AS turn1_write_tokens_p50
  FROM runs k
  LEFT JOIN sessions s ON s.repository = k.repository AND s.workflow = k.workflow AND s.run_id = k.run_id AND s.run_attempt = k.run_attempt
  GROUP BY k.last_event_date, k.persona
)
SELECT
  k.last_event_date AS day,
  k.persona,
  count(*) AS runs,
  count_if(k.conclusion IS NOT NULL) AS outcome_runs,
  round(approx_percentile(k.cost_usd, 0.5), 2) AS p50_cost_usd,
  round(approx_percentile(k.cost_usd, 0.9), 2) AS p90_cost_usd,
  round(approx_percentile(k.model_turns, 0.9), 1) AS p90_model_turns,
  CASE WHEN count_if(k.conclusion IS NOT NULL) > 0 THEN round(1.0 * count_if(k.conclusion IS NOT NULL AND k.hold_applied) / count_if(k.conclusion IS NOT NULL), 3) END AS hold_rate,
  CASE WHEN count_if(k.conclusion IS NOT NULL) > 0 THEN round(1.0 * count_if(k.conclusion <> 'success') / count_if(k.conclusion IS NOT NULL), 3) END AS failure_rate,
  CASE WHEN count_if(k.conclusion IS NOT NULL) > 0 THEN round(1.0 * count_if(k.conclusion IS NOT NULL AND k.fallback) / count_if(k.conclusion IS NOT NULL), 3) END AS fallback_rate,
  max(d.cache_write_usd_share) AS cache_write_usd_share,
  max(d.turn1_write_tokens_p50) AS turn1_write_tokens_p50,
  array_join(array_sort(array_distinct(filter(array_agg(k.service_version), v -> v IS NOT NULL))), ';') AS service_versions,
  array_join(array_sort(array_distinct(filter(array_agg(k.ring), v -> v IS NOT NULL))), ';') AS rings,
  NOT bool_or(k.unsettled) AS settled
FROM runs k
LEFT JOIN cache_days d ON d.day = k.last_event_date AND d.persona = k.persona
GROUP BY k.last_event_date, k.persona
ORDER BY k.persona, day
