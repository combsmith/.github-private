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
#   - live mode against an aws stub: the six queries in the report workgroup,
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
  export AWS_S3="${T}/s3"
  mkdir -p "$AWS_Q" "${T}/bin" "$AWS_S3"
  : > "$AWS_LOG"
  : > "$GH_LOG"
  unset ANOMALY_DRY_RUN ANOMALY_INPUT_DIR
  # publish: CI sets GITHUB_EVENT_NAME=pull_request, which forces the
  # investigation issues' dry run (#2910; tests/otel_anomaly_issues.bats).
  unset GITHUB_EVENT_NAME ANOMALY_ISSUES_DRY_RUN DEV_LEAD_TOKEN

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
    *turn1_write_usd*) echo cache-efficiency ;;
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
    if [[ "$dst" == s3://* ]]; then
      # an upload (#2907): into the fake bucket store $AWS_S3, or fail
      [[ -z "${AWS_PUT_FAIL:-}" ]] || exit 1
      key="${dst#s3://}"
      mkdir -p "${AWS_S3:?}/${key%/*}"
      cp "$src" "${AWS_S3}/${key}"
    else
      n="${src##*/q}"; n="${n%.csv}"
      cp "${AWS_FIXTURES:?}/$(csv_for "$n").csv" "$dst"
    fi ;;
  "s3 rm")
    # s3 rm s3://<prefix>/ --recursive [--exclude <name>]: delete every object
    # under the prefix in the fake store but the excluded one
    target="${3#s3://}" exclude=""
    for ((i = 3; i < ${#args[@]}; i++)); do
      [[ "${args[$i]}" == --exclude ]] && exclude="${args[$((i + 1))]}"
    done
    if [[ -d "${AWS_S3:?}/${target}" ]]; then
      find "${AWS_S3}/${target}" -type f ! -name "${exclude:-/}" -delete
    fi ;;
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
  for q in run-features run-outliers-mad persona-daily-series tool-loops cost-per-outcome cache-efficiency; do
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

@test "report: a MAD flag under the z threshold (5.0, as the SQL default) is not counted (#2935)" {
  # the fixture's 7003 flag is at z 4.20, from a saved query still on 3.5
  grep -Fq '"7003","2","7","2026-12-04 09:00:00.000","duration_min","duration_min","6.0","1.00","0.40","4.20"' \
    "${FIX}/run-outliers-mad.csv"
  build_fixture
  r="${OUT}/report.md"
  grep -Eq '^\| Runs flagged: MAD baselines .*\| 4 \|$' "$r"
  # the report's threshold is the query's params default
  run python3 - "$PY" "${REPO_ROOT}/otel/athena/queries/run-outliers-mad.sql" <<'PY'
import re, sys
py, sql = open(sys.argv[1]).read(), open(sys.argv[2]).read()
a = re.search(r"^MAD_Z_THRESHOLD = ([0-9.]+)$", py, re.M).group(1)
b = re.search(r"([0-9.]+) AS z_threshold\b", sql).group(1)
assert float(a) == float(b) == 5.0, (a, b)
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "report: personas skipped for low volume, per method" {
  build_fixture
  r="${OUT}/report.md"
  # a MAD group is a persona and run kind (#2935); only persona baselines are listed
  grep -Eq '^\| Personas skipped: MAD baselines .*\| docs-writer \(issue, 6 runs\) \|$' "$r"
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
  for f in run-features run-outliers-mad tool-loops cost-per-outcome persona-daily-series cache-efficiency; do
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

@test "live: runs the six queries in the report workgroup and builds the report" {
  export AWS_FIXTURES="$FIX"
  ANOMALY_DRY_RUN=false run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; cat "$AWS_LOG"; false; }
  [ "$(grep -c '^athena start-query-execution --work-group otel-report ' "$AWS_LOG")" -eq 6 ]
  run ! grep -q 'work-group otel ' "$AWS_LOG"
  # the MAD window is widened to cover the settled window, then filtered
  grep -l 'too_few_runs' "$AWS_Q"/*.sql | xargs grep -q 'SELECT 21 AS window_days'
  run ! grep -l 'SELECT 14 AS window_days' "$AWS_Q"/*.sql
  # results are fetched only from the report's own prefix
  grep '^s3 cp s3://' "$AWS_LOG" | grep -q 'athena-results/anomaly-report/'
  [ "$(grep -c '^s3 cp s3://' "$AWS_LOG")" -eq 6 ]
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
# actions: read to see the dev-lead runs the investigation issues start (#2910)
assert p["permissions"] == {"contents": "read", "issues": "write", "pull-requests": "read", "actions": "read"}, p["permissions"]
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

@test "foundation: the report role is read-only except for its own query results and the results table" {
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
        # writes: its own query results, and the results table's prefix (#2907)
        if a in ("s3:PutObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"):
            assert all("/athena-results/anomaly-report/" in r or "/parquet/anomaly_results/" in r
                       for r in res), (s["Sid"], res)
        if a == "s3:DeleteObject":
            assert all("/parquet/anomaly_results/" in r for r in res), (s["Sid"], res)
        assert a not in ("athena:CreateNamedQuery", "athena:DeleteNamedQuery"), a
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

# ---------------------------------------------------------------------------
# the stored results: otel_agent.anomaly_results (#2907)
# ---------------------------------------------------------------------------

# results_csv: the CSV a fixture build leaves for the results table.
results_csv() { printf '%s' "${OUT}/anomaly-results.csv"; }

@test "results: the build writes one row per change point, flagged run, and insufficient or skipped entry" {
  build_fixture
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  f="$(results_csv)"
  [ -s "$f" ]
  head -n 1 "$f" | grep -qx 'method,result,persona,metric,change_date,level_before,level_after,nearby_change,repository,workflow,run_id,run_attempt,rank,score,est_cost_usd,top_features,note,window_start,window_end'
  # the two change points dated in the window, with the version change beside them
  [ "$(grep -c '^changepoint,change,' "$f")" -eq 2 ]
  grep -q '^changepoint,change,dev-lead,p50_cost_usd,2026-12-06,0.98,2.04,service_version 2.1.40 -> 2.1.40;2.1.41 on 2026-12-05;' "$f"
  # "no change" series are not results
  run ! grep -q 'no change' "$f"
  # one row per insufficient-data series, the reason in note
  [ "$(grep -c '^changepoint,insufficient data,docs-writer,' "$f")" -eq 5 ]
  grep -q '^changepoint,insufficient data,docs-writer,p50_cost_usd,.*,2026-12-01..2026-12-03: 3 days\\, fewer than 14,2026-11-30,2026-12-13$' "$f"
  # the Isolation Forest: flagged window runs with their three features, and the skipped persona
  grep -Eq '^isolation_forest,flagged,dev-lead,,,,,,combsmith/broodly,Dev Lead,7001,1,1,0.712,4.20,tool_failures z=\+6.1; cost_usd z=\+3.0; model_turns z=\+2.2,,2026-11-30,2026-12-13$' "$f"
  grep -q '^isolation_forest,skipped,pr-review,.*,3 runs,2026-11-30,2026-12-13$' "$f"
  # every row has the same number of fields as the header (escaped commas do not split)
  run python3 - "$f" <<'PY'
import re, sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
n = len(lines[0].split(","))
for l in lines[1:]:
    assert len(re.split(r"(?<!\\),", l)) == n, l
print("ok")
PY
  [ "$output" = "ok" ]
}

@test "results: a flagged run outside the window is not stored" {
  mkdir -p "${T}/in"
  cp "${FIX}"/* "${T}/in/"
  sed -i '2a 1\t0.900\tcombsmith/broodly\tDev Lead\t999999\t1\t9.99\tcost_usd z=+9.0; tool_calls z=+1.0; model_turns z=+0.5' "${T}/in/iforest.tsv"
  build_fixture "${T}/in"
  [ "$status" -eq 0 ]
  run ! grep -q ',999999,' "$(results_csv)"
}

@test "results: an offline build makes no aws call and stores nothing" {
  build_fixture
  [ "$status" -eq 0 ]
  [ ! -s "$AWS_LOG" ]
  [ -z "$(find "$AWS_S3" -type f)" ]
}

@test "results writer: live, the week's CSV replaces the run_date partition instead of appending" {
  export AWS_FIXTURES="$FIX"
  part="${AWS_S3}/otel-agent-telemetry-210987654321-us-east-1/parquet/anomaly_results/run_date=2026-12-21"
  # an earlier run's objects in the same partition, and another day's partition
  mkdir -p "$part" "${part%=*}=2026-12-14"
  echo stale > "${part}/anomaly_results.csv"
  echo stale > "${part}/part-00000.csv"
  echo keep > "${part%=*}=2026-12-14/anomaly_results.csv"
  ANOMALY_DRY_RUN=false run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; cat "$AWS_LOG"; false; }
  # one object, the new one; the other day untouched
  [ "$(find "$part" -type f | wc -l)" -eq 1 ]
  cmp -s "${part}/anomaly_results.csv" "$(results_csv)"
  [ "$(cat "${part%=*}=2026-12-14/anomaly_results.csv")" = keep ]
  # the upload comes first, to a fixed key, then everything else in that partition is removed
  grep -n '^s3 ' "$AWS_LOG" | grep -v '^[0-9]*:s3 cp s3://' > "${T}/writes"
  grep -q "^[0-9]*:s3 cp .*anomaly-results.csv s3://otel-agent-telemetry-210987654321-us-east-1/parquet/anomaly_results/run_date=2026-12-21/anomaly_results.csv" "${T}/writes"
  grep -q '^[0-9]*:s3 rm s3://otel-agent-telemetry-210987654321-us-east-1/parquet/anomaly_results/run_date=2026-12-21/ --recursive --exclude anomaly_results.csv' "${T}/writes"
  [ "$(head -n 1 "${T}/writes" | cut -d: -f2 | cut -c1-5)" = "s3 cp" ]
  # every write is under the one prefix
  run ! grep -v 'parquet/anomaly_results/run_date=2026-12-21/' "${T}/writes"
  # a rerun for the same run_date replaces again: still one object, never two
  ANOMALY_DRY_RUN=false run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ]
  [ "$(find "$part" -type f | wc -l)" -eq 1 ]
  [ "$(grep -c '^changepoint,change,' "${part}/anomaly_results.csv")" -eq 2 ]
  # the summary says so, without the bucket
  [[ "$output" == *"anomaly_results: wrote run_date=2026-12-21"* ]]
  [[ "$output" != *"otel-agent-telemetry"* && "$output" != *"210987654321"* ]]
}

@test "results writer: a failed upload deletes nothing and the report still stands" {
  export AWS_FIXTURES="$FIX" AWS_PUT_FAIL=1
  part="${AWS_S3}/otel-agent-telemetry-210987654321-us-east-1/parquet/anomaly_results/run_date=2026-12-21"
  mkdir -p "$part"
  echo earlier > "${part}/anomaly_results.csv"
  ANOMALY_DRY_RUN=false run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ]
  [ -s "${OUT}/report.md" ]
  [ "$(cat "${part}/anomaly_results.csv")" = earlier ]
  run ! grep -q '^s3 rm ' "$AWS_LOG"
}

@test "results writer: not stored when an analysis did not run, so a good partition is kept" {
  export AWS_FIXTURES="$FIX" AWS_FAIL_MATCH=outcome_runs
  ANOMALY_DRY_RUN=false run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"anomaly_results: not stored"* ]]
  run ! grep -Eq '^s3 (rm|cp [^s])' "$AWS_LOG"
}

@test "results DDL: otel_agent.anomaly_results, partitioned by run_date under parquet/anomaly_results/" {
  ddl="${REPO_ROOT}/otel/athena/ddl/60-anomaly_results.sql"
  [ -f "$ddl" ]
  grep -q '^CREATE EXTERNAL TABLE IF NOT EXISTS otel_agent.anomaly_results (' "$ddl"
  grep -q '^PARTITIONED BY (run_date string)$' "$ddl"
  grep -q "^LOCATION 's3://\${OTEL_S3_BUCKET}/parquet/anomaly_results/'$" "$ddl"
  grep -q "'storage.location.template' = 's3://\${OTEL_S3_BUCKET}/parquet/anomaly_results/run_date=\${run_date}/'" "$ddl"
  grep -q "'projection.run_date.type' = 'date'" "$ddl"
  grep -q "'skip.header.line.count' = '1'" "$ddl"
  grep -q "'serialization.null.format' = ''" "$ddl"
  grep -q "FIELDS TERMINATED BY ',' ESCAPED BY" "$ddl"
  # the columns, in the order the writer emits them
  cols="$(sed -n '/^CREATE EXTERNAL TABLE/,/^)/p' "$ddl" | sed -n 's/^  \([a-z_]*\) [a-z]*,\{0,1\}$/\1/p' | paste -sd, -)"
  [ "$cols" = "$(build_fixture >/dev/null; head -n 1 "$(results_csv)")" ] || { echo "$cols"; false; }
  # the score and levels are numbers, the run identity typed like the other tables
  grep -Eq '^  score double,$' "$ddl"
  grep -Eq '^  level_before double,$' "$ddl"
  grep -Eq '^  run_id bigint,$' "$ddl"
  # it renders with the bucket filled in, and the template is untouched
  OTEL_S3_BUCKET=example-bucket run bash "${REPO_ROOT}/scripts/otel-parquet.sh" render "$ddl"
  [ "$status" -eq 0 ]
  [[ "$output" == *"s3://example-bucket/parquet/anomaly_results/run_date=\${run_date}/"* ]]
}

@test "results foundation: the report role's only new grant is write and delete on parquet/anomaly_results/*" {
  run python3 - "$FOUNDATION" <<'PY'
import json, subprocess, sys
doc = json.loads(subprocess.check_output(["yq", "-o=json",
    ".Resources.AnomalyReportRole.Properties.Policies", sys.argv[1]]))
stmts = [s for p in doc for s in p["PolicyDocument"]["Statement"]]
def lst(v): return v if isinstance(v, list) else [v]
writes = {"s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"}
w = [s for s in stmts if s["Sid"] == "WriteAnomalyResults"]
assert len(w) == 1, [s["Sid"] for s in stmts]
assert set(lst(w[0]["Action"])) == {"s3:PutObject", "s3:DeleteObject"}, w[0]["Action"]
# yq renders the !Sub tag's argument as a plain string
assert lst(w[0]["Resource"]) == ["${TelemetryBucket.Arn}/parquet/anomaly_results/*"], w[0]["Resource"]
# no other statement writes outside the role's own query results
for s in stmts:
    if s["Sid"] == "WriteAnomalyResults":
        continue
    if writes & set(lst(s["Action"])):
        assert all("/athena-results/anomaly-report/*" in json.dumps(r) for r in lst(s["Resource"])), s["Sid"]
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # the Grafana workspace role already reads parquet/*: unchanged
  yq '.Resources' "${REPO_ROOT}/otel/aws/grafana.yaml" | grep -q 'parquet/\*'
  run ! grep -q 'anomaly_results' "${REPO_ROOT}/otel/aws/grafana.yaml"
}

@test "results dashboard: two panels read the table through otel/grafana/sql and prune on run_date" {
  dash="${REPO_ROOT}/otel/grafana/dashboards/anomalies.json"
  for f in anomaly-changepoints anomaly-iforest-runs; do
    sql="${REPO_ROOT}/otel/grafana/sql/${f}.sql"
    [ -f "$sql" ]
    grep -q 'otel_agent.anomaly_results' "$sql"
    grep -q "run_date BETWEEN \$__rawTimeFrom('yyyy-MM-dd') AND \$__rawTimeTo('yyyy-MM-dd')" "$sql"
    grep -q "\"sqlFile\": \"otel/grafana/sql/${f}.sql\"" "$dash"
  done
  grep -q 'nearby_change' "${REPO_ROOT}/otel/grafana/sql/anomaly-changepoints.sql"
  grep -q 'top_features' "${REPO_ROOT}/otel/grafana/sql/anomaly-iforest-runs.sql"
  grep -q 'session_id' "${REPO_ROOT}/otel/grafana/sql/anomaly-iforest-runs.sql"
  run python3 - "$dash" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
# the time picker is shown: it selects the stored runs by run_date
assert d["timepicker"].get("hidden") is not True
p = {t["sqlFile"]: panel for panel in d["panels"] for t in panel["targets"]}
iforest = p["otel/grafana/sql/anomaly-iforest-runs.sql"]
links = [l["url"] for o in iforest["fieldConfig"]["overrides"] for q in o["properties"]
         if q["id"] == "links" for l in q["value"]]
assert links and all(u.startswith("/d/otel-session?var-session=${__data.fields.session_id}") for u in links), links
cp = p["otel/grafana/sql/anomaly-changepoints.sql"]
assert "change" in cp["title"].lower() and "Isolation Forest" in iforest["title"]
for panel in (cp, iforest):
    assert "${persona:regex}" in json.dumps(panel["transformations"]), panel["title"]
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "results: no account ID, bucket name or ARN in the new files" {
  run grep -En '[0-9]{12}|arn:aws|otel-agent-telemetry-|amazonaws\.com' \
    "${REPO_ROOT}/otel/athena/ddl/60-anomaly_results.sql" \
    "${REPO_ROOT}/otel/grafana/sql/anomaly-changepoints.sql" \
    "${REPO_ROOT}/otel/grafana/sql/anomaly-iforest-runs.sql" \
    "${REPO_ROOT}/otel/grafana/dashboards/anomalies.json"
  [ "$status" -eq 1 ]
  run grep -En '[0-9]{12}|arn:aws:[a-z0-9-]*:[a-z0-9-]*:[0-9]|otel-agent-telemetry-[a-z0-9]' "$SCRIPT" "$PY" "$FOUNDATION"
  [ "$status" -eq 1 ]
}

@test "results docs: the table and the role change are documented" {
  grep -q 'anomaly_results' "$ATHENA_README"
  grep -q 'parquet/anomaly_results/' "$AWS_README"
  grep -q 'WriteAnomalyResults' "$AWS_README"
  grep -q 'anomaly-iforest-runs' "${REPO_ROOT}/otel/grafana/README.md"
}

# ---------------------------------------------------------------------------
# churn (#3037)
# ---------------------------------------------------------------------------

# churn_input <n public runs> <n private runs>: the fixtures in ${T}/churn, plus
# settled runs on combsmith/markets PR #500 and on a private PR #9. One in four
# made an edit, one in two took 2 turns.
churn_input() {
  mkdir -p "${T}/churn"
  cp "${FIX}"/*.csv "${FIX}"/*.tsv "${T}/churn/"
  python3 - "${T}/churn/run-features.csv" "$1" "$2" <<'PY'
import csv, sys
path, pub, priv = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
rows = list(csv.DictReader(open(path, newline="")))
fields = list(rows[0].keys()) + ["edit_calls"]
for r in rows:
    r["edit_calls"] = "1"
for repo, pr, n, base in (("combsmith/markets", "500", pub, 80000), ("combsmith/secret-app", "9", priv, 81000)):
    for i in range(n):
        r = dict(rows[0])
        r.update(repository=repo, pr_number=pr, issue_number="", run_id=str(base + i), run_attempt="1",
                 cost_usd="0.25", unsettled="false", first_event_ts="2026-12-05 09:00:00.000",
                 model_turns="2" if i % 2 == 0 else "3", edit_calls="1" if i % 4 == 0 else "0")
        rows.append(r)
with open(path, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=fields, quoting=csv.QUOTE_ALL, lineterminator="\n")
    w.writeheader(); w.writerows(rows)
PY
}

@test "report: the Churn section ranks work items by runs, private ones as counts (#3037)" {
  churn_input 8 12
  build_fixture "${T}/churn"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  r="${OUT}/report.md"
  section="$(awk '/^## /{p=0} /^## Churn/{p=1} p' "$r")"
  [ -n "$section" ] || { cat "$r"; false; }
  first="$(grep '^| \[' <<< "$section" | head -n 1)"
  [ "$first" = "| [combsmith/markets PR #500](https://github.com/combsmith/markets/pull/500) | 8 | \$2.00 | 75% | 50% |" ] || { echo "$section"; false; }
  # the fixture's private PR #9 run joins the 12
  [[ "$section" == *"Plus 1 work item in private repositories (13 runs), not named."* ]] || { echo "$section"; false; }
  [[ "$section" == *"list-price estimate"* ]]
  run ! grep -q 'secret-app' "$r"
  # the checklist still ends the report
  [ "$(tail -n 1 "$r" | cut -c1-6)" = "- [ ] " ]
}

@test "report: the Churn section lists at most 10 work items (#3037)" {
  churn_input 2 0
  python3 - "${T}/churn/run-features.csv" <<'PY'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1], newline="")))
for i in range(24):
    r = dict(rows[-1]); r.update(run_id=str(90000 + i), pr_number=str(600 + i // 2)); rows.append(r)
with open(sys.argv[1], "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=list(rows[0]), quoting=csv.QUOTE_ALL); w.writeheader(); w.writerows(rows)
PY
  build_fixture "${T}/churn"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  section="$(awk '/^## /{p=0} /^## Churn/{p=1} p' "${OUT}/report.md")"
  [ "$(grep -c '^| \[' <<< "$section")" -eq 10 ]
  [[ "$section" == *"and 3 more work items with 2 or more runs."* ]] || { echo "$section"; false; }
}

@test "report: with no other flag, churn is still reported (#3037)" {
  churn_input 8 0
  rm "${T}/churn/iforest.tsv"
  for f in run-outliers-mad tool-loops cost-per-outcome persona-daily-series; do
    head -n 1 "${FIX}/${f}.csv" > "${T}/churn/${f}.csv"
  done
  build_fixture "${T}/churn"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q '^No flags for 2026-11-30 .. 2026-12-13' "${OUT}/report.md"
  grep -q '^## Churn' "${OUT}/report.md"
  grep -q 'pull/500) | 8 |' "${OUT}/report.md"
}

# ---------------------------------------------------------------------------
# prompt cache (#3040)
# ---------------------------------------------------------------------------

cache_section() { awk '/^## /{p=0} /^## Prompt cache/{p=1} p' "${OUT}/report.md"; }

@test "report: the Prompt cache section gives each persona and model its measures (#3040)" {
  build_fixture
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  s="$(cache_section)"
  [ -n "$s" ] || { cat "${OUT}/report.md"; false; }
  # largest spend first; no split reported is n/a, not 0%
  [ "$(grep '^| dev-lead ' <<< "$s" | head -n 1)" = "| dev-lead | claude-opus-5-6 | 290 | 97.1% | 60.1% | 16,400 | 90 | n/a |" ] || { echo "$s"; false; }
  grep -Fxq '| pr-review | claude-sonnet-5-6 | 40 | 91.0% | 40.0% | 12,000 | 2 | 75% / 25% |' <<< "$s" || { echo "$s"; false; }
  [[ "$s" == *"list-price estimate"* ]]
}

@test "report: a persona and model under 20 runs shows its counts only (#3040, #2882 rule)" {
  build_fixture
  s="$(cache_section)"
  grep -Fxq '| dev-lead | claude-haiku-4-5 | 12 | - | - | - | 4 | - |' <<< "$s" || { echo "$s"; false; }
  grep -Fxq '| docs-writer | claude-sonnet-5-6 | 6 | - | - | - | 0 | - |' <<< "$s"
}

@test "report: one TTL recommendation line per persona, beside the configured TTL (#3040)" {
  build_fixture
  s="$(cache_section)"
  # dev-lead: 10 re-read after 5-60 minutes is under 0.65 x 100 written
  [ "$(grep -c '^- dev-lead: \*\*5m\*\*, as configured\.' <<< "$s")" -eq 1 ] || { echo "$s"; false; }
  # pr-review: 40 is over 0.65 x 30, and 1h is its default
  [ "$(grep -c '^- pr-review: \*\*1h\*\*, as configured\.' <<< "$s")" -eq 1 ] || { echo "$s"; false; }
  grep -q '^- docs-writer: no recommendation (6 runs, under 20)\.$' <<< "$s"
  grep '^- dev-lead: ' <<< "$s" | grep -q '18,900 .* 150 .* 3 '
}

@test "report: a prompt-cache query that failed is reported as not run (#3040)" {
  export AWS_FIXTURES="$FIX" AWS_FAIL_MATCH=turn1_write_usd
  ANOMALY_DRY_RUN=false run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  s="$(cache_section)"
  [[ "$s" == *"Not run: FAILED"* ]] || { echo "$s"; false; }
  run ! grep -q '210987654321' "${OUT}/report.md"
  grep -Eq '^\| Runs analysed .*\| 9 \|$' "${OUT}/report.md"
}

@test "TTL rule: 1h only over 0.65 x the tokens it writes, none when little is re-read (#3040, #3036)" {
  run python3 - "$PY" <<'PY'
import os, sys
sys.path.insert(0, os.path.dirname(sys.argv[1]))
import anomaly_report as ar
pick = lambda *a: ar.recommend_ttl(*a)[0]
# docs/prompt-cache-ttl.md: 1h is cheaper only when re-read after 5-60 min > 0.65 x written under 1h
assert pick(1000, 65, 100) == "5m"
assert pick(1000, 66, 100) == "1h"
# caching pays when 0.9 x the re-reads is over the 0.25 write premium
assert pick(27, 0, 100) == "none"
assert pick(28, 0, 100) == "5m"
# nothing re-read within the hour
assert pick(0, 0, 100) == "none"
# no cached prompt at all: nothing to recommend
assert pick(0, 0, 0) is None
costs = ar.recommend_ttl(100, 10, 20)[1]
assert {k: round(v, 6) for k, v in costs.items()} == {"none": 130, "5m": 47.5, "1h": 51}, costs
print("ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

@test "cache-efficiency: the query covers the report's window, CI requests, and has the fixture's columns (#3040)" {
  q="${REPO_ROOT}/otel/athena/queries/cache-efficiency.sql"
  # TODAY-21 .. TODAY-8, read one day further back for the pause before a first request
  grep -Fq "INTERVAL '22' DAY" "$q"
  grep -Fq "INTERVAL '21' DAY" "$q"
  grep -Fq "INTERVAL '8' DAY" "$q"
  grep -Fq "e.raw_source = 'ci'" "$q"
  grep -Fq "e.event_name = 'claude_code.api_request'" "$q"
  run python3 - "$q" "${FIX}/cache-efficiency.csv" "$ATHENA_README" <<'PY'
import re, sys
sql, head, readme = open(sys.argv[1]).read(), open(sys.argv[2]).readline(), open(sys.argv[3]).read()
final = sql.rsplit("\nSELECT", 1)[1].split("\nFROM", 1)[0]
cols = re.findall(r" AS (\w+),?\s*$", final, re.M)
assert cols == re.findall(r'"(\w+)"', head), cols
section = readme.split("\n## Prompt-cache efficiency\n", 1)[1].split("\n## ", 1)[0]
for c in cols:
    assert re.search(rf"^\| `{c}` \| .+ \|$", section, re.M), c
print("ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}
