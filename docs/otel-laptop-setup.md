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
2. **No cloud OTLP receiver exists.** This is the real guard against bypassing
   the collector: Claude Code speaks OTLP, and the only OTLP receiver anywhere is
   the local collector, so it cannot export anywhere else. IAM is a narrower
   backstop, not a barrier. The template (story #2706) grants laptop writes to
   `raw/source=laptop/*` only through the write-only role `otel-laptop-ingest`,
   which cannot read anything. It does **not** stop a local process that holds
   the desk credentials: that process can assume the role and write directly,
   and the bucket has no Deny for other principals. (The story's original "SSO
   permission set" became this role, because the root user cannot assume roles.
   See `otel/aws/README.md`.)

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
| `OTEL_EXPORTER_OTLP_{LOGS,METRICS,TRACES}_PROTOCOL` | `http/protobuf` | A per-signal protocol overrides the base one, so all are pinned; `check` fails on any other value |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | `http://127.0.0.1:4318` | The local collector |
| `OTEL_EXPORTER_OTLP_{LOGS,METRICS,TRACES}_ENDPOINT` | `http://127.0.0.1:4318/v1/<signal>` | A per-signal endpoint overrides the base one, so all of them are pinned |
| `OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE` | `delta` | Matches CI |
| `OTEL_RESOURCE_ATTRIBUTES` | `source=claude-code-laptop` | The analytics tell laptops apart from CI by this value |

Managed `OTEL_EXPORTER_OTLP_*` values replace conflicting variables a developer
sets, at Claude Code startup. `write-settings` merges the block into an existing
file and keeps its other keys and other `env` entries. It first copies an
existing file to `managed-settings.json.bak.<timestamp>`.

### Desk-session persona (`otelHeadersHelper`, #2714)

CI runs carry a persona (`dev-lead`, `qa-lead`…); desk sessions used to carry
none. The generated document also sets the top-level key `otelHeadersHelper` to
`otel-desk-persona.sh`, which `write-settings` installs beside the managed file
(root-owned like it; `uninstall-settings` removes both). Claude Code runs the
helper at startup and periodically, in the session's working directory, and
sends its output as the OTLP request header `x-otel-persona`. The collector
copies that header into the `persona` resource attribute only when the session
did not set a persona itself (`resource/desk_persona`, action `insert`), and
then sanitizes it like any persona.

The label, first match wins:

| Source | Example |
|---|---|
| `CLAUDE_OTEL_PERSONA` in the session's environment | `CLAUDE_OTEL_PERSONA=factory-orchestrator claude` |
| The first line of the nearest `.claude/otel-persona` file, walking up from the working directory | `echo factory-orchestrator > ~/repos/software-factory/.claude/otel-persona` |
| `desk:<repository>`: the main repository's directory name (a worktree reports its parent) | `desk:.github-private` |
| Otherwise | `desk` |

`.claude/otel-persona` is a local file: keep it out of git. This repository
ignores it in `.gitignore`; in any other repository add it to
`.git/info/exclude` (local to the clone, never committed).

A label keeps only `[A-Za-z0-9._:-]`, at most 64 characters, so it can never
carry a path. The helper never fails: on any error the label is `desk`. Subagents
inherit their session's label; the `agent.name` attribute tells them apart.

**`user.email` is left alone on purpose.** Claude Code emits it, and the shared
collector's allowlist drops it (`user.email` is not in `allowed_keys`, and
`tests/otel_laptop.bats` checks that it stays out). The setup does not try to
suppress or rewrite it.

**OTel exporter changes, and the persona helper, take effect at the next Claude Code launch.** Restart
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
   `LaptopPrincipalUserName` parameter, default `sf-desk`, an IAM user). Keep
   them current. The role trusts only that IAM user, so an IAM Identity Center
   (AWS SSO) session cannot assume it. Do not use a root session either: root
   cannot assume roles. To use another profile name, set
   `OTEL_LAPTOP_AWS_PROFILE`.

3. **Bucket and region** go in your shell profile, names only in this repo:

   ```sh
   export OTELCOL_S3_BUCKET=<bucket>
   export OTELCOL_S3_REGION=<region>
   ```

4. **Install the collector and write the managed settings.** Install the
   collector as yourself. Only the managed-settings file needs root. Pass just
   the variable it needs (not `sudo -E`, which carries your whole environment
   and `PATH` into a root run):

   ```sh
   scripts/otelcol-install.sh >/dev/null
   sudo OTELCOL_OTLP_PORT="${OTELCOL_OTLP_PORT:-4318}" scripts/otel-laptop-setup.sh write-settings
   ```

   Add `--dry-run` to `write-settings`, `install-agent` or `install` to print
   the target path, the merged document and the LaunchAgent plist without
   writing anything.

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

