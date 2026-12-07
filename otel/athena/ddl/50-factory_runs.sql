-- otel/athena/ddl/50-factory_runs.sql: software-factory Run results (#2755,
-- epic #2703), one row per Run.
--
-- The shipper (scripts/otel-shipper.sh) reads each Run's `result` artifact from
-- combsmith/software-factory with its own read-only token, validates it against
-- result/1 as the factory publishes it (record 1708) with
-- scripts/otel-ship-validate-result.py, and writes ONE normalized JSON line:
--   raw/source=factory/dt=<artifact date>/<owner>.<repo>.<run_id>-<artifact_id>.jsonl
-- The line holds codes, numbers and counts only: no usage.session, no Finding,
-- Effect or coverage content, no free text. The columns below are the
-- validator's OUTPUT_FIELDS, in order (tests/otel_factory_results.bats holds
-- them equal).
--
--   status, reason, engine, effort   open code sets: a new code is a new value,
--                                    never a schema change
--   reason, answering_model, the token counts, turns, cost_usd   NULL when the
--                                    Run did not report them (a failed Run)
--   shown_count                      NULL when the Result had no `shown`
--   gh_run_id, gh_artifact_id        the Actions run and artifact it came from
--
-- dt is the date the artifact was created (UTC), close to the Run's date. The
-- table reads the JSON lines in place: there is no Parquet copy. Partition
-- projection on dt: no partitions to add or repair, and NOW keeps a projected
-- date from running into the future.
--
-- ${OTEL_S3_BUCKET} is filled in by scripts/otel-parquet.sh (render or ddl). This
-- repository is public, so the bucket name is never committed.
CREATE EXTERNAL TABLE IF NOT EXISTS otel_agent.factory_runs (
  `schema` string,
  `run` string,
  `release` string,
  `status` string,
  `reason` string,
  `engine` string,
  `engine_version` string,
  `model` string,
  `answering_model` string,
  `effort` string,
  `input_tokens` bigint,
  `cache_creation_input_tokens` bigint,
  `cache_read_input_tokens` bigint,
  `output_tokens` bigint,
  `turns` bigint,
  `cost_usd` double,
  `seconds` double,
  `findings_count` int,
  `dispositions_count` int,
  `coverage_count` int,
  `shown_count` int,
  `repository` string,
  `gh_run_id` bigint,
  `gh_artifact_id` bigint
)
PARTITIONED BY (dt string)
ROW FORMAT SERDE 'org.openx.data.jsonserde.JsonSerDe'
WITH SERDEPROPERTIES ('ignore.malformed.json' = 'false')
LOCATION 's3://${OTEL_S3_BUCKET}/raw/source=factory/'
TBLPROPERTIES (
  'projection.enabled' = 'true',
  'projection.dt.type' = 'date',
  'projection.dt.format' = 'yyyy-MM-dd',
  'projection.dt.range' = '2026-12-01,NOW',
  'projection.dt.interval' = '1',
  'projection.dt.interval.unit' = 'DAYS',
  'storage.location.template' = 's3://${OTEL_S3_BUCKET}/raw/source=factory/dt=${dt}/'
)
