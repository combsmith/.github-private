-- otel/grafana/sql/tool-calls-day.sql: tool calls per day by tool (top tools; the rest as other).
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
WITH t AS (
  SELECT event_date,
    CASE WHEN tool_name IN ('Bash', 'Read', 'Edit', 'Write', 'Grep', 'Glob', 'Agent', 'WebFetch', 'WebSearch', 'ToolSearch')
         THEN tool_name WHEN (tool_name = 'mcp_tool' OR starts_with(tool_name, 'mcp__')) THEN 'MCP' ELSE 'other' END AS tool
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name = 'claude_code.tool_result'
)
SELECT date_parse(event_date, '%Y-%m-%d') AS time, tool, count(*) AS calls
FROM t GROUP BY 1, 2 ORDER BY 1, 2
