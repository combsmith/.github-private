#!/usr/bin/env bats
# Tests for the central OTel shipper (#2728, epic #2703, ADR-0019 decision 9,
# option b): scripts/otel-shipper.sh, scripts/otel-ship-validate.py and
# .github/workflows/otel-shipper.yml.
#
# Covers:
#   - the validator: rules are read from the real otel/collector.yaml; real
#     collector output passes unchanged; each reject (non-JSON, an attribute
#     outside the allowlist, a blocked value, a bad identifier value, an extra
#     file, oversize, an unknown OTLP field, exemplars, a non-event body, a
#     structured value, not a zip) exits 1;
#   - the sweep: listing (name pattern, expired, lookback, pagination), dedup by
#     marker, provenance (fork, other workflow, run id mismatch, lookup failure),
#     name and listed-size rejects, the per-sweep cap, dry-run (no aws call at
#     all) and live shipping (keys, marker written after the data);
#   - the workflow's shape (environment, id-token only on the ship job, pinned
#     action, variables by name).
#
# No network: gh and aws are stubs that read fixtures. Run:
#   scripts/test-local.sh tests/otel_shipper.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/otel-shipper.sh"
  VALIDATE="${REPO_ROOT}/scripts/otel-ship-validate.py"
  CONFIG="${REPO_ROOT}/otel/collector.yaml"
  WORKFLOW="${REPO_ROOT}/.github/workflows/otel-shipper.yml"
  FIX="${BATS_TEST_DIRNAME}/fixtures/otel-shipper"
  T="$BATS_TEST_TMPDIR"

  export GH_FIX="${T}/gh"
  export GH_LOG="${T}/gh.log"
  export AWS_LOG="${T}/aws.log"
  export AWS_OBJ="${T}/s3"
  mkdir -p "$GH_FIX" "$AWS_OBJ" "${T}/bin"
  : > "$GH_LOG"
  : > "$AWS_LOG"

  # gh stub: answers from files in $GH_FIX, logs every call.
  cat > "${T}/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_LOG:?}"
[[ "$1" == "api" ]] || exit 2
path="$2"
case "$path" in
  orgs/*/repos*)
    cat "${GH_FIX}/repos.json" ;;
  repos/*/actions/artifacts/*/zip)
    id="${path#*/actions/artifacts/}"; id="${id%/zip}"
    [[ -f "${GH_FIX}/zip.${id}" ]] || exit 1
    cat "${GH_FIX}/zip.${id}" ;;
  repos/*/actions/artifacts\?*)
    repo="${path#repos/}"; repo="${repo%%/actions/*}"
    page="${path##*page=}"
    f="${GH_FIX}/artifacts.${repo//\//_}.${page}.json"
    [[ -e "${GH_FIX}/artifacts.${repo//\//_}.fail" ]] && { echo "HTTP 404" >&2; exit 1; }
    if [[ -f "$f" ]]; then cat "$f"; else printf '{"total_count":0,"artifacts":[]}\n'; fi ;;
  repos/*/actions/runs/*)
    id="${path##*/}"
    [[ -f "${GH_FIX}/run.${id}.json" ]] || { echo "HTTP 404" >&2; exit 1; }
    cat "${GH_FIX}/run.${id}.json" ;;
  *) exit 2 ;;
esac
EOF
  # aws stub: an object store under $AWS_OBJ, logs every call.
  cat > "${T}/bin/aws" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${AWS_LOG:?}"
op="$2"; key="" prefix="" body=""
shift 2
while [[ $# -gt 0 ]]; do
  case "$1" in
    --key) key="$2"; shift 2 ;;
    --prefix) prefix="$2"; shift 2 ;;
    --body) body="$2"; shift 2 ;;
    *) shift ;;
  esac
done
case "$op" in
  list-objects-v2)
    [[ -n "${AWS_STUB_FAIL_LIST:-}" ]] && exit 254
    if [[ -e "${AWS_OBJ}/${prefix}" ]]; then echo 1; else echo 0; fi ;;
  put-object)
    if [[ -n "${AWS_STUB_FAIL_PUT:-}" && "$key" == *"${AWS_STUB_FAIL_PUT}"* ]]; then exit 254; fi
    mkdir -p "$(dirname "${AWS_OBJ}/${key}")"
    cp "$body" "${AWS_OBJ}/${key}"
    echo '{"ETag":"x"}' ;;
  *) exit 2 ;;
esac
EOF
  chmod +x "${T}/bin/gh" "${T}/bin/aws"
  export PATH="${T}/bin:${PATH}"

  export ORG=acme
  # The reusables the default provenance rules (SHIP_PROVENANCE_RULES) expect; the
  # tests build run objects from them, the script does not read them.
  SHIP_EXPECTED_REUSABLE="combsmith/.github-private/.github/workflows/dev-lead-reusable.yml"
  PERSONA_REUSABLE="combsmith/.github-private/.github/workflows/persona-runner-reusable.yml"
  # The factory sweep (#2755) has its own suite, tests/otel_factory_results.bats.
  unset SHIP_PROVENANCE_RULES OTEL_SF_READ_TOKEN
  export SHIP_COLLECTOR_CONFIG="$CONFIG"
  export SHIP_NOW="2026-12-06T12:00:00Z"
  export ARTIFACT_OP_TIMEOUT=0
  unset SHIP_DRY_RUN OTEL_S3_BUCKET SHIP_MAX_ARTIFACTS SHIP_MAX_SWEEP_BYTES \
    SHIP_MAX_ARTIFACT_BYTES SHIP_LOOKBACK_HOURS SHIP_MAX_PAGES
  printf '[{"full_name":"acme/widget","archived":false},{"full_name":"acme/old","archived":true}]\n' \
    > "${GH_FIX}/repos.json"
}

