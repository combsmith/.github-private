#!/usr/bin/env bats
# Tests for the collector wiring in .github/workflows/dev-lead-reusable.yml and
# .github/workflows/persona-runner-reusable.yml (#2711, at the end of this file)
# (#2708, epic #2703, ADR-0019 decisions 6 and 9, ADR-0005).
#
# The dispatch job runs the story-4 collector (otel/collector.yaml, installed by
# scripts/otelcol-install.sh) next to every Claude session. ADR-0019 option b
# sets the transport. The collector writes redacted OTLP-JSON with its `file`
# exporter, and the job uploads the output as the short-lived artifact
# `otel-<run_id>-<attempt>`. The central shipper (#2728) moves it to S3. The agent job gets
# no OIDC token and no AWS credentials, and the caller stubs are not changed.
#
# Telemetry is advisory. A collector failure must never change a run's
# conclusion or slow it down noticeably. So:
#   - every telemetry step is continue-on-error: true and has a timeout-minutes;
#   - the flush and the upload are if: always();
#   - the collector is installed and started in the background;
#   - the Claude Code OTel env is written only once the collector listens, so
#     Claude never exports to a dead port.
#
# The static half reads the workflow with yq. The behavioral half runs the
# steps' own `run:` scripts (extracted with yq) against a fake collector.
#
# Run: scripts/test-local.sh tests/otel_dev_lead_wiring.bats

bats_require_minimum_version 1.5.0

START="Start OTel collector (advisory)"
ENABLE="Enable Claude Code telemetry (advisory)"
FLUSH="Flush OTel collector (advisory)"
UPLOAD="Upload OTel telemetry (advisory)"

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  WF="${REPO_ROOT}/.github/workflows/dev-lead-reusable.yml"
  STUB="${REPO_ROOT}/.github/workflows/dev-lead.yml"
  command -v yq >/dev/null 2>&1 || skip "yq required"
}

