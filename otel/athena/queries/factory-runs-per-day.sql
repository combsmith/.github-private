-- otel/athena/queries/factory-runs-per-day.sql: software-factory Runs and their
-- cost per day, by status and release (#2755).
--
-- One row per (day, release, status) over the last 30 days:
--   runs              Runs in the group
--   runs_with_cost    Runs that reported cost_usd (a failed Run may not)
--   cost_usd          the sum of the reported cost_usd, rounded to cents
--                     (AGENTS.md#cost-reporting). NULL when no Run in the group
--                     reported one: not 0, so a missing cost is not read as free.
--   day_release_runs  Runs that day on that release, all statuses
--   status_share_pct  runs / day_release_runs, in percent. NULL when that
--                     day's release had fewer than 20 Runs: a share of a small
--                     group says nothing and is never shown.
--
-- day is the partition dt (the artifact's creation date, UTC). A Result's
-- status and reason are open code sets, so a new code shows up as a new row,
-- never as an error.
--
-- Partition pruning: filtered on dt. To change the window, edit the INTERVAL.
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
WITH groups AS (
  SELECT
    r.dt AS day,
    r.release,
    r.status,
    count(*) AS runs,
    count(r.cost_usd) AS runs_with_cost,
    round(sum(r.cost_usd), 2) AS cost_usd
  FROM otel_agent.factory_runs r
  WHERE r.dt >= CAST(current_date - INTERVAL '30' DAY AS varchar)
  GROUP BY r.dt, r.release, r.status
),
totals AS (
  SELECT
    g.*,
    sum(g.runs) OVER (PARTITION BY g.day, g.release) AS day_release_runs
  FROM groups g
)
SELECT
  t.day,
  t.release,
  t.status,
  t.runs,
  t.runs_with_cost,
  t.cost_usd,
  t.day_release_runs,
  CASE WHEN t.day_release_runs >= 20 THEN round(100.0 * t.runs / t.day_release_runs, 1) END AS status_share_pct
FROM totals t
ORDER BY t.day DESC, t.release, t.status
