# 0019. Agent-session observability pipeline on AWS

## Status

accepted (2026-12-06). Proposed in #2727; accepted after the story-1 probe measurement below.

## Context

The agent fleet leaves almost no structured, queryable record of how a session
behaved. Today we piece it together from Actions logs, PR comments, run artifacts
and scorecard scripts. Discussion #2695 approved an initiative (epic #2703) whose
main goal is **skill-behavior analytics**: which skills, tools and subagents a
session invokes, in what order, and what comes before a held or reverted
outcome. Cost attribution and stall diagnosis come second. The research is on
issue #2696. The maintainer decision record in #2695 is the input to this ADR.

Facts that limit the design:

- **Claude Code emits OTel metrics and events natively.** Skills loaded from
  project or user settings are reported as the placeholder `custom_skill` unless
  `OTEL_LOG_TOOL_DETAILS=1` is set. That flag also emits untruncated Bash
  commands and tool parameters. Recovering skill names therefore needs redaction
  close to the source. Traces exist but are beta.
- **Native OTLP ingest on AWS expects cloud identity (SigV4), not a static
  header.** How a runner authenticates is the real decision.
- **Caller stubs grant no `id-token: write`.** For example,
  `.github/workflows/dev-lead.yml` sets `contents`, `pull-requests`, `issues`,
  `actions`, `checks` and `statuses` only. A reusable workflow can never hold
  more permissions than its caller. Pushing live over GitHub OIDC from the agent
  job would need a fleet-wide stub change. The decision record says both "GitHub
  OIDC on runners" and "stubs don't change". Those two cannot both hold for the
  agent job itself.
- **This repository is public.** It may name secrets and variables, never ARNs,
  account IDs or bucket names.
- **Cost-figure sources.** Two inputs set the scale of the design:
  - **Volume:** the story-1 probe (#2704, PR #2722) runs when the Actions
    variable `OTEL_PROBE` is set to `true`. It uploads a redacted
    `otel-probe-<run_id>` artifact, and its summary prints bytes per session and
    a `fleet_monthly_ESTIMATE` line. Those bytes are OTLP/HTTP-JSON request
    bodies. A protobuf/gzip collector ships fewer, so the figure is an upper
    bound. **Measured 2026-12-06** on dev-lead run 47645722166 (one Claude
    session, 52 s, 6 API requests, 5 tool calls): **79,233 bytes per session**
    (logs 55,581, metrics 23,652, in 11 export requests). The token counters in
    the capture match `token-metrics.sh` for the same run exactly (input 12,
    output 4,444, cache read 351,045, cache creation 55,389), so the ±5% check
    in decision 7 is workable.
    Fleet scale: about 11,000 successful dev-lead runs in the 30 days to
    2026-12-06 across the org's repos (a lower bound: two repos report the API's
    2,500 cap), and many runs start no Claude session. Even 20,000 sessions a
    month is about 1.6 GB of uncompressed OTLP JSON a month, or about 21 GB held
    at the 13-month steady state.
  - **Monthly cost ceiling: $50** for the initiative, decided by a maintainer on
    #2705 (2026-12-05). Story #2706 alerts on it with an AWS Budgets alarm at
    $50/month (an alert, not a hard stop; see decision 8).

## Decision

We will build the agent-session observability pipeline on **AWS**, as follows.

1. **Collector on each machine, on localhost, with redaction before data
   leaves.** Each runner and maintainer laptop runs one versioned OpenTelemetry
   Collector config listening on `localhost`. Claude Code exports only to that
   collector. The redaction processors in the collector are the only path to
   storage.
2. **Tool details are on, and redacted at the collector.** We will set
   `OTEL_LOG_TOOL_DETAILS=1` everywhere, so skill names are recovered. The
   collector redacts Bash commands, file paths and `user.email` before anything
   leaves the machine. Redaction is an allowlist that fails closed, the same rule
   as `scripts/otel-probe-redact.sh`. We keep `skill.name`, `agent.name`, tool
   names, MCP names, sizes and durations.
