-- otel/grafana/sql/session-state.sql: one session's steps as intervals over time, for the state timeline.
-- Dashboard query (#2714). ${session} is the dashboard's session variable; reads the dashboard
-- range, to the event (the session table's link fits it to the session, a prompt link to the prompt;
-- ${prompt} keeps only that prompt's events). Costs are list-price estimates.
-- A tool result or API request is logged when it completes, so a step runs from
-- event_ts - duration_ms to event_ts; a prompt is a one-second marker. The state timeline
-- shows each value until the next row, so each start emits its step and each end emits
-- 'idle' only when no other step is still running; otherwise it restores the most recently
-- started step that is still running.
WITH raw AS (
  SELECT event_sequence AS seq,
    CASE WHEN event_name = 'claude_code.api_request' THEN 'model'
         WHEN event_name = 'claude_code.user_prompt' THEN 'prompt'
         WHEN (tool_name = 'mcp_tool' OR starts_with(tool_name, 'mcp__')) THEN 'MCP'
         ELSE coalesce(tool_name, regexp_replace(event_name, '^claude_code\.', '')) END AS step,
    CASE WHEN event_name = 'claude_code.user_prompt' THEN event_ts
         ELSE event_ts - greatest(coalesce(duration_ms, 0), 1) * INTERVAL '0.001' SECOND END AS start_ts,
    CASE WHEN event_name = 'claude_code.user_prompt' THEN event_ts + INTERVAL '1' SECOND
         ELSE event_ts END AS end_ts
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND session_id = ${session:sqlstring}
    AND (${prompt:sqlstring} = 'all' OR prompt_id = ${prompt:sqlstring})
    AND event_name IN ('claude_code.user_prompt', 'claude_code.api_request', 'claude_code.tool_result')
),
-- keep every step that overlaps the window (a step is logged when it ends), clipped to it;
-- a step that only touches the window edge is left out, and resuming orders by the real start
win AS (
  SELECT CAST(from_unixtime(${__from} / 1000e0) AS timestamp) AS w0,
         CAST(from_unixtime(${__to} / 1000e0) AS timestamp) AS w1
),
iv AS (
  SELECT seq, step, start_ts AS orig_start, greatest(start_ts, w0) AS start_ts, least(end_ts, w1) AS end_ts
  FROM raw CROSS JOIN win
  WHERE end_ts > w0 AND start_ts < w1
),
edges AS (
  SELECT start_ts AS t, 1 AS delta, step, seq, orig_start FROM iv
  UNION ALL
  SELECT end_ts AS t, -1 AS delta, 'idle' AS step, seq, orig_start FROM iv
),
counted AS (
  -- at one instant, ends sort before starts, so back-to-back steps do not overlap; starts
  -- clipped to the window edge sort by their real start, so the latest-started step shows
  SELECT t, delta, step, seq, orig_start,
         sum(delta) OVER (ORDER BY t, delta, orig_start, seq ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS running
  FROM edges
),
resumed AS (
  SELECT c.t, c.seq, max_by(i.step, ROW(i.orig_start, i.seq)) AS step
  FROM counted c JOIN iv i ON i.start_ts <= c.t AND i.end_ts > c.t
  WHERE c.delta = -1 AND c.running > 0
  GROUP BY c.t, c.seq
)
SELECT c.t AS time,
  CASE WHEN c.delta = 1 THEN c.step
       WHEN c.running = 0 THEN 'idle'
       ELSE coalesce(r.step, 'idle') END AS step
FROM counted c LEFT JOIN resumed r ON r.t = c.t AND r.seq = c.seq AND c.delta = -1
ORDER BY c.t, c.delta, c.orig_start, c.seq
