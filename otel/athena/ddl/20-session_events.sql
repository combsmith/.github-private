-- otel/athena/ddl/20-session_events.sql: Claude Code session events, as Parquet
-- (#2710, ADR-0019 decisions 5 and 10).
--
-- One row per OTLP log record that is not a dev-lead outcome record (those go
-- to run_outcomes). Written by otel/athena/convert/session_events.sql.
-- Partitioned by EVENT date (UTC). A record with no timestamp falls back to the
-- date it reached S3 (raw_dt).
--
-- Session order comes from events, not traces (decision 5): order by session_id,
-- then time_unix_nano, then event_sequence. event_name always reads
-- claude_code.<event>, for example claude_code.skill_activated. skill_name holds
-- a real skill name only because OTEL_LOG_TOOL_DETAILS=1 is set. Without it,
-- Claude Code reports the placeholder custom_skill. It is skill.name, or
-- skill_name (copied out of tool_parameters by the collector).
--
-- Resource columns (source .. issue_number) come from scripts/lib/otel-attrs.sh
-- and join this table to metrics and run_outcomes on run_id and run_attempt.
-- attributes keeps every allowlisted record attribute as text, so a field
-- that has no column yet can still be queried. It also holds one resource
-- attribute, tier: the engine's task tier (#3044).
-- The hook timing (#3172) is read from it: hook_event and total_duration_ms on
-- claude_code.hook_execution_complete.
--
-- Add a new column LAST. CREATE ... IF NOT EXISTS leaves an existing table as it
-- is, so `otel-parquet.sh ddl` adds the columns it lacks with ALTER TABLE, which
-- appends. Rows written before a column existed read NULL.
--
-- cache_creation_5m_tokens .. request_status (#3039) are NULL when the event did
-- not carry them. Claude Code reports BOTH cache lifetimes as 0 when the API gave
-- no split, so 0 and 0 next to cache_creation_tokens > 0 means unknown.
CREATE EXTERNAL TABLE IF NOT EXISTS otel_agent.session_events (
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
  prompt_id string,
  event_name string,
  event_sequence bigint,
  time_unix_nano bigint,
  event_ts timestamp,
  skill_name string,
  agent_name string,
  tool_name string,
  mcp_server_name string,
  mcp_tool_name string,
  model string,
  decision string,
  success boolean,
  duration_ms bigint,
  cost_usd double,
  input_tokens bigint,
  output_tokens bigint,
  cache_read_tokens bigint,
  cache_creation_tokens bigint,
  attributes map<string,string>,
  raw_dt string,
  cache_creation_5m_tokens bigint,
  cache_creation_1h_tokens bigint,
  ttft_ms bigint,
  query_source string,
  effort string,
  speed string,
  request_status string
)
PARTITIONED BY (event_date string)
STORED AS PARQUET
LOCATION 's3://${OTEL_S3_BUCKET}/parquet/session_events/'
TBLPROPERTIES ('parquet.compression' = 'SNAPPY')
