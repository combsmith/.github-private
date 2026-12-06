# Maintainer-laptop telemetry setup

Story #2712 of epic #2703, built to
[ADR-0019](./architecture/adr/0019-agent-session-observability-pipeline-on-aws.md).

Interactive Claude Code sessions on a maintainer laptop are covered by v1 the
same way CI sessions are. Claude Code exports only to a local collector on
`127.0.0.1:4318`. The collector runs the **same** [`otel/collector.yaml`](../otel/collector.yaml)
as CI, with the [`otel/exporter-s3.yaml`](../otel/exporter-s3.yaml) overlay, and
redacts Bash commands, tool parameters, file paths, prompts and user emails
before anything leaves the laptop. There is no laptop copy of the config.
[`scripts/otel-laptop-setup.sh`](../scripts/otel-laptop-setup.sh) does the
setup. Supported on macOS and Linux.

This repository is public. The account ID, role ARN, bucket, region and any SSO
start URL live only in your shell profile and `~/.aws/config`. Never commit them.

## Why a guard: direct export skips redaction

If Claude Code points straight at a cloud OTLP endpoint, it skips the collector,
and the redaction with it (ADR-0019, "Laptop redaction can be bypassed"; gap 5
of the decision record). There are two defences:

1. **Local guard.** `otel-laptop-setup.sh check` fails when any OTLP endpoint is
   not loopback. That covers `OTEL_EXPORTER_OTLP_ENDPOINT` and the per-signal
   `_LOGS_`, `_METRICS_` and `_TRACES_` endpoints, in the managed settings,
   `~/.claude/settings.json`, any settings file you pass it, and your shell
   environment. `run` runs the guard and refuses to start the collector when it
   fails.
2. **No direct ingest in IAM** (story #2706). The role `otel-laptop-ingest` is
   the **only** laptop ingest path. It is the only principal that can write
   `raw/source=laptop/*`, it can only be assumed from the desk IAM user, and it
   cannot read anything. Claude Code itself holds no AWS credential. So telemetry
   that does not go through the collector has nowhere to land. (The story's
   original "SSO permission set" became this role, because the root user cannot
   assume roles. See `otel/aws/README.md`.)

## What the managed settings contain

On Pro/Max there are no claude.ai server-managed settings, so the system-level
`managed-settings.json` is the only central control on a laptop:

| OS | Path |
|---|---|
| macOS | `/Library/Application Support/ClaudeCode/managed-settings.json` |
| Linux | `/etc/claude-code/managed-settings.json` |

`otel-laptop-setup.sh settings` prints this `env` block (port from
`OTELCOL_OTLP_PORT`, default `4318`):

| Variable | Value | Why |
|---|---|---|
| `CLAUDE_CODE_ENABLE_TELEMETRY` | `1` | Turns telemetry on |
| `OTEL_LOG_TOOL_DETAILS` | `1` | Skill and MCP names need it. The collector strips the sensitive detail it adds |
| `OTEL_METRICS_EXPORTER`, `OTEL_LOGS_EXPORTER` | `otlp` | Managed **selectors**: without them a developer could still turn a signal off or switch it to the console exporter |
| `OTEL_TRACES_EXPORTER` | `none` | The collector has no traces pipeline |
| `OTEL_EXPORTER_OTLP_PROTOCOL` | `http/protobuf` | The collector listens on OTLP/HTTP only |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | `http://127.0.0.1:4318` | The local collector |
| `OTEL_EXPORTER_OTLP_{LOGS,METRICS,TRACES}_ENDPOINT` | `http://127.0.0.1:4318/v1/<signal>` | A per-signal endpoint overrides the base one, so all of them are pinned |
| `OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE` | `delta` | Matches CI |
| `OTEL_RESOURCE_ATTRIBUTES` | `source=claude-code-laptop` | The analytics tell laptops apart from CI by this value |

Managed `OTEL_EXPORTER_OTLP_*` values replace conflicting variables a developer
sets, at Claude Code startup. `write-settings` merges the block into an existing
file and keeps its other keys and other `env` entries.

**`user.email` is left alone on purpose.** Claude Code emits it, and the shared
collector's allowlist drops it (`user.email` is not in `allowed_keys`, and
`tests/otel_laptop.bats` checks that it stays out). The setup does not try to
suppress or rewrite it.

