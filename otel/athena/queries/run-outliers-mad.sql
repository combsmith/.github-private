-- otel/athena/queries/run-outliers-mad.sql: CI agent runs that are far from
-- their own persona's normal range, by median and MAD (#2884, part of #2882,
-- epic #2703).
--
-- Built on run-features.sql (#2883): its CTEs and final SELECT are copied
-- here word for word (Athena has no include), ending in the run_features CTE.
-- tests/otel_parquet.bats fails if the copy drifts from the file; change
-- run-features.sql first, then paste it here again.
--
-- Window: runs whose first session event is in the last params.window_days
-- days (default 14). Set window_days to change it; at most 28, because
-- run-features reads 30 days and a run can span a day boundary. The params
-- CTE also holds z_threshold, the flag cut-off (default 5.0).
--
-- Run kind (#2935): 'pr' when the run has a pr_number, 'issue' when it has
-- only an issue_number, 'none' otherwise. It is derived here, not in
-- run-features.sql, so the copy above stays word for word. A persona can mix
-- run kinds with very different sizes: dev-lead's PR runs are short and cheap,
-- its issue runs long, so one persona baseline flags ordinary issue runs.
--
-- Baselines: each run is scored twice, against its persona and run kind
-- (baseline 'persona', ring NULL) and against its persona, ring and run kind
-- (baseline 'persona_ring'). For each group and each of cost_usd, model_turns,
-- tool_calls, tool_failures, duration_min and max_context:
--   median      approx_percentile 0.5 of the metric over the group's runs
--   mad         approx_percentile 0.5 of |value - median| (median absolute
--               deviation). median and mad are on the raw value, for reading.
--   log_median  the same two on ln(1 + value), the scale that is scored
--   log_mad     (#2914): the metrics are right-skewed, and on raw values a
--               robust z of 3.5 flags the whole long tail. run_anomalies.py
--               (#2888) uses the same log1p scale.
--   z_score     0.6745 * (ln(1 + value) - log_median) / log_mad, the robust
--               z-score on the log scale. NULL, with no division, when the
--               log MAD is 0 (more than half the runs share one value) or the
--               value is NULL.
-- A run is flagged when any metric has |z_score| >= params.z_threshold
-- (default 5.0, #2935: at 3.5, even with the log scale of #2914, 11% of runs
-- were flagged; with the run-kind split, 5.0 flags under 5%).
-- scripts/otel/anomaly_report.py uses the same default.
--
-- The #2882 rule, per group (persona + run kind, or persona + ring + run
-- kind): a group with fewer than 20 runs in the window gets no
-- z-score, so it flags nothing. It gets one row_type 'too_few_runs' row with
-- its run count only. A metric with fewer than 20 non-NULL values in a group
-- gets no z-score either.
--
-- Output: one row_type 'flagged' row per flagged metric of a flagged run, per
-- baseline. flagged_metrics lists all of that run's flagged metrics in the
-- baseline. Every column is defined in otel/athena/README.md ("Run outliers").
-- Costs are list-price estimates, not billed amounts. Rows with unsettled =
-- true are in the 7-day rewrite window and can still change.
--
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
WITH params AS (SELECT 14 AS window_days, 5.0 AS z_threshold),
run_events AS (
  SELECT
    e.repository, e.workflow, e.run_id, e.run_attempt,
    max(e.persona) AS persona,
    max(e.ring) AS ring,
    max(e.service_version) AS service_version,
    max(e.pr_number) AS pr_number,
    max(e.issue_number) AS issue_number,
    sum(e.cost_usd) AS cost_usd,
    count_if(e.event_name = 'claude_code.api_request') AS model_turns,
    count_if(e.event_name = 'claude_code.tool_result') AS tool_calls,
    count_if(e.event_name = 'claude_code.tool_result' AND e.success = false) AS tool_failures,
    count(DISTINCT CASE WHEN e.event_name = 'claude_code.tool_result' THEN e.tool_name END) AS distinct_tools,
    count_if(e.event_name = 'claude_code.tool_result' AND e.tool_name = 'Bash') AS bash_calls,
    count_if(e.event_name = 'claude_code.tool_result' AND e.tool_name IN ('Edit', 'Write')) AS edit_calls,
    count_if(e.event_name = 'claude_code.subagent_completed') AS subagent_runs,
    count_if(e.event_name = 'claude_code.compaction') AS compactions,
    count(DISTINCT e.session_id) AS sessions,
    max(CASE WHEN e.event_name = 'claude_code.api_request'
             THEN coalesce(e.input_tokens, 0) + coalesce(e.cache_read_tokens, 0) + coalesce(e.cache_creation_tokens, 0) END) AS max_context,
    sum(CASE WHEN e.event_name = 'claude_code.api_request' THEN e.input_tokens END) AS input_tokens,
    sum(CASE WHEN e.event_name = 'claude_code.api_request' THEN e.output_tokens END) AS output_tokens,
    sum(CASE WHEN e.event_name = 'claude_code.api_request' THEN e.cache_read_tokens END) AS cache_read_tokens,
    round(date_diff('millisecond', min(e.event_ts), max(e.event_ts)) / 60000.0, 1) AS duration_min,
    min(e.event_ts) AS first_event_ts,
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
    max_by(o.termination, o.time_unix_nano) FILTER (WHERE o.termination IS NOT NULL) AS termination,
    max_by(o.stage_tier, o.time_unix_nano) FILTER (WHERE o.termination IS NOT NULL) AS stage_tier,
    max_by(o.stage_budget_sec, o.time_unix_nano) FILTER (WHERE o.termination IS NOT NULL) AS stage_budget_sec,
    max_by(o.stage_elapsed_sec, o.time_unix_nano) FILTER (WHERE o.termination IS NOT NULL) AS stage_elapsed_sec,
    max(o.event_date) AS outcome_date
  FROM otel_agent.run_outcomes o
  WHERE o.event_date >= CAST(current_date - INTERVAL '32' DAY AS varchar)
    AND o.raw_source = 'ci'
  GROUP BY o.repository, o.workflow, o.run_id, o.run_attempt
),
run_features AS (
SELECT
  r.persona,
  r.ring,
  r.service_version,
  r.repository,
  r.workflow,
  r.run_id,
  r.run_attempt,
  r.pr_number,
  r.issue_number,
  round(r.cost_usd, 2) AS cost_usd,
  r.model_turns,
  r.tool_calls,
  r.tool_failures,
  r.distinct_tools,
  CASE WHEN r.tool_calls > 0 THEN round(1.0 * r.bash_calls / r.tool_calls, 3) END AS bash_share,
  r.subagent_runs,
  r.compactions,
  r.sessions,
  r.max_context,
  r.input_tokens,
  r.output_tokens,
  r.cache_read_tokens,
  r.duration_min,
  r.first_event_ts,
  o.conclusion,
  o.hold_applied,
  o.fallback,
  greatest(r.last_event_date, coalesce(o.outcome_date, CAST(CAST(r.last_event_date AS date) + INTERVAL '1' DAY AS varchar)))
    >= CAST(current_date - INTERVAL '7' DAY AS varchar) AS unsettled,
  r.edit_calls,
  o.termination,
  o.stage_tier,
  o.stage_budget_sec,
  o.stage_elapsed_sec
FROM run_events r
LEFT JOIN outcomes o ON o.repository = r.repository AND o.workflow = r.workflow AND o.run_id = r.run_id AND o.run_attempt = r.run_attempt
),
windowed AS (
  SELECT f.*
  FROM run_features f
  CROSS JOIN params p
  WHERE CAST(f.first_event_ts AS date) >= date_add('day', -p.window_days, current_date)
),
long AS (
  SELECT
    g.baseline,
    w.persona,
    CASE WHEN g.baseline = 'persona_ring' THEN w.ring END AS ring,
    CASE WHEN w.pr_number IS NOT NULL THEN 'pr' WHEN w.issue_number IS NOT NULL THEN 'issue' ELSE 'none' END AS run_kind,
    w.repository, w.workflow, w.run_id, w.run_attempt, w.pr_number, w.first_event_ts,
    w.conclusion, w.hold_applied, w.unsettled,
    m.metric, m.value, ln(1 + m.value) AS log_value
  FROM windowed w
  CROSS JOIN UNNEST(ARRAY['persona', 'persona_ring']) AS g(baseline)
  CROSS JOIN UNNEST(
    ARRAY['cost_usd', 'model_turns', 'tool_calls', 'tool_failures', 'duration_min', 'max_context'],
    ARRAY[CAST(w.cost_usd AS double), CAST(w.model_turns AS double), CAST(w.tool_calls AS double),
          CAST(w.tool_failures AS double), CAST(w.duration_min AS double), CAST(w.max_context AS double)]
  ) AS m(metric, value)
),
centred AS (
  SELECT
    l.*,
    approx_percentile(l.value, 0.5) OVER (PARTITION BY l.baseline, l.persona, l.ring, l.run_kind, l.metric) AS median,
    approx_percentile(l.log_value, 0.5) OVER (PARTITION BY l.baseline, l.persona, l.ring, l.run_kind, l.metric) AS log_median,
    count(*) OVER (PARTITION BY l.baseline, l.persona, l.ring, l.run_kind, l.metric) AS group_runs,
    count(l.value) OVER (PARTITION BY l.baseline, l.persona, l.ring, l.run_kind, l.metric) AS value_runs
  FROM long l
),
spread AS (
  SELECT
    c.*,
    approx_percentile(abs(c.value - c.median), 0.5) OVER (PARTITION BY c.baseline, c.persona, c.ring, c.run_kind, c.metric) AS mad,
    approx_percentile(abs(c.log_value - c.log_median), 0.5) OVER (PARTITION BY c.baseline, c.persona, c.ring, c.run_kind, c.metric) AS log_mad
  FROM centred c
),
scored AS (
  SELECT
    s.*,
    CASE WHEN s.group_runs >= 20 AND s.value_runs >= 20 AND s.log_mad > 0 THEN 0.6745 * (s.log_value - s.log_median) / s.log_mad END AS z_score
  FROM spread s
),
run_flags AS (
  SELECT
    z.baseline, z.repository, z.workflow, z.run_id, z.run_attempt,
    array_join(array_sort(array_agg(z.metric)), ', ') AS flagged_metrics
  FROM scored z
  CROSS JOIN params p
  WHERE abs(z.z_score) >= p.z_threshold
  GROUP BY z.baseline, z.repository, z.workflow, z.run_id, z.run_attempt
)
SELECT
  'flagged' AS row_type,
  z.baseline,
  z.persona,
  z.ring,
  z.run_kind,
  z.group_runs,
  z.repository,
  z.workflow,
  z.run_id,
  z.run_attempt,
  z.pr_number,
  z.first_event_ts,
  r.flagged_metrics,
  z.metric,
  z.value,
  round(z.median, 2) AS median,
  round(z.mad, 2) AS mad,
  round(z.log_median, 3) AS log_median,
  round(z.log_mad, 3) AS log_mad,
  round(z.z_score, 2) AS z_score,
  z.conclusion,
  z.hold_applied,
  z.unsettled
FROM scored z
JOIN run_flags r ON r.baseline = z.baseline
  AND r.repository IS NOT DISTINCT FROM z.repository
  AND r.workflow IS NOT DISTINCT FROM z.workflow
  AND r.run_id IS NOT DISTINCT FROM z.run_id
  AND r.run_attempt IS NOT DISTINCT FROM z.run_attempt
CROSS JOIN params p
WHERE abs(z.z_score) >= p.z_threshold
UNION ALL
SELECT
  'too_few_runs' AS row_type,
  s.baseline,
  s.persona,
  s.ring,
  s.run_kind,
  max(s.group_runs) AS group_runs,
  NULL AS repository,
  NULL AS workflow,
  NULL AS run_id,
  NULL AS run_attempt,
  NULL AS pr_number,
  NULL AS first_event_ts,
  NULL AS flagged_metrics,
  NULL AS metric,
  NULL AS value,
  NULL AS median,
  NULL AS mad,
  NULL AS log_median,
  NULL AS log_mad,
  NULL AS z_score,
  NULL AS conclusion,
  NULL AS hold_applied,
  NULL AS unsettled
FROM scored s
GROUP BY s.baseline, s.persona, s.ring, s.run_kind
HAVING max(s.group_runs) < 20
ORDER BY row_type, baseline, persona, ring, run_kind, first_event_ts DESC, repository, run_id, run_attempt, metric