Stop it with Ctrl-C or `SIGTERM`, which flushes the batch.

### Keep it running (macOS LaunchAgent)

Sessions outside an open terminal are lost unless the collector runs on its own.
`install-agent` writes `~/Library/LaunchAgents/dev.combsmith.otel-laptop-collector.plist`
for your user (never root; it refuses to run as root) with `RunAtLoad`,
`KeepAlive`, `ProgramArguments` `[scripts/otel-laptop-setup.sh, run]`, logs under
`~/Library/Logs`, and an `EnvironmentVariables` block holding the bucket, region,
profile and port, because launchd does not read your shell profile. It then
loads it with `launchctl bootstrap gui/$UID`:

```sh
export OTELCOL_S3_BUCKET=<bucket> OTELCOL_S3_REGION=<region>   # read now, written to the plist
scripts/otel-laptop-setup.sh install-agent --dry-run            # review first
scripts/otel-laptop-setup.sh install-agent
```

The plist lives in your home directory, not in this repository. To stop it and
remove the plist, run `scripts/otel-laptop-setup.sh uninstall-agent`
(`launchctl bootout`). On Linux, wrap `run` in a systemd user unit that exports
the same variables.

### Uninstall the managed settings

`sudo OTELCOL_OTLP_PORT="${OTELCOL_OTLP_PORT:-4318}" scripts/otel-laptop-setup.sh uninstall-settings`
removes only the generated keys from the managed file's `env` block (after
backing it up) and leaves every other key and entry.

If the collector is not running, Claude Code's exports fail quietly and the
session is simply not recorded. Nothing is sent anywhere else.

Run the guard on its own at any time. Pass project settings files to include
them:

```sh
scripts/otel-laptop-setup.sh check .claude/settings.json .claude/settings.local.json
```

The guard accepts `http(s)://` with host `127.0.0.1` or `[::1]` (not `localhost`, which an `/etc/hosts` entry can remap), an
optional port and an optional path. It refuses everything else, including
look-alike hosts (`127.0.0.1.example.com`), userinfo (`http://127.0.0.1@host`),
queries, fragments and `0.0.0.0`.

## Blocked-session phone alerts (`alerts`, #2815)

