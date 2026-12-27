-- otel/grafana/sql/cache-hit-ratio-day.sql: prompt-cache hit ratio per day, by persona.
-- Dashboard query (#2703, prompt cache). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Token counts per API request from session_events.
-- hit_ratio = cache read / (input + cache read + cache write): the share of the prompt served
-- from cache. reuse = cache read / cache write: how many times each written token was read back.
SELECT
  date_parse(event_date, '%Y-%m-%d') AS time,
  coalesce(persona, 'desk') AS persona,
  round(100.0 * sum(coalesce(cache_read_tokens, 0))
    / nullif(sum(coalesce(input_tokens, 0) + coalesce(cache_read_tokens, 0) + coalesce(cache_creation_tokens, 0)), 0), 1) AS hit_ratio
  FROM otel_agent.session_events
  WHERE event_date BETWEEN $__rawTimeFrom('yyyy-MM-dd') AND $__rawTimeTo('yyyy-MM-dd')
    AND $__timeFilter(event_ts)
    AND raw_source IN (${source:singlequote})
    AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name = 'claude_code.api_request'
GROUP BY 1, 2
ORDER BY 1, 2
