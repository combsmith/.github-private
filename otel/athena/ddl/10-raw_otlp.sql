-- otel/athena/ddl/10-raw_otlp.sql: the raw collector output, as written to S3
-- (#2710, ADR-0019 decisions 3 and 10).
--
-- One row per line. Each line is an OTLP/JSON export request, either
-- {"resourceLogs": ...} or {"resourceMetrics": ...}. The conversion SQL
-- (otel/athena/convert/) parses it with json_parse, so this table needs no
-- schema for OTLP's nested JSON, and a field added by a later collector does not
-- break it. Fields TERMINATED BY \001 means the whole line is the one column:
-- JSON escapes control characters, so a line never contains that byte.
--
-- Layout (otel/README.md, otel/aws/README.md):
--   raw/source=ci/dt=<artifact date>/signal=logs|metrics/<owner>.<repo>.<run>-<attempt>.jsonl
--   raw/source=laptop/dt=<upload date>/hour=<HH>/<...>.json.gz
-- dt is the date the data reached S3, not the event date. The Parquet tables are
-- partitioned by event date. Athena reads the files below each partition's
-- location, including the signal= and hour= subfolders, and decompresses .gz by
-- extension.
--
-- Partition projection: no partitions to add or repair. The range starts at the
-- pipeline's first month. NOW keeps a projected date from running into the
-- future.
--
-- ${OTEL_S3_BUCKET} is filled in by scripts/otel-parquet.sh (render or ddl). This
-- repository is public, so the bucket name is never committed.
CREATE EXTERNAL TABLE IF NOT EXISTS otel_agent.raw_otlp (
  line string
)
PARTITIONED BY (source string, dt string)
ROW FORMAT DELIMITED FIELDS TERMINATED BY '\001'
STORED AS TEXTFILE
LOCATION 's3://${OTEL_S3_BUCKET}/raw/'
TBLPROPERTIES (
  'projection.enabled' = 'true',
  'projection.source.type' = 'enum',
  'projection.source.values' = 'ci,laptop',
  'projection.dt.type' = 'date',
  'projection.dt.format' = 'yyyy-MM-dd',
  'projection.dt.range' = '2026-12-01,NOW',
  'projection.dt.interval' = '1',
  'projection.dt.interval.unit' = 'DAYS',
  'storage.location.template' = 's3://${OTEL_S3_BUCKET}/raw/source=${source}/dt=${dt}/'
)
