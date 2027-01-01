# otel/ — the agent-session OpenTelemetry Collector config

One versioned [OpenTelemetry Collector](https://opentelemetry.io/docs/collector/)
config runs on every CI runner and maintainer laptop
([ADR-0019](../docs/architecture/adr/0019-agent-session-observability-pipeline-on-aws.md),
epic #2703, story #2707). Claude Code exports only to this collector, on
`127.0.0.1:4318`. The collector removes Bash commands, tool parameters and inputs,
file paths, prompts and user emails **before** any telemetry leaves the machine.

| File | What it is |
|---|---|
| [`collector.yaml`](./collector.yaml) | Receiver (OTLP/HTTP, loopback only), the allowlist redaction chain, delta temporality, batch, and the default `file/logs` and `file/metrics` exporters. Each signal has its own exporter: a shared one lost the logs on shutdown |
| [`exporter-s3.yaml`](./exporter-s3.yaml) | Overlay that swaps the exporters for `awss3/logs` and `awss3/metrics`. The redaction chain is unchanged |
| [`../scripts/otelcol-install.sh`](../scripts/otelcol-install.sh) | Installs `otelcol-contrib`, pinned by version and sha256 |
| [`../scripts/lib/otel-attrs.sh`](../scripts/lib/otel-attrs.sh) | Builds `OTEL_RESOURCE_ATTRIBUTES` (`source`, `persona`, `ring`, `github.*`, `tier`) |
| [`athena/`](./athena/README.md) | Athena DDL, the daily Parquet conversion SQL and the saved held-run skill-and-cost query (#2710). Run by [`../scripts/otel-parquet.sh`](../scripts/otel-parquet.sh) from `.github/workflows/otel-parquet.yml` |
| [`../scripts/otel-laptop-setup.sh`](../scripts/otel-laptop-setup.sh) | Maintainer laptops (#2712): writes the Claude Code managed-settings `env` block, guards against any non-loopback OTLP endpoint, and runs this config with the S3 overlay under the `otel-laptop-ingest` role. See [docs/otel-laptop-setup.md](../docs/otel-laptop-setup.md) |

## Redaction

Redaction is an **allowlist**. The `redaction` processor deletes every resource,
record and datapoint attribute that is not in `allowed_keys`. An attribute added by
a future Claude Code version is therefore dropped until someone allowlists it. Around
the allowlist:

- `transform/extract` copies `skill_name`, `mcp_server_name` and `mcp_tool_name` out
  of `tool_parameters` before that attribute is dropped. It copies a value only when
  it is a plain identifier.
- `blocked_values` masks email-, credential- and path-shaped text inside the values it keeps.
- `transform/sanitize` replaces `error` text with `redacted`, blanks any log body
  that is not a `claude_code.<event>` name, and clears scope attributes.
- Identifier-style keys (`skill.name`, `agent.name`, `tool_name`, `mcp_*` ...) keep a
  value only when it is a plain identifier: structured values and path-shaped values
  (one slash, backslash) are dropped. `error` is replaced on resources and datapoints too.
- `effort`, `speed` and `request_status` keep only the values Claude Code documents, and
  `query_source` only a plain identifier (#3039). A new documented value is dropped until
  it is added to its pattern. `tier`, the engine's task tier (#3044), must be a short lowercase word.
- `total_duration_ms` and `hook_event`, the hook timing on `claude_code.hook_execution_complete`
  (#3172), keep only a string of 1 to 7 digits and a hook event name Claude Code documents.
  A new hook event is dropped until it is added to the pattern.
- A metric datapoint carrying exemplars is dropped (`filter/exemplars`), because
  exemplar attributes bypass the allowlist. Claude Code emits none.
- There is no traces pipeline, so spans are refused.

`tests/otel_collector.bats` sends fixture telemetry that carries each sensitive field
through the real pinned binary. It checks that none of those fields survive and
that the allowlisted fields do. Run it with
`scripts/test-local.sh tests/otel_collector.bats`. The first run downloads about
115 MB. Locally the test skips when the binary cannot be fetched; in CI it fails
instead.

To keep a new attribute, add it to `allowed_keys` only if it is safe to publish. The
redacted artifact is public while it exists (ADR-0019, Consequences).

## Running it

```bash
bin="$(scripts/otelcol-install.sh)"

# default transport (ADR-0019 option b, proposed): redacted OTLP-JSON to a file
OTELCOL_FILE_DIR="$RUNNER_TEMP/otel" "$bin" --config otel/collector.yaml   # writes otel-logs.jsonl, otel-metrics.jsonl

# direct to S3: add the overlay; bucket and region come from env (names only)
OTELCOL_S3_BUCKET=... OTELCOL_S3_REGION=... \
  "$bin" --config otel/collector.yaml --config otel/exporter-s3.yaml
```

Enable Claude Code telemetry with `CLAUDE_CODE_ENABLE_TELEMETRY=1`,
`OTEL_LOGS_EXPORTER=otlp`, `OTEL_METRICS_EXPORTER=otlp` and `OTEL_LOG_TOOL_DETAILS=1`
(skill and MCP names need it; the collector strips the sensitive detail it adds).
Point it at the collector with `OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318`,
`OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf`,
`OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE=delta` (the collector also
converts cumulative sums to delta) and
`OTEL_RESOURCE_ATTRIBUTES="$(otel_resource_attributes)"` (after
`source scripts/lib/otel-attrs.sh`). Stop the collector with `SIGTERM`, which
flushes the batch.

| Variable | Read by | Meaning |
|---|---|---|
| `OTELCOL_OTLP_PORT` | `collector.yaml` | Receiver port (default `4318`). The host is always `127.0.0.1` |
| `OTELCOL_FILE_DIR` | `collector.yaml` | Directory for `otel-logs.jsonl` and `otel-metrics.jsonl` (default: the cwd). It must exist |
| `OTELCOL_S3_BUCKET`, `OTELCOL_S3_REGION`, `OTELCOL_S3_PREFIX` | `exporter-s3.yaml` | S3 target. Set them from Actions secrets or variables. Never commit the values |
| `OTELCOL_CACHE_DIR` | `otelcol-install.sh` | Tarball and binary cache |
| `OTEL_SOURCE`, `OTEL_PERSONA`, `OTEL_TIER`, `OTEL_JOB_WORKFLOW_REF`, `PR_NUMBER`, `ISSUE_NUMBER`, `GITHUB_*` | `otel-attrs.sh` | Resource attributes (see the lib header for the ring fallback) |

## Workflow wiring and timeouts (story 5, #2708)

The `dispatch` job of `.github/workflows/dev-lead-reusable.yml` runs the collector in
four advisory steps:

1. "Start OTel collector" installs and starts the collector in the background.
2. "Enable Claude Code telemetry" writes the Claude Code env to `$GITHUB_ENV`, and only
   once the collector listens.
3. "Flush OTel collector" (`if: always()`) stops the collector.
4. "Upload OTel telemetry" (`if: always()`) uploads the output as the artifact
   `otel-<run_id>-<attempt>` (only the two collector files), kept for 1 day.

`tests/otel_dev_lead_wiring.bats` checks the steps. Telemetry must never fail or
stall a run (ADR-0019 decision 6), so the steps use these values:

- The collector start step: `continue-on-error: true`, `timeout-minutes: 1`.
- The flush step (`SIGTERM`, then wait): `if: always()`, `continue-on-error: true`,
  `timeout-minutes: 2`.
- The shutdown drain is bounded in config. The batch processor flushes at most 5 s
  of data. An S3 upload times out after 30 s and stops retrying after 60 s.

The `run` job of `.github/workflows/persona-runner-reusable.yml` (#2711) has the same
steps, with `persona` set from its `persona` input, plus "Record persona run outcome"
(`if: always()`), the #2709 outcome record with the dev-lead-only fields
(`hold_applied`, `fallback`, `fallback_reason`, `termination`, `stage_*`) null. The same test file checks them.
The central shipper below accepts persona runs under their own provenance rule (#2751):
this repository only, `repository_dispatch`, default branch, exact caller
`.github/workflows/persona-runner.yml`, with `persona-runner-reusable.yml` referenced.
A provenance reject writes a final `rejected` marker, so persona attempts from before
that change stay `rejected` and are not recovered; their telemetry stays only in the
1-day GitHub artifact.

Accepted risk: the persona model reads untrusted comment text and runs Bash as the
same user as the collector, so it could write into `out/otel-*.jsonl` directly and
bypass the collector. The shipper re-validates and re-redacts every artifact before
S3, which is the backstop (dev-lead has the same shape).

## Central shipper (story #2728)

`.github/workflows/otel-shipper.yml` is one of the pipeline's two OIDC principals
(the other is the Parquet conversion, `otel-parquet.yml`, with its own Environment;
ADR-0019 decision 9, option b). Every 3 hours (at :17), its `ship` job sweeps the
`otel-<run_id>-<attempt>` artifacts across the org and writes them to S3. The job
declares the `otel-shipper` Environment and is the only job with `id-token: write`.
To read the artifacts it uses the org PAT that `token-report.yml` uses. That token is broad, not
read-only; the shipper uses it only for Actions reads (a fine-grained Actions-read
token is a follow-up).
The logic is in [`scripts/otel-shipper.sh`](../scripts/otel-shipper.sh) and
[`scripts/otel-ship-validate.py`](../scripts/otel-ship-validate.py), tested by
`tests/otel_shipper.bats`.

Every artifact is untrusted. One is shipped only when all of these hold:

1. The name is `otel-<run_id>-<attempt>` (or that with `-push`, the push job's outcome
   record, whose object and marker keys keep the suffix), and the run id in the name matches the
   listing's `workflow_run.id`.
2. The run comes from the repository itself, not a fork.
3. The listed size is under `SHIP_MAX_ARTIFACT_BYTES`.
4. The Actions API shows a run that satisfies one per-caller rule from
   `SHIP_PROVENANCE_RULES` (`referenced_workflows`; not started by Dependabot). Each
   rule names the caller's own workflow path and the reusable it must reference:
   - **dev-lead:** `dev-lead-reusable.yml` from this repository at a channel tag
     (`dev-lead/v<N>-<channel>`), called from `.github/workflows/dev-lead.yml` or
     `.github/workflows/agent-ingress.yml`;
   - **persona runner:** `persona-runner-reusable.yml`, called from
     `.github/workflows/persona-runner.yml`, in this repository only, on
     `repository_dispatch`, on the default branch.

   The API cannot say which job of a run uploaded an artifact, and callers also run
   on `pull_request` from the PR branch, so a branch could add a job that uploads
   an `otel-<id>-<attempt>` artifact next to a legitimate call. This check is not
   a proof of origin; the payload re-validation in step 5 is the backstop.
5. The validator accepts it:
   - the entries are only `otel-logs.jsonl` and/or `otel-metrics.jsonl`;
   - the uncompressed size is under the cap;
   - every line is an OTLP/JSON request with no unknown field;
   - **re-redacting it with the rules read from `collector.yaml` changes
     nothing.**

The rules are read from `collector.yaml`, not copied: `allowed_keys`,
`blocked_values` and every `transform/sanitize` statement. Real collector output is
a fixed point of those rules, so any change means the artifact carries something the
collector removes, and it is rejected. A sanitize statement shape the validator does
not know is a config error, so the shipper ships nothing until the validator learns
it. **When you add a statement here, run `scripts/test-local.sh tests/otel_shipper.bats`.**

S3 layout (the shipper role can write nothing else; the factory results below add
`raw/source=factory/`):

```
raw/source=ci/dt=<artifact created date>/signal=logs/<owner>.<repo>.<run_id>-<attempt>.jsonl
raw/source=ci/dt=<artifact created date>/signal=metrics/<owner>.<repo>.<run_id>-<attempt>.jsonl
state/shipper/<owner>/<repo>/<run_id>-<attempt>.json    marker: outcome shipped | rejected
```

The marker is written after the data, so an attempt with a marker is never
downloaded again. A failed upload leaves no marker, and the next sweep overwrites
the same keys. Some rejects are marked (provenance and validation), so the artifact
is not downloaded again. Cheap rejects (name, fork, run id, listed size) are not
marked: before the run is verified, a marker could pre-empt a real run. A marker is
final for that attempt: a reject for the uncompressed size is marked too, so raising
`SHIP_MAX_ARTIFACT_BYTES` later does not reach an attempt already marked `rejected`.
Transient failures (listing, run look-up, download, a local read error) are retried
on the next sweep, but only while the artifact is unexpired and inside the lookback
window; once it expires it is not listed and is never shipped. Each sweep
is capped at `SHIP_MAX_ARTIFACTS` downloads and `SHIP_MAX_SWEEP_BYTES`, and anything
over the cap is deferred.

**Dry-run** is the default. It makes no AWS call: no marker read and no write. The
workflow runs live only when the Environment secrets `OTEL_SHIPPER_ROLE_ARN` and
`OTEL_S3_BUCKET` and the variable `OTEL_AWS_REGION` are set and the role was assumed. A
`workflow_dispatch` with `dry_run` forces a dry run. To stop shipping (the budget
response in [aws/README.md](./aws/README.md)), disable the workflow.

### Factory Run results (#2755)

The same sweep also ingests each software-factory Run's public Result, using the
contract the factory published in combsmith/software-factory record 1708
(`result/1`, pinned there by
`tests/test_tools.py::Examples.test_the_fields_the_org_reads_of_a_result_stand_as_published`).
Data flows one way only: nothing computed here goes back to the factory or becomes a
Kernel input. Nothing changes in software-factory.

- **Token.** Every factory read (the repository's default branch, the artifact
  listing, the run look-up and the download) uses `OTEL_SF_READ_TOKEN`. Since #2765
  this is a 1-hour installation token the workflow mints each run with
  `actions/create-github-app-token`, from an org-owned GitHub App (Actions: read and
  Metadata: read, installed on combsmith/software-factory only). The mint asks for
  `permission-actions: read` on `software-factory` only. No personal token is
  involved, and there is nothing to rotate yearly. The App is configured by two
  `otel-shipper` Environment settings (names only; this repository is public): the
  variable `OTEL_SF_APP_CLIENT_ID` and the secret `OTEL_SF_APP_PRIVATE_KEY`. The
  broad org token is never used for factory reads. When either setting is unset,
  the mint is skipped and so is the factory part: the summary says so in one line,
  with no WARN. A failed mint also skips the factory part and does not fail the
  CI-artifact sweep.
- **Artifact.** Only the artifact named exactly `result`. `reader-outcome` and the
  Run's other artifacts are never listed.
- **Provenance**, the `factory` rule in `SHIP_PROVENANCE_RULES` (`"artifact": "result"`).
  The rule applies to `result` artifacts only. The dev-lead and persona rules apply
  to `otel-*` only. All of these must hold: the repository is
  `combsmith/software-factory`, both in the listing and in the run's
  `repository.full_name`; the run's `path` is exactly `.github/workflows/run.yml`;
  `event` is `workflow_dispatch`; the head repository is the repository (not a
  fork); `head_branch` is the default branch; and `referenced_workflows` has
  `combsmith/software-factory/.github/workflows/run-jobs.yml` at a ref matching
  `^(refs/tags/)?factory/v[0-9]+-[a-z0-9]+$` (a factory channel tag).
- **Validation**, by
  [`scripts/otel-ship-validate-result.py`](../scripts/otel-ship-validate-result.py).
  It reads only `result.json` and `result.sha256`, at the root of the artifact,
  because the Run's jobs upload the folder `result/` as the artifact. The digest
  file must read `sha256:<hex>` and match. `bundle.patch` and every other member
  are never opened. It keeps `schema` (`result/1`, anything else rejects), `run`,
  `release`, `status`, `reason`, `usage.*` except `session`, and the counts of
  `findings`, `dispositions`, `coverage` and `shown`. Codes must match
  `^[a-z0-9_.:-]{1,64}$`. Code sets are open and are not enumerated. A type,
  nullability or required-field change in a kept field is `result/2` and rejects.
  `usage.session`, Finding paths, Effect bodies and other free text are never
  written.
- **Store.** One normalized JSON line per Run:

  ```
  raw/source=factory/dt=<artifact created date>/<owner>.<repo>.<run_id>-<artifact_id>.jsonl
  state/shipper/<owner>/<repo>/result-<artifact_id>.json   marker: outcome shipped | rejected
  ```

  It is read in place by the Athena table `factory_runs`
  ([`athena/ddl/50-factory_runs.sql`](./athena/ddl/50-factory_runs.sql)).
  The saved query is
  [`athena/queries/factory-runs-per-day.sql`](./athena/queries/factory-runs-per-day.sql).

Tested by `tests/otel_factory_results.bats`. Per-Finding outcomes, from
combsmith/software-factory-control-room, are out of scope here.

## Run outcome record (story 6, #2709)

Before the flush, "Record dev-lead run outcome" (`if: always()`,
`continue-on-error: true`, `timeout-minutes: 1`) sends the dispatch job's OTLP log
record to the collector. It has `event.name=dev_lead.run_outcome` and the story-4 resource
attributes, so it joins the session telemetry on `github.run_id`. Its attributes:

| Attribute | Value | Source |
|---|---|---|
| `dev_lead.conclusion` | `success`, `failure` or `cancelled` (the job status when the step runs) | `job.status` |
| `dev_lead.hold_applied` | bool: a hold label landed in the dispatch job, by a PR escalation or an issue-run escalation. Null when the run handed off to the push job, which can still apply a hold after this record is sent | `HOLD_LABEL_APPLIED_FILE` (`scripts/lib/hold-label.sh`) |
| `dev_lead.engines_used` | e.g. `claude,gemini`: every engine the writer called, including one whose call failed (#2747). A triage or rubber-duck call is listed only when it succeeds. An engine skipped before any call is not listed | `ENGINE_INVOCATION_LOG_FILE` (`scripts/engine.sh`, each engine the writer called and whether it `served` or `failed`), then the token ledger `TOKEN_LOG_FILE` |
| `dev_lead.fallback` | bool: the writer passed over at least one engine. It does not mean another engine served the run: `dev_lead.engines_used` lists every engine the writer called, failed ones included, and `dev_lead.conclusion` tells whether the run succeeded | `ENGINE_FALLBACK_LOG_FILE` (`scripts/engine.sh`) |
| `dev_lead.fallback_reason` | e.g. `claude:rate-limited`: each engine passed over, and why | the same file |
| `dev_lead.intent` | the run's intent, e.g. `fix-reviews` (#3114) | the classify step's output |
| `dev_lead.cc_blocks` | int: how many times the claim-correction Stop hook blocked in a fix-reviews pass. Absent when the hook did not run (off, no Claude hop served, or no heartbeat), so 0 always means "ran and never blocked" | `CLAIM_CORRECTION_OUTCOME_FILE` (`scripts/lib/claim-correction.sh`) |
| `dev_lead.cc_verdict` | the fix-reviews terminal status, with the hook on or off: `applied`, `partial`, `not-applied`, `no-changes`, `blocked` (hard blockers or an unresolved thread left a retry marker) or `failed` (the pass exited non-zero, or a push guard refused it). Absent when the pass posted no status, for example when every engine was rate-limited | the same file |
| `dev_lead.rate_limit_source` | `structured`, `regex` or `both`: what classified the run's first rate-limited Claude hop. Absent beside a `claude:rate-limited` fallback when nothing classified a hop's error: the headroom check skipped Claude before any call, or the CLI itself exited 2 | `ENGINE_RATE_LIMIT_SOURCE_FILE` (`scripts/engine.sh`) |
| `dev_lead.termination` | how the last engine stage ended: `completed`, `timeout`, `killed`, `error` or `job_timeout` ([definitions](./athena/README.md#how-a-run-ended)). A stage timeout is escalated gracefully, so `dev_lead.conclusion` can be `success` beside `timeout` (#3151) | `ENGINE_STAGE_LOG_FILE` (`scripts/engine.sh`, each writer call's start, budget and exit code), with the job's status, start and `timeout-minutes` |
| `dev_lead.stage_tier` | the tier whose budget bounded that stage. Every dev-lead stage runs under `ACTION_TIMEOUT_SEC`, so `action`, whatever model tier it used | the same file |
| `dev_lead.stage_budget_sec` | int: that budget, in seconds | the same file |
| `dev_lead.stage_elapsed_sec` | int: how long the stage ran, in seconds | the same file |

**A handoff has two records (#3114).** The dispatch job cannot see the verdict of a
pass it hands to the push job, so its record leaves `cc_blocks` and `cc_verdict` out.
The push job writes a second record with the same `github.run_id` and
`github.run_attempt`: the intent, the two claim-correction fields and its own
`conclusion`. So group by run before counting runs. The push job starts and flushes the
collector with the dispatch job's own steps, sends the record from "Record push outcome",
and uploads the output as `otel-<run_id>-<attempt>-push`.

**Records from before #3209 can carry test fixtures.** A dev-lead session inherited the
fallback, hold and claim-correction files, so the bats suites it ran in this repository
wrote to them. In those records `fallback`, `fallback_reason`, `hold_applied` and
`cc_verdict` may not describe the run. The fix applies to a ring once its channel tag has it.

`scripts/lib/dev-lead-outcome.sh` builds the record (pure). An input the step
cannot know (a missing or malformed value, or the hold of a run that handed off to
the push job) is null in the record and is left out of the OTLP attributes. A
sidecar that is configured but absent means nothing happened, so it is `false`. The record is sent even when
no Claude session ran (a full fallback). With no collector running (a failed start), it is only printed to the job log.
Skip runs and enable-auto-merge runs start no collector, so they ship no record. Merge or revert is not known at
job end and is not recorded. `tests/dev_lead_outcome.bats` covers the builder, the
step, and the record passing through the real collector.

## Parquet and Athena (story #2710)

Once a day, `.github/workflows/otel-parquet.yml` rewrites the last 7 event-date
partitions of three Parquet tables from `raw/`: `session_events`, `metrics` and
`run_outcomes` (the outcome record above). It uses Athena `INSERT INTO`
(ADR-0019 decision 10). The saved query
`athena/queries/held-runs-skills-cost.sql` joins `claude_code.skill_activated`
events and `claude_code.cost.usage` to the held outcome records on `run_id`. See
[athena/README.md](./athena/README.md) for the tables, the apply steps and the
cost against the $50 ceiling.

## Known limits

### CI rarely shows `claude_code.api_error`: the pipeline keeps it (#3039)

Checked on 2026-12-27 with Claude Code 2.1.358 and otelcol-contrib 0.166.0. The cause is not
the collector, the allowlist or the shipper:

- **Every stage keeps the event.** The CLI was run as CI runs it (`--print`, the same export
  settings) against a local stub API. A 429 usage limit, a 529 and a refused connection each
  reached the collector's output as `api_error` with `attempt`, and with `status_code` when
  there was an HTTP answer. The shipper's validator accepted the file.
  `tests/otel_collector.bats` pushes an `api_error` through both.
- **Claude Code logs `api_error` only when it gives up on a request.** A request that succeeds
  on a retry logs none. By default it retries 10 times, so a session that the stage
  timeout kills while it is still retrying logs none either.
- **The sampled runs had no failed request.** The 30 CI artifacts then unexpired held 351
  `api_request` events and no `api_error`.

So no `api_error` for a CI run means no request finally failed before the session ended. It
does not mean that nothing was retried. Do not read `dev_lead.fallback_reason` as a count of API errors: six of
those runs recorded `claude:rate-limited` although their only session had no failed request.

### CI agents invoke no skills, so the saved query's skill column is empty (#2790)

The 2026-12-06 to 12-08 store held no `claude_code.skill_activated` events and
no `skill_name`. The cause is that the agents never call a skill. The pipeline
does not lose skill events. Checked with Claude Code 2.1.341 and otelcol-contrib
0.166.0:

- **Every stage keeps the event.** Claude Code emits `skill_activated` with
  `skill.name` (also `skill.source` and `invocation_trigger`, which the allowlist
  drops). The collector keeps `event.name` and `skill.name`, and lifts
  `skill_name` out of `tool_parameters` onto the `Skill` tool's `tool_decision`
  and `tool_result`. The shipper's re-validation accepts that output unchanged.
  `athena/convert/session_events.sql` maps `skill.name` or `skill_name` to
  `skill_name`. `tests/otel_collector.bats` pushes a `skill_activated` fixture
  through the collector and the validator.
- **dev-lead loads no repository or plugin skills.** `scripts/engine.sh` runs every
  Claude hop with `--setting-sources user`, so project skills (`.claude/skills`)
  are not loaded. A `Skill` call for one fails with "Unknown skill", and Claude
  Code then emits **no** `tool_decision`, `tool_result` or `skill_activated`.
  Runners have no user skills. The persona runner does not pass the flag, but it
  runs in a checkout of this repository, which has no `.claude/skills`. The five plugins every CI run loads (the
  `plugin_loaded` events) ship no skills (`skill_path_count` 0; that attribute is
  not on the allowlist).
- **Only bundled skills remain.** They do emit `skill_activated` under
  `--setting-sources user` (`skill.source` `bundled`), but no dev-lead or persona
  prompt asks for one.

So `held-runs-skills-cost.sql` returns empty `skills_in_order` for CI runs. That
is correct, not a fault. It will fill in once the agents load and call skills.
Laptop sessions emit the event whenever a skill is used; the 15 sessions in the
window used none.
