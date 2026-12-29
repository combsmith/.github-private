-- otel/athena/queries/observability-cost.sql: what the observability pipeline
-- itself costs on AWS, per day and service, over the last 35 whole days (#3106).
-- Read by the weekly report (scripts/otel/observability_cost.py) and the Agent
-- cost dashboard. Every column is defined in otel/athena/README.md
-- ("Observability cost").
--
-- What counts, as `attribution`:
--   tag      the line item carries workload=agent-observability, the cost
--            allocation tag of otel/aws/*.yaml. Spend from before the tag was
--            activated in Billing does not.
--   account  a Glue or Managed Grafana line item without the tag, in the account
--            that holds the pipeline. A Glue database cannot be tagged, so this is
--            all of that account's Glue: an upper bound.
-- That account pays for the AWS Organization, so it is the one whose ID is the
-- payer's; no account ID is written here or returned.
--
-- Billed cost before credits, refunds and tax, as the monthly budget leaves out
-- credits. A day's S3 cost is a fraction of a cent, so cost_usd is not rounded to
-- cents: round the sum when you show it.
--
-- Register it as an Athena saved (named) query: see otel/athena/README.md.
WITH line_items AS (
  SELECT
    CAST(date(line_item_usage_start_date) AS varchar) AS day,
    line_item_product_code AS product,
    coalesce(element_at(resource_tags, 'user_workload'), '') = 'agent-observability' AS tagged,
    line_item_usage_account_id = bill_payer_account_id AS own_account,
    line_item_line_item_type IN ('Credit', 'Refund') AS is_credit,
    line_item_unblended_cost AS cost
  FROM otel_agent.aws_cost
  WHERE billing_period >= substr(CAST(current_date - INTERVAL '35' DAY AS varchar), 1, 7)
    AND line_item_line_item_type <> 'Tax'
)
SELECT
  day,
  CASE product
    WHEN 'AmazonS3' THEN 'Amazon S3'
    WHEN 'AmazonAthena' THEN 'Amazon Athena'
    WHEN 'AWSGlue' THEN 'AWS Glue'
    WHEN 'AmazonGrafana' THEN 'Amazon Managed Grafana'
    ELSE product
  END AS service,
  CASE WHEN tagged THEN 'tag' ELSE 'account' END AS attribution,
  round(sum(CASE WHEN is_credit THEN 0 ELSE cost END), 6) AS cost_usd,
  round(sum(CASE WHEN is_credit THEN cost ELSE 0 END), 6) AS credit_usd
FROM line_items
WHERE day >= CAST(current_date - INTERVAL '35' DAY AS varchar)
  AND day <= CAST(current_date - INTERVAL '1' DAY AS varchar)
  AND (tagged OR (own_account AND product IN ('AWSGlue', 'AmazonGrafana')))
GROUP BY 1, 2, 3
ORDER BY 1, 2, 3
