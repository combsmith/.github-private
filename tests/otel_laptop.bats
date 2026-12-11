#!/usr/bin/env bats
# Tests for scripts/otel-laptop-setup.sh — maintainer-laptop telemetry setup
# (#2712, epic #2703, ADR-0019 "Laptop redaction can be bypassed").
#
# Covers:
#   - the managed-settings `env` generator (`settings`, `write-settings`), and
#     the desk-persona otelHeadersHelper it installs (#2714);
#   - the endpoint guard (`check`): any OTLP endpoint that is not loopback fails,
#     so a direct export to the cloud, which would skip redaction, is refused
#     before Claude Code starts;
#   - `run`: the shared collector config plus the S3 overlay, under the
#     otel-laptop-ingest profile, with the laptop prefix (binary and aws stubbed).
#
# No network: the collector binary and the aws CLI are stubs. Run:
#   scripts/test-local.sh tests/otel_laptop.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/otel-laptop-setup.sh"
  # A private HOME, so the maintainer's real ~/.claude/settings.json is never read.
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "$HOME"
  export CLAUDE_MANAGED_SETTINGS_FILE="${BATS_TEST_TMPDIR}/managed/managed-settings.json"
  # Start from an empty OTel/AWS env, so a variable on the runner cannot leak in.
  unset OTEL_EXPORTER_OTLP_ENDPOINT OTEL_EXPORTER_OTLP_LOGS_ENDPOINT \
    OTEL_EXPORTER_OTLP_METRICS_ENDPOINT OTEL_EXPORTER_OTLP_TRACES_ENDPOINT \
    OTELCOL_OTLP_PORT OTELCOL_S3_BUCKET OTELCOL_S3_REGION OTELCOL_S3_PREFIX \
    OTEL_LAPTOP_AWS_PROFILE OTELCOL_BIN AWS_PROFILE AWS_ACCESS_KEY_ID \
    AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN OTEL_RESOURCE_ATTRIBUTES OTEL_SOURCE
}

# Write a managed-settings file whose env block is the generated one, with
# optional jq edits applied ($1, a jq filter over the whole document).
_managed() {
  local filter="${1:-.}"
  mkdir -p "$(dirname "$CLAUDE_MANAGED_SETTINGS_FILE")"
  bash "$SCRIPT" settings | jq "$filter" > "$CLAUDE_MANAGED_SETTINGS_FILE"
}

# Put stub otelcol-contrib and aws binaries in place. The collector stub records
# its argv and the env that matters; the aws stub prints $AWS_STUB_ARN.
_stubs() {
  STUB_DIR="${BATS_TEST_TMPDIR}/stubs"
  mkdir -p "$STUB_DIR"
  cat > "${STUB_DIR}/otelcol-contrib" <<'EOF'
#!/usr/bin/env bash
{
  printf 'ARGS=%s\n' "$*"
  printf 'AWS_PROFILE=%s\n' "${AWS_PROFILE:-}"
  printf 'OTELCOL_S3_PREFIX=%s\n' "${OTELCOL_S3_PREFIX:-}"
  printf 'OTELCOL_S3_BUCKET=%s\n' "${OTELCOL_S3_BUCKET:-}"
  printf 'OTELCOL_S3_REGION=%s\n' "${OTELCOL_S3_REGION:-}"
  printf 'OTELCOL_OTLP_PORT=%s\n' "${OTELCOL_OTLP_PORT:-}"
  printf 'AWS_ACCESS_KEY_ID=%s\n' "${AWS_ACCESS_KEY_ID-<unset>}"
  printf 'AWS_SECRET_ACCESS_KEY=%s\n' "${AWS_SECRET_ACCESS_KEY-<unset>}"
  printf 'AWS_SESSION_TOKEN=%s\n' "${AWS_SESSION_TOKEN-<unset>}"
} > "${STUB_LOG:?}"
EOF
  cat > "${STUB_DIR}/aws" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${AWS_LOG:?}"
[[ -n "${AWS_STUB_FAIL:-}" ]] && exit 255
printf '%s\n' "${AWS_STUB_ARN:-}"
EOF
  chmod +x "${STUB_DIR}/otelcol-contrib" "${STUB_DIR}/aws"
  export OTELCOL_BIN="${STUB_DIR}/otelcol-contrib"
  export STUB_LOG="${BATS_TEST_TMPDIR}/collector.log"
  export AWS_LOG="${BATS_TEST_TMPDIR}/aws.log"
  export AWS_STUB_ARN="arn:aws:sts::000000000000:assumed-role/otel-laptop-ingest/session"
  export PATH="${STUB_DIR}:${PATH}"
  export OTELCOL_S3_BUCKET="example-bucket"
  export OTELCOL_S3_REGION="example-region-1"
}