# _zip <out> <name>=<path> ... — a zip holding each <path> under <name>.
_zip() {
  python3 - "$@" <<'PY'
import sys, zipfile
out = sys.argv[1]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for spec in sys.argv[2:]:
        name, path = spec.split("=", 1)
        z.write(path, name)
PY
}

# _good_zip <out> — the real collector output, as the reusable uploads it.
_good_zip() {
  _zip "$1" "otel-logs.jsonl=${FIX}/otel-logs.jsonl" "otel-metrics.jsonl=${FIX}/otel-metrics.jsonl"
}

# _logs_line <jq filter> — the fixture's logs line with an edit applied.
_logs_line() {
  jq -c "$1" "${FIX}/otel-logs.jsonl"
}

# _bad_logs_zip <out> <jq filter> — a zip whose logs file is the edited fixture.
_bad_logs_zip() {
  _logs_line "$2" > "${T}/edited-logs.jsonl"
  _zip "$1" "otel-logs.jsonl=${T}/edited-logs.jsonl" "otel-metrics.jsonl=${FIX}/otel-metrics.jsonl"
}

# _artifact <id> <name> <run_id> [<size>] [<created_at>] [<expired>] [<head_repo_id>]
_artifact() {
  jq -nc --argjson id "$1" --arg name "$2" --argjson run "$3" --argjson size "${4:-2048}" \
    --arg created "${5:-2026-12-06T08:00:00Z}" --argjson expired "${6:-false}" \
    --argjson head "${7:-10}" \
    '{id: $id, name: $name, size_in_bytes: $size, expired: $expired, created_at: $created,
      workflow_run: {id: $run, repository_id: 10, head_repository_id: $head, head_branch: "main"}}'
}

# _page <repo> <page> <artifact json> ... — one artifacts listing page.
_page() {
  local repo="$1" page="$2"; shift 2
  printf '%s\n' "$@" | jq -s '{total_count: length, artifacts: .}' \
    > "${GH_FIX}/artifacts.${repo//\//_}.${page}.json"
}

# _run <run_id> [<reusable path>] [<head repo id>] [<attempt>] [<caller path>] — a run object.
_run() {
  jq -nc --argjson id "$1" --arg path "${2:-${SHIP_EXPECTED_REUSABLE}@dev-lead/v1-stable}" \
    --argjson head "${3:-10}" --argjson attempt "${4:-1}" \
    --arg caller "${5:-.github/workflows/dev-lead.yml}" \
    '{id: $id, path: $caller, run_attempt: $attempt, event: "issues", repository: {id: 10}, head_repository: {id: $head},
      actor: {login: "someone"}, triggering_actor: {login: "someone"},
      referenced_workflows: [{path: $path, sha: "abc"}]}' > "${GH_FIX}/run.$1.json"
}

# _persona_repos [<default branch>] — org discovery lists combsmith/.github-private
# (default branch main unless given; "" leaves it out) and acme/widget.
_persona_repos() {
  jq -nc --arg db "${1-main}" \
    '[({full_name: "combsmith/.github-private", archived: false}
       + (if $db == "" then {} else {default_branch: $db} end)),
      {full_name: "acme/widget", archived: false, default_branch: "main"}]' > "${GH_FIX}/repos.json"
}

# _persona_run <run_id> [<reusable path>] [<caller>] [<repo full name>] [<head branch>] [<event>]
# — a run of the persona stub as repository_dispatch starts it: the reusable
# called by local path, so referenced at the branch, never at a channel tag.
_persona_run() {
  jq -nc --argjson id "$1" --arg path "${2:-${PERSONA_REUSABLE}@refs/heads/main}" \
    --arg caller "${3:-.github/workflows/persona-runner.yml}" \
    --arg full "${4:-combsmith/.github-private}" --arg branch "${5:-main}" \
    --arg event "${6:-repository_dispatch}" \
    '{id: $id, path: $caller, run_attempt: 1, event: $event, head_branch: $branch,
      repository: {id: 10, full_name: $full}, head_repository: {id: 10, full_name: $full},
      actor: {login: "someone"}, triggering_actor: {login: "someone"},
      referenced_workflows: [{path: $path, sha: "abc", ref: ($path | sub("^[^@]*@"; ""))}]}' \
    > "${GH_FIX}/run.$1.json"
}

# ---------------------------------------------------------------------------
# validator: rules come from the collector config
# ---------------------------------------------------------------------------

@test "validate: rules parse from the real otel/collector.yaml" {
  run python3 "$VALIDATE" --config "$CONFIG" --check-config
  [ "$status" -eq 0 ]
  [[ "$output" == *"allowed_keys="* ]]
  # every allowlisted key the collector keeps is known to the validator
  n="$(python3 -c 'import yaml,sys;print(len(yaml.safe_load(open(sys.argv[1]))["processors"]["redaction"]["allowed_keys"]))' "$CONFIG")"
  [[ "$output" == *"allowed_keys=${n} "* ]]
}

