-- otel/athena/convert/session_events.sql: raw OTLP logs -> session_events
-- Parquet (#2710, ADR-0019 decision 10).
--
-- Run by scripts/otel-parquet.sh once a day, after it has dropped and deleted
-- the event-date partitions in the window, so each run replaces those
-- partitions instead of appending to them (idempotent). Placeholders, filled in
-- by the script:
--   ${START_DATE} .. ${END_DATE}   event dates to write (partitions)
--   ${RAW_START} .. ${RAW_END}     raw upload dates to read: one day before the
--                                  first event date to the late-data allowance
--                                  after the last
--
-- Everything is parsed defensively: a line that is not JSON, a missing
-- field or a value of the wrong type becomes NULL. It never fails the
-- insert. Attributes are read with element_at, which yields NULL for a missing
-- key, where m['k'] would fail.
INSERT INTO otel_agent.session_events (
  source, raw_source, service_version, persona, ring, repository, workflow,
  run_id, run_attempt, pr_number, issue_number,
  session_id, prompt_id, event_name, event_sequence, time_unix_nano, event_ts,
  skill_name, agent_name, tool_name, mcp_server_name, mcp_tool_name, model,
  decision, success, duration_ms, cost_usd,
  input_tokens, output_tokens, cache_read_tokens, cache_creation_tokens,
  attributes, raw_dt,
  cache_creation_5m_tokens, cache_creation_1h_tokens, ttft_ms,
  query_source, effort, speed, request_status, event_date
)
WITH lines AS (
  SELECT r.source AS raw_source, r.dt AS raw_dt, try(json_parse(r.line)) AS doc
  FROM otel_agent.raw_otlp r
  WHERE r.dt BETWEEN '${RAW_START}' AND '${RAW_END}'
),
records AS (
  SELECT l.raw_source, l.raw_dt, rl, lr
  FROM lines l
  CROSS JOIN UNNEST(try_cast(json_extract(l.doc, '$.resourceLogs') AS array(json))) AS t1 (rl)
  CROSS JOIN UNNEST(try_cast(json_extract(rl, '$.scopeLogs') AS array(json))) AS t2 (sl)
  CROSS JOIN UNNEST(try_cast(json_extract(sl, '$.logRecords') AS array(json))) AS t3 (lr)
),
parsed AS (
  SELECT
    raw_source,
    raw_dt,
    -- OTLP attributes [{key, value: {stringValue|intValue|doubleValue|boolValue}}]
    -- as map(varchar, varchar)
    try(transform_values(multimap_from_entries(transform(
      filter(try_cast(json_extract(rl, '$.resource.attributes') AS array(json)),
             a -> json_extract_scalar(a, '$.key') IS NOT NULL),
      a -> ROW(json_extract_scalar(a, '$.key'), coalesce(
        json_extract_scalar(a, '$.value.stringValue'), json_extract_scalar(a, '$.value.intValue'),
        json_extract_scalar(a, '$.value.doubleValue'), json_extract_scalar(a, '$.value.boolValue')))
    )), (k, v) -> element_at(v, 1))) AS res,
    try(transform_values(multimap_from_entries(transform(
      filter(try_cast(json_extract(lr, '$.attributes') AS array(json)),
             a -> json_extract_scalar(a, '$.key') IS NOT NULL),
      a -> ROW(json_extract_scalar(a, '$.key'), coalesce(
        json_extract_scalar(a, '$.value.stringValue'), json_extract_scalar(a, '$.value.intValue'),
        json_extract_scalar(a, '$.value.doubleValue'), json_extract_scalar(a, '$.value.boolValue')))
    )), (k, v) -> element_at(v, 1))) AS att,
    nullif(json_extract_scalar(lr, '$.body.stringValue'), '') AS body,
    nullif(json_extract_scalar(lr, '$.eventName'), '') AS record_event_name,
    coalesce(
      nullif(try_cast(json_extract_scalar(lr, '$.timeUnixNano') AS bigint), 0),
      nullif(try_cast(json_extract_scalar(lr, '$.observedTimeUnixNano') AS bigint), 0)
    ) AS ns
  FROM records
),
timed AS (
  SELECT
    p.*,
    coalesce(element_at(att, 'event.name'), record_event_name, body) AS ev,
    coalesce(
      CAST(from_unixtime_nanos(ns) AS timestamp(3)),
      CAST(try(from_iso8601_timestamp(element_at(att, 'event.timestamp'))) AS timestamp(3))
    ) AS ts
  FROM parsed p
  WHERE element_at(att, 'event.name') IS DISTINCT FROM 'dev_lead.run_outcome'
),
events AS (
  SELECT
    element_at(res, 'source') AS source,
    raw_source AS raw_source,
    element_at(res, 'service.version') AS service_version,
    element_at(res, 'persona') AS persona,
    element_at(res, 'ring') AS ring,
    element_at(res, 'github.repository') AS repository,
    element_at(res, 'github.workflow') AS workflow,
    try_cast(element_at(res, 'github.run_id') AS bigint) AS run_id,
    try_cast(element_at(res, 'github.run_attempt') AS integer) AS run_attempt,
    try_cast(element_at(res, 'github.pr_number') AS bigint) AS pr_number,
    try_cast(element_at(res, 'github.issue_number') AS bigint) AS issue_number,
    coalesce(element_at(att, 'session.id'), element_at(res, 'session.id')) AS session_id,
    element_at(att, 'prompt.id') AS prompt_id,
    CASE WHEN starts_with(ev, 'claude_code.') THEN ev ELSE concat('claude_code.', ev) END AS event_name,
    try_cast(try_cast(element_at(att, 'event.sequence') AS double) AS bigint) AS event_sequence,
    coalesce(ns, CAST(to_unixtime(ts) * 1000000000 AS bigint)) AS time_unix_nano,
    ts AS event_ts,
    coalesce(element_at(att, 'skill.name'), element_at(att, 'skill_name')) AS skill_name,
    coalesce(element_at(att, 'agent.name'), element_at(att, 'agent_name')) AS agent_name,
    element_at(att, 'tool_name') AS tool_name,
    coalesce(element_at(att, 'mcp_server.name'), element_at(att, 'mcp_server_name')) AS mcp_server_name,
    coalesce(element_at(att, 'mcp_tool.name'), element_at(att, 'mcp_tool_name')) AS mcp_tool_name,
    element_at(att, 'model') AS model,
    element_at(att, 'decision') AS decision,
    try_cast(element_at(att, 'success') AS boolean) AS success,
    try_cast(try_cast(element_at(att, 'duration_ms') AS double) AS bigint) AS duration_ms,
    try_cast(element_at(att, 'cost_usd') AS double) AS cost_usd,
    try_cast(try_cast(element_at(att, 'input_tokens') AS double) AS bigint) AS input_tokens,
    try_cast(try_cast(element_at(att, 'output_tokens') AS double) AS bigint) AS output_tokens,
    try_cast(try_cast(element_at(att, 'cache_read_tokens') AS double) AS bigint) AS cache_read_tokens,
    try_cast(try_cast(element_at(att, 'cache_creation_tokens') AS double) AS bigint) AS cache_creation_tokens,
    -- the task tier (#3044) is a resource attribute with no column of its own
    CASE WHEN element_at(res, 'tier') IS NULL THEN att
      ELSE map_concat(coalesce(att, CAST(MAP() AS map(varchar, varchar))), MAP(ARRAY['tier'], ARRAY[element_at(res, 'tier')])) END AS attributes,
    raw_dt AS raw_dt,
    try_cast(try_cast(element_at(att, 'cache_creation_5m_tokens') AS double) AS bigint) AS cache_creation_5m_tokens,
    try_cast(try_cast(element_at(att, 'cache_creation_1h_tokens') AS double) AS bigint) AS cache_creation_1h_tokens,
    try_cast(try_cast(element_at(att, 'ttft_ms') AS double) AS bigint) AS ttft_ms,
    element_at(att, 'query_source') AS query_source,
    element_at(att, 'effort') AS effort,
    element_at(att, 'speed') AS speed,
    element_at(att, 'request_status') AS request_status,
    coalesce(CAST(CAST(ts AS date) AS varchar), raw_dt) AS event_date
  FROM timed
)
SELECT
  e.source, e.raw_source, e.service_version, e.persona, e.ring, e.repository, e.workflow,
  e.run_id, e.run_attempt, e.pr_number, e.issue_number,
  e.session_id, e.prompt_id, e.event_name, e.event_sequence, e.time_unix_nano, e.event_ts,
  e.skill_name, e.agent_name, e.tool_name, e.mcp_server_name, e.mcp_tool_name, e.model,
  e.decision, e.success, e.duration_ms, e.cost_usd,
  e.input_tokens, e.output_tokens, e.cache_read_tokens, e.cache_creation_tokens,
  e.attributes, e.raw_dt,
  e.cache_creation_5m_tokens, e.cache_creation_1h_tokens, e.ttft_ms,
  e.query_source, e.effort, e.speed, e.request_status, e.event_date
FROM events e
WHERE e.event_date BETWEEN '${START_DATE}' AND '${END_DATE}'