3. **Storage and query are S3 → Parquet → Athena.** We will write telemetry to
   S3 partitioned by date, convert it to Parquet, and query it with Athena.
   Telemetry stays in S3 Standard for the whole retention and is deleted after
   13 months. We do not use a Standard-IA transition: at this volume the files
   are small, IA bills a 128 KB minimum per object, and the transition requests
   cost $0.01 per 1,000 objects, so IA would likely cost more than it saves.
   Intelligent-Tiering is the fallback if the measured volume ever makes tiering
   worthwhile.
4. **A `source` resource attribute on every record.** It tells apart the surfaces that
   emit: in v1, CI runners and laptops. Story #2707 sets the value names. Antigravity (v2, through its hook system) adds its own value later,
   with no change to the schema.
5. **v1 does not depend on traces.** We will rebuild session order from events
   (`session.id` plus timestamps and `event.sequence`). Beta traces are not
   required.
6. **Config lives only in the reusables' job env, and rolls out by ring.** OTel
   settings go only in the `*-reusable.yml` job env (ADR-0001). Caller stubs are
   not edited. Rollout follows normal ring promotion (ADR-0002). The collector
   steps are `continue-on-error` and are flushed in an `if: always()` step, so
   a telemetry failure can never fail a run. Delay is bounded, not zero: each
   collector and flush step sets a `timeout-minutes` (the flush at most 2
   minutes), and the collector's shutdown drain has its own short deadline.
   Story #2707 sets the exact values. That keeps telemetry advisory, in line
   with ADR-0005.
7. **`scripts/lib/token-metrics.sh` stays the cost source of truth for v1.**
   Decided by a maintainer on #2705. OTel `claude_code.cost.usage` is checked
   against it and must agree within ±5%. Retiring `token-metrics.sh` and
   `scripts/token_report.sh` is a later decision, made only after a soak shows
   the two agree.
8. **The monthly cost target is $50.** Story #2706 sets an AWS Budgets alarm at
   $50/month. That is an alert, not enforcement: Budgets notifies with a delay
   and does not stop ingestion, conversion or queries, so spend can pass $50
   before anyone acts. Story #2706 must also define the response (who is
   notified, and the shutdown step: disable the shipper and CTAS schedules) and
   leave headroom for billing delay, for example a forecast alert at 80%.

### Proposed (the maintainer confirms by accepting this ADR)

A maintainer asked on #2705 for this ADR to *propose* these two choices, with
trade-offs, instead of leaving them blank. Each one counts as decided only
when this ADR's status moves to `accepted`.