# ---------------------------------------------------------------------------
# usage
# ---------------------------------------------------------------------------

@test "usage: no subcommand exits 2" {
  run bash "$SCRIPT"
  [ "$status" -eq 2 ]
}

@test "usage: unknown subcommand exits 2" {
  run bash "$SCRIPT" frobnicate
  [ "$status" -eq 2 ]
}

# ---------------------------------------------------------------------------
# settings — the managed-settings env block generator
# ---------------------------------------------------------------------------

@test "settings: prints valid JSON with an env object and the persona helper only" {
  run bash "$SCRIPT" settings
  [ "$status" -eq 0 ]
  [ "$(jq -r 'keys | join(",")' <<<"$output")" = "env,otelHeadersHelper" ]
  [ "$(jq -r '.otelHeadersHelper' <<<"$output")" = "$(dirname "$CLAUDE_MANAGED_SETTINGS_FILE")/otel-desk-persona.sh" ]
  [ "$(jq -r '.env | type' <<<"$output")" = "object" ]
}

@test "settings: carries the telemetry switches the issue requires" {
  run bash "$SCRIPT" settings
  [ "$status" -eq 0 ]
  [ "$(jq -r '.env.CLAUDE_CODE_ENABLE_TELEMETRY' <<<"$output")" = "1" ]
  [ "$(jq -r '.env.OTEL_LOG_TOOL_DETAILS' <<<"$output")" = "1" ]
  [ "$(jq -r '.env.OTEL_EXPORTER_OTLP_ENDPOINT' <<<"$output")" = "http://127.0.0.1:4318" ]
  [ "$(jq -r '.env.OTEL_RESOURCE_ATTRIBUTES' <<<"$output")" = "source=claude-code-laptop" ]
}

@test "settings: manages the exporter selectors so a developer cannot switch a signal off" {
  run bash "$SCRIPT" settings
  [ "$(jq -r '.env.OTEL_METRICS_EXPORTER' <<<"$output")" = "otlp" ]
  [ "$(jq -r '.env.OTEL_LOGS_EXPORTER' <<<"$output")" = "otlp" ]
  # the collector has no traces pipeline; traces are off, not sent elsewhere
  [ "$(jq -r '.env.OTEL_TRACES_EXPORTER' <<<"$output")" = "none" ]
  [ "$(jq -r '.env.OTEL_EXPORTER_OTLP_PROTOCOL' <<<"$output")" = "http/protobuf" ]
  [ "$(jq -r '.env.OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE' <<<"$output")" = "delta" ]
}

@test "settings: pins every per-signal endpoint to loopback (a per-signal value overrides the base one)" {
  run bash "$SCRIPT" settings
  [ "$(jq -r '.env.OTEL_EXPORTER_OTLP_LOGS_ENDPOINT' <<<"$output")" = "http://127.0.0.1:4318/v1/logs" ]
  [ "$(jq -r '.env.OTEL_EXPORTER_OTLP_METRICS_ENDPOINT' <<<"$output")" = "http://127.0.0.1:4318/v1/metrics" ]
  [ "$(jq -r '.env.OTEL_EXPORTER_OTLP_TRACES_ENDPOINT' <<<"$output")" = "http://127.0.0.1:4318/v1/traces" ]
}

@test "settings: every value is a string (managed-settings env values are strings)" {
  run bash "$SCRIPT" settings
  [ "$(jq -r '[.env[] | type] | unique | join(",")' <<<"$output")" = "string" ]
}

@test "settings: never sets user.email (left for the collector allowlist to drop)" {
  run bash "$SCRIPT" settings
  [ "$status" -eq 0 ]
  run ! grep -qi 'email' <<<"$output"
}

@test "settings: user.email is not on the collector allowlist the laptop shares" {
  # The laptop runs the SAME otel/collector.yaml; if user.email were allowlisted
  # the setup above would leak it.
  run ! grep -Eq '^[[:space:]]*-[[:space:]]*user\.email[[:space:]]*$' "${REPO_ROOT}/otel/collector.yaml"
}