@test "validate: an unrecognised sanitize statement is a config error (fail closed)" {
  python3 - "$CONFIG" "${T}/collector.yaml" <<'PY'
import sys, yaml
c = yaml.safe_load(open(sys.argv[1]))
c["processors"]["transform/sanitize"]["log_statements"].append('set(log.attributes["x"], "y")')
yaml.safe_dump(c, open(sys.argv[2], "w"))
PY
  run python3 "$VALIDATE" --config "${T}/collector.yaml" --check-config
  [ "$status" -eq 2 ]
  [[ "$output" == *"unrecognised"* ]]
}

@test "validate: allow_all_keys true is a config error" {
  python3 - "$CONFIG" "${T}/collector.yaml" <<'PY'
import sys, yaml
c = yaml.safe_load(open(sys.argv[1]))
c["processors"]["redaction"]["allow_all_keys"] = True
yaml.safe_dump(c, open(sys.argv[2], "w"))
PY
  run python3 "$VALIDATE" --config "${T}/collector.yaml" --check-config
  [ "$status" -eq 2 ]
}

# ---------------------------------------------------------------------------
# validator: real collector output is a fixed point
# ---------------------------------------------------------------------------

@test "validate: real collector output passes and is written unchanged" {
  _good_zip "${T}/a.zip"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 0 ]
  cmp "${T}/out/otel-logs.jsonl" "${FIX}/otel-logs.jsonl"
  cmp "${T}/out/otel-metrics.jsonl" "${FIX}/otel-metrics.jsonl"
}

@test "validate: an artifact with only the logs file passes" {
  _zip "${T}/a.zip" "otel-logs.jsonl=${FIX}/otel-logs.jsonl"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 0 ]
  [ -f "${T}/out/otel-logs.jsonl" ]
  [ ! -e "${T}/out/otel-metrics.jsonl" ]
}

# ---------------------------------------------------------------------------
# validator: rejects
# ---------------------------------------------------------------------------

@test "validate: rejects a line that is not JSON" {
  { cat "${FIX}/otel-logs.jsonl"; echo 'rm -rf / # not json'; } > "${T}/l.jsonl"
  _zip "${T}/a.zip" "otel-logs.jsonl=${T}/l.jsonl"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
  [[ "$output" == *"REJECT"*"not JSON"* ]]
  [ ! -e "${T}/out/otel-logs.jsonl" ]
}

@test "validate: rejects an object that repeats a key (parser differential)" {
  # Python keeps the last key (session.id, allowlisted); a first-wins parser
  # would read user.email. Refuse both readings.
  sed 's/"key":"session.id"/"key":"user.email","key":"session.id"/' "${FIX}/otel-logs.jsonl" > "${T}/l.jsonl"
  _zip "${T}/a.zip" "otel-logs.jsonl=${T}/l.jsonl"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
  [[ "$output" == *"repeats a key"* ]]
}

@test "validate: rejects NaN and non-finite numbers" {
  sed 's/"asDouble":1200/"asDouble":NaN/' "${FIX}/otel-metrics.jsonl" > "${T}/m.jsonl"
  _zip "${T}/a.zip" "otel-metrics.jsonl=${T}/m.jsonl"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
  sed 's/"asDouble":1200/"asDouble":1e999/' "${FIX}/otel-metrics.jsonl" > "${T}/m.jsonl"
  _zip "${T}/a.zip" "otel-metrics.jsonl=${T}/m.jsonl"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
}

@test "validate: rejects a JSON line that is not an OTLP logs request" {
  echo '{"hello":"world"}' > "${T}/l.jsonl"
  _zip "${T}/a.zip" "otel-logs.jsonl=${T}/l.jsonl"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
  [[ "$output" == *"REJECT"* ]]
}

@test "validate: rejects an attribute key outside the allowlist" {
  _bad_logs_zip "${T}/a.zip" \
    '.resourceLogs[0].scopeLogs[0].logRecords[0].attributes += [{"key":"user.email","value":{"stringValue":"x"}}]'
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
  [[ "$output" == *"REJECT"*"re-redaction changes it"* ]]
  # the untrusted key name is never copied into the log
  [[ "$output" != *"user.email"* ]]
}

@test "validate: rejects a resource attribute outside the allowlist" {
  _bad_logs_zip "${T}/a.zip" \
    '.resourceLogs[0].resource.attributes += [{"key":"host.name","value":{"stringValue":"box"}}]'
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
}

@test "validate: rejects an allowlisted key whose value is blocked (an email)" {
  _bad_logs_zip "${T}/a.zip" \
    '(.resourceLogs[0].scopeLogs[0].logRecords[0].attributes[] | select(.key == "event.timestamp") | .value.stringValue) = "someone@example.com"'
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
  [[ "$output" == *"REJECT"* ]]
}

@test "validate: rejects an identifier value outside its pattern (a path)" {
  _bad_logs_zip "${T}/a.zip" \
    '.resourceLogs[0].scopeLogs[0].logRecords[0].attributes += [{"key":"skill.name","value":{"stringValue":"/etc"}}]'
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
}

@test "validate: rejects error text that is not the redacted marker" {
  _bad_logs_zip "${T}/a.zip" \
    '.resourceLogs[0].scopeLogs[0].logRecords[0].attributes += [{"key":"error","value":{"stringValue":"ENOENT open secrets.txt"}}]'
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
}

@test "validate: rejects a log body that is not a claude_code event name" {
  _bad_logs_zip "${T}/a.zip" \
    '.resourceLogs[0].scopeLogs[0].logRecords[0].body = {"stringValue":"git push --force"}'
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
}