teardown() {
  local f
  for f in "${BATS_TEST_TMPDIR}"/*.pid; do
    [ -f "$f" ] || continue
    kill "$(cat "$f")" 2>/dev/null || true
  done
}

# _step <name> <yq path below the step>: print one field of a dispatch step.
_step() {
  NAME="$1" yq -r ".jobs.dispatch.steps[] | select(.name == strenv(NAME)) | $2" "$WF"
}

# _index <name>: the position of a dispatch step (empty when absent).
_index() {
  NAME="$1" yq -r '.jobs.dispatch.steps | to_entries | .[] | select(.value.name == strenv(NAME)) | .key' "$WF"
}

# A free TCP port on loopback.
_free_port() {
  python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

# _workdir: a workspace that looks like the dispatch job's (.dev-lead is the
# dev-lead scripts checkout) with an OTel dir and an empty GITHUB_ENV.
_workdir() {
  WORK="${BATS_TEST_TMPDIR}/work"
  mkdir -p "$WORK"
  ln -s "$REPO_ROOT" "$WORK/.dev-lead"
  export OTEL_DIR="${BATS_TEST_TMPDIR}/otel"
  mkdir -p "$OTEL_DIR/out"
  export GITHUB_ENV="${BATS_TEST_TMPDIR}/github_env"
  : > "$GITHUB_ENV"
}

# _run_step <name>: run a dispatch step's `run:` script in the workspace.
_run_step() {
  local script="${BATS_TEST_TMPDIR}/step.sh"
  _step "$1" '.run' > "$script"
  [ -s "$script" ]
  cd "$WORK" && run bash -e "$script"
}

# _spawn <pidfile> <cmd...>: start a process that is NOT a child of the test
# shell (the subshell exits), like the collector the start step leaves behind.
# It is reaped as soon as it dies, so `kill -0` sees it gone. fd 3 is closed,
# or bats waits for the process to exit before it finishes the test.
_spawn() {
  local pidfile="$1"
  shift
  ( "$@" >/dev/null 2>&1 < /dev/null 3>&- & echo "$!" > "$pidfile" )
}

# ---------------------------------------------------------------------------
# AC #1 / #2: the steps exist, run in order, and are advisory
# ---------------------------------------------------------------------------

@test "the dispatch job has the four telemetry steps" {
  local s
  for s in "$START" "$ENABLE" "$FLUSH" "$UPLOAD"; do
    [ -n "$(_index "$s")" ] || { echo "missing step: $s"; return 1; }
  done
}

@test "every telemetry step is continue-on-error: true" {
  local s
  for s in "$START" "$ENABLE" "$FLUSH" "$UPLOAD"; do
    [ "$(_step "$s" '.["continue-on-error"]')" = "true" ] || { echo "not advisory: $s"; return 1; }
  done
}

@test "every telemetry step has a timeout; the flush is bounded at 2 minutes" {
  local s t
  for s in "$START" "$ENABLE" "$FLUSH" "$UPLOAD"; do
    t="$(_step "$s" '.["timeout-minutes"]')"
    [[ "$t" =~ ^[0-9]+$ ]] && (( t >= 1 && t <= 2 )) || { echo "bad timeout on $s: $t"; return 1; }
  done
  [ "$(_step "$FLUSH" '.["timeout-minutes"]')" = "2" ]
}

@test "the flush and the upload are if: always()" {
  [[ "$(_step "$FLUSH" '.if')" == always\(\)* ]]
  [[ "$(_step "$UPLOAD" '.if')" == always\(\)* ]]
}

@test "the start and enable steps run only where a model session can run" {
  local s cond
  for s in "$START" "$ENABLE"; do
    cond="$(_step "$s" '.if')"
    [[ "$cond" == *"env.INTENT_TYPE != 'skip'"* ]] || { echo "$s: $cond"; return 1; }
    [[ "$cond" == *"env.INTENT_TYPE != 'enable-auto-merge'"* ]] || { echo "$s: $cond"; return 1; }
  done
}

@test "the telemetry steps stand down while the opt-in OTel probe owns the endpoint" {
  local s
  for s in "$START" "$ENABLE" "$FLUSH" "$UPLOAD"; do
    [[ "$(_step "$s" '.if')" == *"vars.OTEL_PROBE != 'true'"* ]] || { echo "no probe guard: $s"; return 1; }
  done
}

@test "order: start before the CLI install, enable before every handler, flush and upload after them" {
  local start enable flush upload install i name
  start="$(_index "$START")"
  enable="$(_index "$ENABLE")"
  flush="$(_index "$FLUSH")"
  upload="$(_index "$UPLOAD")"
  install="$(_index "Install engine CLIs")"
  (( start < install && install < enable && enable < flush && flush < upload ))
  # Every handler (a step that runs a dev-lead pass) sits between enable and flush.
  while IFS=$'\t' read -r i name; do
    (( enable < i && i < flush )) || { echo "handler out of order: $name ($i)"; return 1; }
  done < <(yq -r '.jobs.dispatch.steps | to_entries | .[] | select(.value.name | test("^Run |^Enable auto-merge")) | [.key, .value.name] | @tsv' "$WF")
}

# ---------------------------------------------------------------------------
# AC #1: background start, the pinned binary, the versioned config
# ---------------------------------------------------------------------------

@test "start: installs the pinned binary and runs the versioned config in the background" {
  local run_script
  run_script="$(_step "$START" '.run')"
  [[ "$run_script" == *".dev-lead/scripts/otelcol-install.sh"* ]]
  [[ "$run_script" == *"--config .dev-lead/otel/collector.yaml"* ]]
  [[ "$run_script" == *'OTELCOL_FILE_DIR="$OTEL_DIR/out"'* ]]
  # Backgrounded, with its pid recorded for the flush step.
  [[ "$run_script" == *") > \"\$OTEL_DIR/collector.log\" 2>&1 < /dev/null &"* ]]
  [[ "$run_script" == *'echo "$!" > "$OTEL_DIR/collector.pid"'* ]]
  # It never waits for the collector: no readiness poll in this step.
  [[ "$run_script" != *curl* ]]
  # Only the S3 overlay would push from the runner; option b never loads it.
  [[ "$run_script" != *exporter-s3* ]]
}

@test "start (behavioral): returns fast, pid file names a live listener, flush stops it" {
  _workdir
  # A stub installer that yields a fake collector: a loopback TCP listener.
  rm "$WORK/.dev-lead"
  mkdir -p "$WORK/.dev-lead/scripts" "$WORK/.dev-lead/otel"
  : > "$WORK/.dev-lead/otel/collector.yaml"
  local port fake="${BATS_TEST_TMPDIR}/fake-otelcol"
  port="$(_free_port)"
  cat > "$fake" <<'FAKE'
#!/usr/bin/env bash
exec python3 -I -c '
import socket, time
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(__import__("os").environ["OTELCOL_OTLP_PORT"])))
s.listen(8)
time.sleep(300)
'
FAKE
  chmod +x "$fake"
  printf '#!/usr/bin/env bash\necho "%s"\n' "$fake" > "$WORK/.dev-lead/scripts/otelcol-install.sh"
  export OTELCOL_OTLP_PORT="$port"
  local t0=$SECONDS
  _run_step "$START"
  [ "$status" -eq 0 ]
  (( SECONDS - t0 < 2 ))
  cp "$OTEL_DIR/collector.pid" "${BATS_TEST_TMPDIR}/collector.pid"
  local pid i
  pid="$(cat "$OTEL_DIR/collector.pid")"
  [[ "$pid" =~ ^[0-9]+$ ]]
  for i in $(seq 1 50); do
    python3 -I -c "import socket,sys; socket.create_connection(('127.0.0.1', $port), 1)" 2>/dev/null && break
    sleep 0.1
  done
  kill -0 "$pid"
  python3 -I -c "import socket; socket.create_connection(('127.0.0.1', $port), 1)"
  OTEL_DRAIN_SEC=10 _run_step "$FLUSH"
  [ "$status" -eq 0 ]
  run kill -0 "$pid"
  [ "$status" -ne 0 ]
}

@test "the dev-lead scripts checkout includes otel/ so the config ships at the channel's commit" {
  local sparse
  sparse="$(yq -r '.jobs.dispatch.steps[] | select(.name == "Checkout dev-lead scripts") | .with["sparse-checkout"]' "$WF")"
  grep -qx 'otel' <<<"$sparse"
}

@test "the collector port is 4318 in every step that names it" {
  local s
  for s in "$START" "$ENABLE"; do
    [ "$(_step "$s" '.env.OTELCOL_OTLP_PORT')" = "4318" ] || { echo "$s"; return 1; }
  done
}

@test "every telemetry step shares one OTel dir under runner.temp" {
  local s want='${{ runner.temp }}/otel-${{ github.run_id }}'
  for s in "$START" "$ENABLE" "$FLUSH"; do
    [ "$(_step "$s" '.env.OTEL_DIR')" = "$want" ] || { echo "$s"; return 1; }
  done
  [ "$(_step "$UPLOAD" '.with.path')" = "${want}/out/otel-logs.jsonl
${want}/out/otel-metrics.jsonl" ]
}

# ---------------------------------------------------------------------------
# AC #1: the Claude Code OTel env
# ---------------------------------------------------------------------------

@test "enable: writes the Claude Code OTel env to the job env (GITHUB_ENV)" {
  local run_script v
  run_script="$(_step "$ENABLE" '.run')"
  [[ "$run_script" == *'>> "$GITHUB_ENV"'* ]]
  for v in \
    'CLAUDE_CODE_ENABLE_TELEMETRY=1' \
    'OTEL_LOG_TOOL_DETAILS=1' \
    'OTEL_LOGS_EXPORTER=otlp' \
    'OTEL_METRICS_EXPORTER=otlp' \
    'OTEL_TRACES_EXPORTER=none' \
    'OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf' \
    'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE=delta' \
    'OTEL_METRIC_EXPORT_INTERVAL=10000' \
    'OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint' \
    'OTEL_RESOURCE_ATTRIBUTES=$attrs'; do
    [[ "$run_script" == *"$v"* ]] || { echo "missing: $v"; return 1; }
  done
  [[ "$run_script" == *'endpoint="http://127.0.0.1:${OTELCOL_OTLP_PORT}"'* ]]
  [[ "$run_script" == *"source .dev-lead/scripts/lib/otel-attrs.sh"* ]]
  [[ "$run_script" == *'attrs="$(otel_resource_attributes)"'* ]]
  [ "$(_step "$ENABLE" '.env.OTEL_PERSONA')" = "dev-lead" ]
}

@test "the trace beta is never enabled (v1 is events and metrics only)" {
  run grep -nE 'CLAUDE_CODE_ENHANCED_TELEMETRY_BETA|OTEL_TRACES_EXPORTER=otlp' "$WF"
  [ "$status" -eq 1 ]
}

@test "the OTel env is not set in a job-level env block or in the caller stub" {
  run yq -r '.jobs.dispatch.env | keys | .[] | select(test("^(OTEL_|CLAUDE_CODE_ENABLE_TELEMETRY)"))' "$WF"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run grep -nE 'OTEL_|CLAUDE_CODE_ENABLE_TELEMETRY' "$STUB"
  [ "$status" -eq 1 ]
}

# ---------------------------------------------------------------------------
# AC #2 / ADR-0019 option b: the always() flush and the short-lived artifact
# ---------------------------------------------------------------------------

@test "upload: SHA-pinned upload-artifact, artifact otel-<run_id>, retention 1 day" {
  [[ "$(_step "$UPLOAD" '.uses')" =~ ^actions/upload-artifact@[0-9a-f]{40}$ ]]
  [ "$(_step "$UPLOAD" '.with.name')" = 'otel-${{ github.run_id }}-${{ github.run_attempt }}' ]
  [ "$(_step "$UPLOAD" '.with["retention-days"]')" = "1" ]
  [ "$(_step "$UPLOAD" '.with["if-no-files-found"]')" = "ignore" ]
}

@test "flush: SIGTERM, a bounded drain, then a hard stop" {
  local run_script
  run_script="$(_step "$FLUSH" '.run')"
  [[ "$run_script" == *'kill -TERM "$pid"'* ]]
  [[ "$run_script" == *'kill -KILL "$pid"'* ]]
  [[ "$(_step "$FLUSH" '.env.OTEL_DRAIN_SEC')" =~ ^[0-9]+$ ]]
}

# ---------------------------------------------------------------------------
# AC #3: no new permission, no credentials on the runner (ADR-0019 option b)
# ---------------------------------------------------------------------------

@test "no job requests id-token, and no AWS credentials action is used" {
  run yq -r '.. | select(type == "!!map" and has("id-token")) | path | join(".")' "$WF"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run grep -nE 'configure-aws-credentials|ACTIONS_ID_TOKEN_REQUEST|AWS_ROLE|role-to-assume' "$WF"
  [ "$status" -eq 1 ]
}

@test "the dispatch job asks for no permission the caller stub does not grant" {
  local perm level granted
  while IFS=$'\t' read -r perm level; do
    granted="$(P="$perm" yq -r '.jobs["dev-lead"].permissions[strenv(P)] // ""' "$STUB")"
    [ -n "$granted" ] || { echo "stub does not grant $perm"; return 1; }
    if [ "$level" = "write" ]; then
      [ "$granted" = "write" ] || { echo "$perm: dispatch wants write, stub grants $granted"; return 1; }
    fi
  done < <(yq -r '.jobs.dispatch.permissions | to_entries | .[] | [.key, .value] | @tsv' "$WF")
}

@test "no AWS literal (ARN, account endpoint) is committed in the workflow" {
  run grep -nE 'arn:aws|amazonaws\.com|s3://' "$WF"
  [ "$status" -eq 1 ]
}

@test "the token-usage ledger is unchanged" {
  [ "$(yq -r '.jobs.dispatch.env.TOKEN_LOG_FILE' "$WF")" = '/tmp/token-usage-${{ github.run_id }}.jsonl' ]
  [ "$(yq -r '.jobs.dispatch.steps[] | select(.name == "Upload token usage log") | .with.name' "$WF")" = 'token-usage-${{ github.run_id }}' ]
}

# ---------------------------------------------------------------------------
# Behavior: the steps' own scripts against a fake collector
# ---------------------------------------------------------------------------

@test "enable: collector never started -> exits 0, telemetry stays off" {
  _workdir
  export OTELCOL_OTLP_PORT="$(_free_port)" OTEL_WAIT_SEC=2
  _run_step "$ENABLE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"telemetry stays off"* ]]
  [ ! -s "$GITHUB_ENV" ]
}

@test "enable: collector died -> exits 0 at once, telemetry stays off" {
  _workdir
  export OTELCOL_OTLP_PORT="$(_free_port)" OTEL_WAIT_SEC=30
  _spawn "$OTEL_DIR/collector.pid" true
  sleep 0.2
  local t0=$SECONDS
  _run_step "$ENABLE"
  [ "$status" -eq 0 ]
  (( SECONDS - t0 < 10 ))
  [ ! -s "$GITHUB_ENV" ]
}

@test "enable: collector listening -> the OTel env and resource attributes are exported" {
  _workdir
  local port
  port="$(_free_port)"
  _spawn "${BATS_TEST_TMPDIR}/listener.pid" python3 -I -m http.server --bind 127.0.0.1 "$port"
  cp "${BATS_TEST_TMPDIR}/listener.pid" "$OTEL_DIR/collector.pid"
  export OTELCOL_OTLP_PORT="$port" OTEL_WAIT_SEC=20 OTEL_PERSONA=dev-lead \
    AGENT_REF="refs/tags/dev-lead/v1-ring0" PR_NUMBER="" ISSUE_NUMBER="2708" \
    GITHUB_ACTIONS=true GITHUB_REPOSITORY="combsmith/example" GITHUB_RUN_ID=42
  unset GITHUB_WORKFLOW_REF GITHUB_REF
  _run_step "$ENABLE"
  [ "$status" -eq 0 ]
  grep -qx 'CLAUDE_CODE_ENABLE_TELEMETRY=1' "$GITHUB_ENV"
  grep -qx 'OTEL_LOG_TOOL_DETAILS=1' "$GITHUB_ENV"
  grep -qx 'OTEL_TRACES_EXPORTER=none' "$GITHUB_ENV"
  grep -qx "OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:${port}" "$GITHUB_ENV"
  local attrs
  attrs="$(sed -n 's/^OTEL_RESOURCE_ATTRIBUTES=//p' "$GITHUB_ENV")"
  [[ ",$attrs," == *",source=claude-code-ci,"* ]]
  [[ ",$attrs," == *",persona=dev-lead,"* ]]
  [[ ",$attrs," == *",ring=ring0,"* ]]
  [[ ",$attrs," == *",github.issue_number=2708,"* ]]
  [[ ",$attrs," == *",github.run_id=42,"* ]]
  # Every line is KEY=value: nothing can spill into an extra env entry.
  run grep -vcE '^[A-Z_]+=' "$GITHUB_ENV"
  [ "$output" = "0" ]
}

@test "enable: agent_ref main -> the ring falls back to github.workflow_ref" {
  _workdir
  local port
  port="$(_free_port)"
  _spawn "${BATS_TEST_TMPDIR}/listener.pid" python3 -I -m http.server --bind 127.0.0.1 "$port"
  cp "${BATS_TEST_TMPDIR}/listener.pid" "$OTEL_DIR/collector.pid"
  export OTELCOL_OTLP_PORT="$port" OTEL_WAIT_SEC=20 OTEL_PERSONA=dev-lead \
    AGENT_REF="refs/heads/main" \
    GITHUB_WORKFLOW_REF="combsmith/example/.github/workflows/dev-lead.yml@refs/heads/feature"
  _run_step "$ENABLE"
  [ "$status" -eq 0 ]
  grep -q '^OTEL_RESOURCE_ATTRIBUTES=.*ring=branch' "$GITHUB_ENV"
}

@test "flush: no collector -> exits 0" {
  _workdir
  export OTEL_DRAIN_SEC=5
  _run_step "$FLUSH"
  [ "$status" -eq 0 ]
}

@test "flush: stops the collector, keeps output, drops empty files" {
  _workdir
  export OTEL_DRAIN_SEC=10
  _spawn "$OTEL_DIR/collector.pid" sleep 300
  cp "$OTEL_DIR/collector.pid" "${BATS_TEST_TMPDIR}/collector.pid"
  echo '{"resourceLogs":[]}' > "$OTEL_DIR/out/otel-logs.jsonl"
  : > "$OTEL_DIR/out/otel-metrics.jsonl"
  _run_step "$FLUSH"
  [ "$status" -eq 0 ]
  run kill -0 "$(cat "$OTEL_DIR/collector.pid")"
  [ "$status" -ne 0 ]
  [ -s "$OTEL_DIR/out/otel-logs.jsonl" ]
  [ ! -e "$OTEL_DIR/out/otel-metrics.jsonl" ]
}

@test "flush: a collector that ignores SIGTERM is killed after the drain bound" {
  _workdir
  export OTEL_DRAIN_SEC=1
  _spawn "$OTEL_DIR/collector.pid" bash -c 'trap "" TERM; exec sleep 10'
  cp "$OTEL_DIR/collector.pid" "${BATS_TEST_TMPDIR}/collector.pid"
  sleep 0.2
  _run_step "$FLUSH"
  [ "$status" -eq 0 ]
  [[ "$output" == *"did not drain"* ]]
  sleep 0.2
  run kill -0 "$(cat "$OTEL_DIR/collector.pid")"
  [ "$status" -ne 0 ]
}

# ===========================================================================
# persona-runner-reusable.yml (#2711): the same collector, env and outcome
# record in the persona runner's model job (`run`). Same step shape as the
# dev-lead dispatch job above. The persona checkout is this repo at the
# workflow SHA, so the paths have no .dev-lead/ prefix.
# ===========================================================================

P_OUTCOME="Record persona run outcome (advisory)"
P_PROCEED="needs.gate.outputs.proceed == 'true'"

# _pwf: the persona reusable and its caller stub.
_pwf() {
  PWF="${REPO_ROOT}/.github/workflows/persona-runner-reusable.yml"
  PSTUB="${REPO_ROOT}/.github/workflows/persona-runner.yml"
}

# _pstep <name> <yq path below the step>: one field of a persona `run` step.
_pstep() {
  _pwf
  NAME="$1" yq -r ".jobs.run.steps[] | select(.name == strenv(NAME)) | $2" "$PWF"
}

# _pindex <name>: the position of a persona `run` step (empty when absent).
_pindex() {
  _pwf
  NAME="$1" yq -r '.jobs.run.steps | to_entries | .[] | select(.value.name == strenv(NAME)) | .key' "$PWF"
}

# _run_pstep <name>: run a persona step's `run:` script in a workspace that is
# a checkout of this repo (the persona job checks the repo out at its root).
_run_pstep() {
  local script="${BATS_TEST_TMPDIR}/pstep.sh"
  _pstep "$1" '.run' > "$script"
  [ -s "$script" ]
  cd "$REPO_ROOT" && run bash -e "$script"
}

_pworkdir() {
  export OTEL_DIR="${BATS_TEST_TMPDIR}/otel"
  mkdir -p "$OTEL_DIR/out"
  export GITHUB_ENV="${BATS_TEST_TMPDIR}/github_env"
  : > "$GITHUB_ENV"
  export GITHUB_ACTIONS=true GITHUB_REPOSITORY=combsmith/.github-private \
    GITHUB_WORKFLOW="Persona Runtime" GITHUB_RUN_ID=777 GITHUB_RUN_ATTEMPT=2 \
    GITHUB_WORKFLOW_REF="combsmith/.github-private/.github/workflows/persona-runner.yml@refs/heads/main" \
    OTEL_PERSONA=qa-lead SOURCE_REPO=combsmith/widget ITEM_NUMBER=12 ITEM_KIND=pull_request \
    JOB_STATUS=success ADVISE_OUTCOME=success CLAUDE_CALLED=true
  unset GITHUB_REF PR_NUMBER ISSUE_NUMBER OTEL_JOB_WORKFLOW_REF
}

@test "persona: the model job has the five telemetry steps" {
  local s
  for s in "$START" "$ENABLE" "$P_OUTCOME" "$FLUSH" "$UPLOAD"; do
    [ -n "$(_pindex "$s")" ] || { echo "missing step: $s"; return 1; }
  done
  # Only the model's job runs a collector.
  _pwf
  run yq -r '.jobs.gate.steps[].name, .jobs.post.steps[].name' "$PWF"
  [[ "$output" != *OTel* && "$output" != *telemetry* ]]
}

@test "persona: every telemetry step is continue-on-error with a 1-2 minute timeout" {
  local s t
  for s in "$START" "$ENABLE" "$P_OUTCOME" "$FLUSH" "$UPLOAD"; do
    [ "$(_pstep "$s" '.["continue-on-error"]')" = "true" ] || { echo "not advisory: $s"; return 1; }
    t="$(_pstep "$s" '.["timeout-minutes"]')"
    [[ "$t" =~ ^[0-9]+$ ]] && (( t >= 1 && t <= 2 )) || { echo "bad timeout on $s: $t"; return 1; }
  done
  [ "$(_pstep "$FLUSH" '.["timeout-minutes"]')" = "2" ]
}

@test "persona: the outcome, flush and upload are if: always(); every step needs the gate's verdict" {
  local s
  for s in "$P_OUTCOME" "$FLUSH" "$UPLOAD"; do
    [[ "$(_pstep "$s" '.if')" == always\(\)* ]] || { echo "not always(): $s"; return 1; }
  done
  for s in "$START" "$ENABLE" "$P_OUTCOME" "$FLUSH" "$UPLOAD"; do
    [[ "$(_pstep "$s" '.if')" == *"$P_PROCEED"* ]] || { echo "no gate verdict: $s"; return 1; }
  done
}

@test "persona: order: start before the CLI install, enable before the advisory, then outcome, flush, upload" {
  local start install enable advise outcome flush upload v
  start="$(_pindex "$START")"
  install="$(_pindex "Install Claude Code")"
  enable="$(_pindex "$ENABLE")"
  advise="$(_pindex "Produce the advisory (agent — read only, no post)")"
  outcome="$(_pindex "$P_OUTCOME")"
  flush="$(_pindex "$FLUSH")"
  upload="$(_pindex "$UPLOAD")"
  for v in start install enable advise outcome flush upload; do
    [ -n "${!v}" ] || { echo "missing index for $v"; return 1; }
  done
  (( start < install && install < enable && enable < advise && advise < outcome \
    && outcome < flush && flush < upload ))
}

@test "persona: start installs the pinned binary and runs the versioned config in the background" {
  local run_script
  run_script="$(_pstep "$START" '.run')"
  [[ "$run_script" == *"bash scripts/otelcol-install.sh"* ]]
  [[ "$run_script" == *"--config otel/collector.yaml"* ]]
  [[ "$run_script" == *'OTELCOL_FILE_DIR="$OTEL_DIR/out"'* ]]
  [[ "$run_script" == *") > \"\$OTEL_DIR/collector.log\" 2>&1 < /dev/null &"* ]]
  [[ "$run_script" == *'echo "$!" > "$OTEL_DIR/collector.pid"'* ]]
  [[ "$run_script" != *curl* ]]
  [[ "$run_script" != *exporter-s3* ]]
}

@test "persona: port 4318, one OTel dir under runner.temp, the same artifact as dev-lead" {
  local s want='${{ runner.temp }}/otel-${{ github.run_id }}'
  for s in "$START" "$ENABLE" "$P_OUTCOME"; do
    [ "$(_pstep "$s" '.env.OTELCOL_OTLP_PORT')" = "4318" ] || { echo "port: $s"; return 1; }
  done
  for s in "$START" "$ENABLE" "$P_OUTCOME" "$FLUSH"; do
    [ "$(_pstep "$s" '.env.OTEL_DIR')" = "$want" ] || { echo "dir: $s"; return 1; }
  done
  [ "$(_pstep "$UPLOAD" '.with.path')" = "${want}/out/otel-logs.jsonl
${want}/out/otel-metrics.jsonl" ]
  [[ "$(_pstep "$UPLOAD" '.uses')" =~ ^actions/upload-artifact@[0-9a-f]{40}$ ]]
  [ "$(_pstep "$UPLOAD" '.with.name')" = 'otel-${{ github.run_id }}-${{ github.run_attempt }}' ]
  [ "$(_pstep "$UPLOAD" '.with["retention-days"]')" = "1" ]
  [ "$(_pstep "$UPLOAD" '.with["if-no-files-found"]')" = "ignore" ]
}

@test "persona: enable writes the same Claude Code OTel env, with persona from the input" {
  local run_script v
  run_script="$(_pstep "$ENABLE" '.run')"
  [[ "$run_script" == *'>> "$GITHUB_ENV"'* ]]
  for v in \
    'CLAUDE_CODE_ENABLE_TELEMETRY=1' \
    'OTEL_LOG_TOOL_DETAILS=1' \
    'OTEL_LOGS_EXPORTER=otlp' \
    'OTEL_METRICS_EXPORTER=otlp' \
    'OTEL_TRACES_EXPORTER=none' \
    'OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf' \
    'OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE=delta' \
    'OTEL_METRIC_EXPORT_INTERVAL=10000' \
    'OTEL_EXPORTER_OTLP_ENDPOINT=$endpoint' \
    'OTEL_RESOURCE_ATTRIBUTES=$attrs'; do
    [[ "$run_script" == *"$v"* ]] || { echo "missing: $v"; return 1; }
  done
  [[ "$run_script" == *"source scripts/lib/otel-attrs.sh"* ]]
  [ "$(_pstep "$ENABLE" '.env.OTEL_PERSONA')" = '${{ inputs.persona }}' ]
  [ "$(_pstep "$P_OUTCOME" '.env.OTEL_PERSONA')" = '${{ inputs.persona }}' ]
  [ "$(_pstep "$P_OUTCOME" '.env.JOB_STATUS')" = '${{ job.status }}' ]
  [ "$(_pstep "$P_OUTCOME" '.env.ADVISE_OUTCOME')" = '${{ steps.advise.outcome }}' ]
  [ "$(_pstep "$P_OUTCOME" '.env.SKIP_POST')" = '${{ steps.advise.outputs.skip_post }}' ]
  [ "$(_pstep "$P_OUTCOME" '.env.CLAUDE_CALLED')" = '${{ steps.advise.outputs.claude_called }}' ]
  _pwf
  run grep -nE 'CLAUDE_CODE_ENHANCED_TELEMETRY_BETA|OTEL_TRACES_EXPORTER=otlp' "$PWF"
  [ "$status" -eq 1 ]
}

@test "persona: the advisory step resets no env, so the OTel env reaches the CLI" {
  local run_script
  run_script="$(_pstep "Produce the advisory (agent — read only, no post)" '.run')"
  [[ "$run_script" != *"env -i"* ]]
  [[ "$run_script" != *"unset OTEL"* ]]
  run grep -nE 'env -i|unset[[:space:]].*OTEL' "${REPO_ROOT}/scripts/lib/persona-runner.sh"
  [ "$status" -eq 1 ]
}

@test "persona: no caller-stub change, no new permission, no OIDC, no AWS literal" {
  _pwf
  # The caller stub carries no telemetry env and forwards no new input.
  run grep -nE 'OTEL_|CLAUDE_CODE_ENABLE_TELEMETRY' "$PSTUB"
  [ "$status" -eq 1 ]
  run bash -c "diff <(yq -r '.jobs.run.with | keys | .[]' '$PSTUB' | sort) <(yq -r '.on.workflow_call.inputs | keys | .[]' '$PWF' | sort)"
  [ "$status" -eq 0 ]
  # The model job asks for no permission the stub does not grant, and only reads.
  local perm level granted
  while IFS=$'\t' read -r perm level; do
    granted="$(P="$perm" yq -r '.jobs.run.permissions[strenv(P)] // ""' "$PSTUB")"
    [ -n "$granted" ] || { echo "stub does not grant $perm"; return 1; }
    [ "$level" = "read" ] || { echo "$perm: $level"; return 1; }
  done < <(yq -r '.jobs.run.permissions | to_entries | .[] | [.key, .value] | @tsv' "$PWF")
  run yq -r '.. | select(type == "!!map" and has("id-token")) | path | join(".")' "$PWF"
  [ -z "$output" ]
  run grep -nE 'configure-aws-credentials|ACTIONS_ID_TOKEN_REQUEST|AWS_ROLE|role-to-assume|arn:aws|amazonaws\.com|s3://' "$PWF"
  [ "$status" -eq 1 ]
  # No OTel env in a job-level env block.
  run yq -r '.jobs.run.env // {} | keys | .[] | select(test("^(OTEL_|CLAUDE_CODE_ENABLE_TELEMETRY)"))' "$PWF"
  [ -z "$output" ]
}

@test "persona (behavioral): enable with a listening collector exports persona and the fallback ring" {
  _pworkdir
  local port
  port="$(_free_port)"
  _spawn "${BATS_TEST_TMPDIR}/listener.pid" python3 -I -m http.server --bind 127.0.0.1 "$port"
  cp "${BATS_TEST_TMPDIR}/listener.pid" "$OTEL_DIR/collector.pid"
  export OTELCOL_OTLP_PORT="$port" OTEL_WAIT_SEC=20
  _run_pstep "$ENABLE"
  [ "$status" -eq 0 ]
  grep -qx 'CLAUDE_CODE_ENABLE_TELEMETRY=1' "$GITHUB_ENV"
  grep -qx "OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:${port}" "$GITHUB_ENV"
  local attrs
  attrs="$(sed -n 's/^OTEL_RESOURCE_ATTRIBUTES=//p' "$GITHUB_ENV")"
  [[ ",$attrs," == *",persona=qa-lead,"* ]]
  [[ ",$attrs," == *",source=claude-code-ci,"* ]]
  [[ ",$attrs," == *",ring=main,"* ]]
  [[ ",$attrs," == *",github.run_id=777,"* ]]
  # The item is in another repository: its number is not joined to this one.
  [[ "$attrs" != *github.pr_number* && "$attrs" != *github.issue_number* ]]
  run grep -vcE '^[A-Z_]+=' "$GITHUB_ENV"
  [ "$output" = "0" ]
}

@test "persona (behavioral): enable with no collector exits 0 and leaves telemetry off" {
  _pworkdir
  export OTELCOL_OTLP_PORT="$(_free_port)" OTEL_WAIT_SEC=2
  _run_pstep "$ENABLE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"telemetry stays off"* ]]
  [ ! -s "$GITHUB_ENV" ]
}

@test "persona (behavioral): outcome with no collector is logged, dev-lead-only fields null, exit 0" {
  _pworkdir
  export OTELCOL_OTLP_PORT=1
  _run_pstep "$P_OUTCOME"
  [ "$status" -eq 0 ]
  [[ "$output" == *'"run_id":777'* ]]
  [[ "$output" == *'"run_attempt":2'* ]]
  [[ "$output" == *'"conclusion":"success"'* ]]
  [[ "$output" == *'"engines_used":"claude"'* ]]
  [[ "$output" == *'"hold_applied":null'* ]]
  [[ "$output" == *'"fallback":null'* ]]
  [[ "$output" == *'"fallback_reason":null'* ]]
  [[ "$output" == *'"pr_number":null'* ]]
  [[ "$output" == *"not shipped"* ]]
}

@test "persona (behavioral): a rate-limited run is not recorded as a real advisory" {
  _pworkdir
  export OTELCOL_OTLP_PORT=1 SKIP_POST=true
  _run_pstep "$P_OUTCOME"
  [ "$status" -eq 0 ]
  [[ "$output" == *'"engines_used":"claude"'* ]]
  [[ "$output" == *'"fallback_reason":"claude:rate-limited"'* ]]
  [[ "$output" == *'"fallback":true'* ]]
}

@test "persona (behavioral): outcome for an item in this repository carries its number" {
  _pworkdir
  export OTELCOL_OTLP_PORT=1 SOURCE_REPO=combsmith/.github-private ITEM_KIND=issue \
    ADVISE_OUTCOME=failure JOB_STATUS=failure
  _run_pstep "$P_OUTCOME"
  [ "$status" -eq 0 ]
  [[ "$output" == *'"issue_number":12'* ]]
  [[ "$output" == *'"pr_number":null'* ]]
  [[ "$output" == *'"conclusion":"failure"'* ]]
  # The advisory step ran and failed: Claude was called (#2747).
  [[ "$output" == *'"engines_used":"claude"'* ]]
}

@test "persona (behavioral): an advisory step that did not run leaves engines_used unknown" {
  _pworkdir
  export OTELCOL_OTLP_PORT=1 ADVISE_OUTCOME=skipped JOB_STATUS=failure
  _run_pstep "$P_OUTCOME"
  [ "$status" -eq 0 ]
  [[ "$output" == *'"engines_used":null'* ]]
}

@test "persona (behavioral): a setup failure before the Claude call leaves engines_used unknown" {
  _pworkdir
  export OTELCOL_OTLP_PORT=1 ADVISE_OUTCOME=failure JOB_STATUS=failure CLAUDE_CALLED=
  _run_pstep "$P_OUTCOME"
  [ "$status" -eq 0 ]
  [[ "$output" == *'"engines_used":null'* ]]
}

@test "persona (behavioral): outcome is posted to the collector with the persona resource attributes" {
  _pworkdir
  local capture="${BATS_TEST_TMPDIR}/capture.jsonl" portfile="${BATS_TEST_TMPDIR}/port"
  _spawn "$OTEL_DIR/collector.pid" python3 -I "$REPO_ROOT/scripts/otel-probe-sink.py" --out "$capture" --port-file "$portfile"
  cp "$OTEL_DIR/collector.pid" "${BATS_TEST_TMPDIR}/sink.pid"
  local i
  for i in $(seq 1 50); do [ -s "$portfile" ] && break; sleep 0.1; done
  export OTELCOL_OTLP_PORT="$(cat "$portfile")" SOURCE_REPO=combsmith/.github-private
  _run_pstep "$P_OUTCOME"
  [ "$status" -eq 0 ]
  [[ "$output" == *"sent to the collector"* ]]
  local payload rec res
  payload="$(jq -c 'select(.signal == "logs") | .payload' "$capture")"
  rec="$(jq -c '.resourceLogs[0].scopeLogs[0].logRecords[0].attributes | map({(.key): .value}) | add' <<< "$payload")"
  res="$(jq -c '.resourceLogs[0].resource.attributes | map({(.key): .value.stringValue}) | add' <<< "$payload")"
  [ "$(jq -c '."event.name".stringValue' <<< "$rec")" = '"dev_lead.run_outcome"' ]
  [ "$(jq -c '."dev_lead.conclusion".stringValue' <<< "$rec")" = '"success"' ]
  [ "$(jq -c '."dev_lead.engines_used".stringValue' <<< "$rec")" = '"claude"' ]
  [ "$(jq -c 'has("dev_lead.hold_applied") or has("dev_lead.fallback")' <<< "$rec")" = "false" ]
  [ "$(jq -c '.persona' <<< "$res")" = '"qa-lead"' ]
  [ "$(jq -c '."github.run_id"' <<< "$res")" = '"777"' ]
  [ "$(jq -c '."github.pr_number"' <<< "$res")" = '"12"' ]
}

@test "persona (behavioral): flush stops the collector and drops empty output" {
  _pworkdir
  export OTEL_DRAIN_SEC=10
  _spawn "$OTEL_DIR/collector.pid" sleep 300
  cp "$OTEL_DIR/collector.pid" "${BATS_TEST_TMPDIR}/collector.pid"
  : > "$OTEL_DIR/out/otel-metrics.jsonl"
  _run_pstep "$FLUSH"
  [ "$status" -eq 0 ]
  run kill -0 "$(cat "$OTEL_DIR/collector.pid")"
  [ "$status" -ne 0 ]
  [ ! -e "$OTEL_DIR/out/otel-metrics.jsonl" ]
}
