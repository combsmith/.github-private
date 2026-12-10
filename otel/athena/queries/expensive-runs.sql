-- otel/athena/queries/expensive-runs.sql: what drives the expensive tail of CI
-- agent runs (#2791, epic #2703).
--
-- One row per CI run attempt (raw_source = 'ci') whose last Claude cost point is
-- in the last 30 days, every persona. Its cost is complete: cost points are read
-- two days further back, so a run that straddles the window start keeps its
-- earlier cost:
--   cost_usd          the sum of the run's claude_code.cost.usage delta points,
--                     rounded to cents (AGENTS.md#cost-reporting). A list-price
--                     estimate, not a billed amount. scripts/lib/token-metrics.sh
--                     is still the source of truth (ADR-0019 decision 7).
--   api_requests      claude_code.api_request events: one per model turn.
--   tool_calls        claude_code.tool_result events: one per finished tool call.
--   bash_share_pct    Bash tool calls / tool_calls, in percent. NULL for a run
--                     with no tool call.
--   sessions          distinct Claude session IDs, the union of those on the
--                     cost points and on the events (a retried or resumed engine call adds one).
--   hold_applied      from the dev-lead outcome record (#2709). NULL for a run
--                     with no outcome record (any persona but dev-lead) and for
--                     a dev-lead run that handed off to the push job.
--   top_decile        true when the run's cost is in the top 10% of its
--                     persona's settled runs in this result: the ceil(10% of
--                     the settled count) most expensive, ranked by cost with run_id and
--                     run_attempt breaking ties, so equal costs never mark the
--                     whole group. For a persona with fewer than 10 settled
--                     runs only its most expensive run is marked. Unsettled
--                     runs are not ranked and always read false.
--   settled           false while any of the run's partitions is inside the
--                     7-day rewrite window (ADR-0019 decision 10): those
--                     partitions can still change. Cost checks use settled rows
--                     only.
--
-- A run with no Claude session (a full engine fallback) has no cost point and is
-- not listed: this query ranks Claude spend. held-runs-skills-cost.sql lists
-- fallback runs. Joined on run_id and run_attempt: a re-run attempt is its own
-- row. repository, workflow, persona, pr_number and issue_number are the run's
-- resource attributes (scripts/lib/otel-attrs.sh).
--
-- Partition pruning: every table is filtered on event_date. Events and outcomes
-- look one day further back than the cost, because a session can start the day
-- before its last cost point and a job can end the day after. To change the
-- window, edit the INTERVALs (keep the cost read 2 days wider than the window).
--
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
WITH run_cost AS (
  SELECT
    m.run_id, m.run_attempt,
    max(m.repository) AS repository,
    max(m.workflow) AS workflow,
    max(m.persona) AS persona,
    max(m.pr_number) AS pr_number,
    max(m.issue_number) AS issue_number,
    array_distinct(array_agg(m.session_id) FILTER (WHERE m.session_id IS NOT NULL)) AS cost_session_ids,
    sum(m.point_value) AS cost_usd,
    max(m.event_date) AS last_cost_date
  FROM otel_agent.metrics m
  WHERE m.event_date >= CAST(current_date - INTERVAL '32' DAY AS varchar)
    AND m.raw_source = 'ci'
    AND m.metric_name = 'claude_code.cost.usage'
    AND m.aggregation_temporality = 'delta'
  GROUP BY m.run_id, m.run_attempt
  HAVING max(m.event_date) >= CAST(current_date - INTERVAL '30' DAY AS varchar)
),
run_events AS (
  SELECT
    e.run_id, e.run_attempt,
    count_if(e.event_name = 'claude_code.api_request') AS api_requests,
    count_if(e.event_name = 'claude_code.tool_result') AS tool_calls,
    count_if(e.event_name = 'claude_code.tool_result' AND e.tool_name = 'Bash') AS bash_calls,
    array_distinct(array_agg(e.session_id) FILTER (WHERE e.session_id IS NOT NULL)) AS event_session_ids,
    max(e.event_date) AS last_event_date
  FROM otel_agent.session_events e
  WHERE e.event_date >= CAST(current_date - INTERVAL '31' DAY AS varchar)
    AND e.raw_source = 'ci'
  GROUP BY e.run_id, e.run_attempt
),
outcomes AS (
  SELECT
    o.run_id, o.run_attempt,
    bool_or(o.hold_applied) AS hold_applied,
    max(o.event_date) AS outcome_date
  FROM otel_agent.run_outcomes o
  WHERE o.event_date >= CAST(current_date - INTERVAL '31' DAY AS varchar)
  GROUP BY o.run_id, o.run_attempt
),
runs AS (
  SELECT
    c.repository, c.workflow, c.persona, c.run_id, c.run_attempt,
    c.pr_number, c.issue_number, c.cost_usd,
    coalesce(ev.api_requests, 0) AS api_requests,
    coalesce(ev.tool_calls, 0) AS tool_calls,
    coalesce(ev.bash_calls, 0) AS bash_calls,
    cardinality(array_distinct(concat(coalesce(c.cost_session_ids, CAST(ARRAY[] AS array(varchar))),
                                      coalesce(ev.event_session_ids, CAST(ARRAY[] AS array(varchar)))))) AS sessions,
    o.hold_applied,
    greatest(c.last_cost_date, coalesce(ev.last_event_date, c.last_cost_date),
             coalesce(o.outcome_date, c.last_cost_date)) AS last_date,
    greatest(c.last_cost_date, coalesce(ev.last_event_date, c.last_cost_date),
             coalesce(o.outcome_date, c.last_cost_date)) < CAST(current_date - INTERVAL '7' DAY AS varchar) AS settled
  FROM run_cost c
  LEFT JOIN run_events ev ON ev.run_id = c.run_id AND ev.run_attempt = c.run_attempt
  LEFT JOIN outcomes o ON o.run_id = c.run_id AND o.run_attempt = c.run_attempt
),
settled_runs AS (
  SELECT r.*
  FROM runs r
  WHERE r.settled = true
),
numbered AS (
  SELECT
    r.*,
    row_number() OVER (PARTITION BY r.persona ORDER BY r.cost_usd DESC, r.run_id DESC, r.run_attempt DESC) AS cost_rank,
    count(*) OVER (PARTITION BY r.persona) AS persona_runs
  FROM settled_runs r
),
ranked AS (
  SELECT n.*, n.cost_rank <= ceil(n.persona_runs * 0.1) AS top_decile
  FROM numbered n
),
all_with_ranking AS (
  SELECT r.*, n.top_decile
  FROM runs r
  LEFT JOIN ranked n ON n.run_id = r.run_id AND n.run_attempt = r.run_attempt
)
SELECT
  k.repository,
  k.workflow,
  k.persona,
  k.run_id,
  k.run_attempt,
  k.pr_number,
  k.issue_number,
  round(k.cost_usd, 2) AS cost_usd,
  k.api_requests,
  k.tool_calls,
  CASE WHEN k.tool_calls > 0 THEN round(100.0 * k.bash_calls / k.tool_calls, 1) END AS bash_share_pct,
  k.sessions,
  k.hold_applied,
  coalesce(k.top_decile, false) AS top_decile,
  k.settled
FROM all_with_ranking k
ORDER BY k.cost_usd DESC, k.repository, k.run_id, k.run_attempt