An unattended session that waits on you should reach your phone within a
minute, whichever agent harness it runs in. Each harness has its own phone
channel, and no hook can trigger it (Claude Code pushes only through Remote
Control; Antigravity's hooks have no permission or notification event). So the
alert is a **per-harness adapter** that turns the harness's native channel on.
There is no shared transport, and none is added without a maintainer decision.

```sh
scripts/otel-laptop-setup.sh alerts --dry-run     # review the targets first
scripts/otel-laptop-setup.sh alerts               # default: installed, onboarded harnesses
ALERT_HARNESSES=claude scripts/otel-laptop-setup.sh alerts
```

Run it as yourself, not with `sudo`: the adapters write your user settings. It
refuses to run as root and under `GITHUB_ACTIONS=true`, because it is for laptops
only. Re-running it is safe. A file that already holds the keys is not rewritten.
Otherwise the existing file is first copied to `<file>.bak.<timestamp>`, and only
the adapter's keys change. Each backup name is unique, so earlier backups are kept.
Stop Claude Code and any other editor of the settings file before running it:
the write checks for a concurrent save but holds no lock, so a save made in its
last instant can be lost from both the file and the backup.

### Selection

| `ALERT_HARNESSES` | Runs |
|---|---|
| unset or empty | Every adapter whose status is `onboarded` and whose harness is installed |
| `claude,agy` | The named adapters, in that order. An `experimental` adapter runs only when it is named here |

A named harness with no adapter, or one not installed on this machine, is
reported and skipped. The other harnesses still run. A harness that has not been
onboarded is never configured by default.

### Adapter contract

One file per harness: `scripts/hooks/alerts/<name>.sh`, where the name is lower
case (`a-z0-9_-`). The setup sources each file in its own subshell. The file sets
four things:

| Part | Meaning |
|---|---|
| `ALERT_ADAPTER_STATUS` | `onboarded` or `experimental` |
| `alert_detect` | Exit 0 when the harness is installed |
| `alert_configure [1]` | Turn the native channel on, idempotently, touching no unrelated key. `1` means a dry run: print, write nothing |
| `alert_verify_steps` | Print the exit-check steps, with the harness CLI version |

The framework, [`scripts/lib/alert-adapters.sh`](../scripts/lib/alert-adapters.sh),
gives adapters `alert_install_keys` (merge top-level keys into a settings file)
and `alert_install_hooks` (merge hook entries without duplicating them; the
groundwork for #2816).

### Onboarding checklist

An adapter moves from `experimental` to `onboarded` only when:

- [ ] the native channel is documented, or proven by the exit check;
- [ ] the permission-prompt and idle-prompt results are recorded below, with the
      CLI version;
- [ ] the adapter has bats tests in `tests/alert_adapters.bats`;
- [ ] a maintainer has confirmed delivery on their phone.

Each further harness is its own onboarding story (Antigravity: #2831).

### Claude Code adapter (`claude`, onboarded)

The adapter is `onboarded`. The exit check below passed on Mac 1, the Mac that
hosts the unattended Remote Control sessions, and the maintainer confirmed
delivery on their phone. A default `alerts` run configures it wherever Claude Code
is installed.

The adapter sets three documented keys
([settings reference](https://code.claude.com/docs/en/settings-reference)) in
`~/.claude/settings.json` (or `$CLAUDE_CONFIG_DIR/settings.json`). It sets them
in the user file because Claude Code ignores a project or local `true` for
`remoteControlAtStartup`.

| Key | `/config` name | Effect |
|---|---|---|
| `remoteControlAtStartup` | Enable Remote Control for all sessions | Remote Control connects at session start |
| `inputNeededNotifEnabled` | Push when actions required | Push for permission prompts and questions |
| `agentPushNotifEnabled` | Push when Claude decides | Push when Claude judges one worth sending |

A push needs all of the following:

- the Claude phone app is signed in to the same account and organization as the
  CLI;
- Remote Control is connected;
- the session uses api.anthropic.com;
- "Push when actions required" is saved to your account: once, in a terminal
  session, run `/config` and turn it on (if it already shows on, toggle it off
  and on). The settings key sets only the displayed row, so a permission-prompt
  push can be missing while `/config` shows on.

Pushes are skipped while you type in the connected terminal.

**Launchd Remote Control hosts.** Sessions served by a `claude remote-control`
server already run under Remote Control. They follow the value saved to your
**account** for "Push when Claude decides", not the settings key. The adapter
leaves launchd plists and server flags alone and prints a one-time step instead:
in a terminal session, run `/config` and turn **Push when Claude decides** on. If
it already shows on, toggle it off and on so that the value is saved to the
account.

### Antigravity adapter (`agy`, experimental, #2831)

The adapter is `experimental` until the exit checks below are recorded. A default
`alerts` run skips it; run it with
`ALERT_HARNESSES=agy scripts/otel-laptop-setup.sh alerts`.

The native channel is Antigravity's **Remote Control**. The CLI has a
`remote-control` daemon subcommand (`start`, `status`, `stop`; seen on 1.5.15).
Third-party guides say Remote Control pushes to the phone when an agent waits
for a tool confirmation or finishes a plan. Google's own documentation for that
push has not been found, so only the exit check proves it.

`configure` runs `agy remote-control status` and, if the daemon is not running,
`agy remote-control start`, then checks that it now reports running. A re-run
with the daemon up changes nothing. It writes no settings file and adds no hook
and no third-party notifier. A CLI without `remote-control` fails with a
message. `--dry-run` prints the start command and runs nothing. Set `AGY_BIN` to
use an `agy` that is not on `PATH`.

Known limits:

- **Hooks cannot carry the alert.** As of 1.5.28, `hooks.json` has no
  permission or notification event and no `http` handler
  (google-antigravity/antigravity-cli#2464). Do **not** hold approvals in a
  `PreToolUse` hook: that is how third-party notifiers work around the missing
  event, and it hides Antigravity's own prompt. If Remote Control does not push
  permission prompts, record the gap.
- **Persistence is unproven.** No documented setting turns Remote Control on
  for every session, so the adapter relies on the daemon. Whether the daemon
  survives a logout or reboot is step 4 of the printed exit check. If it does
  not, rerun `ALERT_HARNESSES=agy` `alerts` after each login (a default run
  skips experimental adapters) and record the gap.

### Exit check (recorded per harness)

The exit check is passed when a forced **permission prompt** and a forced **idle
prompt** each reach the phone in under 60 s. For Antigravity, the second case is
an idle or finished turn, and only the permission-prompt case decides whether
the adapter is `onboarded`. `alerts` prints the steps. Record
each result here with the harness and CLI version it ran on. Record a gap (for
example, idle prompts not pushed) as a gap; do not work around it. Record the
machine as "Mac 1" and "Mac 2", never by hostname, serial or account. This
repository is public.

| Harness | Machine | CLI version | Permission prompt | Idle prompt | Date | Notes |
|---|---|---|---|---|---|---|
| Claude Code | Mac 1 | 2.1.347 | PASS (under 60 s) | PASS (under 60 s) | 2026-12-16 | Settings were already configured; `alerts` made no change. Permission prompt forced with `claude --permission-mode default`, because this Mac's default mode is `bypassPermissions` and never prompts. `remoteControlAtStartup` is written to `~/.claude/settings.json`, so it turns on Remote Control for every Claude Code session that reads that file. A session with another config directory (`CLAUDE_CONFIG_DIR`) is not covered. Delivery confirmed on the phone by the maintainer |
| Claude Code | Mac 2 | not run | not run | not run | 2026-12-16 | Not required. The maintainer onboarded the adapter on the Mac 1 result, because Mac 1 hosts the unattended sessions (#2815) |
| Antigravity | Mac 1 | pending | pending | pending | | Not yet run; also record whether the daemon survives a reboot |
| Antigravity | Mac 2 | pending | pending | pending | | Not yet run; also record whether the daemon survives a reboot |

## Maintainer guard hook (`guards`, #2816)

A Claude Code `PreToolUse` hook on the `Bash` tool that **asks** before a
command breaks one of the maintainer-session rules. The rules used to exist only
as prose in CLAUDE.md and memory; the hook checks them when the command runs.

```sh
scripts/otel-laptop-setup.sh guards --dry-run     # review the target first
scripts/otel-laptop-setup.sh guards
```

The script copies [`scripts/hooks/guards/maintainer-guard.sh`](../scripts/hooks/guards/maintainer-guard.sh)
to `~/.claude/hooks/` (or `$CLAUDE_CONFIG_DIR/hooks/`). It then adds one entry
to `~/.claude/settings.json` with `alert_install_hooks`: matcher `Bash`, an
explicit `timeout`, and `onFailure: "block"`. The settings entry points at the
copy, so a branch switch or a moved clone cannot break it. Re-run `guards` to
update the copy. Re-running is safe: an entry that is already there is not added
twice. Run it as yourself, not with `sudo`. It refuses to run under
`GITHUB_ACTIONS=true`, because `ask` does nothing under `bypassPermissions`,
which is how CI sessions run.

| Rule | Asks before |
|---|---|
| `admin-merge` | `gh pr merge ... --admin` |
| `bare-stash` | a stash with no name: `git stash`, `git stash push` or `git stash save` with no message. `git stash push -m <msg>`, `list`, `pop` and the rest are not asked about |
| `pkill-killall` | `pkill`, `killall` |
| `headful-chrome` | Chrome or Chromium without `--headless`: `google-chrome`, `chromium`, the macOS app binary, `open -a "Google Chrome"` |
| `commit-identity` | `git commit` when the email git would use differs from `MAINTAINER_GIT_EMAIL`. That email is `git config user.email` where the session runs, or a `-c user.email=` or `GIT_*_EMAIL=` override. If `MAINTAINER_GIT_EMAIL` is unset, every commit asks |
| `ansi-c-quoting` | a guarded program in a command that uses `$'...'` quoting. The guard does not decode it, so it asks instead of guessing |
| `too-long` | any command over 32768 characters. It is not scanned |

Every other command gets no decision, and normal permission handling applies.
Set `MAINTAINER_GIT_EMAIL` in your shell profile or in the `env` block of
`~/.claude/settings.json`. It is never written to this repository.

**It is a mistake guard, not a security boundary.** Reading the text of a
command can never be exact. A variable, an alias, a script file or `eval` gets
past it, and quoted text that holds a separator can cause an extra ask. Every
rule that must hold keeps its required check, ruleset or engine-side control
(software-factory decision 0041, discussion #2809). The guard adds no required
check. Its matching avoids the bypass and fail-open patterns in the advisories
cited on #2809. Matching takes linear time: split and compare, with no
backtracking regex. Bad input exits 2, so `onFailure: "block"` applies.

To remove it, delete the `PreToolUse` entry whose command ends in
`maintainer-guard.sh` from `~/.claude/settings.json`, then delete the copied file.

## Tests

```sh
scripts/test-local.sh tests/otel_laptop.bats tests/alert_adapters.bats tests/maintainer_guard.bats
shellcheck -x scripts/otel-laptop-setup.sh scripts/lib/alert-adapters.sh scripts/hooks/alerts/*.sh scripts/hooks/guards/*.sh
```

The suites stub the collector, the `aws` CLI, `claude` and `agy`, so they need no
network and no AWS access. On macOS, run it through `scripts/test-local.sh` after
`brew bundle --file=Brewfile`.

Antigravity telemetry is out of scope (v2, ADR-0019). The Antigravity phone alert
above is a separate thing.