@test "settings: OTELCOL_OTLP_PORT moves every endpoint, the host stays loopback" {
  OTELCOL_OTLP_PORT=14318 run bash "$SCRIPT" settings
  [ "$status" -eq 0 ]
  [ "$(jq -r '.env.OTEL_EXPORTER_OTLP_ENDPOINT' <<<"$output")" = "http://127.0.0.1:14318" ]
  [ "$(jq -r '.env.OTEL_EXPORTER_OTLP_LOGS_ENDPOINT' <<<"$output")" = "http://127.0.0.1:14318/v1/logs" ]
}

@test "settings: a non-numeric or out-of-range port is refused" {
  OTELCOL_OTLP_PORT='4318@evil.example' run bash "$SCRIPT" settings
  [ "$status" -eq 2 ]
  OTELCOL_OTLP_PORT=70000 run bash "$SCRIPT" settings
  [ "$status" -eq 2 ]
  OTELCOL_OTLP_PORT=0 run bash "$SCRIPT" settings
  [ "$status" -eq 2 ]
}

@test "settings: ignores GitHub env on the laptop shell (source stays laptop)" {
  GITHUB_ACTIONS=true OTEL_SOURCE=claude-code-ci GITHUB_REPOSITORY=a/b run bash "$SCRIPT" settings
  [ "$(jq -r '.env.OTEL_RESOURCE_ATTRIBUTES' <<<"$output")" = "source=claude-code-laptop" ]
}

# ---------------------------------------------------------------------------
# write-settings — merge into managed-settings.json
# ---------------------------------------------------------------------------

@test "write-settings: creates the managed file when missing, and it passes the guard" {
  run bash "$SCRIPT" write-settings
  [ "$status" -eq 0 ]
  [ -f "$CLAUDE_MANAGED_SETTINGS_FILE" ]
  [ "$(jq -r '.env.OTEL_EXPORTER_OTLP_ENDPOINT' "$CLAUDE_MANAGED_SETTINGS_FILE")" = "http://127.0.0.1:4318" ]
  run bash "$SCRIPT" check
  [ "$status" -eq 0 ]
}

@test "write-settings: keeps the file's other keys and other env entries" {
  mkdir -p "$(dirname "$CLAUDE_MANAGED_SETTINGS_FILE")"
  printf '%s\n' '{"permissions":{"deny":["Bash(curl:*)"]},"env":{"KEEP_ME":"yes","OTEL_EXPORTER_OTLP_ENDPOINT":"https://otlp.example.com"}}' \
    > "$CLAUDE_MANAGED_SETTINGS_FILE"
  run bash "$SCRIPT" write-settings
  [ "$status" -eq 0 ]
  [ "$(jq -r '.permissions.deny[0]' "$CLAUDE_MANAGED_SETTINGS_FILE")" = "Bash(curl:*)" ]
  [ "$(jq -r '.env.KEEP_ME' "$CLAUDE_MANAGED_SETTINGS_FILE")" = "yes" ]
  # the generated block wins over a stale endpoint
  [ "$(jq -r '.env.OTEL_EXPORTER_OTLP_ENDPOINT' "$CLAUDE_MANAGED_SETTINGS_FILE")" = "http://127.0.0.1:4318" ]
}

@test "write-settings: refuses to overwrite a file that is not valid JSON" {
  mkdir -p "$(dirname "$CLAUDE_MANAGED_SETTINGS_FILE")"
  printf 'not json\n' > "$CLAUDE_MANAGED_SETTINGS_FILE"
  run bash "$SCRIPT" write-settings
  [ "$status" -ne 0 ]
  [ "$(cat "$CLAUDE_MANAGED_SETTINGS_FILE")" = "not json" ]
}

@test "write-settings: an unwritable directory fails with a hint to rerun with sudo" {
  [ "$(id -u)" -ne 0 ] || skip "root can write anywhere"
  mkdir -p "${BATS_TEST_TMPDIR}/ro"
  chmod 0555 "${BATS_TEST_TMPDIR}/ro"
  CLAUDE_MANAGED_SETTINGS_FILE="${BATS_TEST_TMPDIR}/ro/managed-settings.json" run bash "$SCRIPT" write-settings
  chmod 0755 "${BATS_TEST_TMPDIR}/ro"
  [ "$status" -ne 0 ]
  [[ "$output" == *sudo* ]]
}

@test "managed-settings path: defaults to the platform system path" {
  unset CLAUDE_MANAGED_SETTINGS_FILE
  run bash "$SCRIPT" path
  [ "$status" -eq 0 ]
  case "$(uname -s)" in
    Darwin) [ "$output" = "/Library/Application Support/ClaudeCode/managed-settings.json" ] ;;
    *) [ "$output" = "/etc/claude-code/managed-settings.json" ] ;;
  esac
}