@test "validate: rejects a token-shaped string doubleValue on an allowlisted key" {
  tok="ghp_$(printf 'a%.0s' {1..36})"
  jq -c --arg t "$tok" '.resourceMetrics[0].scopeMetrics[0].metrics[0].sum.dataPoints[0].attributes += [{"key":"cost_usd","value":{"doubleValue":$t}}]' \
    "${FIX}/otel-metrics.jsonl" > "${T}/m.jsonl"
  _zip "${T}/a.zip" "otel-metrics.jsonl=${T}/m.jsonl"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
  [[ "$output" != *"$tok"* ]]
}

@test "validate: rejects a token-shaped string asDouble" {
  tok="ghp_$(printf 'a%.0s' {1..36})"
  jq -c --arg t "$tok" '.resourceMetrics[0].scopeMetrics[0].metrics[0].sum.dataPoints[0].asDouble = $t' \
    "${FIX}/otel-metrics.jsonl" > "${T}/m.jsonl"
  _zip "${T}/a.zip" "otel-metrics.jsonl=${T}/m.jsonl"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
}

@test "validate: rejects free text in a log severityText and a metric description" {
  tok="ghp_$(printf 'a%.0s' {1..36})"
  _bad_logs_zip "${T}/a.zip" \
    ".resourceLogs[0].scopeLogs[0].logRecords[0].severityText = \"${tok}\""
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
  jq -c --arg t "$tok" '.resourceMetrics[0].scopeMetrics[0].metrics[0].description = $t' \
    "${FIX}/otel-metrics.jsonl" > "${T}/m.jsonl"
  _zip "${T}/b.zip" "otel-metrics.jsonl=${T}/m.jsonl"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/b.zip"
  [ "$status" -eq 1 ]
}

@test "validate: rejects a non-hex traceId and non-digit timestamp" {
  _bad_logs_zip "${T}/a.zip" '.resourceLogs[0].scopeLogs[0].logRecords[0].traceId = "not-hex-secret"'
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
  _bad_logs_zip "${T}/b.zip" '.resourceLogs[0].scopeLogs[0].logRecords[0].timeUnixNano = "12ab"'
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/b.zip"
  [ "$status" -eq 1 ]
}

@test "validate: an unknown redaction setting is a config error" {
  python3 - "$CONFIG" "${T}/collector.yaml" <<'PY'
import sys, yaml
c = yaml.safe_load(open(sys.argv[1]))
c["processors"]["redaction"]["allowed_values"] = ["x"]
yaml.safe_dump(c, open(sys.argv[2], "w"))
PY
  run python3 "$VALIDATE" --config "${T}/collector.yaml" --check-config
  [ "$status" -eq 2 ]
}

@test "validate: rejects scope attributes" {
  _bad_logs_zip "${T}/a.zip" \
    '.resourceLogs[0].scopeLogs[0].scope.attributes = [{"key":"session.id","value":{"stringValue":"x"}}]'
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
}

@test "validate: rejects a structured value on an allowlisted key" {
  _bad_logs_zip "${T}/a.zip" \
    '(.resourceLogs[0].scopeLogs[0].logRecords[0].attributes[] | select(.key == "event.name") | .value) = {"kvlistValue":{"values":[{"key":"cmd","value":{"stringValue":"secret"}}]}}'
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
}

@test "validate: rejects an unknown OTLP field" {
  _bad_logs_zip "${T}/a.zip" '.resourceLogs[0].scopeLogs[0].logRecords[0].command = "make deploy"'
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
  [[ "$output" == *"fields OTLP does not define"* ]]
  [[ "$output" != *"command"* ]]
}

@test "validate: a scalar allowed_keys is a config error" {
  python3 - "$CONFIG" "${T}/collector.yaml" <<'PY'
import sys, yaml
c = yaml.safe_load(open(sys.argv[1]))
c["processors"]["redaction"]["allowed_keys"] = "session.id"
yaml.safe_dump(c, open(sys.argv[2], "w"))
PY
  run python3 "$VALIDATE" --config "${T}/collector.yaml" --check-config
  [ "$status" -eq 2 ]
}

@test "validate: rejects out-of-range integers and string or overflowing numbers" {
  m='.resourceMetrics[0].scopeMetrics[0].metrics[0].sum'
  for f in "${m}.dataPoints[0].asInt = \"9223372036854775808\"" \
           "${m}.dataPoints[0].asDouble = ($(printf '9%.0s' {1..400}))" \
           "${m}.aggregationTemporality = \"2\"" \
           "${m}.dataPoints[0].timeUnixNano = \"18446744073709551616\""; do
    jq -c "$f" "${FIX}/otel-metrics.jsonl" > "${T}/m.jsonl"
    _zip "${T}/a.zip" "otel-metrics.jsonl=${T}/m.jsonl"
    run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
    [ "$status" -eq 1 ]
  done
}

@test "validate: the path rule uses Go's \\s (a no-break space or VT does not split segments)" {
  for sep in $'\xc2\xa0' $'\v'; do
    jq -c --arg v "a/b${sep}c/d" '(.resourceLogs[0].scopeLogs[0].logRecords[0].attributes[] | select(.key == "event.name") | .value.stringValue) = $v' \
      "${FIX}/otel-logs.jsonl" > "${T}/l.jsonl"
    _zip "${T}/a.zip" "otel-logs.jsonl=${T}/l.jsonl"
    run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
    [ "$status" -eq 1 ]
  done
  # owner/repo stays accepted
  jq -c '(.resourceLogs[0].scopeLogs[0].logRecords[0].attributes[] | select(.key == "event.name") | .value.stringValue) = "owner/repo"' \
    "${FIX}/otel-logs.jsonl" > "${T}/l.jsonl"
  _zip "${T}/a.zip" "otel-logs.jsonl=${T}/l.jsonl"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 0 ]
}

