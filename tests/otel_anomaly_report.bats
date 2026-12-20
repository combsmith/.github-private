#!/usr/bin/env bats
# Tests for the weekly OTel anomaly report (#2889, part of #2882, epic #2703):
# scripts/otel-anomaly-report.sh, scripts/otel/anomaly_report.py,
# .github/workflows/otel-anomaly-report.yml and the report role in
# otel/aws/foundation.yaml.
#
# Covers:
#   - the window: the 14 newest settled days (today-21 .. today-8) and the
#     week's Monday as the title date;
#   - dry-run (the default without credentials): no aws call, no report;
#   - the report, built from the committed fixtures in
#     tests/fixtures/otel-anomaly-report/ with ANOMALY_TODAY=2026-12-21:
#       the summary table (runs analysed, runs flagged per method, personas
#       skipped for low volume), the clusters (a run flagged by several
#       methods; runs sharing persona + metric + tool) with a hypothesis and
#       links, the change points with the version change beside them, the
#       triage checklist; unsettled and out-of-window runs left out;
#   - privacy: no private repository by name, PR or run link, and no account
#     ID, ARN, s3:// URI or bucket name in the report;
#   - a week with no flags is one line;
#   - live mode against an aws stub: the five queries in the report workgroup,
#     the MAD window widened to 21 days, a failed query reported as not run;
#   - publish: edits the week's existing issue, else creates one with the label;
#   - the workflow's shape and the report role's scope.
#
# No network: aws and gh are stubs. Needs python3; the Isolation Forest test
# path skips every persona (under 200 runs), so scikit-learn is not imported.
# Run:
#   scripts/test-local.sh tests/otel_anomaly_report.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/otel-anomaly-report.sh"
  PY="${REPO_ROOT}/scripts/otel/anomaly_report.py"
  FIX="${REPO_ROOT}/tests/fixtures/otel-anomaly-report"
  WORKFLOW="${REPO_ROOT}/.github/workflows/otel-anomaly-report.yml"
  FOUNDATION="${REPO_ROOT}/otel/aws/foundation.yaml"
  AWS_README="${REPO_ROOT}/otel/aws/README.md"
  ATHENA_README="${REPO_ROOT}/otel/athena/README.md"
  T="$BATS_TEST_TMPDIR"
  OUT="${T}/out"

  export ANOMALY_TODAY=2026-12-21
  export ATHENA_POLL_SECONDS=0
  export AWS_LOG="${T}/aws.log"
  export AWS_Q="${T}/queries"
  export GH_LOG="${T}/gh.log"
  mkdir -p "$AWS_Q" "${T}/bin"
  : > "$AWS_LOG"
  : > "$GH_LOG"
  unset ANOMALY_DRY_RUN ANOMALY_INPUT_DIR

  # aws stub. start-query-execution saves the SQL to $AWS_Q/<n>.sql and prints
  # q<n>; get-query-execution reports SUCCEEDED with an output location, or
  # FAILED when the SQL holds $AWS_FAIL_MATCH; s3 cp copies the fixture CSV the
  # query's SQL names (see csv_for below). Every call is logged on one line.
  cat > "${T}/bin/aws" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${AWS_LOG:?}"
sql="" id=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[$i]}" in
    --query-string) sql="${args[$((i + 1))]}" ;;
    --query-execution-id) id="${args[$((i + 1))]}" ;;
  esac