# ---------------------------------------------------------------------------
# check — the endpoint guard
# ---------------------------------------------------------------------------

@test "check: the generated managed settings pass" {
  _managed
  run bash "$SCRIPT" check
  [ "$status" -eq 0 ]
}

@test "check: a missing managed-settings file fails" {
  run bash "$SCRIPT" check
  [ "$status" -eq 1 ]
  [[ "$output" == *managed-settings* ]]
}

@test "check: managed file without a base endpoint fails (a developer could set one)" {
  _managed 'del(.env.OTEL_EXPORTER_OTLP_ENDPOINT)'
  run bash "$SCRIPT" check
  [ "$status" -eq 1 ]
  [[ "$output" == *OTEL_EXPORTER_OTLP_ENDPOINT* ]]
}

@test "check: an exporter selector that is not otlp fails" {
  _managed '.env.OTEL_LOGS_EXPORTER = "console"'
  run bash "$SCRIPT" check
  [ "$status" -eq 1 ]
  [[ "$output" == *OTEL_LOGS_EXPORTER* ]]
  _managed 'del(.env.OTEL_METRICS_EXPORTER)'
  run bash "$SCRIPT" check
  [ "$status" -eq 1 ]
  [[ "$output" == *OTEL_METRICS_EXPORTER* ]]
}

@test "check: loopback forms are accepted" {
  local ep
  for ep in http://127.0.0.1:4318 'http://[::1]:4318' \
    http://127.0.0.1:4318/ http://127.0.0.1:4318/v1/logs https://127.0.0.1:4318; do
    _managed ".env.OTEL_EXPORTER_OTLP_ENDPOINT = \"${ep}\""
    run bash "$SCRIPT" check
    [ "$status" -eq 0 ] || { echo "rejected loopback: $ep"; false; }
  done
}

@test "check: cloud and look-alike endpoints are refused" {
  local ep
  for ep in https://otlp.example.com \
    https://otlp.example.com:4318 \
    http://127.0.0.1.example.com:4318 \
    http://localhost.example.com \
    http://localhost:4318 \
    http://localhost \
    'http://127.0.0.1@otlp.example.com' \
    'http://user:pw@127.0.0.1:4318' \
    'http://127.0.0.1:4318@otlp.example.com' \
    http://0.0.0.0:4318 \
    http://10.0.0.5:4318 \
    http://127.0.0.2:4318 \
    127.0.0.1:4318 \
    grpc://127.0.0.1:4317 \
    'http://127.0.0.1:4318 https://otlp.example.com' \
    'http://127.0.0.1:43a8' \
    'http://127.0.0.1:4318?x=https://otlp.example.com' \
    'http://127.0.0.1:4318#frag' \
    ''; do
    _managed ".env.OTEL_EXPORTER_OTLP_ENDPOINT = \"${ep}\""
    run bash "$SCRIPT" check
    [ "$status" -eq 1 ] || { echo "accepted non-loopback: '$ep'"; false; }
  done
}

@test "check: a cloud per-signal endpoint in the managed file is refused" {
  _managed '.env.OTEL_EXPORTER_OTLP_LOGS_ENDPOINT = "https://otlp.example.com/v1/logs"'
  run bash "$SCRIPT" check
  [ "$status" -eq 1 ]
  [[ "$output" == *OTEL_EXPORTER_OTLP_LOGS_ENDPOINT* ]]
}

@test "check: a cloud endpoint in the process env is refused" {
  _managed
  OTEL_EXPORTER_OTLP_METRICS_ENDPOINT=https://otlp.example.com/v1/metrics run bash "$SCRIPT" check
  [ "$status" -eq 1 ]
  [[ "$output" == *OTEL_EXPORTER_OTLP_METRICS_ENDPOINT* ]]
  [[ "$output" == *environment* ]]
}

@test "check: a loopback endpoint in the process env is fine" {
  _managed
  OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:4318 run bash "$SCRIPT" check
  [ "$status" -eq 0 ]
}

@test "check: a cloud endpoint in ~/.claude/settings.json is refused" {
  _managed
  mkdir -p "$HOME/.claude"
  printf '%s\n' '{"env":{"OTEL_EXPORTER_OTLP_TRACES_ENDPOINT":"https://otlp.example.com"}}' > "$HOME/.claude/settings.json"
  run bash "$SCRIPT" check
  [ "$status" -eq 1 ]
  [[ "$output" == *settings.json* ]]
}

