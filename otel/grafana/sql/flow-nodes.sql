-- otel/grafana/sql/flow-nodes.sql: interaction-flow nodes: tools by calls, plus the prompt start node.
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
WITH ev AS (
  SELECT session_id, event_sequence,
    CASE WHEN event_name = 'claude_code.user_prompt' THEN 'prompt'
         WHEN (tool_name = 'mcp_tool' OR starts_with(tool_name, 'mcp__')) THEN 'MCP' ELSE tool_name END AS step
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name IN ('claude_code.user_prompt', 'claude_code.tool_result')
)
SELECT step AS id, step AS title, count(*) AS mainstat
FROM ev
GROUP BY 1, 2
HAVING count(*) >= 5
ORDER BY 3 DESC
LIMIT 20