done
csv_for() {
  local q; q="$(cat "${AWS_Q}/${1}.sql")"
  case "$q" in
    *longest_same_tool_run*) echo tool-loops ;;
    *public_repositories*) echo cost-per-outcome ;;
    *too_few_runs*) echo run-outliers-mad ;;
    *outcome_runs*) echo persona-daily-series ;;
    *) echo run-features ;;
  esac
}
case "$1 $2" in
  "athena start-query-execution")
    n=$(( $(find "$AWS_Q" -name '*.sql' | wc -l) + 1 ))
    printf '%s' "$sql" > "${AWS_Q}/${n}.sql"
    echo "q${n}" ;;
  "athena get-query-execution")
    n="${id#q}"
    q="$(cat "${AWS_Q}/${n}.sql")"
    if [[ -n "${AWS_FAIL_MATCH:-}" && "$q" == *"$AWS_FAIL_MATCH"* ]]; then
      printf '{"QueryExecution":{"Status":{"State":"FAILED","StateChangeReason":"Access denied for arn:aws:iam::210987654321:role/otel-anomaly-report on s3://otel-agent-telemetry-210987654321-us-east-1/x"},"Statistics":{"DataScannedInBytes":0}}}\n'
    else
      printf '{"QueryExecution":{"Status":{"State":"SUCCEEDED"},"Statistics":{"DataScannedInBytes":2048},"ResultConfiguration":{"OutputLocation":"s3://otel-agent-telemetry-210987654321-us-east-1/athena-results/anomaly-report/"}}}\n'
    fi ;;
  "athena stop-query-execution") : ;;
  "s3 cp")
    src="$3" dst="$4"
    n="${src##*/q}"; n="${n%.csv}"
    cp "${AWS_FIXTURES:?}/$(csv_for "$n").csv" "$dst" ;;
  *) echo "unexpected aws call: $*" >&2; exit 1 ;;
esac
EOF
  chmod +x "${T}/bin/aws"

  # gh stub: `issue list` prints $GH_ISSUES (a JSON array); label lookups
  # succeed; every call is logged.
  cat > "${T}/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_LOG:?}"
case "$1 $2" in
  "issue list") cat "${GH_ISSUES:?}" ;;
  "issue create") echo "https://github.com/combsmith/.github-private/issues/99" ;;
  "issue edit") echo "https://github.com/combsmith/.github-private/issues/17" ;;
  "api repos/combsmith/.github-private/labels/otel-anomaly-report") echo '{"name":"otel-anomaly-report"}' ;;
  *) : ;;
esac
EOF
  chmod +x "${T}/bin/gh"
  export PATH="${T}/bin:${PATH}"
}

# build_fixture [input dir]: the offline build over the committed fixtures.
build_fixture() {
  ANOMALY_INPUT_DIR="${1:-$FIX}" run bash "$SCRIPT" build "$OUT"
}

# ---------------------------------------------------------------------------
# window
# ---------------------------------------------------------------------------

@test "window: the 14 newest settled days, titled by the week's Monday" {
  run bash "$SCRIPT" window
  [ "$status" -eq 0 ]
  [ "$output" = "2026-11-30 2026-12-13 2026-12-21" ]
  ANOMALY_TODAY=2026-12-24 run bash "$SCRIPT" window
  [ "$output" = "2026-12-03 2026-12-16 2026-12-21" ]
  ANOMALY_TODAY=2026-12-27 run bash "$SCRIPT" window
  [ "$output" = "2026-12-06 2026-12-19 2026-12-21" ]
}

@test "window: a malformed ANOMALY_TODAY exits 2" {
  ANOMALY_TODAY=2026-13-40 run bash "$SCRIPT" window
  [ "$status" -eq 2 ]
  ANOMALY_TODAY='2026-12-21; rm -rf /' run bash "$SCRIPT" window
  [ "$status" -eq 2 ]
}

# ---------------------------------------------------------------------------
# dry-run
# ---------------------------------------------------------------------------

@test "dry-run is the default: no aws call, no report, the plan printed" {
  run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY-RUN"* ]]
  [[ "$output" == *"2026-11-30 .. 2026-12-13"* ]]
  for q in run-features run-outliers-mad persona-daily-series tool-loops cost-per-outcome; do
    [[ "$output" == *"${q}.sql"* ]] || { echo "missing $q"; false; }
  done
  [ ! -s "$AWS_LOG" ]
  [ ! -e "${OUT}/report.md" ]
}

