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
-- Two series are about the prompt cache (#3040): the share of the day's spend
-- that is cache writes, priced as in prompt-cache.sql, and the median tokens a
-- session's first main-thread request wrote (day count cache_sessions; a session
-- counts on its run's day). The price list is filled in from
-- scripts/lib/model-pricing.tsv by scripts/otel-parquet.sh render.
--
-- Partition pruning: both tables are filtered on event_date, read two days
-- further back than the window, as in run-features.sql. To change the window,
-- edit the INTERVALs (keep the reads 2 days wider).
--
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
-- Download the result as CSV and pass it to scripts/otel/changepoints.py.
WITH p AS (
  SELECT CAST(${claude_prices} AS array(row(
    pattern varchar, effective_from varchar, over_tokens bigint, p_in double, p_read double, p_out double))) AS prices
),
events AS (
  SELECT
    e.repository, e.workflow, e.run_id, e.run_attempt, e.persona, e.ring, e.service_version, e.cost_usd,
    e.event_name, e.event_date, e.session_id, e.agent_name, e.time_unix_nano, e.event_sequence, e.model,
    coalesce(e.input_tokens, 0) AS inp, coalesce(e.output_tokens, 0) AS outp,
    coalesce(e.cache_read_tokens, 0) AS rd, coalesce(e.cache_creation_tokens, 0) AS wr,
    coalesce(e.cache_creation_5m_tokens, 0) AS w5m, coalesce(e.cache_creation_1h_tokens, 0) AS w1h
  FROM otel_agent.session_events e
  WHERE e.event_date >= CAST(current_date - INTERVAL '32' DAY AS varchar)
    AND e.raw_source = 'ci'
),
priced AS (
  SELECT events.*,
    element_at(filter(p.prices, x -> events.model LIKE x.pattern AND events.event_date >= x.effective_from
      AND events.inp + events.rd + events.wr > x.over_tokens), 1) AS price
  FROM events CROSS JOIN p
),
costed AS (
  SELECT priced.*,
    CASE WHEN price.p_in IS NOT NULL THEN cost_usd END AS priced_cost_usd,
    -- 1.25x input for a 5-minute write, 2x for a 1-hour one (reported, else implied by cost_usd)
    CASE WHEN cost_usd IS NOT NULL THEN price.p_in / 1e6 * (1.25 * wr + 0.75 * CASE
      WHEN w5m + w1h > 0 THEN w1h
      WHEN (1e6 * cost_usd - price.p_in * inp - price.p_read * rd - price.p_out * outp)
        / nullif(price.p_in * nullif(wr, 0), 0) >= 1.625 THEN wr
      ELSE 0 END) END AS write_usd
  FROM priced
),
run_events AS (
  SELECT
    e.repository, e.workflow, e.run_id, e.run_attempt,
    -- a NULL persona is '(no persona)', as in prompt-cache.sql and anomaly_issues.persona_of
    coalesce(max(e.persona), '(no persona)') AS persona,
    max(e.ring) AS ring,
    max(e.service_version) AS service_version,
    sum(e.cost_usd) AS cost_usd,
    count_if(e.event_name = 'claude_code.api_request') AS model_turns,
    sum(e.write_usd) AS write_usd,
    sum(e.priced_cost_usd) AS priced_cost_usd,
    max(e.event_date) AS last_event_date
  FROM costed e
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
    r.last_event_date, r.persona, r.ring, r.service_version, r.cost_usd, r.model_turns, r.write_usd, r.priced_cost_usd,
    r.repository, r.workflow, r.run_id, r.run_attempt,
    o.conclusion, o.hold_applied, o.fallback,
    -- as run-features.sql: with no outcome record yet, assume one lands the
    -- day after the last event
    greatest(r.last_event_date, coalesce(o.outcome_date, CAST(CAST(r.last_event_date AS date) + INTERVAL '1' DAY AS varchar)))
      >= CAST(current_date - INTERVAL '7' DAY AS varchar) AS unsettled
  FROM run_events r
  LEFT JOIN outcomes o ON o.repository = r.repository AND o.workflow = r.workflow AND o.run_id = r.run_id AND o.run_attempt = r.run_attempt
),
turns AS (
  SELECT t.repository, t.workflow, t.run_id, t.run_attempt, t.wr,
    row_number() OVER (PARTITION BY t.session_id ORDER BY t.time_unix_nano, t.event_sequence) AS turn
  FROM costed t
  WHERE t.event_name = 'claude_code.api_request' AND t.agent_name IS NULL
),
cache_days AS (
  SELECT r.last_event_date, r.persona,
    count(*) AS cache_sessions, approx_percentile(t.wr, 0.5) AS p50_turn1_write_tokens
  FROM turns t
  JOIN runs r ON r.repository = t.repository AND r.workflow = t.workflow AND r.run_id = t.run_id AND r.run_attempt = t.run_attempt
  WHERE t.turn = 1
  GROUP BY r.last_event_date, r.persona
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
  coalesce(max(c.cache_sessions), 0) AS cache_sessions,
  round(sum(k.write_usd) / nullif(sum(k.priced_cost_usd), 0), 3) AS cache_write_cost_share,
  max(c.p50_turn1_write_tokens) AS p50_turn1_write_tokens,
  array_join(array_sort(array_distinct(filter(array_agg(k.service_version), v -> v IS NOT NULL))), ';') AS service_versions,
  array_join(array_sort(array_distinct(filter(array_agg(k.ring), v -> v IS NOT NULL))), ';') AS rings,
  NOT bool_or(k.unsettled) AS settled
FROM runs k
LEFT JOIN cache_days c ON c.last_event_date = k.last_event_date AND c.persona = k.persona
GROUP BY k.last_event_date, k.persona
ORDER BY k.persona, day
