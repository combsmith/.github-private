-- otel/athena/convert/metrics.sql: raw OTLP metrics -> metrics Parquet
-- (#2710, ADR-0019 decision 10).
--
-- Same contract as convert/session_events.sql: run by scripts/otel-parquet.sh
-- after the window's partitions are dropped and deleted. It fills in
-- ${START_DATE}, ${END_DATE}, ${RAW_START} and ${RAW_END}. One row per sum or
-- gauge data point. Claude Code emits no histograms, and they are not read.
INSERT INTO otel_agent.metrics (
  source, raw_source, service_version, persona, ring, repository, workflow,
  run_id, run_attempt, pr_number, issue_number,
  session_id, metric_name, unit, metric_type, aggregation_temporality, is_monotonic,
  model, attr_type, skill_name,
  start_time_unix_nano, time_unix_nano, point_ts, point_value,
  attributes, raw_dt, event_date
)
WITH lines AS (
  SELECT r.source AS raw_source, r.dt AS raw_dt, try(json_parse(r.line)) AS doc
  FROM otel_agent.raw_otlp r
  WHERE r.dt BETWEEN '${RAW_START}' AND '${RAW_END}'
),
points AS (
  SELECT l.raw_source, l.raw_dt, rm, m, dp
  FROM lines l
  CROSS JOIN UNNEST(try_cast(json_extract(l.doc, '$.resourceMetrics') AS array(json))) AS t1 (rm)
  CROSS JOIN UNNEST(try_cast(json_extract(rm, '$.scopeMetrics') AS array(json))) AS t2 (sm)
  CROSS JOIN UNNEST(try_cast(json_extract(sm, '$.metrics') AS array(json))) AS t3 (m)
  CROSS JOIN UNNEST(try_cast(coalesce(json_extract(m, '$.sum.dataPoints'),
                                      json_extract(m, '$.gauge.dataPoints')) AS array(json))) AS t4 (dp)
),
parsed AS (
  SELECT
    raw_source,
    raw_dt,
    try(transform_values(multimap_from_entries(transform(
      filter(try_cast(json_extract(rm, '$.resource.attributes') AS array(json)),
             a -> json_extract_scalar(a, '$.key') IS NOT NULL),
      a -> ROW(json_extract_scalar(a, '$.key'), coalesce(
        json_extract_scalar(a, '$.value.stringValue'), json_extract_scalar(a, '$.value.intValue'),
        json_extract_scalar(a, '$.value.doubleValue'), json_extract_scalar(a, '$.value.boolValue')))
    )), (k, v) -> element_at(v, 1))) AS res,
    try(transform_values(multimap_from_entries(transform(
      filter(try_cast(json_extract(dp, '$.attributes') AS array(json)),
             a -> json_extract_scalar(a, '$.key') IS NOT NULL),
      a -> ROW(json_extract_scalar(a, '$.key'), coalesce(
        json_extract_scalar(a, '$.value.stringValue'), json_extract_scalar(a, '$.value.intValue'),
        json_extract_scalar(a, '$.value.doubleValue'), json_extract_scalar(a, '$.value.boolValue')))
    )), (k, v) -> element_at(v, 1))) AS att,
    json_extract_scalar(m, '$.name') AS metric_name,
    json_extract_scalar(m, '$.unit') AS unit,
    CASE
      WHEN json_extract(m, '$.sum') IS NOT NULL THEN 'sum'
      WHEN json_extract(m, '$.gauge') IS NOT NULL THEN 'gauge'
    END AS metric_type,
    -- OTLP/JSON may write the enum as its number or its name
    CASE json_extract_scalar(m, '$.sum.aggregationTemporality')
      WHEN '1' THEN 'delta'
      WHEN 'AGGREGATION_TEMPORALITY_DELTA' THEN 'delta'
      WHEN '2' THEN 'cumulative'
      WHEN 'AGGREGATION_TEMPORALITY_CUMULATIVE' THEN 'cumulative'
    END AS temporality,
    try_cast(json_extract_scalar(m, '$.sum.isMonotonic') AS boolean) AS monotonic,
    nullif(try_cast(json_extract_scalar(dp, '$.startTimeUnixNano') AS bigint), 0) AS start_ns,
    nullif(try_cast(json_extract_scalar(dp, '$.timeUnixNano') AS bigint), 0) AS ns,
    coalesce(try_cast(json_extract_scalar(dp, '$.asDouble') AS double),
             try_cast(json_extract_scalar(dp, '$.asInt') AS double)) AS val
  FROM points
),
rows_out AS (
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
    element_at(att, 'session.id') AS session_id,
    metric_name AS metric_name,
    unit AS unit,
    metric_type AS metric_type,
    temporality AS aggregation_temporality,
    monotonic AS is_monotonic,
    element_at(att, 'model') AS model,
    element_at(att, 'type') AS attr_type,
    coalesce(element_at(att, 'skill.name'), element_at(att, 'skill_name')) AS skill_name,
    start_ns AS start_time_unix_nano,
    ns AS time_unix_nano,
    CAST(from_unixtime_nanos(ns) AS timestamp(3)) AS point_ts,
    val AS point_value,
    att AS attributes,
    raw_dt AS raw_dt,
    coalesce(CAST(CAST(from_unixtime_nanos(ns) AS date) AS varchar), raw_dt) AS event_date
  FROM parsed
)
SELECT
  o.source, o.raw_source, o.service_version, o.persona, o.ring, o.repository, o.workflow,
  o.run_id, o.run_attempt, o.pr_number, o.issue_number,
  o.session_id, o.metric_name, o.unit, o.metric_type, o.aggregation_temporality, o.is_monotonic,
  o.model, o.attr_type, o.skill_name,
  o.start_time_unix_nano, o.time_unix_nano, o.point_ts, o.point_value,
  o.attributes, o.raw_dt, o.event_date
FROM rows_out o
WHERE o.event_date BETWEEN '${START_DATE}' AND '${END_DATE}'
