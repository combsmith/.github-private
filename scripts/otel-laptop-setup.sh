#!/usr/bin/env bash
set -euo pipefail
# otel-laptop-setup.sh — route a maintainer laptop's Claude Code telemetry through
# the local, shared collector (#2712, epic #2703, ADR-0019). Doc:
# docs/otel-laptop-setup.md.
#
# Claude Code exports to the collector on loopback, and the collector redacts.
# If Claude Code is pointed straight at a cloud endpoint, it skips the collector
# and the redaction with it (ADR-0019, "Laptop redaction can be bypassed"; gap 5
# of the decision record). There are two defences. This script is the local one:
# the `check` guard fails on any OTLP endpoint that is not loopback. The other is
# in IAM: only the otel-laptop-ingest role can write the laptop ingest path
# (otel/aws/foundation.yaml, #2706).
#
# The collector runs the SAME otel/collector.yaml as CI, plus the
# otel/exporter-s3.yaml overlay. There is no laptop copy of the config.
#
# Usage: otel-laptop-setup.sh <command> [args]
#   settings          print the managed-settings JSON ({"env": {...}}) on stdout
#   path              print the managed-settings.json path for this platform
#   write-settings    merge the env block into managed-settings.json (keeps the
#                     file's other keys), then run `check`. Needs root for the
#                     system path: sudo -E otel-laptop-setup.sh write-settings
#   check [FILE...]   the endpoint guard. Inspects the managed file, ~/.claude/settings.json,
#                     any FILE given, and the process env
#   install           install the pinned collector, then write-settings
#   run               check, verify the AWS role, then exec the collector
#                     (foreground; stop it with SIGTERM or Ctrl-C, which flushes)
#
# Environment (names only; this repository is public, so no account ID, role
# ARN, SSO start URL, bucket or region is ever written here):
#   CLAUDE_MANAGED_SETTINGS_FILE  managed-settings.json path (default: platform path)
#   OTELCOL_OTLP_PORT             receiver port on 127.0.0.1 (default 4318)
#   OTELCOL_S3_BUCKET             telemetry bucket (run: required)
#   OTELCOL_S3_REGION             bucket region (run: required)
#   OTEL_LAPTOP_AWS_PROFILE       AWS profile that assumes otel-laptop-ingest via
#                                 role_arn + source_profile (default otel-laptop-ingest)
#   OTELCOL_BIN                   collector binary (default: scripts/otelcol-install.sh)
#
# Exit codes: 0 ok; 1 guard failed; 2 usage; 3 missing prerequisite (env, tool,
# credentials, unwritable or invalid file).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly SCRIPT_DIR REPO_ROOT
readonly LAPTOP_SOURCE="claude-code-laptop"
readonly LAPTOP_S3_PREFIX="raw/source=laptop"
readonly INGEST_ROLE="otel-laptop-ingest"
# Every endpoint variable an OTLP exporter reads. A per-signal value overrides
# the base one, so the guard checks all four.
readonly ENDPOINT_VARS=(
  OTEL_EXPORTER_OTLP_ENDPOINT
  OTEL_EXPORTER_OTLP_LOGS_ENDPOINT
  OTEL_EXPORTER_OTLP_METRICS_ENDPOINT
  OTEL_EXPORTER_OTLP_TRACES_ENDPOINT
)

# shellcheck source=scripts/lib/otel-attrs.sh
source "${SCRIPT_DIR}/lib/otel-attrs.sh"

usage() {
  awk '/^# Usage:/,/^# Exit codes/' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
}

die() {
  local code="$1"
  shift
  echo "otel-laptop-setup: $*" >&2
  exit "$code"
}

require_jq() {
  command -v jq >/dev/null 2>&1 || die 3 "jq is required (brew bundle --file=Brewfile, or apt-get install jq)"
}

