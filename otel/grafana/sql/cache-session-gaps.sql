-- otel/grafana/sql/cache-session-gaps.sql: sessions by the time since the same persona's previous
-- session started: under 5 minutes, 5 to 60, or over 60. The prefix sessions share (tools and
-- system prompt) stays cached between them only while the gap is inside the cache lifetime (#3040,
-- docs/prompt-cache-ttl.md).
-- Dashboard query (#2703, prompt cache). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. A session starts at its first API request. Reads go
-- back 7 days before the range; a persona's session with none before it there counts as over 60.
WITH s AS (
  SELECT session_id, coalesce(persona, 'desk') AS persona, min(event_ts) AS first_ts, min(time_unix_nano) AS first_ns
  FROM otel_agent.session_events
  WHERE event_date BETWEEN date_format(date_add('day', -7, date_parse($__rawTimeFrom('yyyy-MM-dd'), '%Y-%m-%d')), '%Y-%m-%d')
                       AND $__rawTimeTo('yyyy-MM-dd')
    AND raw_source IN (${source:singlequote})
    AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name = 'claude_code.api_request'
  GROUP BY session_id, coalesce(persona, 'desk')
),
g AS (
  SELECT persona, first_ts,
    (first_ns - lag(first_ns) OVER (PARTITION BY persona ORDER BY first_ns, session_id)) / 1e9 AS gap_s
  FROM s
)
SELECT persona,
  count_if(gap_s < 300) AS under_5m,
  count_if(gap_s >= 300 AND gap_s <= 3600) AS from_5_to_60m,
  count_if(gap_s IS NULL OR gap_s > 3600) AS over_60m
FROM g
WHERE $__timeFilter(first_ts)
GROUP BY persona
ORDER BY count(*) DESC, persona
