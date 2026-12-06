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
| [`../scripts/lib/otel-attrs.sh`](../scripts/lib/otel-attrs.sh) | Builds `OTEL_RESOURCE_ATTRIBUTES` (`source`, `persona`, `ring`, `github.*`) |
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
| `OTEL_SOURCE`, `OTEL_PERSONA`, `OTEL_JOB_WORKFLOW_REF`, `PR_NUMBER`, `ISSUE_NUMBER`, `GITHUB_*` | `otel-attrs.sh` | Resource attributes (see the lib header for the ring fallback) |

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