@test "validate: rejects a datapoint carrying exemplars" {
  jq -c '.resourceMetrics[0].scopeMetrics[0].metrics[0].sum.dataPoints[0].exemplars = [{"asInt":"1","timeUnixNano":"1","filteredAttributes":[{"key":"user.email","value":{"stringValue":"x"}}]}]' \
    "${FIX}/otel-metrics.jsonl" > "${T}/m.jsonl"
  _zip "${T}/a.zip" "otel-metrics.jsonl=${T}/m.jsonl"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
}

@test "validate: rejects metric metadata" {
  jq -c '.resourceMetrics[0].scopeMetrics[0].metrics[0].metadata = [{"key":"cmd","value":{"stringValue":"x"}}]' \
    "${FIX}/otel-metrics.jsonl" > "${T}/m.jsonl"
  _zip "${T}/a.zip" "otel-metrics.jsonl=${T}/m.jsonl"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
}

@test "validate: rejects a file other than the two collector outputs" {
  echo 'collector log' > "${T}/collector.log"
  _zip "${T}/a.zip" "otel-logs.jsonl=${FIX}/otel-logs.jsonl" "collector.log=${T}/collector.log"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
  [[ "$output" == *"unexpected file"* ]]
  [[ "$output" != *"collector.log"* ]]
}

@test "validate: rejects a collector file name under a directory" {
  _zip "${T}/a.zip" "x/otel-logs.jsonl=${FIX}/otel-logs.jsonl"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
}

@test "validate: rejects an artifact whose uncompressed size is over the cap" {
  _good_zip "${T}/a.zip"
  run python3 "$VALIDATE" --config "$CONFIG" --max-bytes 1000 --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
  [[ "$output" == *"REJECT"*"cap"* ]]
}

@test "validate: rejects a file that is not a zip" {
  echo 'not a zip' > "${T}/a.zip"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
}

@test "validate: rejects an artifact with no records" {
  : > "${T}/empty.jsonl"
  _zip "${T}/a.zip" "otel-logs.jsonl=${T}/empty.jsonl"
  run python3 "$VALIDATE" --config "$CONFIG" --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
}

# ---------------------------------------------------------------------------
# sweep: listing
# ---------------------------------------------------------------------------

@test "sweep: lists only unexpired otel-<run_id>-<attempt> artifacts in the lookback, across pages, skipping archived repos" {
  _page acme/widget 1 \
    "$(_artifact 1 otel-101-1 101)" \
    "$(_artifact 2 token-usage-101 101)" \
    "$(_artifact 3 otel-probe-101 101)" \
    "$(_artifact 4 otel-102-1 102 2048 2026-12-06T08:00:00Z true)"
  # pad page 1 to a full page so page 2 is fetched
  python3 - "${GH_FIX}/artifacts.acme_widget.1.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
for i in range(100 - len(d["artifacts"])):
    d["artifacts"].append({"id": 1000 + i, "name": "build-%d" % i, "size_in_bytes": 1, "expired": False,
                           "created_at": "2026-12-06T07:00:00Z", "workflow_run": {"id": 1, "repository_id": 10, "head_repository_id": 10}})
json.dump(d, open(p, "w"))
PY
  _page acme/widget 2 \
    "$(_artifact 5 otel-103-2 103)" \
    "$(_artifact 6 otel-104-1 104 2048 2026-12-01T08:00:00Z)"
  run bash -c "source '$SCRIPT'; ship_list_repo acme/widget"
  [ "$status" -eq 0 ]
  [[ "$output" == *"acme/widget 1 otel-101-1 101 "* ]]
  [[ "$output" == *"acme/widget 5 otel-103-2 103 "* ]]
  [[ "$output" != *"token-usage"* ]]
  [[ "$output" != *"otel-probe"* ]]
  [[ "$output" != *" otel-102-1 "* ]]
  [[ "$output" != *" otel-104-1 "* ]]
  # a full sweep never lists the archived repository
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -q 'repos/acme/widget/actions/artifacts' "$GH_LOG"
  run ! grep -q 'repos/acme/old' "$GH_LOG"
}

@test "sweep: private security-advisory forks are skipped without a WARN; other listing failures still WARN" {
  printf '%s\n' '[{"full_name":"acme/widget","archived":false},
    {"full_name":"acme/widget-ghsa-ab12-cd34-ef56","archived":false},
    {"full_name":"acme/broken","archived":false},
    {"full_name":"acme/widget-ghsa-ab12-cd34-ef56x","archived":false}]' > "${GH_FIX}/repos.json"
  # the org token cannot list an advisory fork, nor (here) acme/broken
  : > "${GH_FIX}/artifacts.acme_widget-ghsa-ab12-cd34-ef56.fail"
  : > "${GH_FIX}/artifacts.acme_broken.fail"
  : > "${GH_FIX}/artifacts.acme_widget-ghsa-ab12-cd34-ef56x.fail"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" != *"widget-ghsa-ab12-cd34-ef56:"* ]]
  # a name that only resembles the pattern is still listed, and still warns
  [[ "$output" == *"WARN acme/widget-ghsa-ab12-cd34-ef56x: artifact listing page 1 could not be read"* ]]
  [[ "$output" == *"WARN acme/broken: artifact listing page 1 could not be read"* ]]
  [[ "$output" == *"- repo listings failed: 2"* ]]
  grep -q 'repos/acme/widget/actions/artifacts' "$GH_LOG"
  grep -q 'repos/acme/widget-ghsa-ab12-cd34-ef56x/actions/artifacts' "$GH_LOG"
  run ! grep -q 'repos/acme/widget-ghsa-ab12-cd34-ef56/' "$GH_LOG"
}