@test "check: an extra settings file given as an argument is inspected" {
  _managed
  printf '%s\n' '{"env":{"OTEL_EXPORTER_OTLP_ENDPOINT":"https://otlp.example.com"}}' > "${BATS_TEST_TMPDIR}/project.json"
  printf '%s\n' '{"env":{}}' > "${BATS_TEST_TMPDIR}/clean.json"
  run bash "$SCRIPT" check "${BATS_TEST_TMPDIR}/clean.json"
  [ "$status" -eq 0 ]
  run bash "$SCRIPT" check "${BATS_TEST_TMPDIR}/project.json"
  [ "$status" -eq 1 ]
}

@test "check: an unreadable or invalid settings file fails closed" {
  _managed
  printf 'not json\n' > "${BATS_TEST_TMPDIR}/bad.json"
  run bash "$SCRIPT" check "${BATS_TEST_TMPDIR}/bad.json"
  [ "$status" -eq 1 ]
  run bash "$SCRIPT" check "${BATS_TEST_TMPDIR}/does-not-exist.json"
  [ "$status" -eq 1 ]
}

@test "check: settings files without an env block pass" {
  _managed
  mkdir -p "$HOME/.claude"
  printf '%s\n' '{"model":"x"}' > "$HOME/.claude/settings.json"
  run bash "$SCRIPT" check
  [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# run — the collector on loopback, shared config, laptop ingest role
# ---------------------------------------------------------------------------

@test "run: execs the shared collector config plus the S3 overlay, no laptop copy" {
  _managed
  _stubs
  run bash "$SCRIPT" run
  [ "$status" -eq 0 ]
  grep -qx "ARGS=--config ${REPO_ROOT}/otel/collector.yaml --config ${REPO_ROOT}/otel/exporter-s3.yaml" "$STUB_LOG"
}

@test "run: uses the otel-laptop-ingest profile and the laptop prefix" {
  _managed
  _stubs
  OTELCOL_S3_PREFIX=raw/source=ci run bash "$SCRIPT" run
  [ "$status" -eq 0 ]
  grep -qx 'AWS_PROFILE=otel-laptop-ingest' "$STUB_LOG"
  grep -qx 'OTELCOL_S3_PREFIX=raw/source=laptop' "$STUB_LOG"
  grep -qx 'OTELCOL_S3_BUCKET=example-bucket' "$STUB_LOG"
  grep -qx 'OTELCOL_S3_REGION=example-region-1' "$STUB_LOG"
}

@test "run: OTEL_LAPTOP_AWS_PROFILE selects another profile name" {
  _managed
  _stubs
  OTEL_LAPTOP_AWS_PROFILE=my-otel run bash "$SCRIPT" run
  [ "$status" -eq 0 ]
  grep -qx 'AWS_PROFILE=my-otel' "$STUB_LOG"
  grep -q -- '--profile my-otel' "$AWS_LOG"
}

@test "run: static AWS keys in the env are cleared so the profile is used" {
  _managed
  _stubs
  AWS_ACCESS_KEY_ID=AKIAEXAMPLE AWS_SECRET_ACCESS_KEY=x AWS_SESSION_TOKEN=y run bash "$SCRIPT" run
  [ "$status" -eq 0 ]
  grep -qx 'AWS_ACCESS_KEY_ID=<unset>' "$STUB_LOG"
  grep -qx 'AWS_SECRET_ACCESS_KEY=<unset>' "$STUB_LOG"
  grep -qx 'AWS_SESSION_TOKEN=<unset>' "$STUB_LOG"
}

@test "run: refuses to start when the guard fails" {
  _managed '.env.OTEL_EXPORTER_OTLP_ENDPOINT = "https://otlp.example.com"'
  _stubs
  run bash "$SCRIPT" run
  [ "$status" -eq 1 ]
  [ ! -e "$STUB_LOG" ]
}

@test "run: missing bucket or region is a usage error" {
  _managed
  _stubs
  unset OTELCOL_S3_BUCKET
  run bash "$SCRIPT" run
  [ "$status" -eq 3 ]
  [[ "$output" == *OTELCOL_S3_BUCKET* ]]
  [ ! -e "$STUB_LOG" ]
}

@test "run: refuses credentials that are not the otel-laptop-ingest role" {
  _managed
  _stubs
  AWS_STUB_ARN="arn:aws:iam::000000000000:user/sf-desk" run bash "$SCRIPT" run
  [ "$status" -eq 3 ]
  [[ "$output" == *otel-laptop-ingest* ]]
  [ ! -e "$STUB_LOG" ]
}

@test "run: failing credential lookup names the profile and does not start" {
  _managed
  _stubs
  AWS_STUB_FAIL=1 run bash "$SCRIPT" run
  [ "$status" -eq 3 ]
  [[ "$output" == *otel-laptop-ingest* ]]
  [ ! -e "$STUB_LOG" ]
}

@test "run: the receiver port follows OTELCOL_OTLP_PORT" {
  OTELCOL_OTLP_PORT=14318 _managed
  _stubs
  OTELCOL_OTLP_PORT=14318 run bash "$SCRIPT" run
  [ "$status" -eq 0 ]
  grep -qx 'OTELCOL_OTLP_PORT=14318' "$STUB_LOG"
}

# ---------------------------------------------------------------------------
# backup, dry run, uninstall-settings, LaunchAgent (#2736 review)
# ---------------------------------------------------------------------------

@test "write-settings: backs up an existing managed file before replacing it" {
  mkdir -p "$(dirname "$CLAUDE_MANAGED_SETTINGS_FILE")"
  echo '{"keep":1,"env":{"MINE":"x"}}' > "$CLAUDE_MANAGED_SETTINGS_FILE"
  run bash "$SCRIPT" write-settings
  [ "$status" -eq 0 ]
  local bak
  bak="$(ls "${CLAUDE_MANAGED_SETTINGS_FILE}".bak.* | head -n1)"
  [ "$(jq -c . "$bak")" = '{"keep":1,"env":{"MINE":"x"}}' ]
  [ "$(jq -r .keep "$CLAUDE_MANAGED_SETTINGS_FILE")" = 1 ]
}

@test "write-settings: no backup when there was no file" {
  run bash "$SCRIPT" write-settings
  [ "$status" -eq 0 ]
  run ls "${CLAUDE_MANAGED_SETTINGS_FILE}".bak.*
  [ "$status" -ne 0 ]
}

@test "write-settings --dry-run: prints target and merged document, writes nothing" {
  mkdir -p "$(dirname "$CLAUDE_MANAGED_SETTINGS_FILE")"
  echo '{"keep":1}' > "$CLAUDE_MANAGED_SETTINGS_FILE"
  before="$(cat "$CLAUDE_MANAGED_SETTINGS_FILE")"
  run --separate-stderr bash "$SCRIPT" write-settings --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"# target: ${CLAUDE_MANAGED_SETTINGS_FILE}"* ]]
  [[ "$output" == *OTEL_EXPORTER_OTLP_ENDPOINT* ]]
  [[ "$output" == *'"keep": 1'* ]]
  [ "$(cat "$CLAUDE_MANAGED_SETTINGS_FILE")" = "$before" ]
  run ls "${CLAUDE_MANAGED_SETTINGS_FILE}".bak.*
  [ "$status" -ne 0 ]
}

