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
#   settings          print the managed-settings JSON ({"env": {...},
#                     "otelHeadersHelper": <path>}) on stdout
#   path              print the managed-settings.json path for this platform
#   write-settings [--dry-run]
#                     merge the env block and otelHeadersHelper into
#                     managed-settings.json (keeps the file's other keys; backs
#                     up an existing file first), install the desk-persona
#                     helper beside it (#2714), then run `check`. Needs root for the system path:
#                     sudo OTELCOL_OTLP_PORT=4318 otel-laptop-setup.sh write-settings
#                     --dry-run prints the target path and the merged document,
#                     and writes nothing
#   uninstall-settings  remove only the generated keys from the managed file's env
#                     block, and our otelHeadersHelper and its helper file
#                     (backs the file up first)
#   check [FILE...]   the endpoint guard. Inspects the managed file, ~/.claude/settings.json,
#                     any FILE given, and the process env
#   install [--dry-run]
#                     install the pinned collector, then write-settings
#                     (--dry-run: print the settings and the agent plist only)
#   install-agent [--dry-run]
#                     macOS: write ~/Library/LaunchAgents/<label>.plist (as the
#                     user, never root) and load it with launchctl bootstrap, so
#                     the collector runs at login and restarts when it dies.
#                     Needs OTELCOL_S3_BUCKET and OTELCOL_S3_REGION now: launchd
#                     does not read your shell profile, so they go in the plist
#   uninstall-agent   stop the agent (launchctl bootout) and remove its plist
#   run               check, verify the AWS role, then exec the collector
#                     (foreground; stop it with SIGTERM or Ctrl-C, which flushes)
#   alerts [--dry-run]
#                     blocked-session phone alerts (#2815): run the per-harness
#                     adapters in scripts/hooks/alerts/ that turn on each
#                     harness's own native alert channel, then print each one's
#                     exit-check steps. Runs as your own user (never root), and
#                     refuses to run under GITHUB_ACTIONS=true: laptops only.
#                     --dry-run prints each target and merged document, writes
#                     nothing
#   guards [--dry-run]
#                     the maintainer guard (#2816): copy
#                     scripts/hooks/guards/maintainer-guard.sh to
#                     ~/.claude/hooks/ and add it to ~/.claude/settings.json as a
#                     PreToolUse hook on Bash (onFailure "block", explicit
#                     timeout). It asks before an admin merge, a bare git stash,
#                     pkill/killall, a headful Chrome and a commit under the
#                     wrong identity. A mistake guard, not a security boundary.
#                     Runs as your own user, and refuses under
#                     GITHUB_ACTIONS=true: `ask` means nothing under
#                     bypassPermissions. --dry-run prints the target and merged
#                     document, writes nothing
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
#   OTEL_LAPTOP_LAUNCHAGENT_DIR   plist directory (default ~/Library/LaunchAgents)
#   ALERT_HARNESSES               alerts: comma-separated harnesses to set up, e.g.
#                                 claude,agy (default: every installed harness
#                                 whose adapter is onboarded; an experimental
#                                 adapter runs only when named here)
#   ALERT_ADAPTER_DIR             alerts: adapter directory (default scripts/hooks/alerts)
#   CLAUDE_CONFIG_DIR             guards: Claude Code user config dir (default ~/.claude)
#   MAINTAINER_GIT_EMAIL          guards: the email this laptop's commits must use,
#                                 read by the hook at run time (never written here)
#
# Exit codes: 0 ok; 1 guard failed; 2 usage; 3 missing prerequisite (env, tool,
# credentials, unwritable or invalid file).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly SCRIPT_DIR REPO_ROOT
readonly LAPTOP_SOURCE="claude-code-laptop"
readonly LAPTOP_S3_PREFIX="raw/source=laptop"
readonly INGEST_ROLE="otel-laptop-ingest"
readonly AGENT_LABEL="dev.combsmith.otel-laptop-collector"
# Claude Code otelHeadersHelper that labels each desk session (#2714). Installed
# beside the managed file, so it is as root-owned as the settings that name it.
readonly PERSONA_HELPER_NAME="otel-desk-persona.sh"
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
# shellcheck source=scripts/lib/alert-adapters.sh
source "${SCRIPT_DIR}/lib/alert-adapters.sh"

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
persona_helper_path() {
  printf '%s/%s\n' "$(dirname "$(managed_settings_path)")" "$PERSONA_HELPER_NAME"
}

