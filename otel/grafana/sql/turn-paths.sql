-- otel/grafana/sql/turn-paths.sql: Sankey of turn paths: the first four distinct steps after each prompt (repeats collapsed).
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
-- A tool result without prompt.id (missing, or removed by the collector's pattern check) has no
-- prompt to belong to, so it is left out rather than merged with other prompts' steps.
WITH ev AS (
  SELECT session_id, prompt_id, time_unix_nano, event_sequence,
    CASE WHEN (tool_name = 'mcp_tool' OR starts_with(tool_name, 'mcp__')) THEN 'MCP' ELSE tool_name END AS step
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name = 'claude_code.tool_result'
    AND prompt_id IS NOT NULL
),
dedup AS (
  SELECT session_id, prompt_id, time_unix_nano, event_sequence, step
  FROM (SELECT *, lag(step) OVER (PARTITION BY session_id, prompt_id ORDER BY time_unix_nano, event_sequence) AS prev FROM ev)
  WHERE prev IS NULL OR prev <> step
),
ranked AS (
  SELECT session_id, prompt_id, step,
         row_number() OVER (PARTITION BY session_id, prompt_id ORDER BY time_unix_nano, event_sequence) AS n
  FROM dedup
),
paths AS (
  SELECT
    max(CASE WHEN n = 1 THEN '1 ' || step END) AS step_1,
    coalesce(max(CASE WHEN n = 2 THEN '2 ' || step END), '2 (no other tool)') AS step_2,
    coalesce(max(CASE WHEN n = 3 THEN '3 ' || step END), '3 (no other tool)') AS step_3,
    coalesce(max(CASE WHEN n = 4 THEN '4 ' || step END), '4 (no other tool)') AS step_4
  FROM ranked
  GROUP BY session_id, prompt_id
)
SELECT step_1, step_2, step_3, step_4, count(*) AS turns
FROM paths
GROUP BY 1, 2, 3, 4
HAVING count(*) >= 3
ORDER BY 5 DESC
LIMIT 40