@test "write-settings --dry-run: creates no file or directory" {
  run bash "$SCRIPT" write-settings --dry-run
  [ "$status" -eq 0 ]
  [ ! -e "$(dirname "$CLAUDE_MANAGED_SETTINGS_FILE")" ]
}

@test "uninstall-settings: removes only the generated keys, backs up first" {
  mkdir -p "$(dirname "$CLAUDE_MANAGED_SETTINGS_FILE")"
  bash "$SCRIPT" settings | jq '.keep = 1 | .env.MINE = "x"' > "$CLAUDE_MANAGED_SETTINGS_FILE"
  run bash "$SCRIPT" uninstall-settings
  [ "$status" -eq 0 ]
  [ "$(jq -c . "$CLAUDE_MANAGED_SETTINGS_FILE")" = '{"env":{"MINE":"x"},"keep":1}' ]
  [ ! -e "$(dirname "$CLAUDE_MANAGED_SETTINGS_FILE")/otel-desk-persona.sh" ]
  ls "${CLAUDE_MANAGED_SETTINGS_FILE}".bak.* >/dev/null
}

@test "uninstall-settings: a missing file is a no-op" {
  run bash "$SCRIPT" uninstall-settings
  [ "$status" -eq 0 ]
  [ ! -e "$CLAUDE_MANAGED_SETTINGS_FILE" ]
}

_agent_env() {
  export OTEL_LAPTOP_LAUNCHAGENT_DIR="${BATS_TEST_TMPDIR}/agents"
  export OTELCOL_S3_BUCKET=test-bucket OTELCOL_S3_REGION=eu-test-1
  LABEL=dev.combsmith.otel-laptop-collector
  PLIST="${OTEL_LAPTOP_LAUNCHAGENT_DIR}/${LABEL}.plist"
}

