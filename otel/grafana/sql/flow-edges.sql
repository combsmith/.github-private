-- otel/grafana/sql/flow-edges.sql: interaction-flow edges: which step follows which inside a session (top 40).
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
WITH ev AS (
  SELECT session_id, event_ts, event_sequence,
    CASE WHEN event_name = 'claude_code.user_prompt' THEN 'prompt'
         WHEN (tool_name = 'mcp_tool' OR starts_with(tool_name, 'mcp__')) THEN 'MCP' ELSE tool_name END AS step
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name IN ('claude_code.user_prompt', 'claude_code.tool_result')
),
pairs AS (
  SELECT step AS target,
         lag(step) OVER (PARTITION BY session_id ORDER BY event_ts, event_sequence) AS source
  FROM ev
)
SELECT source || '>' || target AS id, source, target, count(*) AS mainstat
FROM pairs
WHERE source IS NOT NULL
  AND source <> target  -- a repeat (Bash after Bash) is the node's own count
GROUP BY 1, 2, 3
HAVING count(*) >= 5
ORDER BY 4 DESC
LIMIT 40