# ---------------------------------------------------------------------------
# sweep: dedup, provenance, rejects
# ---------------------------------------------------------------------------

@test "sweep: dry-run ships nothing and makes no aws call" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)"
  _run 201
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=true
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY-RUN"* ]]
  [[ "$output" == *"would ship"*"otel-201-1"* ]]
  [ ! -s "$AWS_LOG" ]
  [ -z "$(find "$AWS_OBJ" -type f)" ]
}

@test "sweep: dry-run is the default when SHIP_DRY_RUN is unset" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)"
  _run 201
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$AWS_LOG" ]
}

@test "sweep: live without a bucket falls back to dry-run" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)"
  _run 201
  _good_zip "${GH_FIX}/zip.7"
  export SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY-RUN"* ]]
  [ ! -s "$AWS_LOG" ]
}

@test "sweep: live ships both signals under raw/source=ci/dt=, then writes the marker" {
  _page acme/widget 1 "$(_artifact 7 otel-201-2 201 2048 2026-12-05T23:30:00Z)"
  _run 201 "" 10 2
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  logs_key="raw/source=ci/dt=2026-12-05/signal=logs/acme.widget.201-2.jsonl"
  metrics_key="raw/source=ci/dt=2026-12-05/signal=metrics/acme.widget.201-2.jsonl"
  marker="state/shipper/acme/widget/201-2.json"
  cmp "${AWS_OBJ}/${logs_key}" "${FIX}/otel-logs.jsonl"
  cmp "${AWS_OBJ}/${metrics_key}" "${FIX}/otel-metrics.jsonl"
  [ "$(jq -r .outcome "${AWS_OBJ}/${marker}")" = "shipped" ]
  [ "$(jq -r .run_id "${AWS_OBJ}/${marker}")" = "201" ]
  # the marker is the last write
  last="$(grep 'put-object' "$AWS_LOG" | tail -1)"
  [[ "$last" == *"--key ${marker} "* || "$last" == *"--key ${marker}" ]]
  # every write stays inside the two prefixes the role may write
  [ "$(grep -c 'put-object' "$AWS_LOG")" -eq 3 ]
  run bash -c "grep 'put-object' '$AWS_LOG' | grep -Ev -e '--key (raw/source=ci/|state/shipper/)'"
  [ -z "$output" ]
  run bash "$SCRIPT"
  [[ "$output" == *"already shipped: 1"* ]]
}

@test "sweep: the push job's -push artifact ships next to the attempt's own, with its own marker (#3114)" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)" "$(_artifact 8 otel-201-1-push 201)"
  _run 201
  _good_zip "${GH_FIX}/zip.7"
  _zip "${GH_FIX}/zip.8" "otel-logs.jsonl=${FIX}/otel-logs.jsonl"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"shipped: 2"* ]]
  local f
  for f in raw/source=ci/dt=2026-12-06/signal=logs/acme.widget.201-1.jsonl \
    raw/source=ci/dt=2026-12-06/signal=logs/acme.widget.201-1-push.jsonl \
    state/shipper/acme/widget/201-1.json state/shipper/acme/widget/201-1-push.json; do
    [ -f "${AWS_OBJ}/${f}" ] || { echo "missing $f"; return 1; }
  done
  run bash "$SCRIPT"
  [[ "$output" == *"already shipped: 2"* ]]
}

@test "sweep: the -push suffix gets no lighter checks (#3114)" {
  _page acme/widget 1 "$(_artifact 7 otel-999-1-push 201)" "$(_artifact 8 otel-201-1-pushx 201)" \
    "$(_artifact 9 otel-201-1-push 201 2048 2026-12-06T08:00:00Z false 99)"
  _run 201
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"otel-999-1-push: run-id-mismatch"* ]]
  [[ "$output" == *"otel-201-1-pushx: bad-name"* ]]
  [[ "$output" == *"otel-201-1-push: fork"* ]]
  run ! grep -q '/zip' "$GH_LOG"
}

@test "sweep: an attempt already marked is not downloaded again (dedup)" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)"
  _run 201
  _good_zip "${GH_FIX}/zip.7"
  mkdir -p "${AWS_OBJ}/state/shipper/acme/widget"
  echo '{"outcome":"shipped"}' > "${AWS_OBJ}/state/shipper/acme/widget/201-1.json"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"already shipped: 1"* ]]
  run ! grep -q 'artifacts/7/zip' "$GH_LOG"
  run ! grep -q 'put-object' "$AWS_LOG"
}

@test "sweep: a second live sweep ships nothing new" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)"
  _run 201
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  : > "$AWS_LOG"; : > "$GH_LOG"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  run ! grep -q 'put-object' "$AWS_LOG"
  run ! grep -q 'artifacts/7/zip' "$GH_LOG"
}

@test "sweep: a fork's artifact is rejected without a download" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201 2048 2026-12-06T08:00:00Z false 99)"
  _run 201 "" 99
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"rejected"* ]]
  run ! grep -q 'artifacts/7/zip' "$GH_LOG"
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
}

