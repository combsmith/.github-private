#!/usr/bin/env bats
# Tests for the committed OpenTelemetry Collector config (otel/collector.yaml,
# otel/exporter-s3.yaml) and its pinned installer (scripts/otelcol-install.sh)
# — #2707, epic #2703, ADR-0019 decisions 1, 2 and 9.
#
# ADR-0019 makes the collector's redaction a security boundary: tool details are
# on (OTEL_LOG_TOOL_DETAILS=1), so Claude Code emits Bash commands, tool
# parameters, file paths, prompts and user emails, and the collector is the only
# thing between them and storage. These tests prove the stripping with the REAL
# collector binary (pinned by version and sha256):
#
#   static     the config's shape: loopback-only receiver, allowlist (not
#              denylist) redaction, delta temporality, no traces pipeline, the
#              exporter chosen by config, the installer's pins.
#   in-the-loop  tests/fixtures/otel-collector/{logs,skill-activated,metrics}.json are POSTed to
#              the running collector over OTLP/HTTP-JSON and the file exporter's
#              output is checked: every value marked SECRET is gone, every
#              attribute key left is on the allowlist, and the allowlisted fields
#              (skill, agent, tool, MCP names, session.id, event.sequence, sizes,
#              durations, success/error, the resource attributes) are still there.
#
# The in-the-loop tests need the collector binary (~115 MB, cached after the
# first fetch). When it cannot be fetched they SKIP with the reason, except in
# CI (GITHUB_ACTIONS=true or CI=true), where they FAIL: the boundary must be
# proven on every CI run. A checksum mismatch always fails.
#
# Run locally: scripts/test-local.sh tests/otel_collector.bats

bats_require_minimum_version 1.5.0

setup_file() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  export REPO_ROOT
  export CONFIG="${REPO_ROOT}/otel/collector.yaml"
  export S3_OVERLAY="${REPO_ROOT}/otel/exporter-s3.yaml"
  export INSTALLER="${REPO_ROOT}/scripts/otelcol-install.sh"
  export FIX="${BATS_TEST_DIRNAME}/fixtures/otel-collector"
  export STATE="${BATS_FILE_TMPDIR}/collector.state"
  export OUT_DIR="${BATS_FILE_TMPDIR}/out"
  # both signals' output, concatenated, for the assertions
  export OUT="${BATS_FILE_TMPDIR}/telemetry.jsonl"
  export COLLECTOR_LOG="${BATS_FILE_TMPDIR}/collector.log"

  # Install (or reuse the cached, re-verified) pinned binary.
  local rc=0 bin
  bin="$(bash "$INSTALLER" 2>"${BATS_FILE_TMPDIR}/install.err")" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    printf 'install-failed %s\n' "$rc" > "$STATE"
    return 0
  fi
  export OTELCOL_BIN="$bin"

  # Push the fixtures through the real collector once; every in-the-loop test
  # reads the same output file.
  if _run_collector_pipeline; then
    printf 'ok\n' > "$STATE"
  else
    printf 'run-failed\n' > "$STATE"
  fi
}

# A free loopback port, so a collector already on 4318 cannot collide.
_free_port() {
  python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
}

_run_collector_pipeline() {
  local port pid i code
  port="$(_free_port)" || return 1
  printf '%s\n' "$port" > "${BATS_FILE_TMPDIR}/port"
  mkdir -p "$OUT_DIR"
  OTELCOL_OTLP_PORT="$port" OTELCOL_FILE_DIR="$OUT_DIR" \
    "$OTELCOL_BIN" --config "$CONFIG" > "$COLLECTOR_LOG" 2>&1 &
  pid=$!
  # Wait for the receiver: an empty export request is a valid no-op.
  for i in $(seq 1 60); do
    code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
      --data '{}' "http://127.0.0.1:${port}/v1/logs" || true)"
    [[ "$code" = "200" ]] && break
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.5
  done
  [[ "$code" = "200" ]] || { kill "$pid" 2>/dev/null; return 1; }

  curl -sf -o /dev/null -H 'Content-Type: application/json' \
    --data-binary "@${FIX}/logs.json" "http://127.0.0.1:${port}/v1/logs" || { kill "$pid"; return 1; }
  # A Skill call as Claude Code 2.1.341 emits it (#2790), with arguments added.
  # Its records use event.sequence 101-103 so they never collide with logs.json.
  curl -sf -o /dev/null -H 'Content-Type: application/json' \
    --data-binary "@${FIX}/skill-activated.json" "http://127.0.0.1:${port}/v1/logs" || { kill "$pid"; return 1; }
  curl -sf -o /dev/null -H 'Content-Type: application/json' \
    --data-binary "@${FIX}/metrics.json" "http://127.0.0.1:${port}/v1/metrics" || { kill "$pid"; return 1; }
  # Traces are not accepted (no traces pipeline): record the status for a test.
  curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
    --data '{"resourceSpans":[]}' "http://127.0.0.1:${port}/v1/traces" \
    > "${BATS_FILE_TMPDIR}/traces.code" || true

  # SIGTERM right away, as the workflow's flush step will: the batch processors
  # must drain into the exporters before they close. Both files must be written
  # (a shared exporter lost the logs here; see otel/collector.yaml).
  kill -TERM "$pid"
  wait "$pid" || true
  [[ -s "$OUT_DIR/otel-logs.jsonl" && -s "$OUT_DIR/otel-metrics.jsonl" ]] || return 1
  cat "$OUT_DIR/otel-logs.jsonl" "$OUT_DIR/otel-metrics.jsonl" > "$OUT"
}

# Gate for the in-the-loop tests: skip locally when the binary could not be
# fetched, fail in CI, always fail on a checksum mismatch or a broken run.
_require_collector() {
  local state rc
  state="$(cat "$STATE")"
  case "$state" in
    ok) return 0 ;;
    run-failed)
      cat "$COLLECTOR_LOG" >&2
      echo "the collector did not start or produced no output (log above)" >&2
      return 1 ;;
    install-failed*)
      rc="${state#install-failed }"
      cat "${BATS_FILE_TMPDIR}/install.err" >&2
      if [[ "$rc" = "4" ]]; then
        echo "otelcol-contrib checksum mismatch: refusing to run an unverified binary" >&2
        return 1
      fi
      if [[ "${GITHUB_ACTIONS:-}" = "true" || "${CI:-}" = "true" ]]; then
        echo "otelcol-contrib could not be installed (exit $rc); this test must run in CI" >&2
        return 1
      fi
      skip "otelcol-contrib could not be fetched (installer exit $rc); the collector-in-the-loop redaction test needs it — it runs in CI" ;;
  esac
}

# Every string value anywhere in the exported output, one per line.
_all_strings() {
  jq -r '.. | strings' "$OUT"
}

# Every attribute key (resource, scope, record, datapoint) in the output.
_all_attr_keys() {
  jq -r '.. | objects | select(has("attributes")) | .attributes[]?.key' "$OUT" | sort -u
}