@test "dry-run: ANOMALY_DRY_RUN=true makes no aws call even with credentials in the environment" {
  ANOMALY_DRY_RUN=true AWS_ACCESS_KEY_ID=x run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ]
  [ ! -s "$AWS_LOG" ]
  [ ! -e "${OUT}/report.md" ]
}

# ---------------------------------------------------------------------------
# the report, from the fixtures
# ---------------------------------------------------------------------------

@test "report: built offline from an input directory, with the week's title" {
  build_fixture
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -s "${OUT}/report.md" ]
  [ "$(cat "${OUT}/title")" = "OTel anomaly report 2026-12-21" ]
  [ ! -s "$AWS_LOG" ]
  grep -q '^<!-- otel-anomaly-report week-of=2026-12-21 -->$' "${OUT}/report.md"
}

@test "report: the summary table counts runs analysed and runs flagged per method" {
  build_fixture
  r="${OUT}/report.md"
  # 11 runs in the fixture: 7006 is unsettled and 7008 is before the window
  grep -Eq '^\| Runs analysed .*\| 9 \|$' "$r"
  grep -Eq '^\| Runs flagged: MAD baselines .*\| 4 \|$' "$r"
  grep -Eq '^\| Runs flagged: Isolation Forest .*\| 2 \|$' "$r"
  grep -Eq '^\| Runs flagged: tool loops .*\| 4 \|$' "$r"
  grep -Eq '^\| Runs flagged: cost per outcome .*\| 1 \|$' "$r"
  grep -Eq '^\| Change points .*\| 2 \|$' "$r"
  grep -Eq '^\| Flagged runs in private repositories .*\| 2 \|$' "$r"
}

@test "report: personas skipped for low volume, per method" {
  build_fixture
  r="${OUT}/report.md"
  grep -Eq '^\| Personas skipped: MAD baselines .*\| docs-writer \(6 runs\) \|$' "$r"
  grep -Eq '^\| Personas skipped: Isolation Forest .*\| pr-review \(3 runs\) \|$' "$r"
  grep -Eq '^\| Personas skipped: change points .*\| docs-writer \|$' "$r"
}

@test "report: a run flagged by several methods clusters with a run sharing persona, metric and tool" {
  build_fixture
  r="${OUT}/report.md"
  # 7001 (MAD, Isolation Forest, tool loops, cost per outcome) and 7003 (tool
  # loops) share dev-lead + longest_failure_streak + Bash
  block="$(awk '/^### Cluster/{p=0} /^### Cluster .*Bash/{p=1} p' "$r")"
  [ -n "$block" ] || { cat "$r"; false; }
  [[ "$block" == *"https://github.com/combsmith/broodly/actions/runs/7001/attempts/1"* ]]
  [[ "$block" == *"https://github.com/combsmith/broodly/pull/41"* ]]
  [[ "$block" == *"https://github.com/combsmith/markets/actions/runs/7003/attempts/2"* ]]
  [[ "$block" == *"https://github.com/combsmith/markets/pull/7"* ]]
  [[ "$block" == *"MAD baselines"* && "$block" == *"tool loops"* && "$block" == *"cost per outcome"* ]]
  grep -A20 '^### Cluster .*Bash' "$r" | grep -q '^- Hypothesis: '
}

@test "report: a cluster with a private run gives that run only as a count" {
  build_fixture
  r="${OUT}/report.md"
  block="$(awk '/^### Cluster/{p=0} /^### Cluster .*cost_usd/{p=1} p' "$r")"
  [ -n "$block" ] || { cat "$r"; false; }
  [[ "$block" == *"https://github.com/combsmith/broodly/pull/42"* ]]
  [[ "$block" == *"1 run in a private repository"* ]]
  [[ "$block" == *"Hypothesis: "* ]]
  [[ "$block" == *"Claude Code 2.1.41"* ]]
}

