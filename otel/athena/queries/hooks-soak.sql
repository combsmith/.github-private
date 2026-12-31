-- otel/athena/queries/hooks-soak.sql: the hook measures the soak go/no-go needs
-- (#3131, for the decision in #2820, epic #2812), from the dev-lead outcome
-- records (#3114), and the hook overhead from the session events (#3172).
--
-- THE WINDOW: set the two dates in BOTH event_date BETWEENs below, both included (UTC event
-- dates). They stay literals so Athena prunes partitions; the settled test near the
-- end repeats the end date, so change it there too (a test fails if any differ). They are the first 14 full days after #3114 merged. A ring has data only
-- from the day its channel tag got #3114, so start on the first full day after
-- that. Rows from before it have no intent and count in no measure.
--
-- One row per ring, and one for every ring together (ring = '(all)'). '(none)' is
-- a record with no ring. Those rows have hook_event = '(all)'. Below each, one row per
-- hook event that ran, with only the two hook columns filled in: the run measures
-- belong to a ring, not to a hook event, and are NULL there. No row at all means no
-- record in the window.
--
-- #2820's thresholds:
--   self_correction_rate            go at 40% (0.40) or more, drop below 15% (0.15)
--   continuations_per_blocked_pass  target below 1.2
--   structured_share                95% (0.95) or more
--   hook_p95_ms                     p95 below 2 s (2000)
--
-- A run that handed off to the push job has two rows, the engine facts on one and
-- the hook's on the other: they are collapsed by run_id and run_attempt first. A
-- handoff that crosses midnight at an edge of the window keeps only its row inside.
--
-- A NULL cc_blocks means the hook left no heartbeat (off, no Claude hop, or
-- broken). It is counted in unknown_block_passes, never as 0 blocks. A blocked
-- pass that ended with no verdict counts as not self-corrected.
-- rate_limit_source is the first source that classified a rate limit in the run, so
-- the coverage counts runs, not rate-limited calls. It covers every intent. The bias
-- is upward: a run whose first rate limit was structured counts as covered even if a
-- later one was regex only, so structured_share reads high against the 95% threshold.
-- Of a handoff's two rows only the dispatch job's can carry it. The collapse takes the
-- non-null value, from the row with the engine facts (fallback is set) if both had one.
--
-- The two shares, the mean and the p95 are NULL when their denominator (blocked_passes,
-- rate_limited_runs or hook_executions) is under 20.
--
-- settled is false until the window's last date is outside the 7-day rewrite window
-- (ADR-0019 decision 10), the same for every row: later window days can still add or
-- rewrite a quiet ring's records, even if its own newest partition is old.
--
-- HOOK OVERHEAD is total_duration_ms on the claude_code.hook_execution_complete event:
-- how long all the hooks of one hook event took together. Both it and hook_event are
-- read from the attributes map. Only events collected after #3172 reached the ring have
-- them; an event without a duration is not counted. hook_event '(none)' is a timed
-- event whose name the collector did not know and dropped. Read each hook's own row
-- against the threshold: in '(all)' a frequent fast hook hides a rare slow one.
-- approx_percentile is an estimate, as in the other queries.
--
-- Every column is defined in otel/athena/README.md ("Hooks soak").
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
WITH runs AS (
  SELECT
    o.run_id, o.run_attempt,
    coalesce(max(o.ring), '(none)') AS ring,
    max(o.intent) AS intent,
    max(o.cc_blocks) AS cc_blocks,
    max(o.cc_verdict) AS cc_verdict,
    max_by(o.rate_limit_source, o.fallback IS NOT NULL) FILTER (WHERE o.rate_limit_source IS NOT NULL) AS rate_limit_source
  FROM otel_agent.run_outcomes o
  WHERE o.event_date BETWEEN '2026-12-31' AND '2027-01-13'
    AND o.persona = 'dev-lead'
  GROUP BY o.run_id, o.run_attempt
),
passes AS (
  -- the claim-correction hook runs on fix-reviews only
  SELECT
    r.ring, r.rate_limit_source,
    r.intent = 'fix-reviews' AS is_pass,
    r.intent = 'fix-reviews' AND r.cc_blocks IS NULL AS is_unknown,
    r.intent = 'fix-reviews' AND r.cc_blocks >= 1 AS is_blocked,
    r.cc_blocks, r.cc_verdict
  FROM runs r
),
ring_rows AS (
  -- every run twice: in its ring's row and in the overall one
  SELECT p.ring AS row_ring, p.* FROM passes p
  UNION ALL
  SELECT '(all)' AS row_ring, p.* FROM passes p
),
counts AS (
  SELECT
    g.row_ring AS ring,
    count_if(g.is_pass) AS fix_reviews_passes,
    count_if(g.is_unknown) AS unknown_block_passes,
    count_if(g.is_blocked) AS blocked_passes,
    count_if(g.is_blocked AND g.cc_verdict = 'applied') AS self_corrected_passes,
    sum(CASE WHEN g.is_blocked THEN g.cc_blocks END) AS continuations,
    count_if(g.rate_limit_source IS NOT NULL) AS rate_limited_runs,
    count_if(g.rate_limit_source = 'structured') AS structured_only_runs,
    count_if(g.rate_limit_source = 'both') AS both_runs,
    count_if(g.rate_limit_source = 'regex') AS regex_only_runs
  FROM ring_rows g
  GROUP BY g.row_ring
),
hook_events AS (
  SELECT
    coalesce(e.ring, '(none)') AS ring,
    coalesce(element_at(e.attributes, 'hook_event'), '(none)') AS hook_event,
    try_cast(element_at(e.attributes, 'total_duration_ms') AS bigint) AS hook_ms
  FROM otel_agent.session_events e
  WHERE e.event_date BETWEEN '2026-12-31' AND '2027-01-13'
    AND e.persona = 'dev-lead'
    AND e.event_name = 'claude_code.hook_execution_complete'
),
hook_rows AS (
  -- every event four times: its ring or all of them, by its hook event or all of them
  SELECT
    CASE WHEN r.is_all = 1 THEN '(all)' ELSE h.ring END AS row_ring,
    CASE WHEN k.is_all = 1 THEN '(all)' ELSE h.hook_event END AS row_hook_event,
    h.hook_ms
  FROM hook_events h
  CROSS JOIN (SELECT 0 AS is_all UNION ALL SELECT 1 AS is_all) r
  CROSS JOIN (SELECT 0 AS is_all UNION ALL SELECT 1 AS is_all) k
  WHERE h.hook_ms IS NOT NULL
),
overhead AS (
  SELECT
    w.row_ring AS ring, w.row_hook_event AS hook_event,
    count(*) AS hook_executions,
    approx_percentile(w.hook_ms, 0.95) AS p95_ms
  FROM hook_rows w
  GROUP BY w.row_ring, w.row_hook_event
),
row_keys AS (
  -- UNION, not UNION ALL: a ring can have outcomes, hook events or both
  SELECT c.ring, '(all)' AS hook_event FROM counts c
  UNION
  SELECT v.ring, v.hook_event FROM overhead v
)
-- divided as double: a bigint ratio through 1.0 is a decimal with one digit
SELECT
  k.ring,
  k.hook_event,
  c.fix_reviews_passes,
  c.unknown_block_passes,
  c.blocked_passes,
  c.self_corrected_passes,
  CASE WHEN c.blocked_passes >= 20 THEN round(CAST(c.self_corrected_passes AS double) / c.blocked_passes, 4) END AS self_correction_rate,
  CASE WHEN c.blocked_passes >= 20 THEN round(CAST(c.continuations AS double) / c.blocked_passes, 4) END AS continuations_per_blocked_pass,
  c.rate_limited_runs,
  c.structured_only_runs,
  c.both_runs,
  c.regex_only_runs,
  CASE WHEN c.rate_limited_runs >= 20 THEN round(CAST(c.structured_only_runs + c.both_runs AS double) / c.rate_limited_runs, 4) END AS structured_share,
  coalesce(v.hook_executions, 0) AS hook_executions,
  CASE WHEN v.hook_executions >= 20 THEN v.p95_ms END AS hook_p95_ms,
  '2027-01-13' < CAST(current_date - INTERVAL '7' DAY AS varchar) AS settled
FROM row_keys k
LEFT JOIN counts c ON c.ring = k.ring AND k.hook_event = '(all)'
LEFT JOIN overhead v ON v.ring = k.ring AND v.hook_event = k.hook_event
ORDER BY CASE WHEN k.ring = '(all)' THEN 0 ELSE 1 END, k.ring, CASE WHEN k.hook_event = '(all)' THEN 0 ELSE 1 END, k.hook_event