# Value of a log-record attribute for the record with the given event.sequence.
_log_attr() {
  local seq="$1" key="$2"
  jq -r --arg seq "$seq" --arg key "$key" '
    .resourceLogs[]?.scopeLogs[]?.logRecords[]?
    | select(any(.attributes[]?; .key == "event.sequence" and .value.intValue == $seq))
    | .attributes[] | select(.key == $key) | .value | (.stringValue // .intValue // .doubleValue // .boolValue | tostring)
  ' "$OUT"
}

_resource_attr() {
  local key="$1"
  jq -r --arg key "$key" '
    [.resourceLogs[]?, .resourceMetrics[]?] | .[].resource.attributes[]?
    | select(.key == $key) | .value.stringValue' "$OUT" | sort -u
}

# ===========================================================================
# static: config shape
# ===========================================================================

@test "config: the OTLP receiver listens on 127.0.0.1 only, port 4318 by default, HTTP only" {
  run yq -r '.receivers.otlp.protocols.http.endpoint' "$CONFIG"
  [ "$output" = '127.0.0.1:${env:OTELCOL_OTLP_PORT:-4318}' ]
  run yq -r '.receivers.otlp.protocols.grpc' "$CONFIG"
  [ "$output" = "null" ]
}

@test "config: redaction is an allowlist that drops every other key" {
  run yq -r '.processors.redaction.allow_all_keys' "$CONFIG"
  [ "$output" = "false" ]
}

@test "config: the allowlist keeps the attributes the analytics join on" {
  local allowed key
  allowed="$(yq -r '.processors.redaction.allowed_keys[]' "$CONFIG")"
  for key in skill.name skill_name agent.name tool_name mcp_server.name mcp_server_name mcp_tool_name mcp_tool.name \
    session.id event.sequence event.name prompt.id duration_ms tool_result_size_bytes prompt_length \
    input_tokens output_tokens cost_usd success error status_code attempt model \
    cache_creation_5m_tokens cache_creation_1h_tokens ttft_ms query_source effort speed request_status \
    total_duration_ms hook_event \
    source persona ring github.repository github.workflow github.run_id github.run_attempt \
    github.pr_number github.issue_number tier service.name; do
    grep -qxF -- "$key" <<< "$allowed" || { echo "missing from allowlist: $key"; false; }
  done
}

@test "config: no sensitive key is on the allowlist" {
  local allowed key
  allowed="$(yq -r '.processors.redaction.allowed_keys[]' "$CONFIG")"
  for key in full_command bash_command tool_parameters tool_input file_path prompt \
    user.email user.id user.account_uuid user.account_id organization.id host.name; do
    run ! grep -qxF -- "$key" <<< "$allowed"
  done
}

@test "config: allowlisted values are scanned for emails and credential formats" {
  run yq -r '.processors.redaction.blocked_values | length' "$CONFIG"
  [ "$output" -ge 2 ]
  run yq -r '.processors.redaction.summary' "$CONFIG"
  [ "$output" = "silent" ]
}

@test "config: no traces pipeline (v1 does not depend on traces; spans fail closed)" {
  run yq -r '.service.pipelines | keys | .[]' "$CONFIG"
  [ "$output" = "$(printf 'logs\nmetrics')" ]
}

@test "config: every pipeline redacts, and redaction runs after extraction and before batch" {
  local p procs
  for p in logs metrics; do
    procs="$(yq -r ".service.pipelines.${p}.processors | join(\" \")" "$CONFIG")"
    [[ " $procs " = *" redaction "* ]]
    [[ "$procs" = *"redaction"*"batch" ]]
  done
  procs="$(yq -r '.service.pipelines.logs.processors | join(" ")' "$CONFIG")"
  [[ "$procs" = "resource/desk_persona transform/extract redaction transform/sanitize batch" ]]
}

@test "config: the desk-persona header only fills an unset persona, first in both pipelines (#2714)" {
  [ "$(yq -r '.receivers.otlp.protocols.http.include_metadata' "$CONFIG")" = "true" ]
  [ "$(yq -r '.processors["resource/desk_persona"].attributes | length' "$CONFIG")" = "1" ]
  [ "$(yq -r '.processors["resource/desk_persona"].attributes[0] | .key + " " + .from_context + " " + .action' "$CONFIG")" \
    = "persona metadata.x-otel-persona insert" ]
  for p in logs metrics; do
    [ "$(yq -r ".service.pipelines.${p}.processors[0]" "$CONFIG")" = "resource/desk_persona" ]
  done
}

@test "config: metrics are normalised to delta temporality" {
  run yq -r '.service.pipelines.metrics.processors | join(" ")' "$CONFIG"
  [[ "$output" = *"cumulative_to_delta"* ]]
}

@test "config: the default transport is the local file exporter (ADR-0019 option b)" {
  run yq -r '.service.pipelines.logs.exporters | join(" ")' "$CONFIG"
  [ "$output" = "file/logs" ]
  run yq -r '.service.pipelines.metrics.exporters | join(" ")' "$CONFIG"
  [ "$output" = "file/metrics" ]
  run yq -r '.exporters["file/logs"].path + " " + .exporters["file/metrics"].path' "$CONFIG"
  [ "$output" = '${env:OTELCOL_FILE_DIR:-.}/otel-logs.jsonl ${env:OTELCOL_FILE_DIR:-.}/otel-metrics.jsonl' ]
}

@test "config: no exporter is shared between pipelines (a shared one loses data on shutdown)" {
  local f
  for f in "$CONFIG" "$S3_OVERLAY"; do
    run yq -r '[.service.pipelines[].exporters[]] | length == (unique | length)' "$f"
    [ "$output" = "true" ]
  done
}

@test "config: the S3 overlay switches both pipelines to awss3, by config only" {
  run yq -r '.service.pipelines.logs.exporters | join(" ")' "$S3_OVERLAY"
  [ "$output" = "awss3/logs" ]
  run yq -r '.service.pipelines.metrics.exporters | join(" ")' "$S3_OVERLAY"
  [ "$output" = "awss3/metrics" ]
  # the overlay must not touch the redaction chain
  run yq -r '.processors // {} | keys | length' "$S3_OVERLAY"
  [ "$output" = "0" ]
  run yq -r '.service.pipelines.logs.processors' "$S3_OVERLAY"
  [ "$output" = "null" ]
}

@test "config: bucket, region and prefix come from env var names, never literals (public repo)" {
  local v e
  for e in awss3/logs awss3/metrics; do
    for v in s3_bucket region; do
      run yq -r "explode(.) | .exporters[\"${e}\"].s3uploader.${v}" "$S3_OVERLAY"
      [[ "$output" =~ ^\$\{env:OTELCOL_S3_[A-Z_]+\}$ ]]
    done
  done
  # otel/aws/ holds the CloudFormation foundation (#2706), whose ARN templates
  # and OIDC audience are legitimate; this guard covers the collector configs.
  run ! grep -rEn --exclude-dir=aws 'arn:aws|[0-9]{12}|amazonaws\.com' "${REPO_ROOT}/otel"
}

# ===========================================================================
# static: installer pins
# ===========================================================================

@test "installer: pins one otelcol-contrib version and a sha256 for each platform" {
  run grep -E '^OTELCOL_VERSION="[0-9]+\.[0-9]+\.[0-9]+"$' "$INSTALLER"
  [ "$status" -eq 0 ]
  local p
  for p in linux_amd64 linux_arm64 darwin_amd64 darwin_arm64; do
    grep -Eq "^  ${p}\) echo [0-9a-f]{64} ;;$" "$INSTALLER" || { echo "no sha256 pin for $p"; false; }
  done
}

@test "installer: an unknown option is a usage error" {
  run bash "$INSTALLER" --bogus
  [ "$status" -eq 2 ]
}

@test "installer: a corrupt cached tarball is refused (exit 4), never run" {
  local cache="${BATS_TEST_TMPDIR}/cache" version platform
  version="$(sed -n 's/^OTELCOL_VERSION="\(.*\)"$/\1/p' "$INSTALLER")"
  platform="$(bash "$INSTALLER" --print-platform)"
  mkdir -p "$cache/$version"
  printf 'not the release\n' > "$cache/$version/otelcol-contrib_${version}_${platform}.tar.gz"
  # no network fallback: --offline uses only the cache
  OTELCOL_CACHE_DIR="$cache" run bash "$INSTALLER" --offline
  [ "$status" -eq 4 ]
  [[ "$output" = *"checksum mismatch"* ]]
  [ ! -e "$cache/$version/otelcol-contrib_${version}_${platform}.tar.gz" ]
  [ ! -e "$cache/$version/${platform}/otelcol-contrib" ]
}

@test "installer: offline with an empty cache fails as a fetch failure (exit 3)" {
  OTELCOL_CACHE_DIR="${BATS_TEST_TMPDIR}/empty" run bash "$INSTALLER" --offline
  [ "$status" -eq 3 ]
}

# ===========================================================================
# the real collector binary
# ===========================================================================

@test "collector: the installed binary is the pinned version" {
  _require_collector
  local version
  version="$(sed -n 's/^OTELCOL_VERSION="\(.*\)"$/\1/p' "$INSTALLER")"
  run "$OTELCOL_BIN" --version
  [ "$status" -eq 0 ]
  [[ "$output" = *"version ${version}"* ]]
}

@test "collector: both configs validate with the real binary" {
  _require_collector
  run "$OTELCOL_BIN" validate --config "$CONFIG"
  [ "$status" -eq 0 ]
  OTELCOL_S3_BUCKET=example-bucket OTELCOL_S3_REGION=us-east-1 \
    run "$OTELCOL_BIN" validate --config "$CONFIG" --config "$S3_OVERLAY"
  [ "$status" -eq 0 ]
}

@test "collector: no sensitive value survives — commands, parameters, inputs, paths, prompt, email" {
  _require_collector
  # the fixtures really do carry each sensitive field (guards against a fixture
  # edit that would make this test pass trivially)
  local key
  for key in full_command tool_parameters tool_input file_path prompt user.email; do
    grep -q "\"$key\"" "$FIX/logs.json" || { echo "fixture lacks $key"; false; }
  done
  run grep -c SECRET "$FIX/logs.json"
  [ "$output" -gt 20 ]

  run grep -n SECRET "$OUT"
  [ "$status" -eq 1 ]
  run ! grep -Eq '@example\.invalid|/home/runner' "$OUT"
}

@test "collector: no sensitive key survives, on records, datapoints or the resource" {
  _require_collector
  local keys key
  keys="$(_all_attr_keys)"
  [ -n "$keys" ]
  for key in full_command bash_command tool_parameters tool_input file_path prompt user.email \
    user.id user.account_uuid organization.id host.name claude_code.future_sensitive_field \
    nested_future scope.secret; do
    run ! grep -qxF -- "$key" <<< "$keys"
  done
}

@test "collector: every attribute key in the output is on the allowlist (fails closed)" {
  _require_collector
  local allowed key
  allowed="$(yq -r '.processors.redaction.allowed_keys[]' "$CONFIG")"
  while IFS= read -r key; do
    grep -qxF -- "$key" <<< "$allowed" || { echo "not allowlisted but exported: $key"; false; }
  done < <(_all_attr_keys)
}

@test "collector: allowlisted record fields survive with their values" {
  _require_collector
  local sid="5f1c2a9e-0b7d-4c55-9a43-1d2e3f405060"
  [ "$(_log_attr 2 tool_name)" = "Bash" ]
  [ "$(_log_attr 2 session.id)" = "$sid" ]
  [ "$(_log_attr 2 event.sequence)" = "2" ]
  [ "$(_log_attr 2 event.name)" = "tool_result" ]
  [ "$(_log_attr 2 success)" = "false" ]
  [ "$(_log_attr 2 duration_ms)" = "120" ]
  [ "$(_log_attr 2 tool_result_size_bytes)" = "512" ]
  [ "$(_log_attr 2 decision)" = "accept" ]
  [ "$(_log_attr 1 prompt_length)" = "57" ]
  [ "$(_log_attr 6 skill.name)" = "dev-lead-implement" ]
  [ "$(_log_attr 6 agent.name)" = "qa-lead" ]
  [ "$(_log_attr 6 cost_usd)" = "0.0123" ]
  [ "$(_log_attr 6 input_tokens)" = "1200" ]
  [ "$(_log_attr 4 mcp_server.name)" = "github" ]
  [ "$(_log_attr 7 status_code)" = "529" ]
  [ "$(_log_attr 7 attempt)" = "2" ]
  # cache and latency attributes of api_request (#3039)
  [ "$(_log_attr 6 cache_creation_5m_tokens)" = "20" ]
  [ "$(_log_attr 6 cache_creation_1h_tokens)" = "30" ]
  [ "$(_log_attr 6 ttft_ms)" = "640" ]
  [ "$(_log_attr 6 query_source)" = "agent:builtin:general-purpose" ]
  [ "$(_log_attr 6 effort)" = "high" ]
  [ "$(_log_attr 6 speed)" = "normal" ]
  [ "$(_log_attr 6 request_status)" = "cancelled" ]
}

@test "collector: the error field is kept as a flag, its free text replaced" {
  _require_collector
  [ "$(_log_attr 2 error)" = "redacted" ]
  [ "$(_log_attr 7 error)" = "redacted" ]
  # a record with no error does not gain one
  [ -z "$(_log_attr 3 error)" ]
}

@test "collector: skill and MCP names are lifted out of tool_parameters before it is dropped" {
  _require_collector
  [ "$(_log_attr 3 skill_name)" = "dev-lead-implement" ]
  [ "$(_log_attr 4 mcp_server_name)" = "github" ]
  [ "$(_log_attr 4 mcp_tool_name)" = "get_issue" ]
  # a value that is not a plain identifier (here a path) is not lifted
  [ -z "$(_log_attr 5 skill_name)" ]
}

# #2790: tests/fixtures/otel-collector/skill-activated.json is one Skill call
# with the attribute set Claude Code 2.1.341 emitted in a local session
# (tool_decision 101, skill_activated 102, tool_result 103), plus skill
# arguments in tool_parameters, tool_input and a skill.args attribute.
@test "collector: skill_activated keeps its event name and skill name, never the skill's arguments" {
  _require_collector
  # the fixture really carries the arguments (no trivial pass)
  grep -q 'SECRET-SKILL-ARGS' "$FIX/skill-activated.json"
  grep -q '"skill.args"' "$FIX/skill-activated.json"

  [ "$(_log_attr 102 event.name)" = "skill_activated" ]
  [ "$(_log_attr 102 skill.name)" = "probe-hello" ]
  [ "$(_log_attr 102 session.id)" = "7a2b3c4d-5e6f-4a1b-8c2d-3e4f5a6b7c8d" ]
  run jq -r '.resourceLogs[]?.scopeLogs[]?.logRecords[]?
    | select(any(.attributes[]?; .key == "event.sequence" and .value.intValue == "102")) | .body.stringValue' "$OUT"
  [ "$output" = "claude_code.skill_activated" ]
  # the Skill tool's decision and result carry the name too (lifted from
  # tool_parameters), and the tool name stays countable
  [ "$(_log_attr 101 skill_name)" = "probe-hello" ]
  [ "$(_log_attr 103 skill_name)" = "probe-hello" ]
  [ "$(_log_attr 103 tool_name)" = "Skill" ]
  # only the name: arguments, parameters, inputs and unlisted skill fields are gone
  local seq key
  for seq in 101 102 103; do
    for key in skill.args skill.source invocation_trigger tool_parameters tool_input user.id user.email; do
      [ -z "$(_log_attr "$seq" "$key")" ] || { echo "seq $seq kept $key"; false; }
    done
  done
  run ! grep -q 'SECRET-SKILL' "$OUT"
}

@test "collector → shipper: output carrying skill_activated passes re-validation with its content unchanged" {
  _require_collector
  local zip="${BATS_TEST_TMPDIR}/otel.zip" out="${BATS_TEST_TMPDIR}/shipped" f
  (cd "$OUT_DIR" && python3 -I -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    for n in ("otel-logs.jsonl", "otel-metrics.jsonl"):
        z.write(n)' "$zip")
  run python3 -I "${REPO_ROOT}/scripts/otel-ship-validate.py" --config "$CONFIG" --out-dir "$out" "$zip"
  [ "$status" -eq 0 ]
  # Same JSON (the validator may re-format a float, e.g. 3.5e-06).
  for f in otel-logs.jsonl otel-metrics.jsonl; do
    [ "$(jq -S -c . "$OUT_DIR/$f")" = "$(jq -S -c . "$out/$f")" ] || { echo "$f changed"; false; }
  done
  run jq -r '.resourceLogs[]?.scopeLogs[]?.logRecords[]? | .attributes[]?
    | select(.key == "skill.name") | .value.stringValue' "$out/otel-logs.jsonl"
  [[ "$output" == *probe-hello* ]]
  # A failed request ships too (#3039): api_error with its status code and attempt.
  run jq -r '.resourceLogs[]?.scopeLogs[]?.logRecords[]?
    | (.attributes | map({key, value: (.value | to_entries[0].value | tostring)}) | from_entries)
    | select(."event.name" == "api_error") | [.status_code, .attempt, .error] | join(" ")' "$out/otel-logs.jsonl"
  [ "$output" = "529 2 redacted" ]
}

@test "collector: an email inside an allowlisted value is masked" {
  _require_collector
  run _log_attr 8 agent.name
  [ -n "$output" ]
  [[ "$output" != *"@"* ]]
  [[ "$output" != *SECRET* ]]
}

@test "collector: a file path inside an allowlisted value is masked whole" {
  _require_collector
  run _log_attr 9 skill.name
  [ -n "$output" ]
  [[ "$output" != *"/"* ]]
  [[ "$output" != *SECRET* && "$output" != *runner* && "$output" != *skill* ]]
  # a repository slug (one slash) is not a path and survives
  [ "$(_resource_attr github.repository)" = "combsmith/widget" ]
}

@test "config: blocked_values carries a whole-token file-path pattern" {
  run yq -r '.processors.redaction.blocked_values[] | select(test("/.*/"))' "$CONFIG"
  [ -n "$output" ]
}

@test "collector: log bodies keep only the claude_code.<event> name" {
  _require_collector
  run jq -r '.resourceLogs[]?.scopeLogs[]?.logRecords[]? | .body.stringValue // "NON-STRING"' "$OUT"
  [[ "$output" = *"claude_code.tool_result"* ]]
  [[ "$output" != *"NON-STRING"* ]]
  local body
  while IFS= read -r body; do
    [[ -z "$body" || "$body" =~ ^claude_code\.[a-z_.]+$ ]] || { echo "unexpected body: $body"; false; }
  done <<< "$output"
}

@test "collector: the resource attributes the analytics join on survive" {
  _require_collector
  [ "$(_resource_attr source)" = "claude-code-ci" ]
  [ "$(_resource_attr persona)" = "dev-lead" ]
  [ "$(_resource_attr ring)" = "ring0" ]
  [ "$(_resource_attr github.repository)" = "combsmith/widget" ]
  [ "$(_resource_attr github.workflow)" = "Dev Lead" ]
  [ "$(_resource_attr github.run_id)" = "123456789" ]
  [ "$(_resource_attr github.run_attempt)" = "2" ]
  [ "$(_resource_attr github.pr_number)" = "42" ]
  [ "$(_resource_attr github.issue_number)" = "41" ]
  [ "$(_resource_attr service.name)" = "claude-code" ]
}

@test "collector: native claude_code.* metric names are kept, with allowlisted datapoint attributes" {
  _require_collector
  run jq -r '.resourceMetrics[]?.scopeMetrics[]?.metrics[]?.name' "$OUT"
  [[ "$output" = *"claude_code.token.usage"* ]]
  [[ "$output" = *"claude_code.cost.usage"* ]]
  [[ "$output" != *"gen_ai"* ]]
  run jq -r '.resourceMetrics[]?.scopeMetrics[]?.metrics[]? | select(.name == "claude_code.token.usage")
    | .sum.dataPoints[].attributes[] | "\(.key)=\(.value.stringValue)"' "$OUT"
  [[ "$output" = *"type=input"* ]]
  [[ "$output" = *"model=claude-sonnet-x"* ]]
  [[ "$output" = *"session.id=5f1c2a9e-0b7d-4c55-9a43-1d2e3f405060"* ]]
}

@test "collector: every exported sum is delta temporality" {
  _require_collector
  run jq -r '.resourceMetrics[]?.scopeMetrics[]?.metrics[]? | select(.sum) | "\(.name) \(.sum.aggregationTemporality)"' "$OUT"
  [ -n "$output" ]
  [[ "$output" = *"claude_code.lines_of_code.count 1"* ]]
  run ! grep -Eq ' 2$' <<< "$output"
}

@test "collector: traces are refused (no traces pipeline)" {
  _require_collector
  run cat "${BATS_FILE_TMPDIR}/traces.code"
  [ "$output" != "200" ]
}

@test "collector: error text, structured and path-shaped values, and exemplars never leave on metrics" {
  _require_collector
  local port pid i dir body
  port="$(_free_port)"
  dir="${BATS_TEST_TMPDIR}/hardening"
  mkdir -p "$dir"
  OTELCOL_OTLP_PORT="$port" OTELCOL_FILE_DIR="$dir" "$OTELCOL_BIN" --config "$CONFIG" > "$dir/log" 2>&1 3>&- &
  pid=$!
  for i in $(seq 1 60); do
    [[ "$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' --data '{}' "http://127.0.0.1:${port}/v1/metrics" || true)" = "200" ]] && break
    sleep 0.5
  done
  body='{"resourceMetrics":[{"resource":{"attributes":[{"key":"error","value":{"stringValue":"RESERR Bearer opaque"}},
    {"key":"skill.name","value":{"stringValue":"/RESONESLASH"}},
    {"key":"agent.name","value":{"stringValue":"C:\\\\RESWIN"}},
    {"key":"plugin.name","value":{"stringValue":"good-plugin"}}]},"scopeMetrics":[{"metrics":[
    {"name":"keep","sum":{"aggregationTemporality":1,"isMonotonic":true,"dataPoints":[{"asInt":"1","timeUnixNano":"1","attributes":[
      {"key":"error","value":{"stringValue":"DPERR Bearer opaque"}},
      {"key":"skill.name","value":{"arrayValue":{"values":[{"stringValue":"ARRAYSECRET"}]}}},
      {"key":"tool_name","value":{"stringValue":"/ONESLASHSECRET"}},
      {"key":"agent.name","value":{"stringValue":"C:\\\\WINSECRET"}},
      {"key":"mcp_tool.name","value":{"stringValue":"get_issue"}}]}]}},
    {"name":"exemplar","sum":{"aggregationTemporality":1,"isMonotonic":true,"dataPoints":[{"asInt":"1","timeUnixNano":"1","exemplars":[{"asInt":"1","timeUnixNano":"1","filteredAttributes":[{"key":"user.email","value":{"stringValue":"EXSECRET"}}]}]}]}}
  ]}]}]}'
  curl -sf -o /dev/null -H 'Content-Type: application/json' --data "$body" "http://127.0.0.1:${port}/v1/metrics" \
    || { kill -TERM "$pid"; wait "$pid" || true; false; }
  # the same resource identifiers on the logs pipeline
  curl -sf -o /dev/null -H 'Content-Type: application/json' "http://127.0.0.1:${port}/v1/logs" --data '{"resourceLogs":[{"resource":{"attributes":[
    {"key":"skill.name","value":{"stringValue":"/RESLOGONESLASH"}},
    {"key":"agent.name","value":{"stringValue":"C:\\\\RESLOGWIN"}},
    {"key":"plugin.name","value":{"stringValue":"good-plugin"}}]},"scopeLogs":[{"logRecords":[{"timeUnixNano":"1","body":{"stringValue":"claude_code.api_request"}}]}]}]}'
  kill -TERM "$pid"
  wait "$pid" || true
  run grep -E 'RESONESLASH|RESWIN|RESLOGONESLASH|RESLOGWIN' "$dir/otel-metrics.jsonl" "$dir/otel-logs.jsonl"
  [ "$status" -eq 1 ]
  [ "$(jq -r '.. | objects | select(.key == "plugin.name") | .value.stringValue' "$dir/otel-metrics.jsonl")" = "good-plugin" ]
  run grep -E 'RESERR|DPERR|ARRAYSECRET|ONESLASHSECRET|WINSECRET|EXSECRET' "$dir/otel-metrics.jsonl"
  [ "$status" -eq 1 ]
  [ "$(jq -r '.. | objects | select(.key == "mcp_tool.name") | .value.stringValue' "$dir/otel-metrics.jsonl")" = "get_issue" ]
  [ "$(jq -r '[.. | objects | select(.key == "error") | .value.stringValue] | unique | join(",")' "$dir/otel-metrics.jsonl")" = "redacted" ]
}