@test "report: change points listed with the version change they line up with" {
  build_fixture
  r="${OUT}/report.md"
  grep -E '^\| dev-lead \| p50_cost_usd \| 2026-12-06 \| 0\.98 \| 2\.04 \|.*service_version 2\.1\.40 -> 2\.1\.40;2\.1\.41 on 2026-12-05' "$r"
  grep -Eq '^\| dev-lead \| p90_cost_usd \| 2026-12-06 \|' "$r"
}

@test "report: unsettled and out-of-window runs are left out" {
  build_fixture
  r="${OUT}/report.md"
  [ -s "$r" ]
  grep -q 'runs/7001' "$r"
  run ! grep -q 'runs/7006' "$r"
  run ! grep -q 'runs/7008' "$r"
  run ! grep -q 'pull/43' "$r"
}

@test "report: ends with a triage checklist and opens no cause issue" {
  build_fixture
  r="${OUT}/report.md"
  grep -q '^## Triage checklist' "$r"
  [ "$(grep -c '^- \[ \] ' "$r")" -ge 3 ]
  [ "$(tail -n 1 "$r" | cut -c1-6)" = "- [ ] " ]
  run ! grep -q 'issue create' "$GH_LOG"
}

@test "privacy: no private repository by name, PR or run link; no account ID, ARN, s3 URI or bucket" {
  build_fixture
  r="${OUT}/report.md"
  [ -s "$r" ]
  for bad in secret-app ghsa 'runs/7004' 'runs/7009' 'pull/9)' 'pull/3)' \
             210987654321 'arn:aws' 's3://' otel-agent-telemetry; do
    if grep -qF -- "$bad" "$r"; then
      echo "report contains '$bad':"; grep -nF -- "$bad" "$r"; false
    fi
  done
  # every repository link is to a repository on the public list
  public="$(sed -n '/^public_repositories AS/,/] AS names/p' "${REPO_ROOT}/otel/athena/queries/cost-per-outcome.sql" \
    | grep -Eo "'combsmith/[^']+'" | tr -d "'")"
  while IFS= read -r repo; do
    grep -qxF -- "$repo" <<< "$public" || { echo "link to non-public $repo"; false; }
  done < <(grep -Eo 'https://github\.com/[^/ )]+/[^/ )]+' "$r" | sed 's#https://github.com/##' | sort -u)
}

@test "privacy: the renderer scrubs an ARN, bucket or account ID wherever it comes from" {
  run python3 "$PY" scrub <<< 'x arn:aws:iam::210987654321:role/r s3://b/k otel-agent-telemetry-210987654321-us-east-1 id 210987654321 https://github.com/combsmith/broodly/actions/runs/210987654321/attempts/1'
  [ "$status" -eq 0 ]
  [[ "$output" != *"arn:aws"* && "$output" != *"s3://"* && "$output" != *"otel-agent-telemetry"* ]]
  [[ "$output" == *"id <id>"* ]]
  # a run link keeps its run ID
  [[ "$output" == *"/actions/runs/210987654321/attempts/1"* ]]
}

@test "no flags: the report body is one line" {
  mkdir -p "${T}/empty"
  for f in run-features run-outliers-mad tool-loops cost-per-outcome persona-daily-series; do
    head -n 1 "${FIX}/${f}.csv" > "${T}/empty/${f}.csv"
  done
  # settled runs that nothing flagged
  sed -n '12p' "${FIX}/run-features.csv" >> "${T}/empty/run-features.csv"
  build_fixture "${T}/empty"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  body="$(grep -v '^<!--' "${OUT}/report.md" | grep -v '^[[:space:]]*$')"
  [ "$(wc -l <<< "$body")" -eq 1 ]
  [[ "$body" == "No flags for 2026-11-30 .. 2026-12-13"* ]]
  [[ "$body" == *"1 settled run analysed"* ]]
}