@test "sweep: a run that is not a dev-lead-reusable run is rejected" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)"
  _run 201 "acme/widget/.github/workflows/evil.yml@refs/heads/main"
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not-dev-lead-run"* ]]
  run ! grep -q 'artifacts/7/zip' "$GH_LOG"
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
  [ "$(jq -r .outcome "${AWS_OBJ}/state/shipper/acme/widget/201-1.json")" = "rejected" ]
}

@test "sweep: the reusable at a non-channel ref is rejected" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)"
  _run 201 "${SHIP_EXPECTED_REUSABLE}@refs/heads/evil"
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not-dev-lead-run"* ]]
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
}

@test "sweep: a run of an unknown caller workflow is rejected" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)"
  _run 201 "" 10 1 ".github/workflows/evil.yml"
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"unknown-caller"* ]]
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
}

@test "sweep: the expected reusable from another repository is rejected" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)"
  _run 201 "evil/.github-private/.github/workflows/dev-lead-reusable.yml@dev-lead/v1-stable"
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
}

@test "sweep: a persona-runner run on the default branch is shipped (no channel tag)" {
  _persona_repos
  _page combsmith/.github-private 1 "$(_artifact 7 otel-301-1 301)"
  _persona_run 301
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  marker="state/shipper/combsmith/.github-private/301-1.json"
  [ "$(jq -r .outcome "${AWS_OBJ}/${marker}")" = "shipped" ]
  cmp "${AWS_OBJ}/raw/source=ci/dt=2026-12-06/signal=logs/combsmith..github-private.301-1.jsonl" \
    "${FIX}/otel-logs.jsonl"
}

@test "sweep: the persona caller in another repository is rejected" {
  _persona_repos
  _page acme/widget 1 "$(_artifact 7 otel-301-1 301)"
  _persona_run 301 "" "" acme/widget
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"wrong-repository"* ]]
  run ! grep -q 'artifacts/7/zip' "$GH_LOG"
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
  [ "$(jq -r .outcome "${AWS_OBJ}/state/shipper/acme/widget/301-1.json")" = "rejected" ]
}

@test "sweep: the persona caller listed in another repository is rejected even if the run says .github-private" {
  _persona_repos
  _page acme/widget 1 "$(_artifact 7 otel-301-1 301)"
  _persona_run 301
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"wrong-repository"* ]]
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
}

@test "sweep: the persona caller on a non-default branch is rejected" {
  _persona_repos
  _page combsmith/.github-private 1 "$(_artifact 7 otel-301-1 301)"
  _persona_run 301 "${PERSONA_REUSABLE}@refs/heads/evil" "" "" evil
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not-default-branch"* ]]
  run ! grep -q 'artifacts/7/zip' "$GH_LOG"
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
}

@test "sweep: the persona caller is rejected when the default branch is not known" {
  _persona_repos ""
  _page combsmith/.github-private 1 "$(_artifact 7 otel-301-1 301)"
  _persona_run 301
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not-default-branch"* ]]
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
}

@test "sweep: the persona caller from another event is rejected" {
  _persona_repos
  _page combsmith/.github-private 1 "$(_artifact 7 otel-301-1 301)"
  _persona_run 301 "" "" "" main workflow_dispatch
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"wrong-event"* ]]
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
}

@test "sweep: the persona caller referencing another reusable is rejected" {
  _persona_repos
  _page combsmith/.github-private 1 "$(_artifact 7 otel-301-1 301)"
  _persona_run 301 "${SHIP_EXPECTED_REUSABLE}@dev-lead/v1-stable"
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not-persona-run"* ]]
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
}

@test "sweep: a dev-lead caller without a channel tag is rejected even in the persona context" {
  _persona_repos
  _page combsmith/.github-private 1 "$(_artifact 7 otel-301-1 301)"
  # everything the persona rule wants, but the dev-lead caller and reusable at a branch
  _persona_run 301 "${SHIP_EXPECTED_REUSABLE}@refs/heads/main" .github/workflows/dev-lead.yml
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not-dev-lead-run"* ]]
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
}

@test "sweep: a dev-lead caller referencing the persona reusable is rejected" {
  _persona_repos
  _page combsmith/.github-private 1 "$(_artifact 7 otel-301-1 301)"
  _persona_run 301 "" .github/workflows/agent-ingress.yml
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not-dev-lead-run"* ]]
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
}

@test "sweep: malformed provenance rules fail the run before any download" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)"
  _run 201
  _good_zip "${GH_FIX}/zip.7"
  local bad
  for bad in 'not json' '{}' '[]' '[{"name":"x","caller":".github/workflows/a.yml"}]' \
      '[{"name":"x","caller":"a","reusable":"o/r/.github/workflows/b.yml","ref":"("}]' \
      '[{"name":"x","caller":"a","reusable":"o/r/.github/workflows/b.yml","head_branch":"main"}]' \
      '[{"name":"x","caller":"a","reusable":"o/r/.github/workflows/b.yml","extra":1}]'; do
    : > "$GH_LOG"
    SHIP_PROVENANCE_RULES="$bad" run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    run ! grep -q 'artifacts' "$GH_LOG"
  done
}

@test "sweep: an artifact whose name names another run is rejected" {
  _page acme/widget 1 "$(_artifact 7 otel-999-1 201)"
  _run 201
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"run-id-mismatch"* ]]
  run ! grep -q 'artifacts/7/zip' "$GH_LOG"
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
}

