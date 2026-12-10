-- otel/athena/queries/persona-cost-by-day.sql: CI agent cost per persona per
-- day, and how much of it the expensive tail carries (#2791, epic #2703).
--
-- One row per (day, persona) over the last 30 days, CI runs only
-- (raw_source = 'ci'). A run is one run attempt with Claude cost; its day is
-- the event date of its last cost point (UTC).
--   runs                       run attempts that day
--   cost_usd                   their summed claude_code.cost.usage delta points,
--                              rounded to cents (AGENTS.md#cost-reporting). A
--                              list-price estimate, not a billed amount.
--   median_cost_usd            approx_percentile 0.5 of the per-run cost
--   p90_cost_usd               approx_percentile 0.9 of the per-run cost
--   top_decile_cost_share_pct  cost of the top 10% of the group's runs
--                              (the ceil(10%) most
--                             expensive, ties broken by run_id) / cost_usd, in percent. NULL
--                              when the group had fewer than 20 runs: a share of
--                              a small group says nothing and is never shown.
--   held_runs                  runs whose dev-lead outcome had hold_applied true
--   held_avg_cost_usd          mean cost of those runs; NULL when there is none.
--                              Read it with held_runs: a mean of one or two runs
--                              is an anecdote.
--   unheld_avg_cost_usd        mean cost of the other runs (hold_applied false or
--                              NULL; NULL also covers every persona but dev-lead)
--   settled                    false while the day, or the outcome partition of
--                              any run in the row, is inside the 7-day rewrite
--                              window (ADR-0019 decision 10). A run with no
--                              outcome row is assumed to end the day after its
--                              last cost point. Cost checks use settled rows
--                              only.
--
-- A run with no Claude session (a full engine fallback) has no cost and is not
-- counted. expensive-runs.sql lists the runs behind each row.
--
-- Partition pruning: both tables are filtered on event_date. Cost points are read
-- two days further back than the window, so a run that straddles its start keeps
-- its full cost; only runs whose last cost point is in the window are reported.
-- Outcomes look one day further back. To change the window, edit the INTERVALs.
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
WITH run_cost AS (
  SELECT
    m.run_id, m.run_attempt,
    max(m.persona) AS persona,
    sum(m.point_value) AS cost_usd,
    max(m.event_date) AS day
  FROM otel_agent.metrics m
  WHERE m.event_date >= CAST(current_date - INTERVAL '32' DAY AS varchar)
    AND m.raw_source = 'ci'
    AND m.metric_name = 'claude_code.cost.usage'
    AND m.aggregation_temporality = 'delta'
  GROUP BY m.run_id, m.run_attempt
  HAVING max(m.event_date) >= CAST(current_date - INTERVAL '30' DAY AS varchar)
),
outcomes AS (
  SELECT o.run_id, o.run_attempt, bool_or(o.hold_applied) AS hold_applied,
         max(o.event_date) AS outcome_date
  FROM otel_agent.run_outcomes o
  WHERE o.event_date >= CAST(current_date - INTERVAL '31' DAY AS varchar)
  GROUP BY o.run_id, o.run_attempt
),
numbered AS (
  SELECT
    c.day, c.persona, c.cost_usd,
    coalesce(o.hold_applied, false) AS hold_applied,
    -- the run is settled when its cost day and its outcome partition are both
    -- outside the rewrite window; with no outcome row yet, assume the outcome
    -- falls on the day after the cost day
    greatest(c.day, coalesce(o.outcome_date, CAST(CAST(c.day AS date) + INTERVAL '1' DAY AS varchar)))
      < CAST(current_date - INTERVAL '7' DAY AS varchar) AS run_settled,
    row_number() OVER (PARTITION BY c.day, c.persona ORDER BY c.cost_usd DESC, c.run_id DESC, c.run_attempt DESC) AS cost_rank,
    count(*) OVER (PARTITION BY c.day, c.persona) AS group_runs
  FROM run_cost c
  LEFT JOIN outcomes o ON o.run_id = c.run_id AND o.run_attempt = c.run_attempt
),
ranked AS (
  SELECT n.*, n.cost_rank <= ceil(n.group_runs * 0.1) AS top_decile
  FROM numbered n
)
SELECT
  k.day,
  k.persona,
  count(*) AS runs,
  round(sum(k.cost_usd), 2) AS cost_usd,
  round(approx_percentile(k.cost_usd, 0.5), 2) AS median_cost_usd,
  round(approx_percentile(k.cost_usd, 0.9), 2) AS p90_cost_usd,
  CASE WHEN count(*) >= 20 THEN round(100.0 * sum(CASE WHEN k.top_decile THEN k.cost_usd ELSE 0 END) / nullif(sum(k.cost_usd), 0), 1) END AS top_decile_cost_share_pct,
  count_if(k.hold_applied) AS held_runs,
  round(avg(CASE WHEN k.hold_applied THEN k.cost_usd END), 2) AS held_avg_cost_usd,
  round(avg(CASE WHEN NOT k.hold_applied THEN k.cost_usd END), 2) AS unheld_avg_cost_usd,
  bool_and(k.run_settled) AS settled
FROM ranked k
GROUP BY k.day, k.persona
ORDER BY k.day DESC, k.persona
