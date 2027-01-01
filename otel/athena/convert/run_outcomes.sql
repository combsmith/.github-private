-- otel/athena/convert/run_outcomes.sql: raw OTLP logs -> run_outcomes Parquet
-- (#2710, story #2709, ADR-0019 decision 10).
--
-- Same contract as convert/session_events.sql. It keeps only the log records
-- with event.name = 'dev_lead.run_outcome' (scripts/lib/dev-lead-outcome.sh).
-- The run's identity (run_id, run_attempt, repository, PR or issue number)
-- comes from the resource attributes, the same as the session telemetry. The
-- outcome fields come from the record attributes. A field the job could not
-- know was left out of the record and reads NULL here.
INSERT INTO otel_agent.run_outcomes (
  source, raw_source, service_version, persona, ring, repository, workflow,
  run_id, run_attempt, pr_number, issue_number,
  conclusion, hold_applied, engines_used, fallback, fallback_reason,
  time_unix_nano, event_ts, raw_dt,
  intent, cc_blocks, cc_verdict, rate_limit_source,
  termination, stage_tier, stage_budget_sec, stage_elapsed_sec, event_date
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
    coalesce(
      nullif(try_cast(json_extract_scalar(lr, '$.timeUnixNano') AS bigint), 0),
      nullif(try_cast(json_extract_scalar(lr, '$.observedTimeUnixNano') AS bigint), 0)
    ) AS ns
  FROM records
),
outcomes AS (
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
    element_at(att, 'dev_lead.conclusion') AS conclusion,
    try_cast(element_at(att, 'dev_lead.hold_applied') AS boolean) AS hold_applied,
    element_at(att, 'dev_lead.engines_used') AS engines_used,
    try_cast(element_at(att, 'dev_lead.fallback') AS boolean) AS fallback,
    element_at(att, 'dev_lead.fallback_reason') AS fallback_reason,
    ns AS time_unix_nano,
    CAST(from_unixtime_nanos(ns) AS timestamp(3)) AS event_ts,
    raw_dt AS raw_dt,
    element_at(att, 'dev_lead.intent') AS intent,
    try_cast(element_at(att, 'dev_lead.cc_blocks') AS integer) AS cc_blocks,
    element_at(att, 'dev_lead.cc_verdict') AS cc_verdict,
    element_at(att, 'dev_lead.rate_limit_source') AS rate_limit_source,
    element_at(att, 'dev_lead.termination') AS termination,
    element_at(att, 'dev_lead.stage_tier') AS stage_tier,
    try_cast(element_at(att, 'dev_lead.stage_budget_sec') AS integer) AS stage_budget_sec,
    try_cast(element_at(att, 'dev_lead.stage_elapsed_sec') AS integer) AS stage_elapsed_sec,
    coalesce(CAST(CAST(from_unixtime_nanos(ns) AS date) AS varchar), raw_dt) AS event_date
  FROM parsed
  WHERE element_at(att, 'event.name') = 'dev_lead.run_outcome'
)
SELECT
  o.source, o.raw_source, o.service_version, o.persona, o.ring, o.repository, o.workflow,
  o.run_id, o.run_attempt, o.pr_number, o.issue_number,
  o.conclusion, o.hold_applied, o.engines_used, o.fallback, o.fallback_reason,
  o.time_unix_nano, o.event_ts, o.raw_dt,
  o.intent, o.cc_blocks, o.cc_verdict, o.rate_limit_source,
  o.termination, o.stage_tier, o.stage_budget_sec, o.stage_elapsed_sec, o.event_date
FROM outcomes o
WHERE o.event_date BETWEEN '${START_DATE}' AND '${END_DATE}'
