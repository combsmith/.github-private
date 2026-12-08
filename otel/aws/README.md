# otel/aws — AWS foundation for agent-session observability

Story #2706 of epic #2703, built to [ADR-0019](../../docs/architecture/adr/0019-agent-session-observability-pipeline-on-aws.md).
This repository is public: no account ID, ARN, bucket name or email address
appears here. They are CloudFormation parameters or deploy-time values, and the
workflows read them from Actions variables by name.

## What `foundation.yaml` creates

| Resource | Purpose |
|---|---|
| S3 bucket `otel-agent-telemetry-<account>-<region>` | Telemetry store. Public access blocked, SSE-S3, TLS-only bucket policy, objects expire after 395 days (13 months, S3 Standard throughout), Athena results after 7 days. |
| GitHub OIDC provider | `token.actions.githubusercontent.com`, audience `sts.amazonaws.com`. |
| Role `otel-shipper` | The central shipper (ADR-0019 decision 9), and the only role that writes CI telemetry. Its Environment, `otel-shipper`, is one of the pipeline's two OIDC subjects. Writes `raw/source=ci/*`, `raw/source=factory/*` (software-factory Run results, #2755) and its own `state/shipper/*`. |
| Role `otel-parquet` | The daily Parquet conversion (#2710, [`../athena/README.md`](../athena/README.md)). Trusted only from its own Environment, `otel-parquet` (main only), so its subject differs from the shipper's and neither role can be assumed from the other's Environment. Reads `raw/*`, writes and deletes `parquet/*`, writes `athena-results/*`, runs queries in the `otel` workgroup, and adds or drops `otel_agent` partitions. It cannot write `raw/` or `state/`. |
| Glue database `otel_agent`, Athena workgroup `otel` | The Athena tables (`otel/athena/ddl/`). The workgroup enforces `athena-results/` as the result location and cancels a query that would scan more than 10 GiB. |
| Role `otel-laptop-ingest` | Maintainer-laptop collectors. Write-only to `raw/source=laptop/*`. |
| Budget `otel-monthly-alerts` | $50/month on S3, Athena and Glue, credits excluded. Required recipient email: a forecast alert at 80% and an actual alert at 100%. |

Every role carries the `desk-otel-boundary` permissions boundary, which caps it
at the pipeline's data path.

## Key layout

```
raw/source=ci/dt=YYYY-MM-DD/signal=logs|metrics/...   central shipper (#2728, otel/README.md)
raw/source=factory/dt=YYYY-MM-DD/...   software-factory Run results, one line per Run (#2755)
raw/source=laptop/dt=YYYY-MM-DD/...   laptop collectors (#2712), OTELCOL_S3_PREFIX=raw/source=laptop
state/shipper/<owner>/<repo>/<run_id>-<attempt>.json   shipper idempotency markers
parquet/<table>/event_date=YYYY-MM-DD/   daily Parquet conversion (#2710, otel/athena/README.md)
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
The ARN and bucket name carry the account ID, so they are secrets (masked in the
public Actions logs), never variables (printed in a step's env listing).

## How laptops are trusted

The root user cannot assume IAM roles, so the laptop collector cannot use an
`aws login` root session. It assumes `otel-laptop-ingest` from the desk IAM
user named by the `LaptopPrincipalUserName` parameter (default `sf-desk`).

## Deploy

**Prerequisite:** the `otel-shipper` and `otel-parquet` Environments must each exist with a deployment
branch rule that allows only `main`. GitHub creates a referenced Environment
that does not exist, with no rules, so a missing rule would let any branch get
the subject. Check each before enabling its workflow:

```sh
gh api repos/combsmith/.github-private/environments/otel-shipper/deployment-branch-policies \
  --jq '[.branch_policies[].name]'   # must print ["main"]
gh api repos/combsmith/.github-private/environments/otel-parquet/deployment-branch-policies \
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

## Response when the budget alert fires

1. Disable the shipper and Parquet-conversion schedules: the workflows
   `otel-shipper.yml` (#2728) and `otel-parquet.yml` (#2710).
2. Check the bill by service, then the `raw/` volume by source and date.
3. Re-enable only once the cause is understood. Sampling or shorter retention are
   the levers (ADR-0019).
