-- otel/athena/queries/cost-per-outcome.sql: cost per successful outcome by
-- persona, repository and work item (#2887, part of #2882, epic #2703).
--
-- Built on run-features.sql: run_events and outcomes below are its CTEs line
-- for line, trimmed to the columns this query needs (fewer Parquet columns
-- scanned). Same window: CI run attempts (raw_source = 'ci') whose last
-- session event is in the last 30 days; a full engine fallback, with no
-- session event, is not an attempt here. Same unsettled rule. To change the
-- window, edit the INTERVALs (keep the reads 2 days wider).
--
-- An attempt is one run-features row. It is
--   successful  conclusion 'success' and hold_applied false; a NULL hold (a
--               push-job handoff, #2709) is unknown, so it is not counted
--   held        hold_applied true (a held success is held, not successful)
--   failed      a conclusion other than 'success' ('failure', 'cancelled')
--   fallback    the outcome record says the run fell back to another engine
-- A run with no outcome record (every persona but dev-lead) is an attempt that
-- is none of these.
--
-- One result, four grains (column grain):
--   persona               one row per persona
--   persona_repository    one row per persona and repository
--   work_item             one row per work item with a successful attempt in
--                         range: the PR the run carries, else its issue, within
--                         a repository; every persona's attempts on it count
--   work_item_no_success  the same, for work items with no successful attempt
-- cost_per_success_usd = cost_usd / successful_attempts, only for a group of at
-- least 20 attempts (the #2882 rule); below that, counts and sums only.
--
-- Private repositories: the tables say nothing of visibility, so the query
-- names the org's public repositories (public_repositories) and fails closed.
-- Any other repository, a NULL one, and every *-ghsa-* advisory fork read
-- 'private', and a private work item loses its kind and number, so all of them
-- fold into one 'private' row per grain (and per persona). When a repository
-- is made private, take it off the list; a new public one is 'private' until
-- it is added.
--
-- Costs are Claude Code's list-price estimates, not billed amounts. Every
-- column is defined in otel/athena/README.md ("Cost per successful outcome").
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
WITH run_events AS (
  SELECT
    e.repository, e.workflow, e.run_id, e.run_attempt,
    max(e.persona) AS persona,
    max(e.pr_number) AS pr_number,
    max(e.issue_number) AS issue_number,
    sum(e.cost_usd) AS cost_usd,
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
    max(o.event_date) AS outcome_date
  FROM otel_agent.run_outcomes o
  WHERE o.event_date >= CAST(current_date - INTERVAL '32' DAY AS varchar)
    AND o.raw_source = 'ci'
  GROUP BY o.repository, o.workflow, o.run_id, o.run_attempt
),
public_repositories AS (
  -- the org's public repositories; every other one is reported as 'private'
  SELECT ARRAY[
    'combsmith/.github',
    'combsmith/.github-private',
    'combsmith/ContentTwin',
    'combsmith/TalkTerm',
    'combsmith/bmad-bgreat-suite',
    'combsmith/broodly',
    'combsmith/broodminder-data',
    'combsmith/empower-personal-dashboard',
    'combsmith/google-app-scripts',
    'combsmith/incubator',
    'combsmith/markets',
    'combsmith/repo-template',
    'combsmith/software-factory',
    'combsmith/software-factory-canary',
    'combsmith/software-factory-control-room',
    'combsmith/worldchest'
  ] AS names
),
runs AS (
  SELECT
    r.persona,
    CASE WHEN contains(p.names, r.repository) AND NOT regexp_like(r.repository, '-ghsa-') THEN r.repository ELSE 'private' END AS repository,
    CASE WHEN r.pr_number IS NOT NULL THEN 'pr' WHEN r.issue_number IS NOT NULL THEN 'issue' END AS work_item_kind,
    coalesce(r.pr_number, r.issue_number) AS work_item_number,
    -- groups a work item's attempts; never returned
    CASE WHEN coalesce(r.pr_number, r.issue_number) IS NOT NULL THEN concat(coalesce(r.repository, ''), CASE WHEN r.pr_number IS NOT NULL THEN ' pr ' ELSE ' issue ' END, CAST(coalesce(r.pr_number, r.issue_number) AS varchar)) END AS work_item_key,
    r.run_id,
    r.run_attempt,
    r.first_event_ts,
    r.cost_usd,
    coalesce(o.conclusion = 'success' AND o.hold_applied = false, false) AS success,
    coalesce(o.hold_applied, false) AS held,
    coalesce(o.conclusion <> 'success', false) AS failed,
    coalesce(o.fallback, false) AS fallback,
    -- with no outcome record yet, assume one lands the day after the last event
    greatest(r.last_event_date, coalesce(o.outcome_date, CAST(CAST(r.last_event_date AS date) + INTERVAL '1' DAY AS varchar)))
      >= CAST(current_date - INTERVAL '7' DAY AS varchar) AS unsettled
  FROM run_events r
  LEFT JOIN outcomes o ON o.repository = r.repository AND o.workflow = r.workflow AND o.run_id = r.run_id AND o.run_attempt = r.run_attempt
  CROSS JOIN public_repositories p
),
attempts AS (
  -- a work item's attempts in the order they ran
  SELECT
    u.*,
    row_number() OVER (PARTITION BY u.work_item_key ORDER BY u.first_event_ts, u.run_id, u.run_attempt) AS attempt_no
  FROM runs u
  WHERE u.work_item_key IS NOT NULL
),
ranked_attempts AS (
  SELECT
    a.*,
    min(CASE WHEN a.success THEN a.attempt_no END) OVER (PARTITION BY a.work_item_key) AS first_success_attempt
  FROM attempts a
),
work_items AS (
  SELECT
    a.work_item_key,
    max(a.repository) AS repository,
    max(a.work_item_kind) AS work_item_kind,
    max(a.work_item_number) AS work_item_number,
    count(*) AS attempts,
    count_if(a.success) AS successful_attempts,
    count_if(a.held) AS held_attempts,
    count_if(a.failed) AS failed_attempts,
    count_if(a.fallback) AS fallback_attempts,
    sum(a.cost_usd) AS cost_usd,
    sum(CASE WHEN a.success THEN a.cost_usd END) AS successful_cost_usd,
    -- the first successful attempt and every one before it; NULL with no success
    sum(CASE WHEN a.attempt_no <= a.first_success_attempt THEN a.cost_usd END) AS cost_to_first_success_usd,
    bool_or(a.unsettled) AS unsettled
  FROM ranked_attempts a
  GROUP BY a.work_item_key
),
work_item_rows AS (
  SELECT
    CASE WHEN w.successful_attempts > 0 THEN 'work_item' ELSE 'work_item_no_success' END AS grain,
    w.repository,
    CASE WHEN w.repository <> 'private' THEN w.work_item_kind END AS work_item_kind,
    CASE WHEN w.repository <> 'private' THEN w.work_item_number END AS work_item_number,
    w.attempts,
    w.successful_attempts,
    w.held_attempts,
    w.failed_attempts,
    w.fallback_attempts,
    w.cost_usd,
    w.successful_cost_usd,
    w.cost_to_first_success_usd,
    w.unsettled
  FROM work_items w
),
grouped AS (
  SELECT
    'persona' AS grain,
    u.persona,
    CAST(NULL AS varchar) AS repository,
    CAST(NULL AS varchar) AS work_item_kind,
    CAST(NULL AS bigint) AS work_item_number,
    CAST(NULL AS bigint) AS work_items,
    count(*) AS attempts,
    count_if(u.success) AS successful_attempts,
    count_if(u.held) AS held_attempts,
    count_if(u.failed) AS failed_attempts,
    count_if(u.fallback) AS fallback_attempts,
    sum(u.cost_usd) AS cost_usd,
    sum(CASE WHEN u.success THEN u.cost_usd END) AS successful_cost_usd,
    CAST(NULL AS double) AS cost_to_first_success_usd,
    bool_or(u.unsettled) AS unsettled
  FROM runs u
  GROUP BY u.persona
  UNION ALL
  SELECT
    'persona_repository' AS grain,
    u.persona,
    u.repository,
    CAST(NULL AS varchar) AS work_item_kind,
    CAST(NULL AS bigint) AS work_item_number,
    CAST(NULL AS bigint) AS work_items,
    count(*) AS attempts,
    count_if(u.success) AS successful_attempts,
    count_if(u.held) AS held_attempts,
    count_if(u.failed) AS failed_attempts,
    count_if(u.fallback) AS fallback_attempts,
    sum(u.cost_usd) AS cost_usd,
    sum(CASE WHEN u.success THEN u.cost_usd END) AS successful_cost_usd,
    CAST(NULL AS double) AS cost_to_first_success_usd,
    bool_or(u.unsettled) AS unsettled
  FROM runs u
  GROUP BY u.persona, u.repository
  UNION ALL
  SELECT
    w.grain,
    CAST(NULL AS varchar) AS persona,
    w.repository,
    w.work_item_kind,
    w.work_item_number,
    count(*) AS work_items,
    sum(w.attempts) AS attempts,
    sum(w.successful_attempts) AS successful_attempts,
    sum(w.held_attempts) AS held_attempts,
    sum(w.failed_attempts) AS failed_attempts,
    sum(w.fallback_attempts) AS fallback_attempts,
    sum(w.cost_usd) AS cost_usd,
    sum(w.successful_cost_usd) AS successful_cost_usd,
    sum(w.cost_to_first_success_usd) AS cost_to_first_success_usd,
    bool_or(w.unsettled) AS unsettled
  FROM work_item_rows w
  GROUP BY w.grain, w.repository, w.work_item_kind, w.work_item_number
)
SELECT
  g.grain,
  g.persona,
  g.repository,
  g.work_item_kind,
  g.work_item_number,
  g.work_items,
  g.attempts,
  g.successful_attempts,
  g.held_attempts,
  g.failed_attempts,
  g.fallback_attempts,
  round(g.cost_usd, 2) AS cost_usd,
  round(g.successful_cost_usd, 2) AS successful_cost_usd,
  CASE WHEN g.attempts >= 20 THEN round(g.cost_usd / nullif(g.successful_attempts, 0), 2) END AS cost_per_success_usd,
  round(g.cost_to_first_success_usd, 2) AS cost_to_first_success_usd,
  g.unsettled
FROM grouped g
ORDER BY CASE g.grain WHEN 'persona' THEN 1 WHEN 'persona_repository' THEN 2 WHEN 'work_item' THEN 3 ELSE 4 END,
  g.persona, g.repository, g.cost_usd DESC, g.work_item_kind, g.work_item_number
