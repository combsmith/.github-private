-- otel/athena/ddl/70-aws_cost.sql: what AWS charged, per day and line item
-- (#3106, epic #2703). Read by otel/athena/queries/observability-cost.sql.
--
-- AWS Data Exports writes it: a CUR 2.0 export named otel-cost, prefix cost,
-- daily granularity, Parquet, overwritten on each refresh (at least once a day).
-- A maintainer creates the export; its exact definition is in otel/aws/README.md
-- ("Observability cost"). The columns below are the ones that export selects.
--
--   line_item_line_item_type   Usage, Credit, Refund, Tax, ...
--   line_item_unblended_cost   in US dollars; what is billed, not an estimate
--   resource_tags              only tags activated as cost allocation tags. A key
--                              reads user_<tag key>, so workload is user_workload
--
-- The export covers every account of the AWS Organization and holds account IDs:
-- it stays in the private store, and no query may return those two columns.
--
-- One folder per billing month, data/BILLING_PERIOD=YYYY-MM/. Partition projection
-- on it: no partitions to add. Before the first delivery the table reads empty.
--
-- ${OTEL_S3_BUCKET} is filled in by scripts/otel-parquet.sh (render or ddl). This
-- repository is public, so the bucket name is never committed.
CREATE EXTERNAL TABLE IF NOT EXISTS otel_agent.aws_cost (
  bill_payer_account_id string,
  line_item_usage_account_id string,
  line_item_usage_start_date timestamp,
  line_item_line_item_type string,
  line_item_product_code string,
  line_item_unblended_cost double,
  resource_tags map<string, string>
)
PARTITIONED BY (billing_period string)
STORED AS PARQUET
LOCATION 's3://${OTEL_S3_BUCKET}/cost/otel-cost/data/'
TBLPROPERTIES (
  'projection.enabled' = 'true',
  'projection.billing_period.type' = 'date',
  'projection.billing_period.format' = 'yyyy-MM',
  'projection.billing_period.range' = '2026-12,NOW',
  'projection.billing_period.interval' = '1',
  'projection.billing_period.interval.unit' = 'MONTHS',
  'storage.location.template' = 's3://${OTEL_S3_BUCKET}/cost/otel-cost/data/BILLING_PERIOD=${billing_period}/'
)
