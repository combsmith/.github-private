# otel/aws — AWS foundation for agent-session observability

Story #2706 of epic #2703, built to [ADR-0019](../../docs/architecture/adr/0019-agent-session-observability-pipeline-on-aws.md).
This repository is public: no account ID, ARN, bucket name or email address
appears here. They are CloudFormation parameters or deploy-time values, and the
workflows read them from Actions variables by name.

## What `foundation.yaml` creates

| Resource | Purpose |
|---|---|
| S3 bucket `otel-agent-telemetry-<account>-<region>` | Telemetry store. Public access blocked, SSE-S3, TLS-only bucket policy, which also lets AWS Data Exports write `cost/*` ([Observability cost](#observability-cost-3106)), objects expire after 395 days (13 months, S3 Standard throughout), Athena results after 7 days. |
| GitHub OIDC provider | `token.actions.githubusercontent.com`, audience `sts.amazonaws.com`. |
| Role `otel-shipper` | The central shipper (ADR-0019 decision 9), and the only role that writes CI telemetry. Its Environment, `otel-shipper`, is one of the pipeline's two OIDC subjects. Writes `raw/source=ci/*`, `raw/source=factory/*` (software-factory Run results, #2755) and its own `state/shipper/*`. |
| Role `otel-parquet` | The daily Parquet conversion (#2710, [`../athena/README.md`](../athena/README.md)). Trusted only from its own Environment, `otel-parquet` (main only), so its subject differs from the shipper's and neither role can be assumed from the other's Environment. Reads `raw/*`, writes and deletes `parquet/*`, writes `athena-results/*`, runs queries in the `otel` workgroup, and adds or drops `otel_agent` partitions. It cannot write `raw/` or `state/`. |
| Role `otel-anomaly-report`, Athena workgroup `otel-report` | The weekly anomaly report (#2889, `.github/workflows/otel-anomaly-report.yml`, [`../athena/README.md`](../athena/README.md#weekly-anomaly-report)). Read-only over the data. Trusted only from its own Environment, `otel-anomaly-report` (main only). Runs queries in its own workgroup `otel-report`, reads the `otel_agent` catalog, `parquet/*` and `cost/*` (#3106), and writes only that workgroup's results, `athena-results/anomaly-report/*` (enforced by the workgroup), and its results table, `parquet/anomaly_results/*` (statement `WriteAnomalyResults`, #2907: put and delete, so a rerun replaces a day's partition). It cannot read `raw/` or `state/`, change a table or partition, or write or delete anywhere else under `parquet/`. The daily surge check (#3042, `.github/workflows/otel-daily-surge.yml`) uses the same Environment, role and workgroup. |
| Glue database `otel_agent`, Athena workgroup `otel` | The Athena tables (`otel/athena/ddl/`). The workgroup enforces `athena-results/` as the result location and cancels a query that would scan more than 10 GiB. |
| Role `otel-laptop-ingest` | Maintainer-laptop collectors. Write-only to `raw/source=laptop/*`. |
| Budget `otel-monthly-alerts` | $50/month on S3, Athena and Glue, credits excluded. Required recipient email: a forecast alert at 80% and an actual alert at 100%. |

Every role carries the `desk-otel-boundary` permissions boundary, which caps it
at the pipeline's data path.

Every resource in both stacks whose type takes tags carries
`workload=agent-observability`, the cost allocation tag (#3106). A bucket policy and
a Glue database have no tag property in CloudFormation. A new resource needs the tag.

## Key layout

```
raw/source=ci/dt=YYYY-MM-DD/signal=logs|metrics/...   central shipper (#2728, otel/README.md)
raw/source=factory/dt=YYYY-MM-DD/...   software-factory Run results, one line per Run (#2755)
raw/source=laptop/dt=YYYY-MM-DD/...   laptop collectors (#2712), OTELCOL_S3_PREFIX=raw/source=laptop
state/shipper/<owner>/<repo>/<run_id>-<attempt>.json   shipper idempotency markers
parquet/<table>/event_date=YYYY-MM-DD/   daily Parquet conversion (#2710, otel/athena/README.md)
parquet/anomaly_results/run_date=YYYY-MM-DD/   weekly anomaly report results, one CSV per run (#2907)
cost/otel-cost/data/BILLING_PERIOD=YYYY-MM/   AWS cost export, written by AWS Data Exports (#3106)
athena-results/                       Athena query results (7-day expiry)
```

## How the shipper is trusted

The repository uses GitHub's immutable OIDC subject format, and other workflows
here already request OIDC tokens. So the subject template is **not** customized
for this repository. Instead the shipper job declares the GitHub Environment
`otel-shipper`, which only `main` may deploy to. The role's trust policy requires
`sub = <repository subject prefix>:environment:otel-shipper` and
`aud = sts.amazonaws.com`. The trust policy does not check the branch or the
workflow: the Environment's deployment rule (`main` only) is the branch control,
and `main`'s protection is the workflow control. Any job on `main` in this
repository that declares `otel-shipper` receives the subject; no other branch,
fork or repository does.

On the `otel-shipper` Environment (names only): the **secrets**
`OTEL_SHIPPER_ROLE_ARN` and `OTEL_S3_BUCKET`, and the variable `OTEL_AWS_REGION`.
The optional variable `OTEL_SF_APP_CLIENT_ID` and secret `OTEL_SF_APP_PRIVATE_KEY`
(#2765) configure the org-owned GitHub App (Actions: read and Metadata: read,
installed on combsmith/software-factory only) from which each run mints a 1-hour
installation token, `OTEL_SF_READ_TOKEN`. It is the only token used to read the
factory's Run results (#2755). Without either setting, that part of the sweep is
skipped.
The Parquet conversion (`otel-parquet.yml`, #2710) declares its own Environment,
`otel-parquet` (main only), holding the secrets `OTEL_PARQUET_ROLE_ARN` (the stack
output `ParquetRoleArn`) and `OTEL_S3_BUCKET`, and the variable `OTEL_AWS_REGION`.
The stack parameter `ParquetEnvironment` (default `otel-parquet`) must differ from
`ShipperEnvironment`.
The weekly anomaly report (`otel-anomaly-report.yml`, #2889) declares its own
Environment, `otel-anomaly-report` (main only), holding the secret
`OTEL_ANOMALY_REPORT_ROLE_ARN` (the stack output `AnomalyReportRoleArn`) and the
variable `OTEL_AWS_REGION`. It needs no bucket. The stack parameter
`AnomalyReportEnvironment` (default `otel-anomaly-report`) must differ from the
other two.
The ARN and bucket name carry the account ID, so they are secrets (masked in the
public Actions logs), never variables (printed in a step's env listing).

## How laptops are trusted

The root user cannot assume IAM roles, so the laptop collector cannot use an
`aws login` root session. It assumes `otel-laptop-ingest` from the desk IAM
user named by the `LaptopPrincipalUserName` parameter (default `sf-desk`).

## Deploy

**Prerequisite:** the `otel-shipper` and `otel-parquet` Environments (and, for the Grafana deploy role, `otel-grafana`) must each exist with a deployment
branch rule that allows only `main`. GitHub creates a referenced Environment
that does not exist, with no rules, so a missing rule would let any branch get
the subject. Check each before enabling its workflow:

```sh
gh api repos/combsmith/.github-private/environments/otel-shipper/deployment-branch-policies \
  --jq '[.branch_policies[].name]'   # must print ["main"]
gh api repos/combsmith/.github-private/environments/otel-parquet/deployment-branch-policies \
  --jq '[.branch_policies[].name]'   # must print ["main"]
gh api repos/combsmith/.github-private/environments/otel-anomaly-report/deployment-branch-policies \
  --jq '[.branch_policies[].name]'   # must print ["main"]
```

Deployed by the scoped provisioning role (a local profile that assumes it),
never by an admin session:

```sh
prefix=$(gh api repos/combsmith/.github-private/actions/oidc/customization/sub --jq .sub_claim_prefix)
aws cloudformation deploy --profile <provisioner-profile> --stack-name otel-foundation \
  --template-file otel/aws/foundation.yaml --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides "GithubSubjectPrefix=$prefix" "BudgetNotificationEmail=<address>"
```

The provisioning role itself comes from a one-time bootstrap stack outside this
repository. It may manage only `otel-*` resources and must attach the boundary
to every role it creates.

### Weekly anomaly report: one-time setup (#2889)

`.github/workflows/otel-anomaly-report.yml` runs every Monday and on dispatch.
Until the role exists and the values below are set, it runs **dry-run**: it
prints the window and the queries it would run, makes no AWS call and opens no
issue. A dispatch with `dry_run` does the same once it is live. A maintainer
does this once, after the change that adds the role is merged:

1. Create the `otel-anomaly-report` Environment with a deployment-branch policy
   that allows only `main`, **before** the role exists:

   ```sh
   gh api -X PUT repos/combsmith/.github-private/environments/otel-anomaly-report \
     -F 'deployment_branch_policy[protected_branches]=false' \
     -F 'deployment_branch_policy[custom_branch_policies]=true'
   gh api -X POST repos/combsmith/.github-private/environments/otel-anomaly-report/deployment-branch-policies \
     -f name=main -f type=branch
   gh api repos/combsmith/.github-private/environments/otel-anomaly-report/deployment-branch-policies \
     --jq '[.branch_policies[].name]'   # must print ["main"]
   ```

2. Update the `otel-foundation` stack with the deploy command above (same stack
   name and parameters, from an up-to-date `main`). It adds the role
   `otel-anomaly-report` and the workgroup `otel-report`.
3. Read the role ARN from the stack output `AnomalyReportRoleArn`:

   ```sh
   aws cloudformation describe-stacks --profile <provisioner-profile> --stack-name otel-foundation \
     --query 'Stacks[0].Outputs[?OutputKey==`AnomalyReportRoleArn`].OutputValue' --output text
   ```

4. Set the secret and the region variable on the Environment. `gh secret set`
   reads the value from the prompt, so it lands in no shell history or file:

   ```sh
   gh secret set OTEL_ANOMALY_REPORT_ROLE_ARN --env otel-anomaly-report -R combsmith/.github-private
   gh variable set OTEL_AWS_REGION --env otel-anomaly-report -R combsmith/.github-private --body <region>
   ```

5. Run it once with `dry_run`, then once live, and check the summary and the
   issue: `gh workflow run otel-anomaly-report.yml -R combsmith/.github-private --ref main -f dry_run=true`.

### Anomaly results table: redeploy (#2907)

The weekly anomaly report also stores its change points and Isolation Forest
runs in `otel_agent.anomaly_results`, under `parquet/anomaly_results/`
([`../athena/README.md`](../athena/README.md#weekly-anomaly-report)). That needs
one new statement on the `otel-anomaly-report` role, `WriteAnomalyResults`:
`s3:PutObject` and `s3:DeleteObject` on `parquet/anomaly_results/*` and nothing
else. Listing that prefix is already allowed (`parquet/*`), and the role still
has no Glue write: the table uses partition projection. Until a maintainer does
the steps below, the report is still built and published; only the store step
fails, as a warning in the run's summary.

1. Check that the `desk-otel-boundary` permissions boundary allows `s3:PutObject`
   and `s3:DeleteObject` on `parquet/*` (it already does for the Parquet
   conversion, [`../athena/README.md`](../athena/README.md#apply-maintainer-once)).
2. Redeploy the `otel-foundation` stack with the [deploy command](#deploy) (same
   stack name and parameters, from an up-to-date `main`). It changes only the
   inline policy of `otel-anomaly-report`; the role ARN, its secret and the
   Environment stay as they are.
3. Create the table with credentials that can create Glue tables (not the
   report role):

   ```sh
   OTEL_S3_BUCKET=<bucket> PARQUET_DRY_RUN=false AWS_PROFILE=<profile> \
     scripts/otel-parquet.sh ddl
   ```

4. Run the report once (`gh workflow run otel-anomaly-report.yml -R combsmith/.github-private --ref main`)
   and check its summary for `anomaly_results: wrote run_date=...`.

The Grafana workspace role needs no change: it already reads `parquet/*`.

## Grafana workspace (`grafana.yaml`, #2714)

A private Amazon Managed Grafana workspace reads the Athena tables through its
own role. The dashboards, the data source and the script that loads them are in
[`../grafana/`](../grafana/README.md).

| Resource | Purpose |
|---|---|
| Workspace `otel-agent` | Grafana 13.2 (#2951), current-account access, sign-in through IAM Identity Center (`AWS_SSO`), the Athena data source. Customer-managed permissions: the workspace uses the role below, and nothing else. |
| Role `desk-otel-grafana` | Trusted only by `grafana.amazonaws.com` from this account. Runs queries in the `otel` workgroup, reads the `otel_agent` Glue catalog, `parquet/*`, `cost/*` (#3106) and `raw/source=factory/*`, and writes `athena-results/*`. It cannot read other `raw/` data or `state/`. |
| Role `otel-grafana-deployer` | The deploy-on-merge role (#2841), assumed by `.github/workflows/otel-grafana-apply.yml`. Trusted only through the GitHub OIDC provider from `foundation.yaml`, with `aud = sts.amazonaws.com` and `sub = <repository subject prefix>:environment:otel-grafana`: only jobs in its own Environment, `otel-grafana` (main only), can assume it, and neither storage role's Environment can. It may describe the workspace and list, mint and delete service-account tokens on this workspace only. IAM cannot narrow a token call to one service account, so the workflow names the apply service account itself. No storage access. |

`raw/source=factory/*` is readable because the `factory_runs` table reads the
software-factory Run results in place (Run codes and counts only, no session or
content). Don approved that read for this private view on 2026-12-11 (#2714).
Publishing Factory panels outside the private view needs the Factory Builder
Orchestrator's agreement.

The role carries no `desk-otel-boundary`. An admin creates it, not the
provisioner, and the boundary lacks the Athena and Glue listing calls the Grafana
Athena plugin makes. Its inline policy is the cap.

**Prerequisites**, done once by hand with an admin session: an AWS Organization
with an organization instance of IAM Identity Center (Managed Grafana does not
accept an account instance), and the maintainer's Identity Center user. No names
or emails are committed.

**Deploy** with an admin session (the provisioner has no Grafana or Identity
Center permissions, on purpose):

```sh
prefix=$(gh api repos/combsmith/.github-private/actions/oidc/customization/sub --jq .sub_claim_prefix)
aws cloudformation deploy --profile <admin-profile> --stack-name desk-otel-grafana \
  --template-file otel/aws/grafana.yaml --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides "BucketName=<telemetry bucket>" "GithubSubjectPrefix=$prefix"
```

`GithubSubjectPrefix` is the value `foundation.yaml` takes; the template accepts
only this repository's prefix. The deploy role relies on the OIDC provider
`foundation.yaml` creates, so deploy that stack first.

Then grant the maintainer's user the workspace Admin role
(`aws grafana update-permissions`), create a service account for the apply
script, and load the dashboards as [`../grafana/README.md`](../grafana/README.md)
describes. Deleting the stack removes the workspace and its dashboards.

### Upgrade the Grafana version (#2951)

The upgrade is **one way**: there is no downgrade, and it can't be paused or cancelled. The workspace
is read-only for up to about 10 minutes. AWS does not update the installed plugins. Do it in a quiet
window, when no `otel-grafana-apply.yml` run is going.

1. Update the stack with a change set, and check that the only change is `Modify` on `Workspace`.

   ```sh
   aws cloudformation create-change-set --profile <admin-profile> --stack-name desk-otel-grafana \
     --change-set-name grafana-13-2 --template-body file://otel/aws/grafana.yaml \
     --capabilities CAPABILITY_NAMED_IAM \
     --parameters ParameterKey=BucketName,UsePreviousValue=true ParameterKey=WorkGroup,UsePreviousValue=true \
       ParameterKey=Database,UsePreviousValue=true ParameterKey=DeployEnvironment,UsePreviousValue=true \
       ParameterKey=GithubSubjectPrefix,UsePreviousValue=true
   # Creation is asynchronous: wait for it before you describe the change set.
   aws cloudformation wait change-set-create-complete --profile <admin-profile> --stack-name desk-otel-grafana \
     --change-set-name grafana-13-2
   aws cloudformation describe-change-set --profile <admin-profile> --stack-name desk-otel-grafana \
     --change-set-name grafana-13-2 --query 'Changes[].ResourceChange.[Action,LogicalResourceId,Replacement]'
   ```

   The describe output must be exactly one change: `Modify` on `Workspace` with `Replacement` `False`.
   A replacement would delete the workspace and its dashboards. Only then execute it, as a separate command:

   ```sh
   aws cloudformation execute-change-set --profile <admin-profile> --stack-name desk-otel-grafana \
     --change-set-name grafana-13-2
   ```

2. Wait for the workspace to return to `ACTIVE` with the new version:
   `aws grafana describe-workspace --profile <admin-profile> --workspace-id <id> --query 'workspace.[status,grafanaVersion]'`.
3. Update `grafana-athena-datasource` and `netsage-sankey-panel` (Administration, Plugins).
4. Re-apply the dashboards: `gh workflow run otel-grafana-apply.yml --ref main`. Every dashboard
   must report `ok`.
5. Open the dashboards:
   - **Tools and flows**: the Sankey, or its table fallback underneath.
   - **Edge cases and tuning**: the `last_interaction` colours.
   - **Session drill-down**: the data links.
   - The rest: every panel loads without a query error.

   If the Sankey no longer loads, keep the table and remove the Sankey panel in a follow-up.

### Deploy on merge: one-time setup (#2841)

`.github/workflows/otel-grafana-apply.yml` applies the dashboards on every
merge to `main` that touches `otel/grafana/**`, `otel/athena/queries/**` or
`scripts/otel-grafana-apply.py`, and on manual dispatch. Each run assumes
`otel-grafana-deployer`, mints a 10-minute token for the apply service account,
runs the apply script, and always deletes the token. Until the values below are
set, it skips with a notice and makes no AWS call.

An admin does this once, after the change that adds the role is merged:

1. Create the `otel-grafana` Environment with a deployment-branch policy that
   allows only `main`, **before** the role exists. The first merge that runs
   the workflow creates the Environment with no rules if it is missing, so check
   the policy even if the Environment is already there:

   ```sh
   gh api -X PUT repos/combsmith/.github-private/environments/otel-grafana \
     -F 'deployment_branch_policy[protected_branches]=false' \
     -F 'deployment_branch_policy[custom_branch_policies]=true'
   gh api -X POST repos/combsmith/.github-private/environments/otel-grafana/deployment-branch-policies \
     -f name=main -f type=branch
   gh api repos/combsmith/.github-private/environments/otel-grafana/deployment-branch-policies \
     --jq '[.branch_policies[].name]'   # must print ["main"]
   ```

2. Update the stack with the new role, using the deploy command above (same
   stack name and parameters, from an up-to-date `main`). The parameter
   `DeployEnvironment` defaults to `otel-grafana`.
3. Read the role ARN and workspace ID from the stack outputs:

   ```sh
   aws cloudformation describe-stacks --profile <admin-profile> --stack-name desk-otel-grafana \
     --query 'Stacks[0].Outputs[?OutputKey==`GrafanaDeployerRoleArn` || OutputKey==`WorkspaceId`]'
   ```

4. Find the apply service account's ID (the one with the Admin role that the
   apply script uses), from the console (the workspace, Service accounts) or:

   ```sh
   aws grafana list-workspace-service-accounts --profile <admin-profile> --workspace-id <workspace-id>
   ```

5. Set the secrets and the region variable on the `otel-grafana` Environment.
   `gh secret set` reads the value from the prompt, so it lands in no shell
   history or file:

   ```sh
   gh secret set OTEL_GRAFANA_ROLE_ARN --env otel-grafana -R combsmith/.github-private      # GrafanaDeployerRoleArn
   gh secret set OTEL_GRAFANA_WORKSPACE_ID --env otel-grafana -R combsmith/.github-private  # WorkspaceId
   gh secret set OTEL_GRAFANA_SA_ID --env otel-grafana -R combsmith/.github-private         # the service account ID
   gh variable set OTEL_AWS_REGION --env otel-grafana -R combsmith/.github-private --body <region>
   ```

6. Run it once by hand and check the summary:
   `gh workflow run otel-grafana-apply.yml -R combsmith/.github-private --ref main`.

Never commit or paste these values: this repository and its Actions logs are
public. The ARN carries the account ID and the workspace ID is part of the
workspace URL, so both are secrets, never variables.

## Observability cost (#3106)

What this pipeline costs on AWS shows on the Agent cost dashboard and in the weekly
report ([`../athena/README.md`](../athena/README.md#observability-cost)). It comes
from an AWS cost export (CUR 2.0) that AWS Data Exports writes to `cost/` in the
telemetry bucket. The bucket policy lets that service write there and nowhere else,
and only for exports this account created. The Grafana role and the weekly report
role read it.

The export covers every account in the AWS Organization and holds account IDs. Both
stay in the private bucket: the query returns only a day, a service, how it was
attributed and a sum.

A maintainer does this once, after the change is merged. Until step 3 is done, the
dashboards are applied but the smoke test in `otel-grafana-apply.yml` fails on the two
new panels, and the weekly report says its AWS cost was not run.

1. Check the permissions that live outside this repository:
   - The provisioning role that deploys `otel-foundation` must be allowed to tag:
     `iam:TagRole`, `iam:TagOpenIDConnectProvider`, `s3:PutBucketTagging`,
     `athena:TagResource` and `budgets:TagResource`. Without them the update fails
     and rolls back.
   - The `desk-otel-boundary` permissions boundary must allow `s3:GetObject` on
     `cost/*`, and `s3:ListBucket` for that prefix, for `otel-anomaly-report`.
2. Redeploy both stacks from an up-to-date `main`: `otel-foundation` with the
   [deploy command](#deploy), then `desk-otel-grafana` with
   [its own](#grafana-workspace-grafanayaml-2714). Look at each change set first, as in
   [Upgrade the Grafana version](#upgrade-the-grafana-version-2951): tags and policies
   change in place, so no resource may show `Replacement` `True`.
3. Create the table, `otel_agent.aws_cost`, with credentials that can create Glue
   tables. It reads empty until the first delivery:

   ```sh
   OTEL_S3_BUCKET=<bucket> PARQUET_DRY_RUN=false AWS_PROFILE=<profile> \
     scripts/otel-parquet.sh ddl
   ```

4. Create the export with an admin session in the account that holds the bucket,
   which is the Organization's management account. The name, the prefix and the
   columns must be exactly these, because the table is built on them:

   ```sh
   cat > /tmp/otel-cost-export.json <<'JSON'
   {
     "Name": "otel-cost",
     "Description": "Daily AWS cost for the observability cost panels (#3106)",
     "DataQuery": {
       "QueryStatement": "SELECT bill_payer_account_id, line_item_usage_account_id, line_item_usage_start_date, line_item_line_item_type, line_item_product_code, line_item_unblended_cost, resource_tags FROM COST_AND_USAGE_REPORT",
       "TableConfigurations": {
         "COST_AND_USAGE_REPORT": {
           "TIME_GRANULARITY": "DAILY",
           "INCLUDE_RESOURCES": "FALSE",
           "INCLUDE_SPLIT_COST_ALLOCATION_DATA": "FALSE"
         }
       }
     },
     "DestinationConfigurations": {
       "S3Destination": {
         "S3Bucket": "<bucket>",
         "S3Prefix": "cost",
         "S3Region": "<region>",
         "S3OutputConfigurations": {
           "OutputType": "CUSTOM",
           "Format": "PARQUET",
           "Compression": "PARQUET",
           "Overwrite": "OVERWRITE_REPORT"
         }
       }
     },
     "RefreshCadence": { "Frequency": "SYNCHRONOUS" }
   }
   JSON
   aws bcm-data-exports create-export --profile <admin-profile> --region us-east-1 \
     --export file:///tmp/otel-cost-export.json
   rm /tmp/otel-cost-export.json   # it names the bucket
   ```

5. Activate the tag once Billing lists it. The key appears up to 24 hours after a
   resource carries it, and activation can take up to another 24 hours:

   ```sh
   aws ce list-cost-allocation-tags --profile <admin-profile> --region us-east-1 --tag-keys workload
   aws ce update-cost-allocation-tags-status --profile <admin-profile> --region us-east-1 \
     --cost-allocation-tags-status TagKey=workload,Status=Active
   ```

6. After the first delivery, check the names the query relies on, in the `otel`
   workgroup. They have not been checked against a real export yet. The product codes
   must be `AmazonS3`, `AmazonAthena`, `AWSGlue` and `AmazonGrafana`, and the tag must
   read `user_workload`:

   ```sql
   SELECT line_item_product_code, map_keys(resource_tags) AS tag_keys, sum(line_item_unblended_cost) AS cost
   FROM otel_agent.aws_cost GROUP BY 1, 2 ORDER BY 3 DESC
   ```

7. Re-run the dashboards (`gh workflow run otel-grafana-apply.yml -R combsmith/.github-private --ref main`):
   every panel must pass.

## Response when the budget alert fires

1. Disable the shipper, Parquet-conversion and anomaly-report schedules: the
   workflows `otel-shipper.yml` (#2728), `otel-parquet.yml` (#2710) and
   `otel-anomaly-report.yml` (#2889).
2. Check the bill by service, then the `raw/` volume by source and date.
3. Re-enable only once the cause is understood. Sampling or shorter retention are
   the levers (ADR-0019).
