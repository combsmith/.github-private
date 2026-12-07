-- otel/athena/ddl/30-metrics.sql: Claude Code metric data points, as Parquet
-- (#2710, ADR-0019 decisions 7 and 10).
--
-- One row per sum or gauge data point, for example claude_code.cost.usage or
-- claude_code.token.usage. Written by otel/athena/convert/metrics.sql.
-- Partitioned by the data point's event date (UTC).
--
-- The collector converts every sum to delta temporality (otel/collector.yaml),
-- so the cost of a run is sum(point_value) over its claude_code.cost.usage
-- points with aggregation_temporality = 'delta'. A cumulative point
-- ('cumulative') must not be summed. scripts/lib/token-metrics.sh is still the
-- source of truth for cost (decision 7). This table is checked against it, to
-- within 5%.
--
-- attr_type is the data point's `type` attribute (input, output, cacheRead,
-- cacheCreation for token.usage). It is renamed to stay clear of the keyword.
CREATE EXTERNAL TABLE IF NOT EXISTS otel_agent.metrics (
  source string,
  raw_source string,
  service_version string,
  persona string,
  ring string,
  repository string,
  workflow string,
  run_id bigint,
  run_attempt int,
  pr_number bigint,
  issue_number bigint,
  session_id string,
  metric_name string,
  unit string,
  metric_type string,
  aggregation_temporality string,
  is_monotonic boolean,
  model string,
  attr_type string,
  skill_name string,
  start_time_unix_nano bigint,
  time_unix_nano bigint,
  point_ts timestamp,
  point_value double,
  attributes map<string,string>,
  raw_dt string
)
PARTITIONED BY (event_date string)
STORED AS PARQUET
LOCATION 's3://${OTEL_S3_BUCKET}/parquet/metrics/'
TBLPROPERTIES ('parquet.compression' = 'SNAPPY')
