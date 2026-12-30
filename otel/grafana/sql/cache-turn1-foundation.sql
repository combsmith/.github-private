-- otel/grafana/sql/cache-turn1-foundation.sql: what a session's first main-thread request read
-- from the prompt cache and what it wrote, by persona, ring, repository, Claude Code version and
-- model. On turn 1 only another session can have written what is read, so read_p50 is the
-- foundation prefix sessions share (#3038, docs/prompt-foundation-prefix.md).
-- Dashboard query (#2703, prompt cache). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Token counts per API request from session_events.
-- Main thread only, numbered as in cache-by-turn.sql. Compare rings on the same version and
-- model: each has its own cache. The medians are empty for a group of fewer than 20 sessions.
WITH n AS (
  SELECT event_ts, coalesce(persona, 'desk') AS persona, coalesce(ring, '(none)') AS ring,
    coalesce(repository, '(none)') AS repository, coalesce(service_version, '(none)') AS claude_code_version,
    coalesce(model, '(none)') AS model,
    row_number() OVER (PARTITION BY session_id ORDER BY time_unix_nano, event_sequence) AS turn,
    coalesce(cache_read_tokens, 0) AS rd, coalesce(cache_creation_tokens, 0) AS wr
  FROM otel_agent.session_events
  -- Read from 7 days before the range, so a session that started earlier keeps its real turn
  -- numbers; the range filter applies after numbering.
  WHERE event_date BETWEEN date_format(date_add('day', -7, date_parse($__rawTimeFrom('yyyy-MM-dd'), '%Y-%m-%d')), '%Y-%m-%d')
                       AND $__rawTimeTo('yyyy-MM-dd')
    AND raw_source IN (${source:singlequote})
    AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name = 'claude_code.api_request'
    AND agent_name IS NULL
)
SELECT persona, ring, repository, claude_code_version, model,
  count(*) AS sessions,
  CASE WHEN count(*) >= 20 THEN approx_percentile(rd, 0.5) END AS read_p50,
  CASE WHEN count(*) >= 20 THEN approx_percentile(wr, 0.5) END AS write_p50,
  round(100.0 * sum(rd) / nullif(sum(rd + wr), 0), 1) AS read_share,
  sum(rd) AS read_tokens,
  sum(wr) AS write_tokens
FROM n
WHERE turn = 1 AND $__timeFilter(event_ts)
GROUP BY 1, 2, 3, 4, 5
ORDER BY sum(wr) DESC
LIMIT 100