@test "isolation forest: run from the windowed run features when no precomputed result is given" {
  mkdir -p "${T}/in"
  cp "${FIX}"/*.csv "${T}/in/"
  build_fixture "${T}/in"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Eq '^\| Personas skipped: Isolation Forest .*\| dev-lead \(7 runs\), pr-review \(2 runs\) \|$' "${OUT}/report.md"
  grep -Eq '^\| Runs flagged: Isolation Forest .*\| 0 \|$' "${OUT}/report.md"
  # the windowed CSV holds only settled runs in the window
  [ "$(($(wc -l < "${OUT}/run-features-window.csv") - 1))" -eq 9 ]
}

# ---------------------------------------------------------------------------
# live, against the aws stub
# ---------------------------------------------------------------------------

@test "live: runs the five queries in the report workgroup and builds the report" {
  export AWS_FIXTURES="$FIX"
  ANOMALY_DRY_RUN=false run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; cat "$AWS_LOG"; false; }
  [ "$(grep -c '^athena start-query-execution --work-group otel-report ' "$AWS_LOG")" -eq 5 ]
  run ! grep -q 'work-group otel ' "$AWS_LOG"
  # the MAD window is widened to cover the settled window, then filtered
  grep -l 'too_few_runs' "$AWS_Q"/*.sql | xargs grep -q 'SELECT 21 AS window_days'
  run ! grep -l 'SELECT 14 AS window_days' "$AWS_Q"/*.sql
  # results are fetched only from the report's own prefix
  grep '^s3 cp ' "$AWS_LOG" | grep -q 'athena-results/anomaly-report/'
  [ "$(grep -c '^s3 cp ' "$AWS_LOG")" -eq 5 ]
  [ -s "${OUT}/report.md" ]
  grep -Eq '^\| Runs analysed .*\| 9 \|$' "${OUT}/report.md"
}

@test "live: the step summary never shows the bucket, an ARN or the account ID" {
  export AWS_FIXTURES="$FIX" AWS_FAIL_MATCH=longest_same_tool_run
  ANOMALY_DRY_RUN=false run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"210987654321"* && "$output" != *"arn:aws"* && "$output" != *"otel-agent-telemetry"* ]]
  [[ "$output" == *"tool-loops"*"FAILED"* ]]
}

@test "live: a failed query is reported as not run, and the rest of the report stands" {
  export AWS_FIXTURES="$FIX" AWS_FAIL_MATCH=longest_same_tool_run
  ANOMALY_DRY_RUN=false run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ]
  r="${OUT}/report.md"
  grep -Eq '^\| Runs flagged: tool loops .*\| not run: ' "$r"
  grep -Eq '^\| Runs flagged: MAD baselines .*\| 4 \|$' "$r"
  run ! grep -q '210987654321' "$r"
  run ! grep -q 'arn:aws' "$r"
}

@test "live: no report when run-features fails" {
  export AWS_FIXTURES="$FIX" AWS_FAIL_MATCH="max_context"
  ANOMALY_DRY_RUN=false run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 1 ]
  [ ! -e "${OUT}/report.md" ]
}

# ---------------------------------------------------------------------------
# publish
# ---------------------------------------------------------------------------

@test "publish: edits the week's existing report instead of opening a second" {
  build_fixture
  export GH_ISSUES="${T}/issues.json"
  printf '[{"number":12,"title":"OTel anomaly report 2026-12-14"},{"number":17,"title":"OTel anomaly report 2026-12-21"}]' > "$GH_ISSUES"
  GITHUB_REPOSITORY=combsmith/.github-private run bash "$SCRIPT" publish "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q '^issue list .*--label otel-anomaly-report.*--state all' "$GH_LOG"
  grep -Eq '^issue edit 17 .*--body-file ' "$GH_LOG"
  run ! grep -q '^issue create' "$GH_LOG"
}

@test "publish: opens the week's report with the label when there is none" {
  build_fixture
  export GH_ISSUES="${T}/issues.json"
  printf '[{"number":12,"title":"OTel anomaly report 2026-12-14"}]' > "$GH_ISSUES"
  GITHUB_REPOSITORY=combsmith/.github-private run bash "$SCRIPT" publish "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q '^issue create .*--title OTel anomaly report 2026-12-21 .*--label otel-anomaly-report' "$GH_LOG"
  run ! grep -q '^issue edit' "$GH_LOG"
}

@test "publish: refuses without a built report" {
  GITHUB_REPOSITORY=combsmith/.github-private run bash "$SCRIPT" publish "${T}/nothing"
  [ "$status" -eq 2 ]
  [ ! -s "$GH_LOG" ]
}

# ---------------------------------------------------------------------------
# workflow
# ---------------------------------------------------------------------------

@test "workflow: weekly off-peak schedule, dispatch with dry_run, permissions {} at the top" {
  run python3 - "$WORKFLOW" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
on = wf.get("on", wf.get(True))
assert "workflow_dispatch" in on and on["workflow_dispatch"]["inputs"]["dry_run"]["type"] == "boolean"
crons = [c["cron"] for c in on["schedule"]]
assert len(crons) == 1, crons
minute, hour, dom, mon, dow = crons[0].split()
assert minute.isdigit() and int(minute) not in (0, 15, 30, 45), crons
assert (dom, mon) == ("*", "*") and dow.isdigit(), crons  # once a week
assert wf["permissions"] == {}, wf["permissions"]
jobs = wf["jobs"]
a, p = jobs["analyse"], jobs["publish"]
assert a["environment"] == "otel-anomaly-report"
assert a["permissions"] == {"contents": "read", "id-token": "write"}, a["permissions"]
assert p["permissions"] == {"contents": "read", "issues": "write"}, p["permissions"]
assert "environment" not in p
assert p["needs"] == "analyse"
assert "publish" in p["if"]
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "workflow: pinned actions, role ARN as a secret by name, inputs only via env" {
  grep -Eq 'uses: aws-actions/configure-aws-credentials@[0-9a-f]{40}( |$)' "$WORKFLOW"
  grep -q 'role-to-assume: ${{ secrets.OTEL_ANOMALY_REPORT_ROLE_ARN }}' "$WORKFLOW"
  grep -q 'mask-aws-account-id: true' "$WORKFLOW"
  run ! grep -Eq 'vars\.OTEL_ANOMALY_REPORT_ROLE_ARN|arn:aws:|[0-9]{12}|OTEL_S3_BUCKET' "$WORKFLOW"
  run ! grep -Eq '^\s*run:.*inputs\.' "$WORKFLOW"
  run ! grep -Eq 'uses: [^ ]+@(v[0-9]+|main|master)\s*$' "$WORKFLOW"
  grep -q 'bash scripts/otel-anomaly-report.sh build' "$WORKFLOW"
  grep -q 'bash scripts/otel-anomaly-report.sh publish' "$WORKFLOW"
  grep -q 'requirements/ci/otel-anomaly.txt' "$WORKFLOW"
}

# ---------------------------------------------------------------------------
# foundation: the read-only report role
# ---------------------------------------------------------------------------

@test "foundation: the report role trusts its own Environment and the report workgroup keeps its results apart" {
  role='.Resources.AnomalyReportRole.Properties'
  [ "$(yq "${role}.RoleName" "$FOUNDATION")" = "otel-anomaly-report" ]
  sub="$(yq "${role}.AssumeRolePolicyDocument.Statement[0].Condition.StringEquals.\"token.actions.githubusercontent.com:sub\"" "$FOUNDATION")"
  [[ "$sub" == *'${AnomalyReportEnvironment}'* ]]
  [ "$(yq '.Parameters.AnomalyReportEnvironment.Default' "$FOUNDATION")" = "otel-anomaly-report" ]
  yq "${role}.PermissionsBoundary" "$FOUNDATION" | grep -q 'desk-otel-boundary'
  wg='.Resources.AnomalyReportWorkGroup.Properties'
  [ "$(yq "${wg}.Name" "$FOUNDATION")" = "otel-report" ]
  [ "$(yq "${wg}.WorkGroupConfiguration.EnforceWorkGroupConfiguration" "$FOUNDATION")" = "true" ]
  yq "${wg}.WorkGroupConfiguration.ResultConfiguration.OutputLocation" "$FOUNDATION" | grep -q 'athena-results/anomaly-report/'
  cap="$(yq "${wg}.WorkGroupConfiguration.BytesScannedCutoffPerQuery" "$FOUNDATION")"
  [[ "$cap" =~ ^[0-9]+$ ]]
  yq '.Outputs.AnomalyReportRoleArn.Value' "$FOUNDATION" | grep -q 'AnomalyReportRole'
}

@test "foundation: the report role is read-only except for its own query results" {
  run python3 - "$FOUNDATION" <<'PY'
import json, subprocess, sys
doc = json.loads(subprocess.check_output(["yq", "-o=json",
    ".Resources.AnomalyReportRole.Properties.Policies", sys.argv[1]]))
stmts = [s for p in doc for s in p["PolicyDocument"]["Statement"]]
def lst(v): return v if isinstance(v, list) else [v]
allowed_glue = {"glue:GetDatabase", "glue:GetTable", "glue:GetTables", "glue:GetPartition",
                "glue:GetPartitions", "glue:BatchGetPartition"}
for s in stmts:
    assert s["Effect"] == "Allow"
    acts = lst(s["Action"])
    res = [json.dumps(r) for r in lst(s["Resource"])]
    assert not any("*" in a for a in acts), (s["Sid"], acts)
    for a in acts:
        assert a.split(":")[0] in ("athena", "glue", "s3"), a
        if a.startswith("glue:"):
            assert a in allowed_glue, a
        if a in ("s3:PutObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"):
            assert all("/athena-results/anomaly-report/" in r for r in res), (s["Sid"], res)
        assert a not in ("s3:DeleteObject", "athena:CreateNamedQuery", "athena:DeleteNamedQuery"), a
        if a.startswith("athena:"):
            assert all("AnomalyReportWorkGroup" in r for r in res), (s["Sid"], res)
    for r in res:
        assert "/raw/" not in r and "/state/" not in r, (s["Sid"], r)
    if "s3:GetObject" in acts:
        assert all("/parquet/" in r or "/athena-results/anomaly-report/" in r for r in res), (s["Sid"], res)
    if "glue:GetTable" in acts:
        assert any("GlueDatabase" in r for r in res), res
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

# ---------------------------------------------------------------------------
# docs and CI wiring
# ---------------------------------------------------------------------------

@test "docs: the role, its secret and the maintainer steps are documented; the report is described" {
  grep -q 'otel-anomaly-report' "$AWS_README"
  grep -q 'OTEL_ANOMALY_REPORT_ROLE_ARN' "$AWS_README"
  grep -q 'AnomalyReportRoleArn' "$AWS_README"
  grep -q 'environments/otel-anomaly-report/deployment-branch-policies' "$AWS_README"
  grep -q '^## Weekly anomaly report' "$ATHENA_README"
  grep -q 'otel-anomaly-report.yml' "${REPO_ROOT}/docs/agentic-interaction-model.md"
  grep -q 'otel-anomaly-report.yml' "${REPO_ROOT}/docs/repo-standards/workflow-files.md"
}

@test "ci: the OTel job runs this suite" {
  grep -q 'tests/otel_anomaly_report.bats' "${REPO_ROOT}/.github/workflows/lint.yml"
}

@test "report: one attempt both failed and held is not two failed-or-held attempts" {
  mkdir -p "${T}/cpo"
  cp "${FIX}"/*.csv "${FIX}"/*.tsv "${T}/cpo/"
  # broodly pr 41: one attempt, failed and held at once
  sed -i 's|^\("work_item_no_success","","combsmith/broodly","pr","41","1"\),"2","0","0","2"|\1,"1","0","1","1"|' "${T}/cpo/cost-per-outcome.csv"
  build_fixture "${T}/cpo"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run python3 - "${OUT}/report.md" <<'PY'
import re, sys
t = open(sys.argv[1]).read()
sys.exit(0 if re.search(r"cost per outcome.*\| 0 \|", t) else 1)
PY
  [ "$status" -eq 0 ]
}

@test "report: a loop measure below its persona's p99 is not a flag; a NULL p99 is the floor only (#2914)" {
  mkdir -p "${T}/p99"
  cp "${FIX}"/*.csv "${FIX}"/*.tsv "${T}/p99/"
  python3 - "${T}/p99/tool-loops.csv" <<'PY'
import csv, sys
p = sys.argv[1]
rows = list(csv.DictReader(open(p)))
cols = list(rows[0].keys())
for m in ("longest_same_tool_run", "longest_failure_streak", "retries_after_failure"):
    cols.insert(cols.index(m) + 1, m + "_p99")
cols.append("persona_sessions")
for r in rows:
    r["longest_same_tool_run_p99"] = r["retries_after_failure_p99"] = ""
    r["persona_sessions"] = "40"
    # dev-lead: a failure streak of 4 and 5 is normal (p99 6); 7001 and 7003 drop out
    r["longest_failure_streak_p99"] = "6" if r["persona"] == "dev-lead" else ""
with open(p, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=cols, quoting=csv.QUOTE_ALL); w.writeheader(); w.writerows(rows)
PY
  build_fixture "${T}/p99"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  r="${OUT}/report.md"
  # 4 with the floors alone; 7009 and 7010 (same-tool run, NULL p99) remain
  grep -Eq '^\| Runs flagged: tool loops .*\| 2 \|$' "$r" || { cat "$r"; false; }
}

@test "report: private work-item aggregates are not counted" {
  build_fixture
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q "Private work items" "${OUT}/report.md"
}

@test "report: an over-long body is trimmed to the limit, checklist kept" {
  mkdir -p "${T}/big"
  cp "${FIX}"/*.csv "${FIX}"/*.tsv "${T}/big/"
  python3 - "${T}/big/run-features.csv" "${T}/big/tool-loops.csv" <<'PY'
import csv, sys
rf, tl = sys.argv[1], sys.argv[2]
rows = list(csv.DictReader(open(rf)))
tmpl = next(r for r in rows if r["unsettled"] == "false" and r["repository"] == "combsmith/broodly")
loops = list(csv.DictReader(open(tl)))
lt = loops[0]
newrows, newloops = [], []
for i in range(1500):
    r = dict(tmpl); r["run_id"] = str(900000 + i); r["run_attempt"] = "1"
    r["persona"] = "persona-%d" % (i // 2)
    newrows.append(r)
    l = dict(lt)
    for k in ("repository", "run_id", "run_attempt"):
        l[k] = r[k]
    l["raw_source"] = "ci"; l["longest_same_tool_run"] = "50"
    l["loop_tool_names"] = "Tool%d" % (i // 2)
    newloops.append(l)
with open(rf, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=list(rows[0].keys()), quoting=csv.QUOTE_ALL); w.writeheader(); w.writerows(rows + newrows)
with open(tl, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=list(loops[0].keys()), quoting=csv.QUOTE_ALL); w.writeheader(); w.writerows(loops + newloops)
PY
  build_fixture "${T}/big"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(wc -m < "${OUT}/report.md")" -le 60000 ]
  grep -q "left out for length" "${OUT}/report.md"
  grep -q "## Triage checklist" "${OUT}/report.md"
}

@test "build: an input directory equal to the build directory is refused, files kept" {
  mkdir -p "${T}/same"
  cp "${FIX}"/*.csv "${T}/same/"
  ANOMALY_INPUT_DIR="${T}/same" run bash "$SCRIPT" build "${T}/same"
  [ "$status" -eq 2 ]
  [ -s "${T}/same/run-features.csv" ]
}
