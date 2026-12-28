-- otel/athena/queries/model-mix.sql: what each model costs and writes, per
-- persona, task tier and kind of work item (#3044, part of #2882). Read by
-- scripts/otel/model_mix.py for the weekly report's "Model mix" section. Every
-- column is defined in otel/athena/README.md ("Model mix").
--
-- Two grains over CI API requests:
--   persona_tier_model  one row per persona, tier, model and work-item kind
--   persona_model       the same over every tier: what the report's rule reads
--
-- The runs are those whose first request is in the report's window, the 14
-- newest settled event dates (today - 21 .. today - 8). Reads are 2 days wider
-- on each side, so a run that crosses an end is measured whole. To change the
-- window, edit the INTERVALs.
--
-- A run counts for every model that answered in it. cost_per_run_usd is what
-- the model cost in such a run; persona_median_run_cost_usd is the median cost
-- of a whole run, on every model, of that persona on that kind of work item.
--
-- The tier is recorded from #3044 on (scripts/engine.sh); events from before,
-- and calls outside a tier, read '(not recorded)'. A rate, percentile, median
-- or ratio needs at least 20 runs (the #2882 rule); below that, counts and sums
-- only. Costs are list-price estimates.
--
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
WITH e AS (
  SELECT
    coalesce(repository, '') || ' ' || coalesce(workflow, '') || ' ' || CAST(run_id AS varchar) || ' ' || CAST(coalesce(run_attempt, 1) AS varchar) AS run_key,
    coalesce(persona, '(no persona)') AS persona,
    coalesce(element_at(attributes, 'tier'), '(not recorded)') AS tier,
    coalesce(model, '(none)') AS model,
    pr_number, issue_number, event_date, cost_usd, output_tokens
  FROM otel_agent.session_events
  WHERE event_date >= CAST(current_date - INTERVAL '23' DAY AS varchar)
    AND event_date <= CAST(current_date - INTERVAL '6' DAY AS varchar)
    AND raw_source = 'ci'
    AND event_name = 'claude_code.api_request'
    AND run_id IS NOT NULL
),
runs AS (
  SELECT
    run_key,
    max(persona) AS persona,
    CASE WHEN max(pr_number) IS NOT NULL THEN 'pr' WHEN max(issue_number) IS NOT NULL THEN 'issue' ELSE 'none' END AS work_item_kind,
    sum(cost_usd) AS run_cost
  FROM e
  GROUP BY run_key
  HAVING min(event_date) >= CAST(current_date - INTERVAL '21' DAY AS varchar)
    AND min(event_date) <= CAST(current_date - INTERVAL '8' DAY AS varchar)
),
baseline AS (
  SELECT persona, work_item_kind, count(*) AS persona_runs,
    CASE WHEN count(*) >= 20 THEN approx_percentile(run_cost, 0.5) END AS median_run_cost
  FROM runs
  GROUP BY persona, work_item_kind
),
turns AS (
  SELECT r.persona, r.work_item_kind, e.run_key, e.tier, e.model, e.cost_usd, e.output_tokens
  FROM e JOIN runs r ON r.run_key = e.run_key
),
grouped AS (
  SELECT 'persona_tier_model' AS grain, persona, tier, model, work_item_kind,
    count(DISTINCT run_key) AS runs, count(*) AS model_turns, sum(cost_usd) AS cost,
    approx_percentile(output_tokens, 0.5) AS p50, approx_percentile(output_tokens, 0.95) AS p95, approx_percentile(output_tokens, 0.99) AS p99
  FROM turns
  GROUP BY persona, tier, model, work_item_kind
  UNION ALL
  SELECT 'persona_model' AS grain, persona, CAST(NULL AS varchar) AS tier, model, work_item_kind,
    count(DISTINCT run_key) AS runs, count(*) AS model_turns, sum(cost_usd) AS cost,
    approx_percentile(output_tokens, 0.5) AS p50, approx_percentile(output_tokens, 0.95) AS p95, approx_percentile(output_tokens, 0.99) AS p99
  FROM turns
  GROUP BY persona, model, work_item_kind
)
SELECT
  g.grain,
  g.persona,
  g.tier,
  g.model,
  g.work_item_kind,
  g.runs,
  g.model_turns,
  round(g.cost, 2) AS cost_usd,
  CASE WHEN g.runs >= 20 THEN round(g.cost / g.runs, 2) END AS cost_per_run_usd,
  CASE WHEN g.runs >= 20 THEN round(1.0 * g.model_turns / g.runs, 1) END AS turns_per_run,
  CASE WHEN g.runs >= 20 THEN g.p50 END AS p50_output_tokens,
  CASE WHEN g.runs >= 20 THEN g.p95 END AS p95_output_tokens,
  CASE WHEN g.runs >= 20 THEN g.p99 END AS p99_output_tokens,
  b.persona_runs,
  round(b.median_run_cost, 2) AS persona_median_run_cost_usd,
  -- from the unrounded costs
  CASE WHEN g.runs >= 20 THEN round(g.cost / g.runs / nullif(b.median_run_cost, 0), 4) END AS cost_ratio
FROM grouped g
JOIN baseline b ON b.persona = g.persona AND b.work_item_kind = g.work_item_kind
ORDER BY g.grain, g.persona, g.work_item_kind, g.cost DESC, g.tier, g.model
