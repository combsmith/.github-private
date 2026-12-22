-- otel/grafana/sql/anomaly-changepoints.sql: the change points the weekly anomaly
-- report stored in otel_agent.anomaly_results (#2907, scripts/otel/changepoints.py),
-- each with the Claude Code version or ring change it lines up with.
-- Dashboard query (Anomalies, #2882). The time range prunes on run_date, the date of
-- the weekly run; a change point found by more than one run in range is shown once,
-- from the newest run. Levels are in the series' unit (dollars for *_cost_usd).
-- The Persona variable filters the rows in Grafana.
WITH r AS (
  SELECT run_date, persona, metric, change_date, level_before, level_after, nearby_change,
    window_start, window_end,
    row_number() OVER (PARTITION BY persona, metric, change_date ORDER BY run_date DESC) AS newest
  FROM otel_agent.anomaly_results
  WHERE run_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND method = 'changepoint'
    AND result = 'change'
)
SELECT change_date, persona, metric AS series, level_before, level_after,
  round(level_after - level_before, 3) AS shift,
  coalesce(nearby_change, 'no version or ring change within 2 days') AS version_or_ring_change,
  run_date, window_start, window_end
FROM r
WHERE newest = 1
ORDER BY change_date DESC, persona, series
