-- otel/grafana/sql/anomaly-iforest-runs.sql: each persona's top Isolation Forest
-- runs the weekly anomaly report stored in otel_agent.anomaly_results (#2907,
-- scripts/otel/run_anomalies.py), with their three most deviant features and the
-- run's first session, which opens the Session drill-down.
-- Dashboard query (Anomalies, #2882). The time range prunes on run_date, the date of
-- the weekly run; a run listed by more than one run in range is shown once, from the
-- newest. A weekly run's window is run_date - 21 .. run_date - 8, so its runs'
-- sessions are read from 23 days before the range start. Costs are list-price
-- estimates, not billed amounts. The Persona variable filters the rows in Grafana.
WITH r AS (
  SELECT run_date, persona, repository, workflow, run_id, run_attempt, rank, score,
    est_cost_usd, top_features,
    row_number() OVER (PARTITION BY repository, workflow, run_id, run_attempt ORDER BY run_date DESC) AS newest
  FROM otel_agent.anomaly_results
  WHERE run_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND method = 'isolation_forest'
    AND result = 'flagged'
),
runs AS (SELECT * FROM r WHERE newest = 1),
sessions AS (
  SELECT e.repository, e.workflow, e.run_id, e.run_attempt,
    min_by(e.session_id, e.event_ts) AS session_id,
    min(e.event_ts) AS start_ts, max(e.event_ts) AS end_ts
  FROM otel_agent.session_events e
  WHERE e.event_date BETWEEN date_format(date_add('day', -23, date_parse($__rawTimeFrom('yyyy-MM-dd'), '%Y-%m-%d')), '%Y-%m-%d')
                         AND $__rawTimeTo('yyyy-MM-dd')
    AND e.raw_source = 'ci'
    AND e.run_id IN (SELECT run_id FROM runs)
  GROUP BY e.repository, e.workflow, e.run_id, e.run_attempt
)
SELECT runs.persona, runs.rank, round(runs.score, 3) AS score, runs.top_features,
  regexp_replace(coalesce(runs.repository, ''), '^[^/]+/', '') AS repository,
  runs.workflow, runs.run_id, runs.run_attempt, runs.est_cost_usd, runs.run_date,
  s.session_id,
  to_unixtime(s.start_ts) * 1000 - 60000 AS from_ms,
  to_unixtime(s.end_ts) * 1000 + 60000 AS to_ms
FROM runs
LEFT JOIN sessions s
  ON s.repository = runs.repository AND s.workflow = runs.workflow
  AND s.run_id = runs.run_id AND s.run_attempt = runs.run_attempt
ORDER BY runs.persona, runs.run_date DESC, runs.rank
