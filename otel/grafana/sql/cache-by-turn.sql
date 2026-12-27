-- otel/grafana/sql/cache-by-turn.sql: prompt-cache hit ratio by the request's turn in its
-- session's main thread. Turn 1 has nothing cached yet, so it writes; a low ratio later on means
-- the prefix changed or the cache expired. Main thread only: the events carry the subagent
-- type but no invocation ID, so two subagents of one type in a session can't be told apart.
-- Dashboard query (#2703, prompt cache). ${source} and ${persona} are dashboard variables; the
-- time range prunes partitions on event_date. Token counts per API request from session_events.
-- hit_ratio = cache read / (input + cache read + cache write): the share of the prompt served
-- from cache. reuse = cache read / cache write: how many times each written token was read back.
WITH n AS (
  SELECT event_ts,
    row_number() OVER (PARTITION BY session_id ORDER BY time_unix_nano, event_sequence) AS turn,
    coalesce(input_tokens, 0) AS inp, coalesce(cache_read_tokens, 0) AS rd, coalesce(cache_creation_tokens, 0) AS wr
  FROM otel_agent.session_events
  -- Read from 7 days before the range, so a session that started earlier keeps its real turn
  -- numbers; the range filter applies after numbering.
  WHERE event_date BETWEEN date_format(date_add('day', -7, date_parse($__rawTimeFrom('yyyy-MM-dd'), '%Y-%m-%d')), '%Y-%m-%d')
                       AND $__rawTimeTo('yyyy-MM-dd')
    AND raw_source IN (${source:singlequote})
    AND coalesce(persona, 'desk') IN (${persona:singlequote})
    AND event_name = 'claude_code.api_request'
    AND agent_name IS NULL
),
b AS (
  SELECT CASE WHEN turn = 1 THEN 1 WHEN turn = 2 THEN 2 WHEN turn <= 5 THEN 3 WHEN turn <= 10 THEN 4
              WHEN turn <= 20 THEN 5 WHEN turn <= 50 THEN 6 ELSE 7 END AS k, inp, rd, wr
  FROM n
  WHERE $__timeFilter(event_ts)
)
SELECT
  element_at(ARRAY['1', '2', '3-5', '6-10', '11-20', '21-50', '51+'], k) AS turn,
  count(*) AS requests,
  round(100.0 * sum(rd) / nullif(sum(inp + rd + wr), 0), 1) AS hit_ratio,
  round(100.0 * sum(wr) / nullif(sum(inp + rd + wr), 0), 1) AS write_share
FROM b
GROUP BY k
ORDER BY k
