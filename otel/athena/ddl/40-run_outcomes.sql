-- otel/athena/ddl/40-run_outcomes.sql: dev-lead job-end outcome records, as
-- Parquet (#2710, story #2709, otel/README.md "Run outcome record").
--
-- One row per OTLP log record with event.name = dev_lead.run_outcome, written
-- by scripts/lib/dev-lead-outcome.sh. Written by
-- otel/athena/convert/run_outcomes.sql. Partitioned by the record's event date
-- (UTC).
--
-- A field the job could not know is NULL. For example, hold_applied is NULL for
-- a run that handed off to the push job. A run that fell back to Gemini or
-- Copilot has a row here but no Claude session in session_events or metrics.
-- Join this table to the sessions on run_id and run_attempt with a LEFT JOIN, or
-- the fallback runs drop out (ADR-0019, Consequences). Whether the PR was later
-- merged or reverted is not known at job end and is not recorded.
--
-- A run that handed off to the push job has TWO rows with the same run_id and
-- run_attempt (#3114): the dispatch job's (engines, fallback, rate_limit_source)
-- and the push job's (cc_blocks, cc_verdict, and that job's own conclusion). Group
-- by run_id and run_attempt before counting runs. intent is on both rows. Rows
-- written before the intent, cc_blocks, cc_verdict and rate_limit_source columns
-- existed read NULL in them.
-- termination and the stage_* columns (#3151) say how the last engine stage ended:
-- conclusion alone reads success for a stage that timed out and was escalated. They
-- are NULL when no stage ran, for other personas, and before #3151. They come last,
-- where ADD COLUMNS puts them in an existing table.
CREATE EXTERNAL TABLE IF NOT EXISTS otel_agent.run_outcomes (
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
  conclusion string,
  hold_applied boolean,
  engines_used string,
  fallback boolean,
  fallback_reason string,
  time_unix_nano bigint,
  event_ts timestamp,
  raw_dt string,
  intent string,
  cc_blocks int,
  cc_verdict string,
  rate_limit_source string,
  termination string,
  stage_tier string,
  stage_budget_sec int,
  stage_elapsed_sec int
)
PARTITIONED BY (event_date string)
STORED AS PARQUET
LOCATION 's3://${OTEL_S3_BUCKET}/parquet/run_outcomes/'
TBLPROPERTIES ('parquet.compression' = 'SNAPPY')
