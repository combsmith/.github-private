-- otel/grafana/sql/session-interarrival.sql: sessions by how long after the persona's previous
-- session they started: under 5 minutes, 5 to 60 minutes, or over 60 minutes.
-- Dashboard query (#3040, prompt cache). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Start to start, any repository: a persona's
-- sessions share their cached prefix (tools and system prompt). A 5-minute TTL keeps it warm in
-- the first group; only a 1-hour TTL does in the second; neither does in the third.
WITH starts AS (
  SELECT session_id, max(coalesce(persona, 'desk')) AS persona, min(event_ts) AS start_ts
  FROM otel_agent.session_events
  -- Read from 7 days before the range, for the session before the first one in range and for
  -- the real start of one that began earlier. A session starts at its first API request.
  WHERE event_date BETWEEN date_format(date_add('day', -7, date_parse($__rawTimeFrom('yyyy-MM-dd'), '%Y-%m-%d')), '%Y-%m-%d')
                       AND $__rawTimeTo('yyyy-MM-dd')
    AND raw_source IN (${source:singlequote})
    AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name = 'claude_code.api_request'
  GROUP BY session_id
),
g AS (
  SELECT persona, start_ts AS event_ts,
    date_diff('millisecond', lag(start_ts) OVER (PARTITION BY persona ORDER BY start_ts), start_ts) / 60000.0 AS gap_min
  FROM starts
)
SELECT persona,
  count_if(gap_min < 5) AS under_5m,
  count_if(gap_min >= 5 AND gap_min <= 60) AS from_5_to_60m,
  -- no earlier session in the 7 days read is over 60 minutes too
  count_if(coalesce(gap_min, 61) > 60) AS over_60m
FROM g
WHERE $__timeFilter(event_ts)
GROUP BY persona
ORDER BY count(*) DESC