9. **Runner transport: we propose a redacted artifact plus a central OIDC
   shipper (option b).** The runner collector writes redacted OTLP with the
   `file` exporter. The reusable uploads it as an `otel-<run_id>` artifact with
   short retention. A scheduled shipper workflow in this repository holds
   `id-token: write` and the only IAM role that can write telemetry. It sweeps
   the artifacts across the org and puts them in S3.
   - *Identity.* The pipeline has exactly **two** OIDC principals: the shipper
     (`otel-shipper`) and the Parquet conversion (`otel-parquet`, decision 10),
     each trusted only from its own Environment, restricted to `main`. Their
     trust subjects differ, so a job on one Environment cannot assume the other's
     role. The shipper's IAM role trust
     policy requires `aud = sts.amazonaws.com` and
     `sub = <repository subject prefix>:environment:otel-shipper`. The shipper
     job declares the GitHub Environment `otel-shipper`. The subject names the
     repository and the Environment, not the workflow file, so the boundary is
     the Environment's deployment rule (only `main` may deploy to it) together
     with `main`'s branch protection: no other repository, fork or branch gets
     the subject, but any job on `main` in this repository that declares the
     Environment does. That is accepted, because every change to `main` is
     reviewed and merged through the protected branch. (Amended 2026-12-06 while building #2706: the first draft pinned
     `job_workflow_ref`, which needs the repository's OIDC subject template
     customized. This repository uses GitHub's immutable subject format, and
     other workflows here already request OIDC tokens, so the template is left
     at its default and the Environment pin is used instead. See
     `otel/aws/README.md`.)
     (Amended 2026-12-13 for #2841: a **third** OIDC principal,
     `otel-grafana-deployer`, deploys the Grafana dashboards on merge from
     `otel-grafana-apply.yml`. It is trusted the same way, only from its own
     Environment `otel-grafana` (main only). It is kept separate from the two
     storage roles so they are not widened: it can only describe the Grafana
     workspace and list, mint and delete that workspace's service-account
     tokens, with no S3, Athena or Glue access, and neither storage role can
     reach Grafana. Defined in `otel/aws/grafana.yaml`.)
     (Amended 2026-12-19 for #2889: a **fourth** OIDC principal,
     `otel-anomaly-report`, runs the weekly anomaly report from
     `otel-anomaly-report.yml`. It is trusted the same way, only from its own
     Environment `otel-anomaly-report` (main only). It is read-only: SELECTs
     over `otel_agent` in its own workgroup `otel-report`, writing only that
     workgroup's results under `athena-results/anomaly-report/`. It cannot
     read `raw/`, change a table or partition, or delete. Defined in
     `otel/aws/foundation.yaml`.)
   - *Cross-repo read.* The artifact read uses the existing org token that
     `scripts/token_report.sh` already uses (named by secret, never by value),
     read-only.
   - *Provenance gate.* Before reading an artifact, the shipper requires an
     equivalent of `_list_repo_artifacts` and `_artifact_run_trusted` in
     `scripts/token_report.sh`: Actions API metadata must show the producing run
     is a trusted one (not a fork pull-request run, and from the expected
     workflow and branch). It never trusts the artifact name or payload fields
     for provenance. This is the cross-repo artifact trust boundary in AGENTS.md.
   - *Validation.* Every artifact must also match the expected name pattern, stay
     under a per-artifact size cap and a per-sweep total cap, parse as OTLP JSON,
     and pass the allowlist redaction again (defense in depth against a tampered
     or older runner). Anything that fails is skipped and logged, never uploaded.
     A malformed, oversized or poisoned artifact therefore cannot pollute S3 or
     the Athena tables, or burn the budget.
   - *Why:* it is the only option that satisfies both "OIDC" and "stubs don't
     change". The OIDC token is minted in a job with no model and no untrusted
     input. A prompt-injected agent job never holds a token.
   - *Alternative (option a):* a fleet-wide stub and template change that adds
     `id-token: write`, with live SigV4 push from the agent job. It gives near
     real-time data. But it changes every caller stub, which goes against
     ADR-0001's "stubs don't change on release". It also exposes
     `ACTIONS_ID_TOKEN_REQUEST_*` to every step of an agent job.
   - *What the proposal adds:* a central-shipper story that epic #2703 does not
     contain yet. It must be added before story #2708 starts.
10. **Parquet conversion: we propose a scheduled Athena CTAS / `INSERT INTO`
    job.** It runs over the raw date partitions and writes Parquet tables that
    are themselves partitioned by date. It can be the shipper's own next step,
    or a sibling scheduled workflow. It runs once a day, not more often, and
    compacts: each run rewrites date partitions and targets large Parquet
    files (128 MB or more where volume allows), avoiding the small-files problem
    and its S3 request and Athena metadata costs. Re-running a day replaces that
    partition rather than appending to it.
    - *Partitions and late data.* Partitions are by event date. Each run
      rewrites the previous 7 event-date partitions (a lookback of 7 days), not
      only the latest. The shipper delivers hours late, and a rerun or backfill
      can deliver days late, so a record dated day 1 that lands after day 1 was
      converted is picked up by the next runs inside the window. Because each
      partition is replaced from the raw copy, the rewrite is idempotent. A
      record that arrives more than 7 days late is outside the window. A manual
      run can rewrite any named partition, and the shipper logs every such late
      record. The ±5% cost check (decision 7) uses only partitions older than
      the lookback, so it reads settled data.
    - *Why:* with option b, data already arrives in batches, hours late, so a
      streaming converter adds nothing. Athena charges per TB scanned, and at
      the measured scale (single-digit GB a month) that is cents, with no
      always-on component.
    - *Alternative:* Kinesis Data Firehose with record-format conversion. It is
      near real time and needs no scheduler. But it needs a Glue schema for
      OTLP's nested JSON, charges per GB ingested plus a conversion fee, and is
      one more managed resource to provision and keep under the $50 ceiling. It
      is the better fit only if option a's live push is chosen.

