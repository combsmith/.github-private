-- otel/grafana/sql/session-outliers.sql: the most expensive sessions in range with the signals
-- that usually explain them: subagent share, Opus share, compactions, context size, cache churn
-- and tool failures, plus when the session last did anything (last_interaction, hours_since_last).
-- share_pct is NULL when the range holds fewer than 20 sessions.
-- Dashboard query (#2703). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
WITH s AS (
  SELECT session_id,
    max(raw_source) AS source,
    coalesce(max(persona), 'desk') AS persona,
    max(repository) AS repository,
    min(event_ts) AS first_ts, max(event_ts) AS last_ts,
    sum(cost_usd) AS cost,
    count_if(event_name = 'claude_code.user_prompt') AS prompts,
    count_if(event_name = 'claude_code.api_request') AS model_turns,
    count_if(event_name = 'claude_code.compaction') AS compactions,
    count_if(event_name = 'claude_code.subagent_completed') AS subagent_runs,
    sum(CASE WHEN agent_name IS NOT NULL THEN cost_usd END) AS subagent_cost,
    sum(CASE WHEN model LIKE '%opus%' THEN cost_usd END) AS opus_cost,
    coalesce(sum(cache_creation_tokens), 0) AS cache_write, coalesce(sum(cache_read_tokens), 0) AS cache_read,
    approx_percentile(CASE WHEN event_name = 'claude_code.api_request'
      THEN coalesce(input_tokens, 0) + coalesce(cache_read_tokens, 0) + coalesce(cache_creation_tokens, 0) END, 0.5) AS p50_context,
    count_if(event_name = 'claude_code.tool_result' AND success = false) AS tool_failures
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  GROUP BY session_id
  HAVING sum(cost_usd) > 0
),
top AS (SELECT s.*, count(*) OVER () AS n_sessions, sum(cost) OVER () AS total_cost FROM s ORDER BY cost DESC LIMIT 50),
-- The link opens the whole session: bounds read up to 7 days either side of the range.
bounds AS (
  SELECT session_id, min(event_ts) AS start_ts, max(event_ts) AS end_ts
  FROM otel_agent.session_events
  WHERE event_date BETWEEN date_format(date_add('day', -7, date_parse($__rawTimeFrom('yyyy-MM-dd'), '%Y-%m-%d')), '%Y-%m-%d')
                       AND date_format(date_add('day', 7, date_parse($__rawTimeTo('yyyy-MM-dd'), '%Y-%m-%d')), '%Y-%m-%d')
    AND session_id IN (SELECT session_id FROM top)
  GROUP BY session_id
),
-- The session's latest event anywhere in the store from the range start on, with no upper
-- bound, so a session that resumed after the range (or after the bounds padding) shows it.
latest AS (
  SELECT session_id, max(event_ts) AS latest_ts
  FROM otel_agent.session_events
  WHERE event_date >= $__rawTimeFrom('yyyy-MM-dd')
    AND session_id IN (SELECT session_id FROM top)
  GROUP BY session_id
)
SELECT t.session_id, source, persona, regexp_replace(coalesce(repository, ''), '^[^/]+/', '') AS repository,
  -- The session's latest stored event (from the latest CTE, not clipped to the range), and how
  -- long ago that was. The store lags real time (shipper every 3 h, Parquet conversion daily),
  -- so a small hours_since_last means recent, not certainly still running.
  l.latest_ts AS last_interaction,
  round(date_diff('second', l.latest_ts, CAST(current_timestamp AS timestamp)) / 3600.0, 1) AS hours_since_last,
  round(date_diff('millisecond', first_ts, last_ts) / 3600000.0, 1) AS hours,
  round(cost, 2) AS cost,
  CASE WHEN n_sessions >= 20 THEN round(100 * cost / total_cost, 1) END AS share_pct,
  round(cost / nullif(prompts, 0), 2) AS cost_per_prompt,
  prompts, model_turns, subagent_runs,
  round(100 * coalesce(subagent_cost, 0) / cost, 0) AS subagent_cost_pct,
  round(100 * coalesce(opus_cost, 0) / cost, 0) AS opus_cost_pct,
  compactions,
  round(compactions / nullif(date_diff('millisecond', first_ts, last_ts) / 3600000.0, 0), 1) AS compactions_per_hour,
  p50_context,
  round(100.0 * cache_write / nullif(cache_write + cache_read, 0), 1) AS cache_write_pct,
  tool_failures,
  to_unixtime(b.start_ts) * 1000 - 60000 AS from_ms,
  to_unixtime(b.end_ts) * 1000 + 60000 AS to_ms
FROM top t JOIN bounds b ON b.session_id = t.session_id
JOIN latest l ON l.session_id = t.session_id
ORDER BY cost DESC