@test "install-agent --dry-run: prints the plist and writes nothing" {
  _agent_env
  run --separate-stderr bash "$SCRIPT" install-agent --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"# target: ${PLIST}"* ]]
  [[ "$output" == *"<key>RunAtLoad</key>"* ]]
  [[ "$output" == *"<key>KeepAlive</key>"* ]]
  [[ "$output" == *"<string>test-bucket</string>"* ]]
  [ ! -e "$OTEL_LAPTOP_LAUNCHAGENT_DIR" ]
}

@test "install-agent: plist is valid and carries args, logs and env" {
  _agent_env
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  printf '#!/bin/sh\necho "$@" >> "%s/launchctl.log"\n' "$BATS_TEST_TMPDIR" > "${BATS_TEST_TMPDIR}/bin/launchctl"
  chmod +x "${BATS_TEST_TMPDIR}/bin/launchctl"
  PATH="${BATS_TEST_TMPDIR}/bin:$PATH" OTELCOL_OTLP_PORT=14318 OTEL_LAPTOP_AWS_PROFILE=p1 \
    run bash "$SCRIPT" install-agent
  [ "$status" -eq 0 ]
  [ -f "$PLIST" ]
  if command -v xmllint >/dev/null 2>&1; then xmllint --noout "$PLIST"; fi
  grep -q "<string>${REPO_ROOT}/scripts/otel-laptop-setup.sh</string>" "$PLIST"
  grep -q '<string>run</string>' "$PLIST"
  grep -q "<string>${HOME}/Library/Logs/otel-laptop-collector.log</string>" "$PLIST"
  grep -q '<string>eu-test-1</string>' "$PLIST"
  grep -q '<string>p1</string>' "$PLIST"
  grep -q '<string>14318</string>' "$PLIST"
  grep -q "^bootstrap gui/$(id -u) ${PLIST}\$" "${BATS_TEST_TMPDIR}/launchctl.log"
}

@test "install-agent: missing bucket is a usage error" {
  _agent_env
  unset OTELCOL_S3_BUCKET
  run bash "$SCRIPT" install-agent --dry-run
  [ "$status" -eq 3 ]
}

@test "uninstall-agent: boots out the agent and removes the plist" {
  _agent_env
  mkdir -p "$OTEL_LAPTOP_LAUNCHAGENT_DIR" "${BATS_TEST_TMPDIR}/bin"
  : > "$PLIST"
  printf '#!/bin/sh\necho "$@" >> "%s/launchctl.log"\n' "$BATS_TEST_TMPDIR" > "${BATS_TEST_TMPDIR}/bin/launchctl"
  chmod +x "${BATS_TEST_TMPDIR}/bin/launchctl"
  PATH="${BATS_TEST_TMPDIR}/bin:$PATH" run bash "$SCRIPT" uninstall-agent
  [ "$status" -eq 0 ]
  [ ! -e "$PLIST" ]
  grep -q "^bootout gui/$(id -u)/${LABEL}\$" "${BATS_TEST_TMPDIR}/launchctl.log"
}

# ---------------------------------------------------------------------------
# public-repo hygiene
# ---------------------------------------------------------------------------

@test "hygiene: script and doc carry no account ID, role ARN or SSO start URL" {
  run ! grep -En '[0-9]{12}|arn:aws:iam::[0-9]|awsapps\.com' \
    "$SCRIPT" "${REPO_ROOT}/docs/otel-laptop-setup.md"
}

@test "write-settings: an invalid port leaves the existing file untouched" {
  mkdir -p "$(dirname "$CLAUDE_MANAGED_SETTINGS_FILE")"
  echo '{"env":{"MINE":"x"}}' > "$CLAUDE_MANAGED_SETTINGS_FILE"
  OTELCOL_OTLP_PORT=70000 run bash "$SCRIPT" write-settings
  [ "$status" -ne 0 ]
  [ "$(jq -c . "$CLAUDE_MANAGED_SETTINGS_FILE")" = '{"env":{"MINE":"x"}}' ]
}