@test "sweep: an attempt above the run's attempt is rejected" {
  _page acme/widget 1 "$(_artifact 7 otel-201-3 201)"
  _run 201 "" 10 1
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
}

@test "sweep: a run that cannot be looked up is skipped and not marked" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)"
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"failed"* ]]
  run ! grep -q 'put-object' "$AWS_LOG"
}

@test "sweep: a bad name is rejected without a download" {
  _page acme/widget 1 "$(_artifact 7 otel-201-x 201)"
  _run 201
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"bad-name"* ]]
  run ! grep -q 'artifacts/7/zip' "$GH_LOG"
  run ! grep -q 'put-object' "$AWS_LOG"
}

@test "sweep: an artifact listed over the size cap is rejected without a download" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201 99999999)"
  _run 201
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false SHIP_MAX_ARTIFACT_BYTES=1048576
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"oversize"* ]]
  run ! grep -q 'artifacts/7/zip' "$GH_LOG"
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
}

@test "sweep: an artifact that fails validation is marked rejected and not uploaded" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)"
  _run 201
  _bad_logs_zip "${GH_FIX}/zip.7" \
    '.resourceLogs[0].scopeLogs[0].logRecords[0].attributes += [{"key":"tool_parameters","value":{"stringValue":"{\"command\":\"cat ~/.ssh/id_rsa\"}"}}]'
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"rejected"* ]]
  run ! grep -q 'raw/source=ci' "$AWS_LOG"
  [ "$(jq -r .outcome "${AWS_OBJ}/state/shipper/acme/widget/201-1.json")" = "rejected" ]
  run ! grep -rq 'id_rsa' "$AWS_OBJ"
}

@test "sweep: a failed upload writes no marker and fails the run" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)"
  _run 201
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false AWS_STUB_FAIL_PUT="signal=metrics"
  run bash "$SCRIPT"
  [ "$status" -ne 0 ]
  [ ! -e "${AWS_OBJ}/state/shipper/acme/widget/201-1.json" ]
}

@test "sweep: a marker that cannot be checked skips the artifact" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)"
  _run 201
  _good_zip "${GH_FIX}/zip.7"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false AWS_STUB_FAIL_LIST=1
  run bash "$SCRIPT"
  [ "$status" -ne 0 ]
  run ! grep -q 'artifacts/7/zip' "$GH_LOG"
  run ! grep -q 'put-object' "$AWS_LOG"
}

@test "sweep: artifacts beyond the per-sweep cap are deferred, not marked" {
  _page acme/widget 1 "$(_artifact 7 otel-201-1 201)" "$(_artifact 8 otel-202-1 202)"
  _run 201; _run 202
  _good_zip "${GH_FIX}/zip.7"; _good_zip "${GH_FIX}/zip.8"
  export OTEL_S3_BUCKET=example-bucket SHIP_DRY_RUN=false SHIP_MAX_ARTIFACTS=1
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"deferred: 1"* ]]
  n="$(find "${AWS_OBJ}/state/shipper" -type f | wc -l | tr -d ' ')"
  [ "$n" -eq 1 ]
}

@test "sweep: org discovery failure fails the run" {
  rm -f "${GH_FIX}/repos.json"
  run bash "$SCRIPT"
  [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# workflow shape
# ---------------------------------------------------------------------------

@test "workflow: one ship job, environment otel-shipper, id-token only there" {
  run python3 - "$WORKFLOW" <<'PY'
import sys, yaml
w = yaml.safe_load(open(sys.argv[1]))
assert w["permissions"] == {}, w["permissions"]
jobs = w["jobs"]
assert list(jobs) == ["ship"], list(jobs)
j = jobs["ship"]
assert j["environment"] == "otel-shipper", j.get("environment")
assert j["permissions"] == {"contents": "read", "id-token": "write"}, j["permissions"]
on = w[True] if True in w else w["on"]
assert "schedule" in on and "workflow_dispatch" in on
for c in on["schedule"]:
    assert not c["cron"].split()[0] in ("0", "00"), c
PY
  [ "$status" -eq 0 ]
}

@test "workflow: configure-aws-credentials is pinned by SHA and reads the role and bucket as secrets" {
  grep -Eq 'uses: aws-actions/configure-aws-credentials@[0-9a-f]{40}( |$)' "$WORKFLOW"
  grep -q 'role-to-assume: ${{ secrets.OTEL_SHIPPER_ROLE_ARN }}' "$WORKFLOW"
  grep -q 'OTEL_S3_BUCKET: ${{ secrets.OTEL_S3_BUCKET }}' "$WORKFLOW"
  grep -q 'vars.OTEL_AWS_REGION' "$WORKFLOW"
  grep -q 'mask-aws-account-id: true' "$WORKFLOW"
  # The ARN and bucket carry the account ID; a variable would be printed in the
  # public Actions log, so neither may be read as a variable.
  run ! grep -Eq 'vars\.OTEL_SHIPPER_ROLE_ARN|vars\.OTEL_S3_BUCKET' "$WORKFLOW"
  run ! grep -Eq 'arn:aws:|[0-9]{12}' "$WORKFLOW"
}

@test "workflow: the org token is the one token_report.sh uses, named by secret" {
  tr_secret="$(grep -o 'secrets.GH_PAT_DON_PETRY || secrets.GH_PAT_WORKFLOWS' "${REPO_ROOT}/.github/workflows/token-report.yml" | head -1)"
  [ -n "$tr_secret" ]
  grep -qF "$tr_secret" "$WORKFLOW"
}
