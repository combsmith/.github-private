#!/usr/bin/env bats
# Tests for ingesting software-factory Run results (#2755, epic #2703): the
# `result/1` contract published by combsmith/software-factory record 1708.
#
# Covers:
#   - the validator, scripts/otel-ship-validate-result.py: a real-shaped Result
#     passes and is written as one normalized line of codes, numbers and counts.
#     It rejects a sha256 mismatch or a missing digest, a bundle.patch-only
#     artifact, schema result/2, a free-text code, and a change of type,
#     nullability or required-ness. usage.session, Finding paths and Effect
#     bodies never reach the output, and bundle.patch is never read;
#   - the sweep, scripts/otel-shipper.sh: the factory rule accepts a real-shaped
#     Run and ships it under raw/source=factory/. It rejects another repository,
#     a fork, push and schedule, a non-default branch, a non-channel reusable ref
#     and another caller. Every factory call uses OTEL_SF_READ_TOKEN, never
#     GH_TOKEN. With that token unset the factory sweep is skipped quietly.
#     reader-outcome is never ingested;
#   - the workflow (#2765): OTEL_SF_READ_TOKEN is minted from the org GitHub App
#     by a SHA-pinned actions/create-github-app-token, Actions: read only on
#     combsmith/software-factory, skipped when either App setting is unset and
#     never fatal; no App ID or key material in the workflow or the docs;
#   - the store: the Athena DDL, the saved query and the shipper role's prefix.
#
# No network: gh and aws are stubs that read fixtures. Run:
#   scripts/test-local.sh tests/otel_factory_results.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/otel-shipper.sh"
  VALIDATE="${REPO_ROOT}/scripts/otel-ship-validate-result.py"
  WORKFLOW="${REPO_ROOT}/.github/workflows/otel-shipper.yml"
  ATHENA="${REPO_ROOT}/otel/athena"
  FOUNDATION="${REPO_ROOT}/otel/aws/foundation.yaml"
  FIX="${BATS_TEST_DIRNAME}/fixtures/otel-shipper"
  RESULT="${FIX}/factory-result.json"
  T="$BATS_TEST_TMPDIR"

  export GH_FIX="${T}/gh"
  export GH_LOG="${T}/gh.log"
  export AWS_LOG="${T}/aws.log"
  export AWS_OBJ="${T}/s3"
  mkdir -p "$GH_FIX" "$AWS_OBJ" "${T}/bin"
  : > "$GH_LOG"
  : > "$AWS_LOG"

  # gh stub: answers from files in $GH_FIX and logs every call WITH the token it
  # was given, so a test can tell the factory token from the org token.
  cat > "${T}/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf 'token=%s %s\n' "${GH_TOKEN:-}" "$*" >> "${GH_LOG:?}"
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
    if [[ -f "$f" ]]; then cat "$f"; else printf '{"total_count":0,"artifacts":[]}\n'; fi ;;
  repos/*/actions/runs/*)
    id="${path##*/}"
    [[ -f "${GH_FIX}/run.${id}.json" ]] || { echo "HTTP 404" >&2; exit 1; }
    cat "${GH_FIX}/run.${id}.json" ;;
  repos/*/*)
    repo="${path#repos/}"
    [[ -f "${GH_FIX}/repo.${repo//\//_}.json" ]] || { echo "HTTP 404" >&2; exit 1; }
    cat "${GH_FIX}/repo.${repo//\//_}.json" ;;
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
    if [[ -e "${AWS_OBJ}/${prefix}" ]]; then echo 1; else echo 0; fi ;;
  put-object)
    mkdir -p "$(dirname "${AWS_OBJ}/${key}")"
    cp "$body" "${AWS_OBJ}/${key}"
    echo '{"ETag":"x"}' ;;
  *) exit 2 ;;
esac
EOF
  chmod +x "${T}/bin/gh" "${T}/bin/aws"
  export PATH="${T}/bin:${PATH}"

  export ORG=acme
  export GH_TOKEN=org-token
  export OTEL_SF_READ_TOKEN=sf-token
  SF=combsmith/software-factory
  SF_REUSABLE="combsmith/software-factory/.github/workflows/run-jobs.yml"
  unset SHIP_PROVENANCE_RULES
  export SHIP_COLLECTOR_CONFIG="${REPO_ROOT}/otel/collector.yaml"
  export SHIP_NOW="2026-12-06T12:00:00Z"
  export ARTIFACT_OP_TIMEOUT=0
  unset SHIP_DRY_RUN OTEL_S3_BUCKET SHIP_MAX_ARTIFACTS SHIP_MAX_SWEEP_BYTES \
    SHIP_MAX_ARTIFACT_BYTES SHIP_LOOKBACK_HOURS SHIP_MAX_PAGES
  # Org discovery lists the factory repository too; the shipper must skip it in
  # the org loop and reach it only through its own token and rule.
  printf '[{"full_name":"acme/widget","archived":false,"default_branch":"main"},{"full_name":"%s","archived":false,"default_branch":"main"}]\n' "$SF" > "${GH_FIX}/repos.json"
  printf '{"full_name":"%s","default_branch":"main"}\n' "$SF" > "${GH_FIX}/repo.combsmith_software-factory.json"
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

# _digest <json file> <out> — result.sha256 as harness/run.py writes it.
_digest() {
  printf 'sha256:%s\n' "$(sha256sum "$1" | cut -d' ' -f1)" > "$2"
}

# _result_zip <out> [<jq filter>] — the artifact `result` as the factory uploads
# it (upload-artifact of the folder result/: its files at the root), with the
# fixture Result edited by <jq filter>, its digest and a bundle.patch.
_result_zip() {
  jq "${2:-.}" "$RESULT" > "${T}/result.json"
  _digest "${T}/result.json" "${T}/result.sha256"
  printf 'diff --git a/x b/x\nBUNDLE-PATCH-TEXT\n' > "${T}/bundle.patch"
  _zip "$1" "result.json=${T}/result.json" "result.sha256=${T}/result.sha256" "bundle.patch=${T}/bundle.patch"
}

# _validate <zip> — run the validator with the provenance arguments the sweep passes.
_validate() {
  run python3 "$VALIDATE" --repository "$SF" --run-id 501 --artifact-id 9 --out-dir "${T}/out" "$1"
}

# _expect_reject <jq filter> — the fixture with that edit is rejected.
_expect_reject() {
  _result_zip "${T}/a.zip" "$1"
  rm -rf "${T}/out"
  _validate "${T}/a.zip"
  [ "$status" -eq 1 ] || { echo "accepted: $1"; echo "$output"; false; }
  [[ "$output" == *"REJECT: "* ]]
  [ ! -e "${T}/out/result.jsonl" ]
}

# _artifact <id> <name> <run_id> [<head_repo_id>]
_artifact() {
  jq -nc --argjson id "$1" --arg name "$2" --argjson run "$3" --argjson head "${4:-10}" \
    '{id: $id, name: $name, size_in_bytes: 2048, expired: false, created_at: "2026-12-06T08:00:00Z",
      workflow_run: {id: $run, repository_id: 10, head_repository_id: $head, head_branch: "main"}}'
}

# _page <repo> <artifact json> ... — the one artifacts listing page of <repo>.
_page() {
  local repo="$1"; shift
  printf '%s\n' "$@" | jq -s '{total_count: length, artifacts: .}' \
    > "${GH_FIX}/artifacts.${repo//\//_}.1.json"
}

# _factory_run <run_id> [<jq filter>] — a real-shaped run of the factory's Run
# shim: run.yml, dispatched on main, calling run-jobs.yml at a channel tag.
_factory_run() {
  jq -nc --argjson id "$1" --arg sf "$SF" --arg reusable "$SF_REUSABLE" '
    {id: $id, path: ".github/workflows/run.yml", run_attempt: 1, event: "workflow_dispatch",
     head_branch: "main",
     repository: {id: 10, full_name: $sf}, head_repository: {id: 10, full_name: $sf},
     actor: {login: "github-actions[bot]"}, triggering_actor: {login: "github-actions[bot]"},
     referenced_workflows: [{path: ($reusable + "@factory/v0-next"), sha: "abc",
                             ref: "refs/tags/factory/v0-next"}]}' \
    | jq -c "${2:-.}" > "${GH_FIX}/run.$1.json"
}

# _factory_case <run jq filter> — one listed `result` artifact (id 9) of run 501.
_factory_case() {
  _page "$SF" "$(_artifact 9 result 501)"
  _factory_run 501 "${1:-.}"
  _result_zip "${GH_FIX}/zip.9"
}

# _expect_sweep_reject <reason> — the sweep rejects artifact 9 for <reason>,
# marks it, and writes nothing under raw/.
_expect_sweep_reject() {
  export SHIP_DRY_RUN=false OTEL_S3_BUCKET=example-bucket
  run bash "$SCRIPT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"REJECT ${SF} result: $1"* ]] || { echo "$output"; false; }
  [ ! -e "${AWS_OBJ}/raw" ]
  jq -e --arg r "$1" '.outcome == "rejected" and .reason == $r' \
    "${AWS_OBJ}/state/shipper/${SF}/result-9.json" >/dev/null
}

# ---------------------------------------------------------------------------
# validator
# ---------------------------------------------------------------------------

@test "validate: a real-shaped Result passes as one normalized line of codes, numbers and counts" {
  _result_zip "${T}/a.zip"
  _validate "${T}/a.zip"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(wc -l < "${T}/out/result.jsonl")" -eq 1 ]
  run jq -e '
    . == {schema: "result/1", run: "r_01KX4Q9M", release: "factory/v0.4.2",
          status: "completed", reason: null,
          engine: "claude-cli", engine_version: "2.1.310", model: "claude-opus",
          answering_model: "claude-opus", effort: "high",
          input_tokens: 3, cache_creation_input_tokens: 18211, cache_read_input_tokens: 0,
          output_tokens: 233, turns: 3, cost_usd: 0.1834, seconds: 3.5,
          findings_count: 2, dispositions_count: 1, coverage_count: 3, shown_count: 1,
          repository: "combsmith/software-factory", gh_run_id: 501, gh_artifact_id: 9}' \
    "${T}/out/result.jsonl"
  [ "$status" -eq 0 ] || { cat "${T}/out/result.jsonl"; false; }
}

@test "validate: usage.session, Finding content, Effect bodies and bundle.patch never reach the output" {
  _result_zip "${T}/a.zip"
  _validate "${T}/a.zip"
  [ "$status" -eq 0 ]
  local leak
  for leak in 0d1e2f3a-4b5c-4d6e-8f70-81a2b3c4d5e6 session secret/finding/path.py PR-2 \
      EFFECT-BODY-TEXT f_3a9c no_rule_added BUNDLE-PATCH-TEXT; do
    run ! grep -qF "$leak" "${T}/out/result.jsonl"
  done
  # nothing but the one normalized file is written
  [ "$(find "${T}/out" -type f | wc -l)" -eq 1 ]
}

@test "validate: bundle.patch is never read, so even an unreadable one does not matter" {
  jq . "$RESULT" > "${T}/result.json"
  _digest "${T}/result.json" "${T}/result.sha256"
  head -c 4096 /dev/urandom > "${T}/bundle.patch"
  _zip "${T}/a.zip" "result.json=${T}/result.json" "result.sha256=${T}/result.sha256" \
    "bundle.patch=${T}/bundle.patch" "notes/other.txt=${T}/bundle.patch"
  _validate "${T}/a.zip"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "validate: a failed Result with every nullable field null passes; an absent shown is a null count" {
  _result_zip "${T}/a.zip" '.status = "failed" | .reason = "result_invalid" | .findings = [] | .dispositions = []
    | .coverage = [] | .effects = {} | del(.shown)
    | .usage |= (.answering_model = null | .input_tokens = null | .cache_creation_input_tokens = null
                 | .cache_read_input_tokens = null | .output_tokens = null | .turns = null | .cost_usd = null)'
  _validate "${T}/a.zip"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  jq -e '.status == "failed" and .reason == "result_invalid" and .shown_count == null
         and .findings_count == 0 and .cost_usd == null and .input_tokens == null and .answering_model == null' \
    "${T}/out/result.jsonl"
}

@test "validate: code sets are open, so an unknown status, reason or effort code still passes" {
  _result_zip "${T}/a.zip" '.status = "parked" | .reason = "new_reason:v2" | .usage.effort = "ultra"
    | .usage.engine = "codex-cli"'
  _validate "${T}/a.zip"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  jq -e '.status == "parked" and .reason == "new_reason:v2" and .effort == "ultra" and .engine == "codex-cli"' \
    "${T}/out/result.jsonl"
}

@test "validate: rejects a sha256 that does not match result.json" {
  jq . "$RESULT" > "${T}/result.json"
  printf 'sha256:%064d\n' 0 > "${T}/result.sha256"
  _zip "${T}/a.zip" "result.json=${T}/result.json" "result.sha256=${T}/result.sha256"
  _validate "${T}/a.zip"
  [ "$status" -eq 1 ]
  [[ "$output" == *"REJECT: "*"sha256"* ]]
  [ ! -e "${T}/out/result.jsonl" ]
}

@test "validate: rejects a missing or malformed result.sha256" {
  jq . "$RESULT" > "${T}/result.json"
  _zip "${T}/a.zip" "result.json=${T}/result.json"
  _validate "${T}/a.zip"
  [ "$status" -eq 1 ]
  sha256sum "${T}/result.json" > "${T}/result.sha256"   # coreutils format, not the factory's
  _zip "${T}/b.zip" "result.json=${T}/result.json" "result.sha256=${T}/result.sha256"
  _validate "${T}/b.zip"
  [ "$status" -eq 1 ]
}

@test "validate: rejects a bundle.patch-only artifact" {
  printf 'diff --git a/x b/x\n' > "${T}/bundle.patch"
  _zip "${T}/a.zip" "bundle.patch=${T}/bundle.patch"
  _validate "${T}/a.zip"
  [ "$status" -eq 1 ]
  [[ "$output" == *"REJECT: "*"result.json"* ]]
}

@test "validate: rejects schema result/2 and any other schema" {
  _expect_reject '.schema = "result/2"'
  _expect_reject '.schema = null'
  _expect_reject 'del(.schema)'
}

@test "validate: rejects a free-text reason, and never echoes it" {
  _expect_reject '.reason = "The engine ran out of time on the big diff"'
  [[ "$output" != *"ran out of time"* ]]
  _expect_reject '.status = "Completed!"'
  _expect_reject '.usage.effort = "a very long effort code that is not a code at all, it is prose"'
}

@test "validate: rejects a release, run or identifier outside its pattern" {
  _expect_reject '.release = "factory/v0.4"'
  _expect_reject '.run = "r_lower"'
  _expect_reject '.usage.model = "claude opus"'
  _expect_reject '.usage.answering_model = "/home/runner/model"'
  _expect_reject '.usage.engine_version = "2.1.310 (beta)"'
  _expect_reject '.status = "completed\n"'
  _expect_reject '.release = "factory/v0.4.2\n"'
}

@test "validate: rejects a type change in a kept field (result/2)" {
  _expect_reject '.usage.input_tokens = "3"'
  _expect_reject '.usage.turns = 2.5'
  _expect_reject '.usage.output_tokens = true'
  _expect_reject '.usage.cost_usd = "0.18"'
  _expect_reject '.usage.seconds = "3.5"'
  _expect_reject '.findings = {}'
  _expect_reject '.coverage = 3'
  _expect_reject '.shown = {}'
  _expect_reject '.usage = []'
  _expect_reject '.usage.session = 7'
}

@test "validate: rejects a nullability change in a kept field (result/2)" {
  _expect_reject '.status = null'
  _expect_reject '.usage.effort = null'
  _expect_reject '.usage.engine = null'
  _expect_reject '.usage.model = null'
  _expect_reject '.usage.seconds = null'
  _expect_reject '.shown = null'
  _expect_reject '.findings = null'
}

@test "validate: rejects a missing required field (result/2)" {
  _expect_reject 'del(.reason)'
  _expect_reject 'del(.findings)'
  _expect_reject 'del(.usage)'
  _expect_reject 'del(.usage.model)'
  _expect_reject 'del(.usage.answering_model)'
  _expect_reject 'del(.usage.cost_usd)'
  _expect_reject 'del(.usage.session)'
}

@test "validate: rejects a repeated key, NaN and a body that is not a JSON object" {
  local body
  for body in '{"schema":"result/1","schema":"result/1"}' '{"schema":"result/1","x":NaN}' '[1]' 'not json'; do
    printf '%s' "$body" > "${T}/result.json"
    _digest "${T}/result.json" "${T}/result.sha256"
    _zip "${T}/a.zip" "result.json=${T}/result.json" "result.sha256=${T}/result.sha256"
    _validate "${T}/a.zip"
    [ "$status" -eq 1 ] || { echo "accepted: $body"; false; }
  done
}

@test "validate: rejects a result.json over the size cap and a file that is not a zip" {
  _result_zip "${T}/a.zip"
  run python3 "$VALIDATE" --repository "$SF" --run-id 501 --artifact-id 9 --max-bytes 100 --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 1 ]
  printf 'not a zip' > "${T}/b.zip"
  _validate "${T}/b.zip"
  [ "$status" -eq 1 ]
}

@test "validate: bad provenance arguments are a usage error, not a reject" {
  _result_zip "${T}/a.zip"
  run python3 "$VALIDATE" --repository 'not a repo' --run-id 501 --artifact-id 9 --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 2 ]
  run python3 "$VALIDATE" --repository "$SF" --run-id x --artifact-id 9 --out-dir "${T}/out" "${T}/a.zip"
  [ "$status" -eq 2 ]
}

# ---------------------------------------------------------------------------
# sweep
# ---------------------------------------------------------------------------

@test "sweep: a real-shaped factory Run ships one line under raw/source=factory/, then its marker" {
  _factory_case
  export SHIP_DRY_RUN=false OTEL_S3_BUCKET=example-bucket
  run bash "$SCRIPT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  key="raw/source=factory/dt=2026-12-06/combsmith.software-factory.501-9.jsonl"
  [ -f "${AWS_OBJ}/${key}" ]
  [ "$(wc -l < "${AWS_OBJ}/${key}")" -eq 1 ]
  jq -e '.run == "r_01KX4Q9M" and .gh_run_id == 501 and .gh_artifact_id == 9 and .findings_count == 2' "${AWS_OBJ}/${key}"
  run ! grep -qF 0d1e2f3a-4b5c-4d6e-8f70-81a2b3c4d5e6 "${AWS_OBJ}/${key}"
  marker="${AWS_OBJ}/state/shipper/${SF}/result-9.json"
  jq -e --arg k "$key" '.outcome == "shipped" and .keys == [$k] and .run_id == 501' "$marker"
  # the data is written before the marker
  data_line="$(grep -n -- "--key ${key}" "$AWS_LOG" | cut -d: -f1)"
  marker_line="$(grep -n -- "--key state/shipper/${SF}/result-9.json" "$AWS_LOG" | tail -1 | cut -d: -f1)"
  [ "$data_line" -lt "$marker_line" ]
  # a second sweep finds the marker and downloads nothing
  : > "$GH_LOG"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"- already shipped: 1"* ]]
  run ! grep -q 'artifacts/9/zip' "$GH_LOG"
}

@test "sweep: every factory call uses OTEL_SF_READ_TOKEN, never the org token" {
  _factory_case
  run bash "$SCRIPT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"DRY-RUN would ship ${SF} result"* ]]
  grep -q "^token=sf-token api repos/${SF}/actions/artifacts?" "$GH_LOG"
  grep -q "^token=sf-token api repos/${SF}/actions/runs/501" "$GH_LOG"
  grep -q "^token=sf-token api repos/${SF}/actions/artifacts/9/zip" "$GH_LOG"
  run ! grep -q "^token=org-token .*software-factory" "$GH_LOG"
  # the org token still sweeps the org for otel-* artifacts
  grep -q "^token=org-token api repos/acme/widget/actions/artifacts" "$GH_LOG"
}

@test "sweep: without OTEL_SF_READ_TOKEN the factory rule is skipped quietly, not swept with the org token" {
  unset OTEL_SF_READ_TOKEN
  _factory_case
  # even when org discovery lists the factory repository
  printf '[{"full_name":"acme/widget","archived":false,"default_branch":"main"},
           {"full_name":"%s","archived":false,"default_branch":"main"}]\n' "$SF" > "${GH_FIX}/repos.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"WARN"* ]]
  [[ "$output" == *"OTEL_SF_READ_TOKEN is not set"* ]]
  [[ "$output" != *"${SF} result"* ]]
  run ! grep -q 'artifacts/9/zip\|actions/runs/501' "$GH_LOG"
}

@test "sweep: reader-outcome and other artifacts of a factory Run are never listed" {
  _page "$SF" "$(_artifact 9 reader-outcome 501)" "$(_artifact 10 verdict 501)" "$(_artifact 11 result-2 501)"
  _factory_run 501
  run bash "$SCRIPT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"- shipped: 0"* ]]
  [[ "$output" == *"- rejected: 0"* ]]
  run ! grep -q 'actions/runs/501\|/zip' "$GH_LOG"
}

@test "sweep: a result artifact in another repository is never listed for the factory rule" {
  _page acme/widget "$(_artifact 9 result 501)"
  _factory_run 501 '.repository.full_name = "acme/widget" | .head_repository.full_name = "acme/widget"'
  _result_zip "${GH_FIX}/zip.9"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  run ! grep -q 'artifacts/9/zip' "$GH_LOG"
}

@test "sweep: a run that says it is from another repository is rejected" {
  _factory_case '.repository.full_name = "acme/software-factory"'
  _expect_sweep_reject wrong-repository
}

@test "sweep: a fork's Run is rejected" {
  _factory_case '.head_repository.id = 99'
  _expect_sweep_reject fork
}

@test "sweep: a push or schedule Run is rejected" {
  _factory_case '.event = "push"'
  _expect_sweep_reject wrong-event
  rm -rf "${AWS_OBJ:?}"/*
  _factory_case '.event = "schedule"'
  _expect_sweep_reject wrong-event
}

@test "sweep: a Run on a non-default branch is rejected" {
  _factory_case '.head_branch = "feature"'
  _expect_sweep_reject not-default-branch
}

@test "sweep: run-jobs.yml at a non-channel ref is rejected" {
  _factory_case '.referenced_workflows = [{path: "combsmith/software-factory/.github/workflows/run-jobs.yml@refs/heads/main", sha: "abc", ref: "refs/heads/main"}]'
  _expect_sweep_reject not-factory-run
  rm -rf "${AWS_OBJ:?}"/*
  # a dev-lead channel tag is not a factory channel tag
  _factory_case '.referenced_workflows = [{path: "combsmith/software-factory/.github/workflows/run-jobs.yml@dev-lead/v1-stable", sha: "abc", ref: "refs/tags/dev-lead/v1-stable"}]'
  _expect_sweep_reject not-factory-run
}

@test "sweep: another caller path in the factory repository is rejected" {
  _factory_case '.path = ".github/workflows/pass.yml"'
  _expect_sweep_reject unknown-caller
}

@test "sweep: a result artifact whose sha256 does not match is marked rejected, nothing stored" {
  _page "$SF" "$(_artifact 9 result 501)"
  _factory_run 501
  jq . "$RESULT" > "${T}/result.json"
  printf 'sha256:%064d\n' 0 > "${T}/result.sha256"
  _zip "${GH_FIX}/zip.9" "result.json=${T}/result.json" "result.sha256=${T}/result.sha256"
  export SHIP_DRY_RUN=false OTEL_S3_BUCKET=example-bucket
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"REJECT ${SF} result: "*"sha256"* ]]
  [ ! -e "${AWS_OBJ}/raw" ]
  jq -e '.outcome == "rejected" and .reason == "validation"' "${AWS_OBJ}/state/shipper/${SF}/result-9.json"
}

@test "sweep: an otel-* artifact cannot pass the factory rule, nor a result artifact a dev-lead rule" {
  # an otel-* artifact uploaded by the factory's run.yml, listed with the org token
  printf '[{"full_name":"%s","archived":false,"default_branch":"main"}]\n' "$SF" > "${GH_FIX}/repos.json"
  _page "$SF" "$(_artifact 7 otel-501-1 501)" "$(_artifact 9 result 502)"
  _factory_run 501
  # a result artifact uploaded by a dev-lead run
  jq -nc '{id: 502, path: ".github/workflows/dev-lead.yml", run_attempt: 1, event: "issues", head_branch: "main",
           repository: {id: 10, full_name: "combsmith/software-factory"}, head_repository: {id: 10},
           actor: {login: "someone"}, triggering_actor: {login: "someone"},
           referenced_workflows: [{path: "combsmith/.github-private/.github/workflows/dev-lead-reusable.yml@dev-lead/v1-stable", sha: "abc"}]}' \
    > "${GH_FIX}/run.502.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # the org loop skips the factory repository, so the otel-* artifact is never listed
  [[ "$output" != *"otel-501-1"* ]]
  [[ "$output" == *"REJECT ${SF} result: unknown-caller"* ]]
  run ! grep -q '/zip' "$GH_LOG"
}

@test "sweep: an unreadable factory repository WARNs and marks nothing" {
  rm "${GH_FIX}/repo.combsmith_software-factory.json"
  _factory_case
  export SHIP_DRY_RUN=false OTEL_S3_BUCKET=example-bucket
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARN ${SF}: "* ]]
  [[ "$output" == *"- repo listings failed: 1"* ]]
  [ ! -e "${AWS_OBJ}/state" ]
}

@test "sweep: a malformed result rule fails the run before any listing" {
  local bad
  for bad in \
      '[{"name":"f","artifact":"result","caller":"a","reusable":"o/r/.github/workflows/b.yml","ref":"^x$","event":"workflow_dispatch","head_branch":"default"}]' \
      '[{"name":"f","artifact":"result","caller":"a","reusable":"o/r/.github/workflows/b.yml","repository":"o/r","event":"workflow_dispatch","head_branch":"default"}]' \
      '[{"name":"f","artifact":"result","caller":"a","reusable":"o/r/.github/workflows/b.yml","ref":"^x$","repository":"o/r/../x","event":"workflow_dispatch","head_branch":"default"}]' \
      '[{"name":"f","artifact":"bogus","caller":"a","reusable":"o/r/.github/workflows/b.yml"}]'; do
    : > "$GH_LOG"
    SHIP_PROVENANCE_RULES="$bad" run bash "$SCRIPT"
    [ "$status" -eq 1 ] || { echo "accepted: $bad"; false; }
    run ! grep -q 'artifacts' "$GH_LOG"
  done
}

@test "sweep: the default factory rule pins repository, caller, event, branch and the channel ref" {
  run bash -c "source '$SCRIPT'; printf '%s' \"\$SHIP_DEFAULT_PROVENANCE_RULES\""
  [ "$status" -eq 0 ]
  jq -e '[.[] | select(.artifact == "result")] == [{
      name: "factory", artifact: "result", caller: ".github/workflows/run.yml",
      reusable: "combsmith/software-factory/.github/workflows/run-jobs.yml",
      ref: "^(refs/tags/)?factory/v[0-9]+-[a-z0-9]+$",
      repository: "combsmith/software-factory", event: "workflow_dispatch", head_branch: "default"}]' <<< "$output"
  # the dev-lead and persona rules are unchanged and still apply to otel-* only
  jq -e '[.[] | select(.artifact == null) | .name] == ["dev-lead", "dev-lead", "persona"]' <<< "$output"
}

# ---------------------------------------------------------------------------
# workflow, store, role
# ---------------------------------------------------------------------------

@test "workflow: create-github-app-token is pinned to a full 40-character commit SHA" {
  grep -Eq '^ +uses: actions/create-github-app-token@[0-9a-f]{40}( |$)' "$WORKFLOW"
  run ! grep -Eq 'uses: actions/create-github-app-token@([^0-9a-f]|[0-9a-f]{0,39}( |$))' "$WORKFLOW"
}

@test "workflow: the App token is minted for combsmith/software-factory with Actions: read only" {
  run python3 - "$WORKFLOW" <<'PY'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["ship"]["steps"]
mint = [s for s in steps if str(s.get("uses", "")).startswith("actions/create-github-app-token@")]
assert len(mint) == 1, mint
w = mint[0]["with"]
assert w["owner"] == "combsmith", w
assert w["repositories"] == "software-factory", w
perms = {k: v for k, v in w.items() if k.startswith("permission-")}
assert perms == {"permission-actions": "read"}, perms
assert w["client-id"] == "${{ vars.OTEL_SF_APP_CLIENT_ID }}", w
assert w["private-key"] == "${{ secrets.OTEL_SF_APP_PRIVATE_KEY }}", w
assert "app-id" not in w, w
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "workflow: the mint is skipped when either App setting is unset, and a failed mint is not fatal" {
  run python3 - "$WORKFLOW" <<'PY'
import re, sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["ship"]["steps"]
mint = [s for s in steps if str(s.get("uses", "")).startswith("actions/create-github-app-token@")][0]
# the gate step exposes only whether both settings are set
m = re.fullmatch(r"\$\{\{\s*steps\.(\w+)\.outputs\.(\w+)\s*==\s*'true'\s*\}\}", mint["if"].strip())
assert m, mint["if"]
gate = [s for s in steps if s.get("id") == m.group(1)]
assert len(gate) == 1, m.group(1)
gate = gate[0]
assert steps.index(gate) < steps.index(mint)
env = gate["env"]
assert set(env.values()) == {"${{ vars.OTEL_SF_APP_CLIENT_ID != '' }}",
                             "${{ secrets.OTEL_SF_APP_PRIVATE_KEY != '' }}"}, env
k_id, k_key = sorted(env, key=lambda k: "PRIVATE_KEY" in env[k])
run = gate["run"]
assert f'"${k_id}" = true' in run and f'"${k_key}" = true' in run and "&&" in run, run
assert f"{m.group(2)}=true" in run and f"{m.group(2)}=false" in run, run
assert mint.get("continue-on-error") is True, mint
# the sweep takes the minted token (empty when skipped or failed: the script
# then skips the factory part with one summary line) and never the PAT secret
sweep = [s for s in steps if s.get("name") == "Sweep and ship"][0]
assert sweep["env"]["OTEL_SF_READ_TOKEN"] == "${{ steps.%s.outputs.token }}" % mint["id"], sweep["env"]
assert "if" not in sweep, sweep
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -Eq '(secrets|vars)\.OTEL_SF_READ_TOKEN' "$WORKFLOW"
}

@test "workflow and docs: the App is named by its Environment settings, with no ID or key material" {
  local f
  for f in "$WORKFLOW" "${REPO_ROOT}/otel/README.md" "${REPO_ROOT}/otel/aws/README.md"; do
    grep -q 'OTEL_SF_APP_CLIENT_ID' "$f" || { echo "no client id name: $f"; false; }
    grep -q 'OTEL_SF_APP_PRIVATE_KEY' "$f" || { echo "no key name: $f"; false; }
    if grep -Eiq 'BEGIN [A-Z ]*PRIVATE KEY|Iv[0-9]\.[0-9a-f]{8,}|Iv23[A-Za-z0-9]{8,}|(app|installation)[-_ ]?id[:=]? *[0-9]{4,}' "$f"; then
      echo "ID or key material in $f"; false
    fi
    if grep -q 'OTEL_SF_READ_TOKEN`, a fine-grained\|secret `OTEL_SF_READ_TOKEN`\|secret OTEL_SF_READ_TOKEN' "$f"; then
      echo "still describes the PAT secret: $f"; false
    fi
  done
}

@test "ddl: factory_runs reads raw/source=factory/ as JSON with partition projection on dt" {
  f="${ATHENA}/ddl/50-factory_runs.sql"
  [ -f "$f" ]
  grep -q "CREATE EXTERNAL TABLE IF NOT EXISTS otel_agent.factory_runs (" "$f"
  grep -q "PARTITIONED BY (dt string)" "$f"
  grep -q "org.openx.data.jsonserde.JsonSerDe" "$f"
  grep -q "LOCATION 's3://\${OTEL_S3_BUCKET}/raw/source=factory/'" "$f"
  grep -q "'projection.enabled' *= *'true'" "$f"
  grep -q "'projection.dt.type' *= *'date'" "$f"
  grep -q "'storage.location.template' *= *'s3://\${OTEL_S3_BUCKET}/raw/source=factory/dt=\${dt}/'" "$f"
  # every field the validator writes is a column, and nothing else
  run python3 - "$f" "$VALIDATE" <<'PY'
import re, sys, importlib.util
ddl = open(sys.argv[1]).read()
body = ddl.split("otel_agent.factory_runs (", 1)[1].split("\n)", 1)[0]
cols = [m.group(1) for m in re.finditer(r"^\s+`?(\w+)`?\s+\w", body, re.M)]
spec = importlib.util.spec_from_file_location("v", sys.argv[2])
v = importlib.util.module_from_spec(spec); spec.loader.exec_module(v)
assert cols == list(v.OUTPUT_FIELDS), (cols, v.OUTPUT_FIELDS)
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "saved query: Runs and cost per day by status and release, no share under 20 Runs" {
  q="${ATHENA}/queries/factory-runs-per-day.sql"
  [ -f "$q" ]
  grep -q "FROM otel_agent.factory_runs" "$q"
  grep -q "GROUP BY r.dt, r.release, r.status" "$q"
  grep -q "sum(r.cost_usd)" "$q"
  # every share is computed under the 20-Run guard: no ratio appears outside a
  # CASE WHEN ... >= 20 THEN
  run python3 - "$q" <<'PY'
import re, sys
sql = "\n".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
shares = re.findall(r"AS (\w*share\w*)", sql)
assert shares, "no share column"
for col in shares:
    expr = sql.split("AS " + col)[0].rsplit("CASE", 1)
    assert len(expr) == 2 and re.search(r"t\.runs >= 20 THEN", expr[1]), col
    assert "/" not in expr[0].rsplit(",", 1)[-1], col
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run bash "${REPO_ROOT}/scripts/otel-parquet.sh" render "$q"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "role: the shipper may write raw/source=factory/* and nothing new besides" {
  run python3 - "$FOUNDATION" <<'PY'
import sys, yaml
class L(yaml.SafeLoader): pass
L.add_multi_constructor("!", lambda l, s, n: l.construct_scalar(n) if isinstance(n, yaml.ScalarNode) else l.construct_sequence(n))
doc = yaml.load(open(sys.argv[1]), Loader=L)
st = doc["Resources"]["ShipperRole"]["Properties"]["Policies"][0]["PolicyDocument"]["Statement"]
puts = [s for s in st if s["Action"] == "s3:PutObject"]
res = []
for s in puts:
    r = s["Resource"]
    res += r if isinstance(r, list) else [r]
assert any(x.endswith("/raw/source=factory/*") for x in res), res
assert any(x.endswith("/raw/source=ci/*") for x in res), res
assert all(x.endswith(("/raw/source=ci/*", "/raw/source=factory/*")) for x in res), res
prefixes = [p for s in st if s.get("Condition") for p in s["Condition"]["StringLike"]["s3:prefix"]]
assert "raw/source=factory/*" not in prefixes, prefixes
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "ci: this suite runs in the otel job" {
  grep -q 'tests/otel_factory_results.bats' "${REPO_ROOT}/.github/workflows/lint.yml"
}
