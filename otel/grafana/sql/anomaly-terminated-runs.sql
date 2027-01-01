-- otel/grafana/sql/anomaly-terminated-runs.sql: runs whose last engine stage was cut
-- short, by tier and reason, latest first (#3151): timeout (its budget), killed (a
-- signal, a cancelled run included) or job_timeout (the job's timeout-minutes).
-- Dashboard query (Anomalies, #2882). The reason is the outcome record's termination,
-- not its conclusion, which reads success for a timeout that was escalated.
-- last_interaction is the run's last Claude event, or the time of the outcome record
-- for a run with no Claude session (another engine). same_reason_runs counts the runs in range with
-- the same persona, tier and reason. The time range prunes on event_date; sessions are
-- read from the day before it. Costs are list-price estimates, not billed amounts. The
-- Persona variable filters the rows in Grafana.
WITH ended AS (
  SELECT o.repository, o.workflow, o.run_id, o.run_attempt,
    max(o.persona) AS persona, max(o.pr_number) AS pr, max(o.issue_number) AS issue,
    max_by(o.termination, o.time_unix_nano) AS reason,
    max_by(o.stage_tier, o.time_unix_nano) AS tier,
    max_by(o.stage_budget_sec, o.time_unix_nano) AS budget_sec,
    max_by(o.stage_elapsed_sec, o.time_unix_nano) AS elapsed_sec,
    max_by(o.conclusion, o.time_unix_nano) AS conclusion,
    max(o.event_ts) AS outcome_ts
  FROM otel_agent.run_outcomes o
  WHERE o.event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND o.raw_source = 'ci'
    AND o.termination IN ('timeout', 'killed', 'job_timeout')
  GROUP BY o.repository, o.workflow, o.run_id, o.run_attempt
),
sessions AS (
  SELECT e.repository, e.workflow, e.run_id, e.run_attempt,
    max_by(e.session_id, e.event_ts) AS session_id,
    sum(e.cost_usd) AS cost_usd,
    min(e.event_ts) AS start_ts, max(e.event_ts) AS end_ts
  FROM otel_agent.session_events e
  WHERE e.event_date BETWEEN date_format(date_add('day', -1, date_parse($__rawTimeFrom('yyyy-MM-dd'), '%Y-%m-%d')), '%Y-%m-%d')
                         AND $__rawTimeTo('yyyy-MM-dd')
    AND e.raw_source = 'ci'
    AND e.run_id IN (SELECT run_id FROM ended)
  GROUP BY e.repository, e.workflow, e.run_id, e.run_attempt
)
SELECT coalesce(s.end_ts, r.outcome_ts) AS last_interaction,
  r.persona, r.tier, r.reason,
  count(*) OVER (PARTITION BY r.persona, r.tier, r.reason) AS same_reason_runs,
  r.elapsed_sec, r.budget_sec, r.conclusion,
  round(s.cost_usd, 2) AS cost_usd,
  regexp_replace(coalesce(r.repository, ''), '^[^/]+/', '') AS repository,
  r.pr, r.issue, r.run_id, r.run_attempt,
  s.session_id,
  to_unixtime(s.start_ts) * 1000 - 60000 AS from_ms,
  to_unixtime(s.end_ts) * 1000 + 60000 AS to_ms
FROM ended r
LEFT JOIN sessions s
  ON s.repository = r.repository AND s.workflow = r.workflow
  AND s.run_id = r.run_id AND s.run_attempt = r.run_attempt
ORDER BY last_interaction DESC
LIMIT 200