## Open

These items are still unanswered on #2705. They are recorded here so this
proposal does not decide them by default.

- **Grafana hosting.** Amazon Managed Grafana or self-run, to be weighed against
  the AWS credit runway. Dashboards stay out of v1 until it is chosen.
- **Per-GB price verification** for S3 and Athena against the bill. At list
  prices (S3 Standard about $0.023 per GB-month, Athena about $5 per TB
  scanned; not re-checked for this ADR) the measured volume costs a few dollars
  a month at most. The AWS Budgets alarm (decision 8) is the check.
- **Session completeness signal.** The probe's `tail_flush` heuristic assumed a
  session ends on an `api_request` event. The measured session ended on
  `assistant_response`, so that heuristic reports `missing` for a complete
  session. Completeness in v1 is measured by joining sessions to the outcome
  record (story #2709), not by the last event's type.
- **Outcome timing.** The job-end outcome record (story #2709) can say held,
  engine used and fallback. It cannot say merged or reverted, which are only
  known later. Still open: is a later sweep, or a query-time join on PR state,
  part of v1?

## Consequences

- **Skill names become queryable,** but only because tool details are on.
  Redaction at the collector is now a security boundary. A redaction bug ships
  Bash commands or file paths to S3. Story #2707 must prove the stripping with
  tests, and the allowlist must fail closed.
- **The redacted artifact is public while it exists.** With option b, the
  `otel-<run_id>` artifact is downloadable by any signed-in GitHub user, because
  the fleet repos are public. The allowlist (decision 2) is what makes that
  acceptable. Keep artifact retention at 1 day. The published fields (skill and
  tool names, session IDs, token counts, cost, timings) are considered public.
  Anything that should not be public must stay off the allowlist.
- **The proposed transport delivers data hours late,** not in near real time.
  Stall diagnosis is retrospective. In exchange, no agent job gains
  `id-token: write`, no stub changes, and nothing on the hot path depends on the
  network. The cost is one more scheduled workflow to maintain, plus artifact
  storage and retention across the fleet.
- **pr-review is not covered in v1.** Its model sandbox
  (`scripts/lib/model-sandbox.sh`) runs the model with an allowlisted
  environment, so `OTEL_*` variables never reach Claude there. Widening that
  allowlist changes a security boundary. It waits for a security-lead review
  and a follow-up story.
- **Engine-fallback runs emit no Claude telemetry.** When `engine.sh` falls back
  to Gemini or Copilot, there is no `claude_code.*` data. The outcome record
  must mark those runs, or the analytics are biased toward runs that stayed on
  Claude.
- **Parquet conversion is an added moving part.** The collector's S3 output is
  OTLP JSON or protobuf, which Athena scans poorly. The CTAS job is one more
  schedule to run and watch, and the raw and Parquet copies are both stored for
  as long as the lifecycle keeps them.
- **There are two cost pipelines during the soak.** `token-metrics.sh` stays
  authoritative and OTel cost is checked against it. Until one is retired, the
  same spend is logged twice, and a mismatch beyond ±5% is a finding to
  investigate, not a reason to switch.
- **Laptop redaction can be bypassed.** If Claude Code on a laptop points
  straight at an AWS endpoint, the collector is skipped. The only role that can
  write to the ingest path must be the one the collector or shipper uses, so a
  direct export is refused. Story #2712 adds the guard.
- **Configuration that lives only in the reusables** lets the rollout be
  ring-gated and reversible. But telemetry for a repo only starts once its
  channel reaches the commit that carries it. Fleet coverage lags behind merge.
- **A fixed $50/month ceiling** leaves wide headroom at the measured volume
  (about 79 KB per session). Sampling or shorter retention would only be needed
  if volume grew by two orders of magnitude.
