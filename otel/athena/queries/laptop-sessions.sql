-- otel/athena/queries/laptop-sessions.sql: what laptop (desk) sessions and the
-- subagents they fan out to cost, for the weekly report's "Laptop sessions"
-- section and its detection (#3043, part of #2882). Read by
-- scripts/otel/laptop_sessions.py. Every column is defined in
-- otel/athena/README.md ("Laptop sessions").
--
-- One row per 7-day week, session and agent type, over the 35 newest settled
-- event dates (today - 42 .. today - 8). weeks_ago 0 is the newest settled week;
-- 0 and 1 together are the report's window, and 1 to 4 are the 4-week baseline.
--
-- The report is a public issue, so no laptop identity leaves this query: the
-- session is the start of a SHA-256 of its ID, and persona (desk:<repository>),
-- repository and every other attribute are left out. Keep it that way.
--
-- agent_type is main where the request has no agent name, as in
-- otel/grafana/sql/desk-cost-by-agent.sql. Costs are list-price estimates.
WITH e AS (
  SELECT
    CASE
      WHEN event_date >= CAST(current_date - INTERVAL '14' DAY AS varchar) THEN 0
      WHEN event_date >= CAST(current_date - INTERVAL '21' DAY AS varchar) THEN 1
      WHEN event_date >= CAST(current_date - INTERVAL '28' DAY AS varchar) THEN 2
      WHEN event_date >= CAST(current_date - INTERVAL '35' DAY AS varchar) THEN 3
      ELSE 4
    END AS weeks_ago,
    substr(lower(to_hex(sha256(to_utf8(session_id)))), 1, 10) AS session_hash,
    coalesce(agent_name, 'main') AS agent_type,
    event_date,
    cost_usd
  FROM otel_agent.session_events
  WHERE event_date >= CAST(current_date - INTERVAL '42' DAY AS varchar)
    AND event_date <= CAST(current_date - INTERVAL '8' DAY AS varchar)
    AND raw_source = 'laptop'
    AND event_name = 'claude_code.api_request'
    AND session_id IS NOT NULL
)
SELECT
  weeks_ago,
  session_hash,
  agent_type,
  min(event_date) AS first_day,
  count(*) AS requests,
  round(coalesce(sum(cost_usd), 0), 4) AS cost_usd
FROM e
GROUP BY weeks_ago, session_hash, agent_type
ORDER BY 1, 6 DESC, 2, 3
