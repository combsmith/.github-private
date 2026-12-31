-- otel/athena/queries/hooks-soak.sql: the hook measures the soak go/no-go needs
-- (#3131, for the decision in #2820, epic #2812), from the dev-lead outcome
-- records (#3114).
--
-- THE WINDOW: set the two dates in the event_date BETWEEN below, both included (UTC event
-- dates). They stay literals so Athena prunes partitions; the settled test near the
-- end repeats the end date, so change it there too (a test fails if they differ). They are the first 14 full days after #3114 merged. A ring has data only
-- from the day its channel tag got #3114, so start on the first full day after
-- that. Rows from before it have no intent and count in no measure.
--
-- One row per ring, and one for every ring together (ring = '(all)'). '(none)' is
-- a record with no ring. No row at all means no record in the window.
--
-- #2820's thresholds:
--   self_correction_rate            go at 40% (0.40) or more, drop below 15% (0.15)
--   continuations_per_blocked_pass  target below 1.2
--   structured_share                95% (0.95) or more
--   hook overhead                   p95 below 2 s: NOT MEASURED HERE, see below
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
-- The two shares and the mean are NULL when their denominator (blocked_passes, or
-- rate_limited_runs) is under 20. The counts are always shown.
--
-- settled is false until the window's last date is outside the 7-day rewrite window
-- (ADR-0019 decision 10), the same for every row: later window days can still add or
-- rewrite a quiet ring's records, even if its own newest partition is old.
--
-- HOOK OVERHEAD has no recorded source. Claude Code reports it, as
-- total_duration_ms on the claude_code.hook_execution_complete event, with
-- hook_event to say which hook. The collector's allowlist (otel/collector.yaml)
-- keeps neither, so session_events has the event without its duration or its hook.
-- The hooks' own heartbeat has an end time only, and is not shipped. The gap between
-- the start and complete events is not used: it cannot be tied to a hook. To measure
-- it, add the two attributes to the allowlist; only events after that will have them.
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
)
-- divided as double: a bigint ratio through 1.0 is a decimal with one digit
SELECT
  c.ring,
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
  '2027-01-13' < CAST(current_date - INTERVAL '7' DAY AS varchar) AS settled
FROM counts c
ORDER BY CASE WHEN c.ring = '(all)' THEN 0 ELSE 1 END, c.ring
