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
-- Partition pruning: both tables are filtered on event_date, read two days
-- further back than the window, as in run-features.sql. To change the window,
-- edit the INTERVALs (keep the reads 2 days wider).
--
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
-- Download the result as CSV and pass it to scripts/otel/changepoints.py.
WITH run_events AS (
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
    r.last_event_date, r.persona, r.ring, r.service_version, r.cost_usd, r.model_turns,
    o.conclusion, o.hold_applied, o.fallback,
    -- as run-features.sql: with no outcome record yet, assume one lands the
    -- day after the last event
    greatest(r.last_event_date, coalesce(o.outcome_date, CAST(CAST(r.last_event_date AS date) + INTERVAL '1' DAY AS varchar)))
      >= CAST(current_date - INTERVAL '7' DAY AS varchar) AS unsettled
  FROM run_events r
  LEFT JOIN outcomes o ON o.repository = r.repository AND o.workflow = r.workflow AND o.run_id = r.run_id AND o.run_attempt = r.run_attempt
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
  array_join(array_sort(array_distinct(filter(array_agg(k.service_version), v -> v IS NOT NULL))), ';') AS service_versions,
  array_join(array_sort(array_distinct(filter(array_agg(k.ring), v -> v IS NOT NULL))), ';') AS rings,
  NOT bool_or(k.unsettled) AS settled
FROM runs k
GROUP BY k.last_event_date, k.persona
ORDER BY k.persona, day