# The receiver port. Only the port can move; the host is always loopback.
otlp_port() {
  local port="${OTELCOL_OTLP_PORT:-4318}"
  if [[ ! "$port" =~ ^[0-9]{1,5}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
    die 2 "OTELCOL_OTLP_PORT must be a port number (1-65535), got '${port}'"
  fi
  printf '%d\n' "$(( 10#$port ))"
}

# Claude Code's system-level managed settings, the only central control on a
# Pro/Max laptop (no server-managed settings).
managed_settings_path() {
  if [[ -n "${CLAUDE_MANAGED_SETTINGS_FILE:-}" ]]; then
    printf '%s\n' "$CLAUDE_MANAGED_SETTINGS_FILE"
  elif [[ "$(uname -s)" = Darwin ]]; then
    printf '%s\n' "/Library/Application Support/ClaudeCode/managed-settings.json"
  else
    printf '%s\n' "/etc/claude-code/managed-settings.json"
  fi
}

# The managed-settings document: {"env": {...}}. The exporter selectors are set
# as well as the endpoints: managed OTEL_EXPORTER_OTLP_* values replace a
# developer's, but without managed selectors a developer could still turn a
# signal off or switch it to the console. user.email is NOT handled here: Claude
# Code emits it and the collector allowlist drops it.
settings_json() {
  local port base attrs
  port="$(otlp_port)"
  base="http://127.0.0.1:${port}"
  # Only the laptop source, never the GitHub env of the maintainer's shell.
  attrs="$(otel_attrs_encode source "$LAPTOP_SOURCE")"
  jq -n --arg base "$base" --arg attrs "$attrs" '{
    env: {
      CLAUDE_CODE_ENABLE_TELEMETRY: "1",
      OTEL_LOG_TOOL_DETAILS: "1",
      OTEL_METRICS_EXPORTER: "otlp",
      OTEL_LOGS_EXPORTER: "otlp",
      OTEL_TRACES_EXPORTER: "none",
      OTEL_EXPORTER_OTLP_PROTOCOL: "http/protobuf",
      OTEL_EXPORTER_OTLP_ENDPOINT: $base,
      OTEL_EXPORTER_OTLP_LOGS_ENDPOINT: ($base + "/v1/logs"),
      OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: ($base + "/v1/metrics"),
      OTEL_EXPORTER_OTLP_TRACES_ENDPOINT: ($base + "/v1/traces"),
      OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE: "delta",
      OTEL_RESOURCE_ATTRIBUTES: $attrs
    }
  }'
}

# endpoint_is_loopback <url>
#   True only for http(s)://127.0.0.1|localhost|[::1], an optional numeric port
#   and an optional path. No userinfo ('@' would make the real host whatever
#   follows it), no query, no fragment, no whitespace, and the host must end
#   right there, so 127.0.0.1.example.com does not match.
endpoint_is_loopback() {
  local url="$1"
  [[ "$url" =~ ^https?://(127\.0\.0\.1|localhost|\[::1\])(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$ ]]
}

# env_entries <file>
#   Print the file's `env` entries as KEY<TAB>VALUE lines. Tabs and newlines inside
#   a key or value become spaces, so a value cannot smuggle in a second line (and
#   a URL with a space fails the loopback match). Exit non-zero when the file is
#   missing, is not a JSON object, or has an `env` that is not an object.
env_entries() {
  local file="$1"
  [[ -r "$file" ]] || return 1
  jq -e 'type == "object"' "$file" >/dev/null 2>&1 || return 1
  jq -r '(.env // {}) | to_entries[]
    | "\(.key | gsub("[\t\r\n]"; " "))\t\(.value | tostring | gsub("[\t\r\n]"; " "))"' \
    "$file" 2>/dev/null
}

# check_entries <label> <lines>
#   Report every endpoint variable in KEY<TAB>VALUE <lines> that is not loopback.
#   Prints one line per failure; returns 1 if any.
check_entries() {
  local label="$1" lines="$2" key value var bad=0
  while IFS=$'\t' read -r key value; do
    [[ -n "$key" ]] || continue
    for var in "${ENDPOINT_VARS[@]}"; do
      if [[ "$key" = "$var" ]] && ! endpoint_is_loopback "$value"; then
        echo "  ${label}: ${key}='${value}' is not a loopback endpoint" >&2
        bad=1
      fi
    done
  done <<<"$lines"
  return "$bad"
}

# The guard. Run it before Claude Code starts; a failure means telemetry could
# go somewhere other than the local collector, skipping redaction.
cmd_check() {
  require_jq
  local managed lines file var value fail=0
  local -a files=()
  managed="$(managed_settings_path)"

  if ! lines="$(env_entries "$managed")"; then
    echo "  ${managed}: missing or not valid JSON (run: sudo -E $0 write-settings)" >&2
    fail=1
  else
    check_entries "$managed" "$lines" || fail=1
    # The managed file must pin the base endpoint and the selectors itself, or a
    # developer-set value would apply.
    value="$(awk -F'\t' '$1 == "OTEL_EXPORTER_OTLP_ENDPOINT" { print $2 }' <<<"$lines")"
    if [[ -z "$value" ]]; then
      echo "  ${managed}: OTEL_EXPORTER_OTLP_ENDPOINT is not set (a developer could set any endpoint)" >&2
      fail=1
    fi
    for var in OTEL_METRICS_EXPORTER OTEL_LOGS_EXPORTER; do
      value="$(awk -F'\t' -v k="$var" '$1 == k { print $2 }' <<<"$lines")"
      if [[ "$value" != "otlp" ]]; then
        echo "  ${managed}: ${var} must be 'otlp', got '${value}'" >&2
        fail=1
      fi
    done
  fi

  [[ -f "${HOME}/.claude/settings.json" ]] && files+=("${HOME}/.claude/settings.json")
  files+=("$@")
  for file in ${files[@]+"${files[@]}"}; do
    if ! lines="$(env_entries "$file")"; then
      echo "  ${file}: missing or not valid JSON" >&2
      fail=1
      continue
    fi
    check_entries "$file" "$lines" || fail=1
  done

  for var in "${ENDPOINT_VARS[@]}"; do
    # An empty variable is treated as unset by the OTel SDKs. printenv avoids
    # ${!var:-}, which crashes bash 3.2 (macOS default) under set -u.
    value=$(printenv "$var" || true)
    if [[ -n "$value" ]] && ! endpoint_is_loopback "$value"; then
      echo "  environment: ${var}='${value}' is not a loopback endpoint" >&2
      fail=1
    fi
  done

  if (( fail )); then
    echo "otel-laptop-setup: check FAILED: telemetry could bypass the local collector and its redaction" >&2
    return 1
  fi
  echo "otel-laptop-setup: check ok: every OTLP endpoint is loopback (${managed})" >&2
}

cmd_write_settings() {
  require_jq
  local managed dir generated tmp
  managed="$(managed_settings_path)"
  dir="$(dirname "$managed")"
  generated="$(settings_json)"
  if [[ -e "$managed" ]] && ! jq -e 'type == "object"' "$managed" >/dev/null 2>&1; then
    die 3 "${managed} exists but is not a JSON object; fix or move it, then rerun"
  fi
  if ! mkdir -p "$dir" 2>/dev/null || [[ ! -w "$dir" ]]; then
    die 3 "cannot write ${dir}; rerun with sudo: sudo -E $0 write-settings"
  fi
  tmp="$(mktemp "${dir}/.managed-settings.XXXXXX")"
  # shellcheck disable=SC2064  # expand $tmp now
  trap "rm -f '${tmp}'" EXIT
  if [[ -e "$managed" ]]; then
    jq --argjson gen "$generated" '.env = ((.env // {}) + $gen.env)' "$managed" > "$tmp"
  else
    printf '%s\n' "$generated" > "$tmp"
  fi
  chmod 0644 "$tmp"
  mv -f "$tmp" "$managed"
  echo "otel-laptop-setup: wrote ${managed}; takes effect at the next Claude Code launch" >&2
  cmd_check
}

cmd_install() {
  local bin
  bin="$("${SCRIPT_DIR}/otelcol-install.sh")" || die 3 "collector install failed"
  echo "otel-laptop-setup: collector installed at ${bin}" >&2
  cmd_write_settings
}

cmd_run() {
  local profile="${OTEL_LAPTOP_AWS_PROFILE:-$INGEST_ROLE}" port arn bin
  port="$(otlp_port)"
  [[ -n "${OTELCOL_S3_BUCKET:-}" ]] || die 3 "OTELCOL_S3_BUCKET is not set (export it from your shell profile; never commit it)"
  [[ -n "${OTELCOL_S3_REGION:-}" ]] || die 3 "OTELCOL_S3_REGION is not set (export it from your shell profile; never commit it)"
  cmd_check || exit 1

  # Static keys in the env would win over the profile in the AWS SDK chain.
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
  export AWS_PROFILE="$profile" AWS_SDK_LOAD_CONFIG=1
  export OTELCOL_S3_PREFIX="$LAPTOP_S3_PREFIX" OTELCOL_OTLP_PORT="$port"

  # Confirm the profile resolves to the ingest role; nothing else can write the
  # laptop prefix, so anything else would only fail later, silently.
  if command -v aws >/dev/null 2>&1; then
    if ! arn="$(aws sts get-caller-identity --profile "$profile" --query Arn --output text 2>/dev/null)"; then
      die 3 "no credentials for AWS profile '${profile}' (refresh the source profile, e.g. aws sso login, then retry); it must assume ${INGEST_ROLE}"
    fi
    if [[ "$arn" != *":assumed-role/${INGEST_ROLE}/"* ]]; then
      die 3 "AWS profile '${profile}' is '${arn}', not the ${INGEST_ROLE} role (set role_arn and source_profile, see docs/otel-laptop-setup.md)"
    fi
  else
    echo "otel-laptop-setup: aws CLI not found; skipping the role check" >&2
  fi

  bin="${OTELCOL_BIN:-}"
  if [[ -z "$bin" ]]; then
    bin="$("${SCRIPT_DIR}/otelcol-install.sh")" || die 3 "collector install failed"
  fi
  echo "otel-laptop-setup: collector on 127.0.0.1:${port}, profile ${profile}, prefix ${LAPTOP_S3_PREFIX}" >&2
  exec "$bin" --config "${REPO_ROOT}/otel/collector.yaml" --config "${REPO_ROOT}/otel/exporter-s3.yaml"
}

main() {
  local cmd="${1:-}"
  [[ "$#" -eq 0 ]] || shift
  case "$cmd" in
    settings) require_jq; settings_json ;;
    path) managed_settings_path ;;
    write-settings) cmd_write_settings ;;
    check) cmd_check "$@" ;;
    install) cmd_install ;;
    run) cmd_run ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 2 ;;
  esac
}

main "$@"
