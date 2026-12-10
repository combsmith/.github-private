-- otel/grafana/sql/subagents-skills-hooks.sql: subagents, skills, hooks, compactions and MCP connections per day.
-- Dashboard query (#2714). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Costs are list-price estimates.
SELECT
  date_parse(event_date, '%Y-%m-%d') AS time,
  CASE event_name
    WHEN 'claude_code.subagent_completed' THEN 'subagents'
    WHEN 'claude_code.skill_activated' THEN 'skills'
    WHEN 'claude_code.hook_execution_complete' THEN 'hooks'
    WHEN 'claude_code.compaction' THEN 'compactions'
    WHEN 'claude_code.mcp_server_connection' THEN 'MCP connections'
  END AS kind,
  count(*) AS events
FROM otel_agent.session_events
WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
  AND $__timeFilter(event_ts)
  AND raw_source IN (${source:singlequote})
  AND coalesce(persona, 'desk') IN (${persona:singlequote})
  AND event_name IN ('claude_code.subagent_completed', 'claude_code.skill_activated',
                     'claude_code.hook_execution_complete', 'claude_code.compaction',
                     'claude_code.mcp_server_connection')
GROUP BY 1, 2
ORDER BY 1, 2