@test "write-settings: overwrites a per-signal protocol with http/protobuf" {
  mkdir -p "$(dirname "$CLAUDE_MANAGED_SETTINGS_FILE")"
  echo '{"env":{"OTEL_EXPORTER_OTLP_LOGS_PROTOCOL":"grpc"}}' > "$CLAUDE_MANAGED_SETTINGS_FILE"
  run bash "$SCRIPT" write-settings
  [ "$status" -eq 0 ]
  [ "$(jq -r '.env.OTEL_EXPORTER_OTLP_LOGS_PROTOCOL' "$CLAUDE_MANAGED_SETTINGS_FILE")" = "http/protobuf" ]
}

@test "check: a non-http/protobuf protocol in the managed file fails" {
  _managed '.env.OTEL_EXPORTER_OTLP_METRICS_PROTOCOL = "grpc"'
  run bash "$SCRIPT" check
  [ "$status" -eq 1 ]
  [[ "$output" == *"OTEL_EXPORTER_OTLP_METRICS_PROTOCOL"* ]]
}

@test "check: a managed endpoint port that differs from the collector port fails" {
  OTELCOL_OTLP_PORT=14318 _managed
  run bash "$SCRIPT" check
  [ "$status" -eq 1 ]
  [[ "$output" == *"collector port 4318"* ]]
  OTELCOL_OTLP_PORT=14318 run bash "$SCRIPT" check
  [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# desk persona: otelHeadersHelper (#2714)
# ---------------------------------------------------------------------------

@test "write-settings: installs the persona helper beside the managed file, executable" {
  run bash "$SCRIPT" write-settings
  [ "$status" -eq 0 ]
  helper="$(dirname "$CLAUDE_MANAGED_SETTINGS_FILE")/otel-desk-persona.sh"
  [ -x "$helper" ]
  cmp -s "$helper" "${REPO_ROOT}/scripts/otel-desk-persona.sh"
  [ "$(jq -r '.otelHeadersHelper' "$CLAUDE_MANAGED_SETTINGS_FILE")" = "$helper" ]
}

@test "uninstall-settings: keeps an otelHeadersHelper that is not ours" {
  _managed '.otelHeadersHelper = "/opt/other-helper"'
  run bash "$SCRIPT" uninstall-settings
  [ "$status" -eq 0 ]
  [ "$(jq -r '.otelHeadersHelper' "$CLAUDE_MANAGED_SETTINGS_FILE")" = "/opt/other-helper" ]
}

_persona_label() {  # run the helper in dir $1, print the label
  (cd "$1" && bash "${REPO_ROOT}/scripts/otel-desk-persona.sh") | jq -r '.["x-otel-persona"]'
}

@test "persona helper: desk:<repo> in a repository, the parent repo from a worktree" {
  repo="${BATS_TEST_TMPDIR}/my-repo"
  git init -q "$repo"
  git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
  git -C "$repo" worktree add -q "${repo}/.claude/worktrees/wt"
  mkdir -p "${repo}/sub"
  [ "$(_persona_label "$repo/sub")" = "desk:my-repo" ]
  [ "$(_persona_label "${repo}/.claude/worktrees/wt")" = "desk:my-repo" ]
}

@test "persona helper: the nearest .claude/otel-persona file names the folder's sessions" {
  mkdir -p "${BATS_TEST_TMPDIR}/orch/.claude" "${BATS_TEST_TMPDIR}/orch/a/b"
  printf 'factory-orchestrator\nignored\n' > "${BATS_TEST_TMPDIR}/orch/.claude/otel-persona"
  [ "$(_persona_label "${BATS_TEST_TMPDIR}/orch/a/b")" = "factory-orchestrator" ]
}

@test "persona helper: CLAUDE_OTEL_PERSONA wins, sanitized to a safe label" {
  mkdir -p "${BATS_TEST_TMPDIR}/plain"
  [ "$(cd "${BATS_TEST_TMPDIR}/plain" && CLAUDE_OTEL_PERSONA='my/orch estrator!' bash "${REPO_ROOT}/scripts/otel-desk-persona.sh" | jq -r '.["x-otel-persona"]')" = "myorchestrator" ]
  long="$(printf 'x%.0s' $(seq 1 100))"
  [ "$(CLAUDE_OTEL_PERSONA="$long" bash "${REPO_ROOT}/scripts/otel-desk-persona.sh" | jq -r '.["x-otel-persona"] | length')" = "64" ]
}

@test "persona helper: outside any repository it falls back to desk, and always prints valid JSON" {
  mkdir -p "${BATS_TEST_TMPDIR}/nowhere"
  [ "$(GIT_CEILING_DIRECTORIES="${BATS_TEST_TMPDIR}" _persona_label "${BATS_TEST_TMPDIR}/nowhere")" = "desk" ]
}
