-- otel/athena/queries/tool-loops.sql: agent sessions that loop: the same tool
-- over and over, a streak of failures, or a burst of retries (#2886, part of
-- #2882, epic #2703).
--
-- One row per Claude session (session_id) whose last event is in the last 30
-- days and that reaches ANY of the three thresholds below. Every source
-- (ci and laptop). Reads otel_agent.session_events only. Each session's events
-- are ordered by time_unix_nano, then event_sequence as the tie-breaker (the
-- sequence is a per-process counter, so it alone can interleave a session that
-- spans processes; ADR-0019 decision 5). An event with no sequence number is
-- left out.
--
-- Parameters: edit the one row of the params CTE. Defaults (#2886, #2914):
--   min_same_tool_run           8    the fixed floors
--   min_failure_streak          4
--   min_retries_after_failure   6
--   min_persona_sessions        20   the persona p99 applies from this many
--                                    sessions up (the #2882 rule)
--
-- Thresholds are relative to the persona (#2914). A measure trips when it is
-- at or above BOTH its floor AND its baseline p99: approx_percentile 0.99 of
-- the measure over the substantive sessions (at least min_same_tool_run tool
-- results, flagged or not) of the same persona, ingest source and run kind
-- (pr, issue or other) in the window (#3026). A kind with fewer than
-- min_persona_sessions such sessions uses the persona's p99 over all its
-- substantive sessions; a persona under that count has a NULL p99 and uses
-- the floor only. Sources are never mixed: a laptop label cannot move a CI
-- persona's p99. One fixed floor alone flagged a fifth of the runs in #2913,
-- and a p99 over every session still flagged normal issue runs in #3026:
-- dev-lead runs Bash many times in a row by design.
--
-- The three measures:
--   longest_same_tool_run   the longest run of consecutive claude_code.tool_result
--                           events with the same tool_name. Other events
--                           (api_request, tool_decision, ...) between them do
--                           not break the run; a result of another tool does.
--   longest_failure_streak  the longest run of consecutive tool_result events
--                           with success = false, of any tool. A result with
--                           success true or NULL ends the streak.
--   retries_after_failure   claude_code.api_request events (model turns) with a
--                           failed tool_result 1, 2 or 3 events before them,
--                           whose next tool call (the next tool_result) is the
--                           same tool as one of those failures: the model tried
--                           the failed tool again.
-- Reported with them:
--   cost_usd       the sum of the session's api_request cost_usd, rounded to
--                  cents (AGENTS.md#cost-reporting). A list-price estimate, not
--                  a billed amount; scripts/lib/token-metrics.sh is still the
--                  source of truth (ADR-0019 decision 7).
--   model_turns    api_request events.
--   *_p99          beside each measure: the baseline p99 it was held to (run
--                  kind, else persona), NULL when neither has
--                  min_persona_sessions substantive sessions.
--   persona_sessions  the persona's substantive sessions in the window.
--   run_kind       pr, issue or other: what the baseline was split by.
--   tool_results   the session's tool_result events.
--   *_tool_names   the tools behind each measure, sorted: the tool(s) of the
--                  longest same-tool run, the tools in the longest failure
--                  streak(s), and the tools retried after a failure. Empty
--                  when the measure is 0.
--   raw_source .. issue_number   the run identity: resource attributes from
--                  scripts/lib/otel-attrs.sh. NULL run_id for a laptop session.
--
-- Only tool names, success flags, ordering and timing are used. The collector
-- drops Bash commands and tool inputs (otel/collector.yaml), so this query can
-- tell that Bash failed eight times, not which command it was.
--
-- Partition pruning: events are read one day further back than the window, so
-- a session that starts the day before the window keeps its earlier events.
--
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
WITH params AS (
  SELECT 8 AS min_same_tool_run, 4 AS min_failure_streak, 6 AS min_retries_after_failure, 20 AS min_persona_sessions
),
events AS (
  SELECT
    e.raw_source, e.repository, e.workflow, e.persona, e.run_id, e.run_attempt,
    e.pr_number, e.issue_number, e.session_id, e.event_name, e.time_unix_nano, e.event_sequence,
    coalesce(e.tool_name, 'unknown') AS tool_name,
    coalesce(e.success = false, false) AS failed,
    e.cost_usd, e.event_date
  FROM otel_agent.session_events e
  WHERE e.event_date >= CAST(current_date - INTERVAL '31' DAY AS varchar)
    AND e.session_id IS NOT NULL
    AND e.event_sequence IS NOT NULL
),
sessions AS (
  SELECT
    v.session_id,
    max(v.raw_source) AS raw_source,
    max(v.repository) AS repository,
    max(v.workflow) AS workflow,
    max(v.persona) AS persona,
    max(v.run_id) AS run_id,
    max(v.run_attempt) AS run_attempt,
    max(v.pr_number) AS pr_number,
    max(v.issue_number) AS issue_number,
    count_if(v.event_name = 'claude_code.api_request') AS model_turns,
    sum(v.cost_usd) FILTER (WHERE v.event_name = 'claude_code.api_request') AS cost_usd
  FROM events v
  GROUP BY v.session_id
  HAVING max(v.event_date) >= CAST(current_date - INTERVAL '30' DAY AS varchar)
),
-- (a) and (b): gaps and islands over the tool results alone. result_rn counts
-- every result; tool_rn and outcome_rn count within one tool or one outcome, so
-- the difference is constant along a run of consecutive equal values.
tool_results AS (
  SELECT
    r.session_id, r.tool_name, r.failed,
    row_number() OVER (PARTITION BY r.session_id ORDER BY r.time_unix_nano, r.event_sequence) AS result_rn,
    row_number() OVER (PARTITION BY r.session_id, r.tool_name ORDER BY r.time_unix_nano, r.event_sequence) AS tool_rn,
    row_number() OVER (PARTITION BY r.session_id, r.failed ORDER BY r.time_unix_nano, r.event_sequence) AS outcome_rn
  FROM events r
  WHERE r.event_name = 'claude_code.tool_result'
),
same_tool_runs AS (
  SELECT t.session_id, t.tool_name, count(*) AS run_length
  FROM tool_results t
  GROUP BY t.session_id, t.tool_name, t.result_rn - t.tool_rn
),
same_tool AS (
  SELECT
    s.session_id,
    max(s.run_length) AS longest_same_tool_run,
    array_sort(array_distinct(array_agg(s.tool_name) FILTER (WHERE s.run_length = m.longest))) AS loop_tool_names
  FROM same_tool_runs s
  JOIN (SELECT session_id, max(run_length) AS longest FROM same_tool_runs GROUP BY session_id) m
    ON m.session_id = s.session_id
  GROUP BY s.session_id, m.longest
),
failure_streaks AS (
  SELECT t.session_id, count(*) AS streak_length, array_agg(t.tool_name) AS tool_names
  FROM tool_results t
  WHERE t.failed
  GROUP BY t.session_id, t.result_rn - t.outcome_rn
),
failure_streak AS (
  SELECT
    f.session_id,
    max(f.streak_length) AS longest_failure_streak,
    array_sort(array_distinct(flatten(array_agg(f.tool_names) FILTER (WHERE f.streak_length = m.longest)))) AS failure_streak_tool_names
  FROM failure_streaks f
  JOIN (SELECT session_id, max(streak_length) AS longest FROM failure_streaks GROUP BY session_id) m
    ON m.session_id = f.session_id
  GROUP BY f.session_id, m.longest
),
-- (c): over every event of the session. failed_tool is set on a failed tool
-- result only; result_tool on any tool result.
marked AS (
  SELECT
    v.session_id, v.event_name, v.time_unix_nano, v.event_sequence,
    CASE WHEN v.event_name = 'claude_code.tool_result' AND v.failed THEN v.tool_name END AS failed_tool,
    CASE WHEN v.event_name = 'claude_code.tool_result' THEN v.tool_name END AS result_tool
  FROM events v
),
lookaround AS (
  SELECT
    k.session_id, k.event_name,
    lag(k.failed_tool, 1) OVER (PARTITION BY k.session_id ORDER BY k.time_unix_nano, k.event_sequence) AS failed_1_back,
    lag(k.failed_tool, 2) OVER (PARTITION BY k.session_id ORDER BY k.time_unix_nano, k.event_sequence) AS failed_2_back,
    lag(k.failed_tool, 3) OVER (PARTITION BY k.session_id ORDER BY k.time_unix_nano, k.event_sequence) AS failed_3_back,
    first_value(k.result_tool) IGNORE NULLS OVER (PARTITION BY k.session_id ORDER BY k.time_unix_nano, k.event_sequence ROWS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING) AS next_tool
  FROM marked k
),
retries AS (
  SELECT
    l.session_id,
    count(*) AS retries_after_failure,
    array_sort(array_distinct(array_agg(l.next_tool))) AS retry_tool_names
  FROM lookaround l
  WHERE l.event_name = 'claude_code.api_request'
    AND l.next_tool IN (l.failed_1_back, l.failed_2_back, l.failed_3_back)
  GROUP BY l.session_id
),
measured AS (
  SELECT
    s.*,
    coalesce(a.longest_same_tool_run, 0) AS longest_same_tool_run,
    coalesce(b.longest_failure_streak, 0) AS longest_failure_streak,
    coalesce(c.retries_after_failure, 0) AS retries_after_failure,
    coalesce(a.loop_tool_names, CAST(ARRAY[] AS array(varchar))) AS loop_tool_names,
    coalesce(b.failure_streak_tool_names, CAST(ARRAY[] AS array(varchar))) AS failure_streak_tool_names,
    coalesce(c.retry_tool_names, CAST(ARRAY[] AS array(varchar))) AS retry_tool_names
  FROM sessions s
  LEFT JOIN same_tool a ON a.session_id = s.session_id
  LEFT JOIN failure_streak b ON b.session_id = s.session_id
  LEFT JOIN retries c ON c.session_id = s.session_id
),
-- The baselines (#2914, tuned in #3026). Only sessions with at least
-- min_same_tool_run tool results count: half of dev-lead's sessions are a
-- handful of calls, and they pulled the p99 down to where every normal
-- implementation run tripped it. The baseline is per run kind (an issue run
-- implements, a PR run fixes; issue runs chain Bash about twice as long) and
-- falls back to the whole persona when the kind has too few sessions.
tool_counts AS (
  SELECT t.session_id, count(*) AS tool_results
  FROM tool_results t
  GROUP BY t.session_id
),
kinded AS (
  SELECT
    x.*,
    coalesce(tc.tool_results, 0) AS tool_results,
    CASE WHEN x.pr_number IS NOT NULL THEN 'pr'
         WHEN x.issue_number IS NOT NULL THEN 'issue'
         ELSE 'other' END AS run_kind
  FROM measured x
  LEFT JOIN tool_counts tc ON tc.session_id = x.session_id
),
persona_baseline AS (
  SELECT
    x.raw_source,
    x.persona,
    count(*) AS persona_sessions,
    approx_percentile(x.longest_same_tool_run, 0.99) AS longest_same_tool_run_p99,
    approx_percentile(x.longest_failure_streak, 0.99) AS longest_failure_streak_p99,
    approx_percentile(x.retries_after_failure, 0.99) AS retries_after_failure_p99
  FROM kinded x
  CROSS JOIN params p
  WHERE x.tool_results >= p.min_same_tool_run
  GROUP BY x.raw_source, x.persona
),
kind_baseline AS (
  SELECT
    x.raw_source,
    x.persona,
    x.run_kind,
    count(*) AS kind_sessions,
    approx_percentile(x.longest_same_tool_run, 0.99) AS longest_same_tool_run_p99,
    approx_percentile(x.longest_failure_streak, 0.99) AS longest_failure_streak_p99,
    approx_percentile(x.retries_after_failure, 0.99) AS retries_after_failure_p99
  FROM kinded x
  CROSS JOIN params p
  WHERE x.tool_results >= p.min_same_tool_run
  GROUP BY x.raw_source, x.persona, x.run_kind
),
baselined AS (
  SELECT
    x.*,
    coalesce(b.persona_sessions, 0) AS persona_sessions,
    CASE WHEN k.kind_sessions >= p.min_persona_sessions THEN k.longest_same_tool_run_p99
         WHEN b.persona_sessions >= p.min_persona_sessions THEN b.longest_same_tool_run_p99 END AS longest_same_tool_run_p99,
    CASE WHEN k.kind_sessions >= p.min_persona_sessions THEN k.longest_failure_streak_p99
         WHEN b.persona_sessions >= p.min_persona_sessions THEN b.longest_failure_streak_p99 END AS longest_failure_streak_p99,
    CASE WHEN k.kind_sessions >= p.min_persona_sessions THEN k.retries_after_failure_p99
         WHEN b.persona_sessions >= p.min_persona_sessions THEN b.retries_after_failure_p99 END AS retries_after_failure_p99
  FROM kinded x
  CROSS JOIN params p
  LEFT JOIN persona_baseline b ON b.persona IS NOT DISTINCT FROM x.persona
    AND b.raw_source IS NOT DISTINCT FROM x.raw_source
  LEFT JOIN kind_baseline k ON k.persona IS NOT DISTINCT FROM x.persona
    AND k.raw_source IS NOT DISTINCT FROM x.raw_source
    AND k.run_kind = x.run_kind
)
SELECT
  x.raw_source,
  x.repository,
  x.workflow,
  x.persona,
  x.run_id,
  x.run_attempt,
  x.pr_number,
  x.issue_number,
  x.session_id,
  x.longest_same_tool_run,
  x.longest_same_tool_run_p99,
  x.longest_failure_streak,
  x.longest_failure_streak_p99,
  x.retries_after_failure,
  x.retries_after_failure_p99,
  x.persona_sessions,
  x.run_kind,
  x.tool_results,
  round(x.cost_usd, 2) AS cost_usd,
  x.model_turns,
  x.loop_tool_names,
  x.failure_streak_tool_names,
  x.retry_tool_names
FROM baselined x
CROSS JOIN params p
WHERE (x.longest_same_tool_run >= p.min_same_tool_run AND x.longest_same_tool_run >= coalesce(x.longest_same_tool_run_p99, 0))
   OR (x.longest_failure_streak >= p.min_failure_streak AND x.longest_failure_streak >= coalesce(x.longest_failure_streak_p99, 0))
   OR (x.retries_after_failure >= p.min_retries_after_failure AND x.retries_after_failure >= coalesce(x.retries_after_failure_p99, 0))
ORDER BY x.cost_usd DESC NULLS LAST, x.session_id
