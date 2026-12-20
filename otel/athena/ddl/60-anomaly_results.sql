-- otel/athena/ddl/60-anomaly_results.sql: the weekly change-point and Isolation
-- Forest results (#2907, part of #2882, epic #2703), kept over time and shown on
-- the Anomalies dashboard (otel/grafana/sql/anomaly-*.sql).
--
-- Written by the weekly anomaly report (scripts/otel-anomaly-report.sh, rows from
-- `scripts/otel/anomaly_report.py results`) as ONE CSV per run, under
--   parquet/anomaly_results/run_date=<the run's UTC date>/anomaly_results.csv
-- A rerun for the same run_date uploads that key again and deletes every other
-- object in the partition, so it replaces the partition and never appends.
--
-- One row per:
--   method changepoint,       result change             a change point dated in the
--                                                       run's window (change_date,
--                                                       level_before, level_after,
--                                                       nearby_change)
--   method changepoint,       result insufficient data  a series not tested (note:
--                                                       the affected days and why)
--   method isolation_forest,  result flagged            one of a persona's top runs
--                                                       in the window (the run's
--                                                       identity, rank, score,
--                                                       est_cost_usd, top_features)
--   method isolation_forest,  result skipped            a persona under the minimum
--                                                       run count (note: its runs)
-- metric is the change-point series (p50_cost_usd, hold_rate, ...); a level is in
-- that series' unit. score: higher is more unusual. top_features: the three most
-- deviant features as "name z=+n.n; ...". window_start .. window_end: the
-- run's 14 settled days. A column that does not apply to the row is NULL. Costs
-- are list-price estimates, not billed amounts.
--
-- Delimited text, not Parquet: a comma or backslash inside a field is escaped
-- with a backslash, and an empty field is NULL. Partition projection on
-- run_date: no partitions to add or repair, and the report role needs no Glue
-- write.
--
-- ${OTEL_S3_BUCKET} is filled in by scripts/otel-parquet.sh (render or ddl). This
-- repository is public, so the bucket name is never committed.
CREATE EXTERNAL TABLE IF NOT EXISTS otel_agent.anomaly_results (
  method string,
  result string,
  persona string,
  metric string,
  change_date string,
  level_before double,
  level_after double,
  nearby_change string,
  repository string,
  workflow string,
  run_id bigint,
  run_attempt int,
  rank int,
  score double,
  est_cost_usd double,
  top_features string,
  note string,
  window_start string,
  window_end string
)
PARTITIONED BY (run_date string)
ROW FORMAT DELIMITED FIELDS TERMINATED BY ',' ESCAPED BY '\\' LINES TERMINATED BY '\n'
STORED AS TEXTFILE
LOCATION 's3://${OTEL_S3_BUCKET}/parquet/anomaly_results/'
TBLPROPERTIES (
  'skip.header.line.count' = '1',
  'serialization.null.format' = '',
  'projection.enabled' = 'true',
  'projection.run_date.type' = 'date',
  'projection.run_date.format' = 'yyyy-MM-dd',
  'projection.run_date.range' = '2026-12-01,NOW',
  'projection.run_date.interval' = '1',
  'projection.run_date.interval.unit' = 'DAYS',
  'storage.location.template' = 's3://${OTEL_S3_BUCKET}/parquet/anomaly_results/run_date=${run_date}/'
)
