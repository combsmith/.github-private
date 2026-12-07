-- otel/athena/queries/held-runs-skills-cost.sql: the saved query for epic
-- #2703's success criterion (discussion #2695): "which skills did dev-lead use
-- on runs that ended in a held PR, and what did they cost?" (#2710)
--
-- One row per held dev-lead run attempt in the last 30 days:
--   skills_in_order   the claude_code.skill_activated skill names, in session
--                     order. Sessions are ordered by their first skill, and
--                     events within a session by time_unix_nano, then
--                     event_sequence. Events, not traces (ADR-0019 decision 5).
--   cost_usd          the sum of the run's claude_code.cost.usage delta points,
--                     rounded to cents (AGENTS.md#cost-reporting). NULL when the
--                     run had no Claude session (a full engine fallback, see
--                     conclusion, fallback and fallback_reason; engines_used also
--                     lists a failed call, so claude in it does not mean a session
--                     ran). It is not 0, so a fallback is not read as a free run.
--
-- "Held" means the outcome record's hold_applied is true. A run that handed off
-- to the push job has hold_applied NULL (story #2709) and is not counted here.
-- settled           false while the outcome's partition is inside the 7-day
--                     rewrite window (ADR-0019 decision 10): those partitions can
--                     still change. Cost checks use settled rows only.
-- Joined on run_id and run_attempt: a re-run attempt is its own row.
-- Skill names are real only because OTEL_LOG_TOOL_DETAILS=1 is set. Otherwise
-- they read custom_skill. A name the collector redacted reads (redacted).
--
-- Partition pruning: every table is filtered on event_date. Sessions and cost
-- look one day further back than the outcomes, because a session can start the
-- day before its job ends. To change the window, edit the three INTERVALs.
--
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
WITH held AS (
  SELECT
    o.repository, o.run_id, o.run_attempt, o.pr_number, o.issue_number,
    o.conclusion, o.engines_used, o.fallback, o.fallback_reason,
    o.event_ts AS outcome_ts, o.event_date AS outcome_date
  FROM otel_agent.run_outcomes o
  WHERE o.event_date >= CAST(current_date - INTERVAL '30' DAY AS varchar)
    AND o.persona = 'dev-lead'
    AND o.hold_applied = true
),
skills AS (
  SELECT
    e.run_id, e.run_attempt, e.session_id,
    coalesce(e.skill_name, '(redacted)') AS skill_name,
    e.time_unix_nano, e.event_sequence,
    min(e.time_unix_nano) OVER (PARTITION BY e.run_id, e.run_attempt, e.session_id) AS session_start
  FROM otel_agent.session_events e
  WHERE e.event_date >= CAST(current_date - INTERVAL '31' DAY AS varchar)
    AND e.event_name = 'claude_code.skill_activated'
),
skill_order AS (
  SELECT
    s.run_id, s.run_attempt,
    array_agg(s.skill_name ORDER BY s.session_start, s.session_id, s.time_unix_nano, s.event_sequence) AS skills_in_order
  FROM skills s
  GROUP BY s.run_id, s.run_attempt
),
run_cost AS (
  SELECT
    m.run_id, m.run_attempt,
    count(DISTINCT m.session_id) AS claude_sessions,
    sum(m.point_value) AS cost_usd
  FROM otel_agent.metrics m
  WHERE m.event_date >= CAST(current_date - INTERVAL '31' DAY AS varchar)
    AND m.metric_name = 'claude_code.cost.usage'
    AND m.aggregation_temporality = 'delta'
  GROUP BY m.run_id, m.run_attempt
)
SELECT
  h.repository,
  h.run_id,
  h.run_attempt,
  h.pr_number,
  h.issue_number,
  h.conclusion,
  h.engines_used,
  h.fallback,
  h.fallback_reason,
  coalesce(c.claude_sessions, 0) AS claude_sessions,
  coalesce(so.skills_in_order, CAST(ARRAY[] AS array(varchar))) AS skills_in_order,
  coalesce(cardinality(so.skills_in_order), 0) AS skill_count,
  round(c.cost_usd, 2) AS cost_usd,
  h.outcome_ts,
  h.outcome_date < CAST(current_date - INTERVAL '7' DAY AS varchar) AS settled
FROM held h
LEFT JOIN skill_order so ON so.run_id = h.run_id AND so.run_attempt = h.run_attempt
LEFT JOIN run_cost c ON c.run_id = h.run_id AND c.run_attempt = h.run_attempt
ORDER BY h.outcome_ts DESC, h.repository, h.run_id, h.run_attempt