**OTel exporter changes take effect at the next Claude Code launch.** Restart
any running sessions after `write-settings`.

## One-time setup

1. **Toolchain.** You need `jq`, `curl`, `tar` and the `aws` CLI. On macOS, run
   `brew bundle --file=Brewfile` (it also installs the GNU tools that
   `scripts/test-local.sh` needs). On Linux, use your package manager.

2. **AWS profile for the ingest role.** In `~/.aws/config` on the laptop (not in
   this repository), add a profile that assumes `otel-laptop-ingest` from your
   desk credentials:

   ```ini
   [profile otel-laptop-ingest]
   role_arn = arn:aws:iam::<account-id>:role/otel-laptop-ingest
   source_profile = <desk-profile>
   region = <region>
   ```

   `<desk-profile>` holds the desk IAM user's credentials (the
   `LaptopPrincipalUserName` parameter, default `sf-desk`). If that profile gets
   its credentials from IAM Identity Center (AWS SSO), run
   `aws sso login --profile <desk-profile>` when its session expires. Do not use
   a root session: root cannot assume roles. To use another profile name, set
   `OTEL_LAPTOP_AWS_PROFILE`.

3. **Bucket and region** go in your shell profile, names only in this repo:

   ```sh
   export OTELCOL_S3_BUCKET=<bucket>
   export OTELCOL_S3_REGION=<region>
   ```

4. **Install the collector and write the managed settings.** Install the
   collector as yourself. Only the managed-settings file needs root, and `-E`
   keeps `OTELCOL_OTLP_PORT` if you set one:

   ```sh
   scripts/otelcol-install.sh >/dev/null
   sudo -E scripts/otel-laptop-setup.sh write-settings
   ```

   The first command installs the pinned `otelcol-contrib`, checked by version
   and sha256. The second merges the `env` block into `managed-settings.json`
   and runs the guard. If you can write the managed path without `sudo`,
   `scripts/otel-laptop-setup.sh install` runs both.

## Every session

Start the collector before Claude Code, and leave it running:

```sh
scripts/otel-laptop-setup.sh run
```

`run` does the following, in order:

1. Runs the guard.
2. Checks with `aws sts get-caller-identity` that the profile resolves to the
   `otel-laptop-ingest` role.
3. Clears any static `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and
   `AWS_SESSION_TOKEN` in its environment, so the profile is used.
4. Sets `OTELCOL_S3_PREFIX=raw/source=laptop`, the only prefix the role can
   write.
5. Runs `otelcol-contrib --config otel/collector.yaml --config otel/exporter-s3.yaml`
   in the foreground.

Stop it with Ctrl-C or `SIGTERM`, which flushes the batch. To keep it running,
wrap the same command in a launchd agent (macOS) or a systemd user unit (Linux)
that exports `OTELCOL_S3_BUCKET` and `OTELCOL_S3_REGION`.

If the collector is not running, Claude Code's exports fail quietly and the
session is simply not recorded. Nothing is sent anywhere else.

Run the guard on its own at any time. Pass project settings files to include
them:

```sh
scripts/otel-laptop-setup.sh check .claude/settings.json .claude/settings.local.json
```

The guard accepts `http(s)://` with host `127.0.0.1`, `localhost` or `[::1]`, an
optional port and an optional path. It refuses everything else, including
look-alike hosts (`127.0.0.1.example.com`), userinfo (`http://127.0.0.1@host`),
queries, fragments and `0.0.0.0`.

## Tests

```sh
scripts/test-local.sh tests/otel_laptop.bats
shellcheck scripts/otel-laptop-setup.sh
```

The suite stubs the collector and the `aws` CLI, so it needs no network and no
AWS access. On macOS, run it through `scripts/test-local.sh` after
`brew bundle --file=Brewfile`.

Antigravity sessions are out of scope (v2).