settings_json() {
  local port base attrs helper
  port="$(otlp_port)" || return $?
  helper="$(persona_helper_path)"
  base="http://127.0.0.1:${port}"
  # Only the laptop source, never the GitHub env of the maintainer's shell.
  attrs="$(otel_attrs_encode source "$LAPTOP_SOURCE")"
  jq -n --arg base "$base" --arg attrs "$attrs" --arg helper "$helper" '{
    otelHeadersHelper: $helper,
    env: {
      CLAUDE_CODE_ENABLE_TELEMETRY: "1",
      OTEL_LOG_TOOL_DETAILS: "1",
      OTEL_METRICS_EXPORTER: "otlp",
      OTEL_LOGS_EXPORTER: "otlp",
      OTEL_TRACES_EXPORTER: "none",
      OTEL_EXPORTER_OTLP_PROTOCOL: "http/protobuf",
      OTEL_EXPORTER_OTLP_LOGS_PROTOCOL: "http/protobuf",
      OTEL_EXPORTER_OTLP_METRICS_PROTOCOL: "http/protobuf",
      OTEL_EXPORTER_OTLP_TRACES_PROTOCOL: "http/protobuf",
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
#   True only for http(s)://127.0.0.1|[::1] (not localhost: an /etc/hosts
#   entry can remap it), an optional numeric port
#   and an optional path. No userinfo ('@' would make the real host whatever
#   follows it), no query, no fragment, no whitespace, and the host must end
#   right there, so 127.0.0.1.example.com does not match.
endpoint_is_loopback() {
  local url="$1"
  [[ "$url" =~ ^https?://(127\.0\.0\.1|\[::1\])(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$ ]]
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
  local managed lines file var value key want_port got_port fail=0
  local -a files=()
  managed="$(managed_settings_path)"

  if ! lines="$(env_entries "$managed")"; then
    echo "  ${managed}: missing or not valid JSON (run: sudo OTELCOL_OTLP_PORT=\"${OTELCOL_OTLP_PORT:-4318}\" $0 write-settings)" >&2
    fail=1
  else
    check_entries "$managed" "$lines" || fail=1
    # Every protocol key must be http/protobuf: the collector speaks only OTLP/HTTP,
    # and a per-signal protocol overrides the base one.
    while IFS=$'\t' read -r key value; do
      if [[ "$key" =~ ^OTEL_EXPORTER_OTLP_.*PROTOCOL$ && "$value" != "http/protobuf" ]]; then
        echo "  ${managed}: ${key} must be 'http/protobuf', got '${value}'" >&2
        fail=1
      fi
    done <<<"$lines"
    # Every managed endpoint must use the port the collector listens on.
    want_port="$(otlp_port)" || return 2
    while IFS=$'\t' read -r key value; do
      for var in "${ENDPOINT_VARS[@]}"; do
        if [[ "$key" = "$var" ]] && endpoint_is_loopback "$value"; then
          got_port=""
          [[ "$value" =~ ^https?://(127\.0\.0\.1|\[::1\]):([0-9]{1,5}) ]] && got_port="$(( 10#${BASH_REMATCH[2]} ))"
          if [[ "$got_port" != "$want_port" ]]; then
            echo "  ${managed}: ${key}='${value}' is not on collector port ${want_port} (set OTELCOL_OTLP_PORT to match, or rerun write-settings)" >&2
            fail=1
          fi
        fi
      done
    done <<<"$lines"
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

# merged_settings <managed-file>
#   The document write-settings would write: the managed file's other keys and
#   env entries, plus the generated env block.
merged_settings() {
  local managed="$1" generated
  generated="$(settings_json)" || return $?
  if [[ -e "$managed" ]]; then
    jq --argjson gen "$generated" \
      '.env = ((.env // {}) + $gen.env) | .otelHeadersHelper = $gen.otelHeadersHelper' "$managed"
  else
    printf '%s\n' "$generated"
  fi
}

# replace_managed <managed-file> <new-content-file>
#   Back up an existing file, then swap the new one in atomically.
replace_managed() {
  local managed="$1" tmp="$2"
  if [[ -e "$managed" ]]; then
    cp -p "$managed" "$managed.bak.$(date +%Y%m%d%H%M%S)"
  fi
  chmod 0644 "$tmp"
  mv -f "$tmp" "$managed"
}

# prepare_managed_tmp <managed-file> <subcommand>
#   Create a temp file beside the managed file; sets MANAGED_TMP.
prepare_managed_tmp() {
  local managed="$1" sub="$2" dir
  dir="$(dirname "$managed")"
  if ! mkdir -p "$dir" 2>/dev/null || [[ ! -w "$dir" ]]; then
    die 3 "cannot write ${dir}; rerun with sudo: sudo OTELCOL_OTLP_PORT=\"${OTELCOL_OTLP_PORT:-4318}\" $0 ${sub}"
  fi
  MANAGED_TMP="$(mktemp "${dir}/.managed-settings.XXXXXX")"
  # shellcheck disable=SC2064  # expand the path now
  trap "rm -f '${MANAGED_TMP}'" EXIT
}

# install_persona_helper
#   Copy scripts/otel-desk-persona.sh beside the managed file (mode 0755), via a
#   temp file and an atomic rename.
install_persona_helper() {
  local dest tmp
  dest="$(persona_helper_path)"
  tmp="$(mktemp "$(dirname "$dest")/.${PERSONA_HELPER_NAME}.XXXXXX")" \
    || die 3 "cannot create a temp file beside ${dest}"
  if ! { cp "${SCRIPT_DIR}/${PERSONA_HELPER_NAME}" "$tmp" && chmod 0755 "$tmp" && mv -f "$tmp" "$dest"; }; then
    rm -f "$tmp"
    die 3 "cannot install ${dest}"
  fi
}

cmd_write_settings() {
  local dry=0 managed
  [[ "${1:-}" != "--dry-run" ]] || dry=1
  require_jq
  otlp_port >/dev/null || exit 2
  managed="$(managed_settings_path)"
  if [[ -e "$managed" ]] && ! jq -e 'type == "object"' "$managed" >/dev/null 2>&1; then
    die 3 "${managed} exists but is not a JSON object; fix or move it, then rerun"
  fi
  if (( dry )); then
    echo "# target: ${managed}"
    merged_settings "$managed"
    echo "otel-laptop-setup: dry run, nothing written" >&2
    return 0
  fi
  prepare_managed_tmp "$managed" write-settings
  merged_settings "$managed" > "$MANAGED_TMP"
  install_persona_helper
  replace_managed "$managed" "$MANAGED_TMP"
  echo "otel-laptop-setup: wrote ${managed}; takes effect at the next Claude Code launch" >&2
  cmd_check
}

cmd_uninstall_settings() {
  require_jq
  local managed generated
  managed="$(managed_settings_path)"
  if [[ ! -e "$managed" ]]; then
    echo "otel-laptop-setup: ${managed} does not exist; nothing to remove" >&2
    return 0
  fi
  jq -e 'type == "object"' "$managed" >/dev/null 2>&1 \
    || die 3 "${managed} is not a JSON object; fix or move it, then rerun"
  generated="$(settings_json)"
  prepare_managed_tmp "$managed" uninstall-settings
  jq --argjson gen "$generated" \
    'if (.env | type) == "object" then .env |= del(.[$gen.env | keys[]]) else . end
     | if .otelHeadersHelper == $gen.otelHeadersHelper then del(.otelHeadersHelper) else . end' \
    "$managed" > "$MANAGED_TMP"
  replace_managed "$managed" "$MANAGED_TMP"
  rm -f "$(persona_helper_path)"
  echo "otel-laptop-setup: removed the generated env keys and the persona helper from ${managed}" >&2
}

xml_escape() {
  sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<<"$1"
}

agent_plist_path() {
  printf '%s/%s.plist\n' "${OTEL_LAPTOP_LAUNCHAGENT_DIR:-${HOME}/Library/LaunchAgents}" "$AGENT_LABEL"
}

# The LaunchAgent plist. launchd does not read the shell profile, so the bucket,
# region, profile and port are written into EnvironmentVariables.
agent_plist() {
  local port="$1" profile="${OTEL_LAPTOP_AWS_PROFILE:-$INGEST_ROLE}" logs="${HOME}/Library/Logs"
  local bucket="${OTELCOL_S3_BUCKET:-}" region="${OTELCOL_S3_REGION:-}"
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${AGENT_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml_escape "${SCRIPT_DIR}/otel-laptop-setup.sh")</string>
    <string>run</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardOutPath</key>
  <string>$(xml_escape "${logs}/otel-laptop-collector.log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "${logs}/otel-laptop-collector.err.log")</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>OTELCOL_S3_BUCKET</key>
    <string>$(xml_escape "$bucket")</string>
    <key>OTELCOL_S3_REGION</key>
    <string>$(xml_escape "$region")</string>
    <key>OTEL_LAPTOP_AWS_PROFILE</key>
    <string>$(xml_escape "$profile")</string>
    <key>OTELCOL_OTLP_PORT</key>
    <string>${port}</string>
  </dict>
</dict>
</plist>
EOF
}

cmd_install_agent() {
  local dry=0 port plist uid
  [[ "${1:-}" != "--dry-run" ]] || dry=1
  port="$(otlp_port)"
  plist="$(agent_plist_path)"
  [[ -n "${OTELCOL_S3_BUCKET:-}" ]] || die 3 "OTELCOL_S3_BUCKET is not set (launchd does not read your shell profile, so the agent needs it now)"
  [[ -n "${OTELCOL_S3_REGION:-}" ]] || die 3 "OTELCOL_S3_REGION is not set (launchd does not read your shell profile, so the agent needs it now)"
  if (( dry )); then
    echo "# target: ${plist}"
    agent_plist "$port"
    echo "otel-laptop-setup: dry run, nothing written" >&2
    return 0
  fi
  uid="$(id -u)"
  (( uid != 0 )) || die 2 "run install-agent as your own user, not root: a LaunchAgent belongs to the logged-in user"
  command -v launchctl >/dev/null 2>&1 || die 3 "launchctl not found (the LaunchAgent is macOS only; on Linux use a systemd user unit)"
  mkdir -p "$(dirname "$plist")" "${HOME}/Library/Logs"
  agent_plist "$port" > "$plist"
  chmod 0644 "$plist"
  # Reload when already loaded; ignore "not loaded".
  launchctl bootout "gui/${uid}/${AGENT_LABEL}" >/dev/null 2>&1 || true
  launchctl bootstrap "gui/${uid}" "$plist" || die 3 "launchctl bootstrap failed for ${plist}"
  echo "otel-laptop-setup: agent ${AGENT_LABEL} loaded from ${plist}; logs in ${HOME}/Library/Logs" >&2
}

cmd_uninstall_agent() {
  local plist uid
  plist="$(agent_plist_path)"
  uid="$(id -u)"
  if command -v launchctl >/dev/null 2>&1; then
    launchctl bootout "gui/${uid}/${AGENT_LABEL}" >/dev/null 2>&1 || true
  fi
  rm -f "$plist"
  echo "otel-laptop-setup: agent ${AGENT_LABEL} stopped and ${plist} removed" >&2
}

cmd_install() {
  local bin
  if [[ "${1:-}" == "--dry-run" ]]; then
    cmd_write_settings --dry-run
    cmd_install_agent --dry-run
    return 0
  fi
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
      die 3 "no credentials for AWS profile '${profile}' (check the source profile's IAM user credentials); it must assume ${INGEST_ROLE}"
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

# _alert_adapter <file> <status|detect|configure|verify> [dry-run]
#   Source one adapter in a subshell, so adapters cannot see or clobber each
#   other's functions, and run one of its four parts.
_alert_adapter() {
  local file="$1" op="$2" dry="${3:-0}"
  (
    # shellcheck source=/dev/null
    source "$file"
    case "$op" in
      status) printf '%s\n' "${ALERT_ADAPTER_STATUS:-}" ;;
      detect) alert_detect ;;
      configure) alert_configure "$dry" ;;
      verify) alert_verify_steps ;;
    esac
  )
}

cmd_alerts() {
  local dry=0 dir file name status detected inventory="" plan action reason fail=0 ran=0
  [[ "${GITHUB_ACTIONS:-}" != "true" ]] \
    || die 2 "alerts is laptop-only and refuses to run under GITHUB_ACTIONS=true"
  case "${1:-}" in
    "") ;;
    --dry-run) dry=1 ;;
    *) usage; exit 2 ;;
  esac
  (( $(id -u) != 0 )) || die 2 "run alerts as your own user, not root: adapters write your user settings"
  require_jq
  dir="${ALERT_ADAPTER_DIR:-${SCRIPT_DIR}/hooks/alerts}"
  for file in "$dir"/*.sh; do
    [[ -f "$file" ]] || continue
    name="$(basename "$file" .sh)"
    alert_name_valid "$name" || continue
    status="$(_alert_adapter "$file" status 2>/dev/null)" || status=""
    status="${status//[[:space:]]/}"
    detected=0
    if _alert_adapter "$file" detect >/dev/null 2>&1; then detected=1; fi
    inventory+="${name}"$'\t'"${status}"$'\t'"${detected}"$'\n'
  done
  plan="$(alert_select "${ALERT_HARNESSES:-}" "$inventory")"
  while IFS=$'\t' read -r action name reason; do
    [[ -n "$action" ]] || continue
    if [[ "$action" != run ]]; then
      echo "otel-laptop-setup: alerts: skip ${name}: ${reason}" >&2
      continue
    fi
    echo "otel-laptop-setup: alerts: configuring ${name}" >&2
    # stdin from /dev/null: the loop reads the plan from stdin.
    if ! _alert_adapter "${dir}/${name}.sh" configure "$dry" </dev/null; then
      echo "otel-laptop-setup: alerts: ${name}: configure FAILED" >&2
      fail=1
      continue
    fi
    ran=$(( ran + 1 ))
    _alert_adapter "${dir}/${name}.sh" verify </dev/null || true
  done <<<"$plan"
  (( ran > 0 )) || echo "otel-laptop-setup: alerts: no harness configured (ALERT_HARNESSES='${ALERT_HARNESSES:-}')" >&2
  (( fail == 0 )) || exit 3
}

# The maintainer guard (#2816). The hook file is copied out of the checkout, so
# switching branches or moving the clone never leaves settings.json pointing at
# a missing or different script (with onFailure "block", that would block every
# Bash call). Re-run `guards` to pick up a new version.
readonly GUARD_NAME="maintainer-guard.sh"

# guard_hooks_json <hook-path> <timeout>
#   The settings `hooks` fragment for the guard. The path is shell-quoted, so a
#   config dir with spaces still works.
guard_hooks_json() {
  local path="$1" timeout="$2" q
  printf -v q '%q' "$path"
  jq -n --arg cmd "$q" --argjson t "$timeout" '{
    PreToolUse: [{
      matcher: "Bash",
      hooks: [{type: "command", command: $cmd, timeout: $t, onFailure: "block"}]
    }]
  }'
}

cmd_guards() {
  local dry=0 src cfg dest settings timeout hooks tmp
  [[ "${GITHUB_ACTIONS:-}" != "true" ]] \
    || die 2 "guards is laptop-only and refuses to run under GITHUB_ACTIONS=true (ask means nothing under bypassPermissions)"
  case "${1:-}" in
    "") ;;
    --dry-run) dry=1 ;;
    *) usage; exit 2 ;;
  esac
  (( $(id -u) != 0 )) || die 2 "run guards as your own user, not root: it writes your user settings"
  require_jq
  src="${SCRIPT_DIR}/hooks/guards/${GUARD_NAME}"
  [[ -r "$src" ]] || die 3 "missing ${src}"
  cfg="${CLAUDE_CONFIG_DIR:-${HOME}/.claude}"
  dest="${cfg}/hooks/${GUARD_NAME}"
  settings="${cfg}/settings.json"
  # The timeout lives in the hook script, so the hook and its entry agree.
  # shellcheck source=scripts/hooks/guards/maintainer-guard.sh
  timeout="$(source "$src" && printf '%s' "$GUARD_TIMEOUT_SECONDS")" \
    || die 3 "cannot read GUARD_TIMEOUT_SECONDS from ${src}"
  hooks="$(guard_hooks_json "$dest" "$timeout")"
  if (( dry )); then
    echo "# hook: ${src} -> ${dest}"
    alert_install_hooks "$settings" "$hooks" 1
    echo "otel-laptop-setup: guards: dry run, nothing written" >&2
    return 0
  fi
  if [[ -f "$dest" ]] && cmp -s "$src" "$dest"; then
    echo "otel-laptop-setup: guards: ${dest} unchanged" >&2
  else
    mkdir -p "$(dirname "$dest")" || die 3 "cannot create $(dirname "$dest")"
    tmp="$(mktemp "$(dirname "$dest")/.${GUARD_NAME}.XXXXXX")" || die 3 "cannot write $(dirname "$dest")"
    if ! { cp "$src" "$tmp" && chmod 0755 "$tmp" && mv -f "$tmp" "$dest"; }; then
      rm -f "$tmp"
      die 3 "cannot install ${dest}"
    fi
    echo "otel-laptop-setup: guards: installed ${dest}" >&2
  fi
  alert_install_hooks "$settings" "$hooks" || die 3 "cannot update ${settings}"
  local has_email=0
  if [[ -n "${MAINTAINER_GIT_EMAIL:-}" ]]; then
    has_email=1
  elif [[ -f "$settings" ]] && jq -e '.env.MAINTAINER_GIT_EMAIL // empty' "$settings" >/dev/null 2>&1; then
    has_email=1
  fi
  if (( ! has_email )); then
    echo "otel-laptop-setup: guards: MAINTAINER_GIT_EMAIL is not set; every git commit will ask until it is (set it in your shell profile or the env block of ${settings})" >&2
  fi
  echo "otel-laptop-setup: guards: active in new Claude Code sessions. A mistake guard, not a security boundary" >&2
}

main() {
  local cmd="${1:-}"
  [[ "$#" -eq 0 ]] || shift
  case "$cmd" in
    settings) require_jq; settings_json ;;
    path) managed_settings_path ;;
    write-settings) cmd_write_settings "$@" ;;
    uninstall-settings) cmd_uninstall_settings ;;
    install-agent) cmd_install_agent "$@" ;;
    uninstall-agent) cmd_uninstall_agent ;;
    check) cmd_check "$@" ;;
    install) cmd_install "$@" ;;
    run) cmd_run ;;
    alerts) cmd_alerts "$@" ;;
    guards) cmd_guards "$@" ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 2 ;;
  esac
}

main "$@"
