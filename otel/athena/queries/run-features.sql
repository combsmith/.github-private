-- otel/athena/queries/run-features.sql: one row per CI agent run attempt with
-- the measures the anomaly analyses share (#2883, part of #2882, epic #2703).
--
-- One row per (repository, workflow, run_id, run_attempt) of a CI run
-- (raw_source = 'ci') whose last session event is in the last 30 days, every
-- persona. Built from otel_agent.session_events, LEFT JOINed to
-- otel_agent.run_outcomes: a run with no outcome record (every persona but
-- dev-lead, or a dev-lead job that never wrote one) still appears with NULL
-- conclusion, hold_applied, fallback, termination and stage_*. A run with no session event (a full
-- engine fallback) does not appear: held-runs-skills-cost.sql lists those.
-- Every column is defined in otel/athena/README.md ("Run features").
--
-- Partition pruning: both tables are filtered on event_date. They are read two
-- days further back than the window, so a run that straddles its start keeps
-- all of its events; only runs whose last event is in the window are reported.
-- To change the window, edit the INTERVALs (keep the reads 2 days wider).
--
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
WITH run_events AS (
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
)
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
  -- with no outcome record yet, assume one lands the day after the last event
  greatest(r.last_event_date, coalesce(o.outcome_date, CAST(CAST(r.last_event_date AS date) + INTERVAL '1' DAY AS varchar)))
    >= CAST(current_date - INTERVAL '7' DAY AS varchar) AS unsettled,
  r.edit_calls,
  o.termination,
  o.stage_tier,
  o.stage_budget_sec,
  o.stage_elapsed_sec
FROM run_events r
LEFT JOIN outcomes o ON o.repository = r.repository AND o.workflow = r.workflow AND o.run_id = r.run_id AND o.run_attempt = r.run_attempt
ORDER BY r.first_event_ts DESC, r.repository, r.run_id, r.run_attempt