# ---------------------------------------------------------------------------
# Free-text allowlisted keys (model, type, language, decision, source, persona,
# ring, github.workflow, service.*, os.*, host.arch, terminal.type, app.version,
# session.id, prompt.id): a value survives only as a string of at most 128
# characters with no `/` or backslash. github.repository must be owner/repo.
# One test per rule; each sends the bad value on the resource, a log record and
# a datapoint, and a good value that must stay.
# ---------------------------------------------------------------------------

# _free_text_case <marker> <value-json-fragment, e.g. {"stringValue":"x"}>
# Sends <value> as `model`, `persona` and `github.workflow` everywhere, plus a
# good `ring` value, and leaves the collector output in $dir.
_free_text_case() {
  local marker="$1" valjson="$2" wfjson="${3:-$2}" port pid i dir attrs
  port="$(_free_port)"
  dir="${BATS_TEST_TMPDIR}/freetext"
  mkdir -p "$dir"
  OTELCOL_OTLP_PORT="$port" OTELCOL_FILE_DIR="$dir" "$OTELCOL_BIN" --config "$CONFIG" > "$dir/log" 2>&1 3>&- &
  pid=$!
  for i in $(seq 1 60); do
    [[ "$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' --data '{}' "http://127.0.0.1:${port}/v1/metrics" || true)" = "200" ]] && break
    sleep 0.5
  done
  attrs='[{"key":"model","value":'"$valjson"'},{"key":"persona","value":'"$valjson"'},{"key":"github.workflow","value":'"$wfjson"'},{"key":"ring","value":{"stringValue":"ring0"}}]'
  curl -sf -o /dev/null -H 'Content-Type: application/json' "http://127.0.0.1:${port}/v1/logs" --data '{"resourceLogs":[{"resource":{"attributes":'"$attrs"'},"scopeLogs":[{"logRecords":[{"timeUnixNano":"1","body":{"stringValue":"claude_code.api_request"},"attributes":'"$attrs"'}]}]}]}' \
    || { kill -TERM "$pid"; wait "$pid" || true; false; }
  curl -sf -o /dev/null -H 'Content-Type: application/json' "http://127.0.0.1:${port}/v1/metrics" --data '{"resourceMetrics":[{"resource":{"attributes":'"$attrs"'},"scopeMetrics":[{"metrics":[{"name":"keep","sum":{"aggregationTemporality":1,"isMonotonic":true,"dataPoints":[{"asInt":"1","timeUnixNano":"1","attributes":'"$attrs"'}]}}]}]}]}' \
    || { kill -TERM "$pid"; wait "$pid" || true; false; }
  kill -TERM "$pid"
  wait "$pid" || true
  FREETEXT_DIR="$dir"
  # the good value is kept in all three places (logs: resource + record; metrics: resource + datapoint)
  [ "$(jq -n '[inputs | .. | objects | select(.key == "ring")] | length' "$dir/otel-logs.jsonl" "$dir/otel-metrics.jsonl")" = "4" ]
  # the bad value is gone for every checked key
  run jq -r '.. | objects | select((.key == "model" or .key == "persona" or .key == "github.workflow") and .value.stringValue != "Dev Lead") | .key' \
    "$dir/otel-logs.jsonl" "$dir/otel-metrics.jsonl"
  [ -z "$output" ]
  run grep -F "$marker" "$dir/otel-logs.jsonl" "$dir/otel-metrics.jsonl"
  [ "$status" -eq 1 ]
}

@test "collector: x-otel-persona labels a desk session, never overrides a set persona, and is sanitized (#2714)" {
  _require_collector
  local port pid i dir body
  port="$(_free_port)"
  dir="${BATS_TEST_TMPDIR}/desk-persona"
  mkdir -p "$dir"
  OTELCOL_OTLP_PORT="$port" OTELCOL_FILE_DIR="$dir" "$OTELCOL_BIN" --config "$CONFIG" > "$dir/log" 2>&1 3>&- &
  pid=$!
  for i in $(seq 1 60); do
    [[ "$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' --data '{}' "http://127.0.0.1:${port}/v1/logs" || true)" = "200" ]] && break
    sleep 0.5
  done
  _log() {  # <tag> [extra resource attribute JSON]
    printf '{"resourceLogs":[{"resource":{"attributes":[{"key":"source","value":{"stringValue":"claude-code-laptop"}},{"key":"session.id","value":{"stringValue":"%s"}}%s]},"scopeLogs":[{"logRecords":[{"timeUnixNano":"1","body":{"stringValue":"claude_code.api_request"}}]}]}]}' "$1" "${2:-}"
  }
  curl -sf -o /dev/null -H 'Content-Type: application/json' -H 'x-otel-persona: desk:software-factory' \
    --data "$(_log header)" "http://127.0.0.1:${port}/v1/logs"
  curl -sf -o /dev/null -H 'Content-Type: application/json' --data "$(_log noheader)" "http://127.0.0.1:${port}/v1/logs"
  curl -sf -o /dev/null -H 'Content-Type: application/json' -H 'x-otel-persona: desk:spoof' \
    --data "$(_log ci ',{"key":"persona","value":{"stringValue":"dev-lead"}}')" "http://127.0.0.1:${port}/v1/logs"
  curl -sf -o /dev/null -H 'Content-Type: application/json' -H 'x-otel-persona: /Users/someone/secret' \
    --data "$(_log pathy)" "http://127.0.0.1:${port}/v1/logs"
  kill -TERM "$pid"
  wait "$pid" || true
  _persona() {  # persona of the resource whose session.id is $1, or "none"
    jq -r --arg s "$1" '.resourceLogs[] | .resource.attributes as $a
      | select(any($a[]; .key == "session.id" and .value.stringValue == $s))
      | ([$a[] | select(.key == "persona") | .value.stringValue] | first // "none")' "$dir/otel-logs.jsonl"
  }
  [ "$(_persona header)" = "desk:software-factory" ]
  [ "$(_persona noheader)" = "none" ]
  [ "$(_persona ci)" = "dev-lead" ]
  # a path never survives: deleted, or masked whole by blocked_values
  [[ "$(_persona pathy)" != */* ]]
  run grep -c 'someone' "$dir/otel-logs.jsonl"
  [ "$output" = "0" ]
}

@test "collector: a map value on a free-text allowlisted key is deleted" {
  _require_collector
  _free_text_case MAPSECRET '{"kvlistValue":{"values":[{"key":"k","value":{"stringValue":"MAPSECRET"}}]}}'
}

@test "collector: a one-slash path on a free-text allowlisted key is deleted" {
  _require_collector
  # github.workflow is exempt from the slash rule (workflow names may hold `/`), so it gets a plain value here
  _free_text_case ONESLASHFT '{"stringValue":"ONESLASHFT/leaf"}' '{"stringValue":"Dev Lead"}'
}

@test "collector: github.workflow keeps a name containing a slash, rejects a backslash" {
  _require_collector
  local port pid i dir attrs
  port="$(_free_port)"
  dir="${BATS_TEST_TMPDIR}/wfslash"
  mkdir -p "$dir"
  OTELCOL_OTLP_PORT="$port" OTELCOL_FILE_DIR="$dir" "$OTELCOL_BIN" --config "$CONFIG" > "$dir/log" 2>&1 3>&- &
  pid=$!
  for i in $(seq 1 60); do
    [[ "$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' --data '{}' "http://127.0.0.1:${port}/v1/metrics" || true)" = "200" ]] && break
    sleep 0.5
  done
  attrs='[{"key":"github.workflow","value":{"stringValue":"Model A/B (non-regression)"}}]'
  curl -sf -o /dev/null -H 'Content-Type: application/json' "http://127.0.0.1:${port}/v1/logs" --data '{"resourceLogs":[{"resource":{"attributes":'"$attrs"'},"scopeLogs":[{"logRecords":[{"timeUnixNano":"1","body":{"stringValue":"claude_code.api_request"},"attributes":'"$attrs"'}]}]}]}' \
    || { kill -TERM "$pid"; wait "$pid" || true; false; }
  curl -sf -o /dev/null -H 'Content-Type: application/json' "http://127.0.0.1:${port}/v1/metrics" --data '{"resourceMetrics":[{"resource":{"attributes":'"$attrs"'},"scopeMetrics":[{"metrics":[{"name":"keep","sum":{"aggregationTemporality":1,"isMonotonic":true,"dataPoints":[{"asInt":"1","timeUnixNano":"1","attributes":'"$attrs"'}]}}]}]}]}' \
    || { kill -TERM "$pid"; wait "$pid" || true; false; }
  kill -TERM "$pid"
  wait "$pid" || true
  [ "$(jq -n '[inputs | .. | objects | select(.key == "github.workflow" and .value.stringValue == "Model A/B (non-regression)")] | length' "$dir/otel-logs.jsonl" "$dir/otel-metrics.jsonl")" = "4" ]
}

@test "collector: a backslash path on a free-text allowlisted key is deleted" {
  _require_collector
  _free_text_case BSLASHFT '{"stringValue":"C:\\BSLASHFT"}'
}

@test "collector: an over-long value on a free-text allowlisted key is deleted" {
  _require_collector
  _free_text_case LONGFTAAAA "{\"stringValue\":\"LONGFTAAAA$(printf 'a%.0s' $(seq 1 130))\"}"
}

@test "collector: github.repository must be owner/repo, and a free-text key with a space survives" {
  _require_collector
  local port pid i dir
  port="$(_free_port)"
  dir="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "$dir"
  OTELCOL_OTLP_PORT="$port" OTELCOL_FILE_DIR="$dir" "$OTELCOL_BIN" --config "$CONFIG" > "$dir/log" 2>&1 3>&- &
  pid=$!
  for i in $(seq 1 60); do
    [[ "$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' --data '{}' "http://127.0.0.1:${port}/v1/logs" || true)" = "200" ]] && break
    sleep 0.5
  done
  curl -sf -o /dev/null -H 'Content-Type: application/json' "http://127.0.0.1:${port}/v1/logs" --data '{"resourceLogs":[
    {"resource":{"attributes":[{"key":"github.repository","value":{"stringValue":"a/b/c"}},{"key":"github.workflow","value":{"stringValue":"Dev Lead"}}]},"scopeLogs":[{"logRecords":[{"timeUnixNano":"1","body":{"stringValue":"claude_code.x"}}]}]},
    {"resource":{"attributes":[{"key":"github.repository","value":{"stringValue":"combsmith/widget"}}]},"scopeLogs":[{"logRecords":[{"timeUnixNano":"1","body":{"stringValue":"claude_code.x"}}]}]}]}' \
    || { kill -TERM "$pid"; wait "$pid" || true; false; }
  kill -TERM "$pid"
  wait "$pid" || true
  [ "$(jq -r '[.. | objects | select(.key == "github.repository") | .value.stringValue] | join(",")' "$dir/otel-logs.jsonl")" = "combsmith/widget" ]
  [ "$(jq -r '[.. | objects | select(.key == "github.workflow") | .value.stringValue] | join(",")' "$dir/otel-logs.jsonl")" = "Dev Lead" ]
}

# ===========================================================================
# review hardening: numeric type checks, credential masks, fail-closed sanitize
# ===========================================================================

# _send_attrs <attrs-json-array>: run the real collector, send one log record and
# one metric datapoint (with the attributes on resource and record/datapoint),
# and leave the output dir in $CASE_DIR.
_send_attrs() {
  local attrs="$1" port pid i
  port="$(_free_port)"
  CASE_DIR="${BATS_TEST_TMPDIR}/case"
  rm -rf "$CASE_DIR"; mkdir -p "$CASE_DIR"
  OTELCOL_OTLP_PORT="$port" OTELCOL_FILE_DIR="$CASE_DIR" "$OTELCOL_BIN" --config "$CONFIG" > "$CASE_DIR/log" 2>&1 3>&- &
  pid=$!
  for i in $(seq 1 60); do
    [[ "$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' --data '{}' "http://127.0.0.1:${port}/v1/metrics" || true)" = "200" ]] && break
    sleep 0.5
  done
  curl -s -o /dev/null -H 'Content-Type: application/json' "http://127.0.0.1:${port}/v1/logs" --data '{"resourceLogs":[{"resource":{"attributes":'"$attrs"'},"scopeLogs":[{"logRecords":[{"timeUnixNano":"1","body":{"stringValue":"claude_code.api_request"},"attributes":'"$attrs"'}]}]}]}' || true
  curl -s -o /dev/null -H 'Content-Type: application/json' "http://127.0.0.1:${port}/v1/metrics" --data '{"resourceMetrics":[{"resource":{"attributes":'"$attrs"'},"scopeMetrics":[{"metrics":[{"name":"keep","sum":{"aggregationTemporality":1,"isMonotonic":true,"dataPoints":[{"asInt":"1","timeUnixNano":"1","attributes":'"$attrs"'}]}}]}]}]}' || true
  kill -TERM "$pid"
  wait "$pid" || true
  touch "$CASE_DIR/otel-logs.jsonl" "$CASE_DIR/otel-metrics.jsonl"
}

# count of attributes with the given key in the case output
_case_key_count() {
  jq -n --arg k "$1" '[inputs | .. | objects | select(.key == $k)] | length' "$CASE_DIR/otel-logs.jsonl" "$CASE_DIR/otel-metrics.jsonl"
}

# _send_records <json array of attribute arrays>: like _send_attrs, but one log
# record per attribute array (named by its body), and no metrics.
_send_records() {
  local port pid i
  port="$(_free_port)"
  CASE_DIR="${BATS_TEST_TMPDIR}/case"
  rm -rf "$CASE_DIR"; mkdir -p "$CASE_DIR"
  OTELCOL_OTLP_PORT="$port" OTELCOL_FILE_DIR="$CASE_DIR" "$OTELCOL_BIN" --config "$CONFIG" > "$CASE_DIR/log" 2>&1 3>&- &
  pid=$!
  for i in $(seq 1 60); do
    [[ "$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' --data '{}' "http://127.0.0.1:${port}/v1/logs" || true)" = "200" ]] && break
    sleep 0.5
  done
  jq -nc --argjson r "$1" '{resourceLogs: [{scopeLogs: [{logRecords: ($r | map(
      {timeUnixNano: "1", body: {stringValue: "claude_code.hook_execution_complete"}, attributes: .}))}]}]}' \
    | curl -s -o /dev/null -H 'Content-Type: application/json' --data-binary @- "http://127.0.0.1:${port}/v1/logs" || true
  kill -TERM "$pid"
  wait "$pid" || true
  touch "$CASE_DIR/otel-logs.jsonl" "$CASE_DIR/otel-metrics.jsonl"
}

# _send_hook_records <key> <json array of bad strings> <one bad structured value>
# Every bad value of <key> must be deleted and leave no text behind, while
# tool_name on the same record stays.
_send_hook_records() {
  local records
  records="$(jq -nc --arg k "$1" --argjson bad "$2" --argjson s "$3" '($bad | map({stringValue: .})) + [$s]
    | map([{key: $k, value: .}, {key: "tool_name", value: {stringValue: "Bash"}}])')"
  _send_records "$records"
  [ "$(_case_key_count tool_name)" = "$(jq length <<< "$records")" ]
  [ "$(_case_key_count "$1")" = "0" ]
  run grep -F HOOKSECRET "$CASE_DIR/otel-logs.jsonl"
  [ "$status" -eq 1 ]
}

@test "collector: a path string on a numeric key (duration_ms) is deleted; a number and a numeric string survive" {
  _require_collector
  _send_attrs '[{"key":"duration_ms","value":{"stringValue":"PATHSECRET-x"}},{"key":"input_tokens","value":{"intValue":"5"}},{"key":"cost_usd","value":{"stringValue":"0.25"}}]'
  [ "$(_case_key_count duration_ms)" = "0" ]
  [ "$(_case_key_count input_tokens)" = "4" ]
  [ "$(_case_key_count cost_usd)" = "4" ]
  run grep -F PATHSECRET "$CASE_DIR/otel-logs.jsonl" "$CASE_DIR/otel-metrics.jsonl"
  [ "$status" -eq 1 ]
}

@test "collector: a map on a numeric key (cost_usd) is deleted" {
  _require_collector
  _send_attrs '[{"key":"cost_usd","value":{"kvlistValue":{"values":[{"key":"k","value":{"stringValue":"MAPNUMSECRET"}}]}}},{"key":"attempt","value":{"doubleValue":1.5}}]'
  [ "$(_case_key_count cost_usd)" = "0" ]
  [ "$(_case_key_count attempt)" = "4" ]
  run grep -F MAPNUMSECRET "$CASE_DIR/otel-logs.jsonl" "$CASE_DIR/otel-metrics.jsonl"
  [ "$status" -eq 1 ]
}

@test "collector: the api_request numbers drop text and maps, and keep numbers (#3039)" {
  _require_collector
  _send_attrs '[{"key":"cache_creation_5m_tokens","value":{"stringValue":"TEXTSECRET"}},{"key":"cache_creation_1h_tokens","value":{"kvlistValue":{"values":[{"key":"k","value":{"stringValue":"TEXTSECRET"}}]}}},{"key":"ttft_ms","value":{"stringValue":"TEXTSECRET 5"}}]'
  [ "$(_case_key_count cache_creation_5m_tokens)" = "0" ]
  [ "$(_case_key_count cache_creation_1h_tokens)" = "0" ]
  [ "$(_case_key_count ttft_ms)" = "0" ]
  run grep -F TEXTSECRET "$CASE_DIR/otel-logs.jsonl" "$CASE_DIR/otel-metrics.jsonl"
  [ "$status" -eq 1 ]
  _send_attrs '[{"key":"cache_creation_5m_tokens","value":{"intValue":"0"}},{"key":"cache_creation_1h_tokens","value":{"stringValue":"9"}},{"key":"ttft_ms","value":{"doubleValue":1.5}}]'
  [ "$(_case_key_count cache_creation_5m_tokens)" = "4" ]
  [ "$(_case_key_count cache_creation_1h_tokens)" = "4" ]
  [ "$(_case_key_count ttft_ms)" = "4" ]
}

@test "collector: effort, speed and request_status keep only their documented values; query_source only an identifier (#3039)" {
  _require_collector
  _send_attrs '[{"key":"effort","value":{"stringValue":"ENUMSECRET"}},{"key":"speed","value":{"stringValue":"fast ENUMSECRET"}},{"key":"request_status","value":{"stringValue":"failed: ENUMSECRET"}},{"key":"query_source","value":{"stringValue":"free text ENUMSECRET"}}]'
  local key
  for key in effort speed request_status query_source; do
    [ "$(_case_key_count "$key")" = "0" ] || { echo "$key kept"; false; }
  done
  run grep -F ENUMSECRET "$CASE_DIR/otel-logs.jsonl" "$CASE_DIR/otel-metrics.jsonl"
  [ "$status" -eq 1 ]
  _send_attrs '[{"key":"effort","value":{"stringValue":"xhigh"}},{"key":"speed","value":{"stringValue":"fast"}},{"key":"request_status","value":{"stringValue":"failed"}},{"key":"query_source","value":{"stringValue":"repl_main_thread"}}]'
  for key in effort speed request_status query_source; do
    [ "$(_case_key_count "$key")" = "4" ] || { echo "$key dropped"; false; }
  done
}

@test "collector: tier keeps only a short lowercase word (#3044)" {
  _require_collector
  _send_attrs '[{"key":"tier","value":{"stringValue":"Free text TIERSECRET"}}]'
  [ "$(_case_key_count tier)" = "0" ]
  run grep -F TIERSECRET "$CASE_DIR/otel-logs.jsonl" "$CASE_DIR/otel-metrics.jsonl"
  [ "$status" -eq 1 ]
  _send_attrs '[{"key":"tier","value":{"stringValue":"adjudicate"}}]'
  [ "$(_case_key_count tier)" = "4" ]
}

# #3172: Claude Code 2.1.358 sends both values as strings on
# claude_code.hook_execution_complete, e.g. total_duration_ms "205".
@test "collector: total_duration_ms keeps only an integer of up to 7 digits (#3172)" {
  _require_collector
  local v
  for v in '{"stringValue":"0"}' '{"stringValue":"9999999"}'; do
    _send_attrs '[{"key":"total_duration_ms","value":'"$v"'}]'
    [ "$(_case_key_count total_duration_ms)" = "4" ] || { echo "dropped: $v"; false; }
  done
  # one record per bad value, so a single collector run covers them all; the
  # good value beside each shows that the record itself arrived
  _send_hook_records total_duration_ms '["-5","1.5","12345678","","205 HOOKSECRET","/HOOKSECRET","205\nHOOKSECRET"]' \
    '{"kvlistValue":{"values":[{"key":"k","value":{"stringValue":"HOOKSECRET"}}]}}'
}

@test "collector: hook_event keeps only a documented hook event name (#3172)" {
  _require_collector
  _send_hook_records hook_event '["HOOKSECRET","stop","Stop HOOKSECRET","StopHOOKSECRET","HOOKSECRETStop","PreToolUse:Bash","","Stop\nHOOKSECRET"]' \
    '{"arrayValue":{"values":[{"stringValue":"Stop"}]}}'
}

@test "collector: hook keys are checked in every scope, not only on log records (#3172)" {
  _require_collector
  # _send_attrs puts the attribute on the resource, a log record and metric datapoints
  _send_attrs '[{"key":"total_duration_ms","value":{"stringValue":"HOOKSECRET"}},{"key":"hook_event","value":{"stringValue":"HOOKSECRET"}}]'
  [ "$(_case_key_count total_duration_ms)" = "0" ]
  [ "$(_case_key_count hook_event)" = "0" ]
  run grep -F HOOKSECRET "$CASE_DIR/otel-logs.jsonl" "$CASE_DIR/otel-metrics.jsonl"
  [ "$status" -eq 1 ]
  _send_attrs '[{"key":"hook_event","value":{"stringValue":"Stop"}},{"key":"total_duration_ms","value":{"stringValue":"205"}}]'
  [ "$(_case_key_count hook_event)" = "4" ]
  [ "$(_case_key_count total_duration_ms)" = "4" ]
}

@test "collector → shipper: hook_execution_complete keeps every documented hook event and its duration (#3172)" {
  _require_collector
  local names zip="${BATS_TEST_TMPDIR}/hook.zip" out="${BATS_TEST_TMPDIR}/hook-shipped"
  # https://code.claude.com/docs/en/hooks, the hook lifecycle table (2026-12-30)
  names='SessionStart Setup UserPromptSubmit UserPromptExpansion PreSkillShellCommand PreToolUse
    PermissionRequest PermissionDenied PostToolUse PostToolUseFailure PostToolBatch Notification
    MessageDisplay SubagentStart SubagentStop TaskCreated TaskCompleted Stop StopFailure Interrupt
    TeammateIdle InstructionsLoaded ConfigChange CwdChanged DirectoryAdded FileChanged WorktreeCreate
    WorktreeRemove PreCompact PostCompact PreModelSwitch PostModelSwitch Elicitation ElicitationResult
    SessionEnd'
  _send_records "$(jq -nc --arg names "$names" '[$names | splits("\\s+")] | map([
    {key: "event.name", value: {stringValue: "hook_execution_complete"}},
    {key: "hook_event", value: {stringValue: .}},
    {key: "hook_name", value: {stringValue: (. + ":HOOKSECRET")}},
    {key: "total_duration_ms", value: {stringValue: "205"}}])')"
  (cd "$CASE_DIR" && python3 -I -c 'import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.write("otel-logs.jsonl")' "$zip")
  run python3 -I "${REPO_ROOT}/scripts/otel-ship-validate.py" --config "$CONFIG" --out-dir "$out" "$zip"
  [ "$status" -eq 0 ]
  run jq -r '.resourceLogs[].scopeLogs[].logRecords[]
    | (.attributes | map({key, value: .value.stringValue}) | from_entries)
    | [."event.name", .hook_event, .total_duration_ms, (.hook_name // "-")] | join(" ")' "$out/otel-logs.jsonl"
  [ "$output" = "$(tr -s ' \n' '\n' <<< "$names" | sed 's/.*/hook_execution_complete & 205 -/')" ]
}

@test "collector: a word on success is deleted; a bool and true/false survive" {
  _require_collector
  _send_attrs '[{"key":"success","value":{"stringValue":"WORDSECRET"}}]'
  [ "$(_case_key_count success)" = "0" ]
  run grep -F WORDSECRET "$CASE_DIR/otel-logs.jsonl" "$CASE_DIR/otel-metrics.jsonl"
  [ "$status" -eq 1 ]
  _send_attrs '[{"key":"success","value":{"boolValue":true}}]'
  [ "$(_case_key_count success)" = "4" ]
  _send_attrs '[{"key":"success","value":{"stringValue":"false"}}]'
  [ "$(_case_key_count success)" = "4" ]
}

@test "collector: each credential format on an allowlisted key is masked" {
  _require_collector
  # Fake tokens are built at runtime so no literal credential sits in the repo.
  local gh pat ant aws
  gh="gh""p_"$(printf '%036d' 0)
  pat="github""_pat_"$(printf '%030d' 0)
  ant="sk""-ant-"$(printf '%030d' 0)
  aws="AK""IA"$(printf 'A%.0s' $(seq 1 16))
  _send_attrs '[{"key":"agent.name","value":{"stringValue":"'"$gh"'"}},{"key":"skill.name","value":{"stringValue":"'"$pat"'"}},{"key":"plugin.name","value":{"stringValue":"'"$ant"'"}},{"key":"tool_name","value":{"stringValue":"'"$aws"'"}}]'
  [ -s "$CASE_DIR/otel-logs.jsonl" ]
  local t
  for t in "$gh" "$pat" "$ant" "$aws"; do
    run grep -F "$t" "$CASE_DIR/otel-logs.jsonl" "$CASE_DIR/otel-metrics.jsonl"
    [ "$status" -eq 1 ]
  done
  # the keys are still present (masked, not dropped) or deleted by the type check; never the raw token
  run grep -F -e "ghp_" -e "github_pat_" -e "sk-ant-" -e "AKIA" "$CASE_DIR/otel-logs.jsonl" "$CASE_DIR/otel-metrics.jsonl"
  [ "$status" -eq 1 ]
}

@test "config: transform/sanitize fails closed (propagate); only transform/extract ignores errors" {
  [ "$(yq -r '.processors."transform/sanitize".error_mode' "$CONFIG")" = "propagate" ]
  [ "$(yq -r '.processors."transform/extract".error_mode' "$CONFIG")" = "ignore" ]
}
