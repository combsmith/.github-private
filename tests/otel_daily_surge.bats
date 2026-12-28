#!/usr/bin/env bats
# Tests for the daily OTel surge check (#3042, part of #2882, epic #2703):
# scripts/otel-daily-surge.sh, scripts/otel/daily_surge.py,
# otel/athena/queries/daily-surge.sql, .github/workflows/otel-daily-surge.yml
# and `daily_surge` in otel/anomaly-thresholds.json.
#
# Covers:
#   - the thresholds, just below and at: surge_ratio times the 14-day median on
#     runs or on cost, and cost over min_cost_usd; days with no run count as 0,
#     days the store has nothing for do not count; too few days is no check;
#   - the evidence: top repositories and work items by runs; a private
#     repository only as a count; the unsettled note;
#   - runner queue time: median and p90, jobs that got no runner left out, jobs
#     still queued counted at their wait so far, the threshold, the sample floor;
#   - build: one Athena query; a failed query still lets the queue check file;
#   - publish: one issue per persona and week, updated on a later day, never a
#     second one; dry run writes nothing;
#   - the workflow's shape, the fleet pause, and the docs.
#
# No network: aws and gh are stubs. Needs python3 (PyYAML for the workflow) and jq.
# Run:
#   scripts/test-local.sh tests/otel_daily_surge.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/otel-daily-surge.sh"
  PY="${REPO_ROOT}/scripts/otel/daily_surge.py"
  QUERY="${REPO_ROOT}/otel/athena/queries/daily-surge.sql"
  CONFIG="${REPO_ROOT}/otel/anomaly-thresholds.json"
  WORKFLOW="${REPO_ROOT}/.github/workflows/otel-daily-surge.yml"
  README="${REPO_ROOT}/otel/athena/README.md"
  T="$BATS_TEST_TMPDIR"
  IN="${T}/in" OUT="${T}/out"
  mkdir -p "$IN" "$OUT" "${T}/bin" "${T}/bodies"

  # 2026-12-27 is a Sunday: the day checked is Saturday 12-26, week 2026-12-21.
  export ANOMALY_TODAY=2026-12-27
  export ATHENA_POLL_SECONDS=0
  export GITHUB_REPOSITORY=combsmith/.github-private
  export GH_LOG="${T}/gh.log" AWS_LOG="${T}/aws.log" GH_ISSUES="${T}/issues.json" GH_BODIES="${T}/bodies"
  export AWS_CSV="${IN}/daily-surge.csv"
  : > "$GH_LOG"; : > "$AWS_LOG"; echo '[]' > "$GH_ISSUES"
  printf 'combsmith/.github-private\ncombsmith/cloudalbumsync\n' > "${IN}/public-repos.txt"
  unset SURGE_DRY_RUN SURGE_ATHENA_LIVE SURGE_INPUT_DIR GITHUB_EVENT_NAME

  cat > "${T}/bin/aws" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1 $2" >> "${AWS_LOG:?}"
case "$1 $2" in
  "athena start-query-execution") echo q1 ;;
  "athena get-query-execution")
    if [[ -n "${AWS_FAIL:-}" ]]; then
      echo '{"QueryExecution":{"Status":{"State":"FAILED","StateChangeReason":"denied for arn:aws:iam::210987654321:role/x"}}}'
    else
      echo '{"QueryExecution":{"Status":{"State":"SUCCEEDED"},"Statistics":{"DataScannedInBytes":2048},"ResultConfiguration":{"OutputLocation":"s3://b-210987654321/r/"}}}'
    fi ;;
  "s3 cp") cp "$AWS_CSV" "$4" ;;
  *) exit 1 ;;
esac
EOF
  cat > "${T}/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_LOG:?}"
body=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  [[ "${args[$i]}" == --body-file ]] && body="${args[$((i + 1))]}"
done
case "$1 $2" in
  "issue list") cat "$GH_ISSUES" ;;
  "issue create")
    [[ -z "${GH_FAIL_CREATE:-}" ]] || exit 1
    n=$(( $(find "$GH_BODIES" -name 'create-*' | wc -l) + 101 ))
    cp "$body" "${GH_BODIES}/create-${n}.md"
    echo "https://github.com/combsmith/.github-private/issues/${n}" ;;
  "issue edit") cp "$body" "${GH_BODIES}/edit-${3}.md" ;;
  "api orgs/combsmith/repos"*)
    [[ -z "${GH_FAIL_REPOS:-}" ]] || exit 1
    printf 'combsmith/.github-private\ncombsmith/cloudalbumsync\n' ;;
  "api repos/combsmith/.github-private/actions/runs?"*)
    # ten runs an hour: two that took no runner, eight to pick from
    jq -n '{workflow_runs: ([{id: 1, conclusion: "skipped"}, {id: 2, conclusion: "cancelled"}]
      + [range(10; 18) | {id: ., conclusion: "success"}])}' ;;
  "api repos/combsmith/.github-private/actions/runs/"*)
    # each run: one job that waited 12 minutes, one that never got a runner
    jq -n '{jobs: [
      {status: "completed", runner_id: 7, created_at: "2026-12-26T10:00:00Z", started_at: "2026-12-26T10:12:00Z", name: "x"},
      {status: "completed", runner_id: 0, created_at: "2026-12-26T10:00:00Z", started_at: "2026-12-26T10:00:00Z", name: "y"}]}' ;;
  *) : ;;
esac
EOF
  chmod +x "${T}/bin/aws" "${T}/bin/gh"
  export PATH="${T}/bin:${PATH}"
}

# rows <days> <runs a day> <cost a day> [persona] [repository] [pr]: that many
# days up to 2026-12-25, one CSV row a day.
rows() {
  python3 - "$@" <<'PY'
import datetime, sys
n, runs, cost = int(sys.argv[1]), sys.argv[2], sys.argv[3]
persona, repo, pr = (sys.argv[4:] + ["dev-lead", "combsmith/.github-private", "7"][len(sys.argv) - 4:])
for i in range(n):
    d = datetime.date(2026, 12, 25) - datetime.timedelta(days=i)
    print(f'"{d}","{persona}","{repo}","pr","{pr}","{runs}","{cost}"')
PY
}
# day <runs> <cost> [persona] [repository] [kind] [number]: a row for the checked day.
day() {
  printf '"2026-12-26","%s","%s","%s","%s","%s","%s"\n' \
    "${3-dev-lead}" "${4-combsmith/.github-private}" "${5-pr}" "${6-9}" "$1" "$2"
}
csv() { { echo '"day","persona","repository","work_item_kind","work_item_number","runs","cost_usd"'; cat; } > "${IN}/daily-surge.csv"; }

# jobs <n> <minutes waited>: jobs that got a runner after that wait.
jobs() {
  jq -nc --argjson n "$1" --argjson m "$2" 'range($n) | {status: "completed", runner_id: 5,
    created_at: "2026-12-26T10:00:00Z", started_at: ("2026-12-26T10:00:00Z" | fromdate + $m * 60 | todate)}'
}

build() { SURGE_DRY_RUN=false SURGE_INPUT_DIR="$IN" run --separate-stderr bash "$SCRIPT" build "$OUT"; }
built() { build; [ "$status" -eq 0 ] || { echo "$output$stderr"; return 1; }; }
keys() { jq -r '.candidates[].key' "${OUT}/surge.json"; }
evidence() { jq -r --arg k "$1" '.candidates[] | select(.key == $k) | .evidence' "${OUT}/surge.json"; }
publish() { SURGE_DRY_RUN=false run bash "$SCRIPT" publish "$OUT"; }
DEV="surge:2026-12-21:dev-lead"
QUEUE="surge:2026-12-21:runner-queue"

# ---------------------------------------------------------------------------
# the persona check
# ---------------------------------------------------------------------------

@test "surge: runs at 2x the median and cost over the floor files; just under 2x does not" {
  { rows 14 100 100; day 200 100; } | csv
  built
  [ "$(keys)" = "$DEV" ]
  { rows 14 100 100; day 199 199; } | csv
  built
  [ -z "$(keys)" ]
}

@test "surge: cost at 2x the median files on its own" {
  { rows 14 100 40; day 100 80; } | csv
  built
  [ "$(keys)" = "$DEV" ]
}

@test "surge: a day at or under min_cost_usd never files, whatever the ratio" {
  { rows 14 1 1; day 50 20; } | csv
  built
  [ -z "$(keys)" ]
  { rows 14 1 1; day 50 20.01; } | csv
  built
  [ "$(keys)" = "$DEV" ]
}

@test "surge: the median, not the mean: one earlier spike does not hide a surge" {
  { rows 13 100 50; echo '"2026-12-12","dev-lead","combsmith/.github-private","pr","7","5000","4000"'; day 210 60; } | csv
  built
  [ "$(keys)" = "$DEV" ]
}

@test "surge: days a persona did not run count as 0, so a new persona's first costly day files" {
  { rows 14 100 50; day 100 50; day 30 45 newcomer; } | csv
  built
  [ "$(keys)" = "surge:2026-12-21:newcomer" ]
  evidence "surge:2026-12-21:newcomer" | grep -q '| Runs | 30 | 0 | no baseline |'
}

@test "surge: a day the store holds nothing for is not a zero; under min_baseline_days nothing is checked" {
  { rows 7 100 50; day 150 60; } | csv
  built
  [ -z "$(keys)" ]   # as zeros, the 7 missing days would halve the median to 50
  { rows 6 100 50; day 900 900; } | csv
  built
  [ -z "$(keys)" ]
  [[ "$output" == *"6 days of history"* ]]
}

@test "surge: no rows for the day is said out loud, not read as a quiet day" {
  rows 14 100 50 | csv
  built
  [ -z "$(keys)" ]
  [[ "$output" == *"no rows for 2026-12-26"* ]]
  [[ "$stderr" == *"::warning"* ]]
}

@test "surge: the evidence lists the top repositories and work items by runs, and says it is unsettled" {
  { rows 14 100 50; day 300 90 dev-lead combsmith/cloudalbumsync pr 12
    day 50 80 dev-lead combsmith/.github-private issue 3042; day 10 1 dev-lead combsmith/.github-private "" ""; } | csv
  built
  ev="$(evidence "$DEV")"
  grep -qF '| Runs | 360 | 100 | 3.6x |' <<< "$ev" || { echo "$ev"; false; }
  grep -qF '| Cost (list-price estimate) | $171.00 | $50.00 | 3.4x |' <<< "$ev"
  # by runs, not by cost
  [ "$(grep -n '| combsmith/cloudalbumsync | 300 |' <<< "$ev" | cut -d: -f1)" -lt "$(grep -n '| combsmith/.github-private | 60 |' <<< "$ev" | cut -d: -f1)" ]
  grep -qF '[combsmith/cloudalbumsync PR #12](https://github.com/combsmith/cloudalbumsync/pull/12) | 300 |' <<< "$ev"
  grep -qF '[combsmith/.github-private issue #3042](https://github.com/combsmith/.github-private/issues/3042) | 50 |' <<< "$ev"
  grep -qi 'unsettled' <<< "$ev"
}

@test "surge: a private repository or advisory fork is a count, never a name" {
  printf 'combsmith/.github-ghsa-aaaa-bbbb-cccc\n' >> "${IN}/public-repos.txt"
  { rows 14 100 50; day 300 90 dev-lead combsmith/secret pr 12; day 10 5 dev-lead combsmith/.github-ghsa-aaaa-bbbb-cccc pr 1; } | csv
  built
  run ! grep -rq 'secret\|ghsa' "${OUT}/surge.json"
  evidence "$DEV" | grep -qF 'Plus 310 runs in private repositories.'
}

@test "surge: the thresholds come from the config; a bad one exits 2" {
  { rows 14 100 100; day 250 100; } | csv
  jq '.daily_surge.surge_ratio = 3' "$CONFIG" > "${T}/cfg.json"
  cp "${IN}/daily-surge.csv" "${IN}/public-repos.txt" "$OUT/"
  run --separate-stderr python3 "$PY" detect --dir "$OUT" --day 2026-12-26 --config "${T}/cfg.json"
  [ "$status" -eq 0 ]
  [ "$(jq '.candidates | length' <<< "$output")" -eq 0 ]
  jq 'del(.daily_surge.queue.max_p90_minutes)' "$CONFIG" > "${T}/cfg.json"
  run python3 "$PY" detect --dir "$OUT" --day 2026-12-26 --config "${T}/cfg.json"
  [ "$status" -eq 2 ]
}

@test "config: the committed thresholds" {
  [ "$(jq -c '.daily_surge' "$CONFIG")" = \
    '{"surge_ratio":2,"min_cost_usd":20,"min_baseline_days":7,"queue":{"max_p90_minutes":10,"min_jobs":20}}' ]
}

# ---------------------------------------------------------------------------
# runner queue time
# ---------------------------------------------------------------------------

@test "queue: p90 over the threshold files with the median and p90; at the threshold it does not" {
  { rows 14 100 50; day 100 50; } | csv
  { jobs 17 1; jobs 3 11; } > "${IN}/queue-jobs.jsonl"
  built
  [ "$(keys)" = "$QUEUE" ]
  evidence "$QUEUE" | grep -qF '| 20 | 1.0 | 11.0 | 10 |'
  { jobs 17 1; jobs 3 10; } > "${IN}/queue-jobs.jsonl"
  built
  [ -z "$(keys)" ]
  [[ "$output" == *"median 1.0 min, p90 10.0 min"* ]]
}

@test "queue: a job that got no runner is left out; one still queued counts at its wait so far" {
  { rows 14 100 50; day 100 50; } | csv
  { jobs 20 1
    jq -nc 'range(50) | {status: "completed", runner_id: 0, created_at: "2026-12-26T10:00:00Z", started_at: "2026-12-26T12:00:00Z"}'
  } > "${IN}/queue-jobs.jsonl"
  built
  [ -z "$(keys)" ]
  [[ "$output" == *"20 jobs"* ]]
  { jobs 20 1
    jq -nc 'range(5) | {status: "queued", runner_id: null, created_at: "2026-12-26T10:00:00Z", started_at: null}'
  } > "${IN}/queue-jobs.jsonl"
  built
  [ "$(keys)" = "$QUEUE" ]
}

@test "queue: under min_jobs it is not judged" {
  { rows 14 100 50; day 100 50; } | csv
  jobs 19 60 > "${IN}/queue-jobs.jsonl"
  built
  [ -z "$(keys)" ]
  [[ "$output" == *"not checked"* ]]
}

# ---------------------------------------------------------------------------
# build
# ---------------------------------------------------------------------------

@test "build: the default is a dry run: no aws call, no gh call" {
  run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"DRY-RUN"* && "$output" == *"2026-12-26"* ]]
  [ ! -s "$AWS_LOG" ]
  [ ! -s "$GH_LOG" ]
  [ ! -e "${OUT}/surge.json" ]
}

@test "build: live runs exactly one Athena query and samples each hour's jobs" {
  { rows 14 100 50; day 300 90; } | csv
  SURGE_DRY_RUN=false SURGE_ATHENA_LIVE=true run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(grep -c 'start-query-execution' "$AWS_LOG")" -eq 1 ]
  [ "$(keys | sort | xargs)" = "$DEV $QUEUE" ]
  [ "$(grep -c 'actions/runs?' "$GH_LOG")" -eq 24 ]
  [ "$(grep -c 'actions/runs/[0-9]*/jobs' "$GH_LOG")" -eq 96 ]
  # skipped and cancelled runs are not asked about
  run ! grep -Eq 'actions/runs/[12]/jobs' "$GH_LOG"
}

@test "build: a failed query exits 1, scrubbed, and the queue check still files" {
  : | csv
  AWS_FAIL=1 SURGE_DRY_RUN=false SURGE_ATHENA_LIVE=true run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error"* ]]
  [[ "$output" != *210987654321* ]]
  [ "$(keys)" = "$QUEUE" ]
}

@test "build: without the AWS role only the queue is checked, and it says so" {
  SURGE_DRY_RUN=false run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -s "$AWS_LOG" ]
  [ "$(keys)" = "$QUEUE" ]
  [[ "$output" == *"no AWS role"* ]]
}

@test "build: with no public-repository list from the API, the committed list decides" {
  { rows 14 100 50; day 300 90 dev-lead combsmith/broodly pr 12; } | csv
  GH_FAIL_REPOS=1 SURGE_DRY_RUN=false SURGE_ATHENA_LIVE=true run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  evidence "$DEV" | grep -qF '| combsmith/broodly | 300 |'
}

# ---------------------------------------------------------------------------
# publish
# ---------------------------------------------------------------------------

@test "publish: opens one issue per key, labelled otel-anomaly and not dev-lead" {
  { rows 14 100 50; day 300 90; } | csv
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(grep -c '^issue create' "$GH_LOG")" -eq 1 ]
  grep -q '^issue create .*--label otel-anomaly ' "$GH_LOG"
  run ! grep -q 'dev-lead --body\|label dev-lead' "$GH_LOG"
  b="${GH_BODIES}/create-101.md"
  grep -qF "<!-- otel-surge key=${DEV} -->" "$b"
  # not the weekly job's marker: that job would route, cap and auto-close it
  run ! grep -qF '<!-- otel-anomaly key=' "$b"
  grep -qi 'unsettled' "$b"
  grep -qF '| 2026-12-26 | 300 (median 100) | $90.00 (median $50.00) |' "$b"
  # the row follows the table's delimiter line: a comment between them ends the table
  [ "$(grep -B1 -F '| 2026-12-26 | 300 (' "$b" | head -1)" = '|---|---|---|' ]
}

@test "publish: a later day of the week updates that issue, open or closed, and keeps the earlier day" {
  { rows 14 100 50; day 300 90; } | csv
  built
  publish
  for state in OPEN CLOSED; do
    jq -n --rawfile b "${GH_BODIES}/create-101.md" --arg s "$state" \
      '[{number: 101, state: $s, body: $b}, {number: 5, state: "OPEN", body: "<!-- otel-anomaly key=mad:x:y -->"}]' > "$GH_ISSUES"
    { rows 14 100 50; printf '"2026-12-27","dev-lead","combsmith/.github-private","pr","9","400","120"\n'; } | csv
    ANOMALY_TODAY=2026-12-28 built
    : > "$GH_LOG"
    ANOMALY_TODAY=2026-12-28 publish
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    run ! grep -q '^issue create' "$GH_LOG"
    b="${GH_BODIES}/edit-101.md"
    grep -qF '| 2026-12-26 | 300 (median 100) |' "$b"
    grep -qF '| 2026-12-27 | 400 (median 100) |' "$b"
    [ "$(grep -c 'otel-surge-evidence:start' "$b")" -eq 1 ]
    grep -qF '| Runs | 400 | 100 | 4.0x |' "$b"
    run ! grep -qF '| Runs | 300 |' "$b"
  done
}

@test "publish: a rerun for the same day does not repeat its line" {
  { rows 14 100 50; day 300 90; } | csv
  built; publish
  # as saved through the web editor: CRLF line ends
  sed 's/$/\r/' "${GH_BODIES}/create-101.md" > "${T}/crlf.md"
  jq -n --rawfile b "${T}/crlf.md" '[{number: 101, state: "OPEN", body: $b}]' > "$GH_ISSUES"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(grep -c '^| 2026-12-26 |' "${GH_BODIES}/edit-101.md")" -eq 1 ]
}

@test "publish: the next week gets its own issue" {
  { rows 14 100 50; day 300 90; } | csv
  built; publish
  jq -n --rawfile b "${GH_BODIES}/create-101.md" '[{number: 101, state: "OPEN", body: $b}]' > "$GH_ISSUES"
  { rows 14 100 50; printf '"2026-12-28","dev-lead","combsmith/.github-private","pr","9","400","120"\n'; } | csv
  ANOMALY_TODAY=2026-12-29 built
  [ "$(keys)" = "surge:2026-12-28:dev-lead" ]
  : > "$GH_LOG"
  ANOMALY_TODAY=2026-12-29 publish
  grep -q '^issue create' "$GH_LOG"
  run ! grep -q '^issue edit' "$GH_LOG"
}

@test "publish: a failed gh call exits 1; a dry run or a pull_request event writes nothing" {
  { rows 14 100 50; day 300 90; } | csv
  built
  GH_FAIL_CREATE=1 publish
  [ "$status" -eq 1 ]
  : > "$GH_LOG"
  run bash "$SCRIPT" publish "$OUT"
  [ "$status" -eq 0 ]
  GITHUB_EVENT_NAME=pull_request publish
  [ "$status" -eq 0 ]
  [[ "$output" == *"would open"* ]]
  run ! grep -Eq '^(issue (create|edit)|label)' "$GH_LOG"
}

# ---------------------------------------------------------------------------
# query, workflow, docs
# ---------------------------------------------------------------------------

DAILY_SURGE_COLS=(day persona repository work_item_kind work_item_number runs cost_usd)

@test "query: its columns in order, run-features' run, 15 whole days, pruned, and it renders" {
  run python3 - "$QUERY" "${REPO_ROOT}/otel/athena/queries/run-features.sql" "${DAILY_SURGE_COLS[@]}" <<'PY'
import re, sys
q, rf = (open(p).read().splitlines() for p in sys.argv[1:3])
sql = "\n".join(l for l in q if not l.lstrip().startswith("--"))
cols = re.findall(r"(?:AS |\.)(\w+),?\s*$", sql.rsplit("\nSELECT", 1)[1].split("\nFROM", 1)[0], re.M)
assert cols == sys.argv[3:], cols
for want in ("AS persona", "AS pr_number", "AS issue_number", "AS cost_usd",
             "GROUP BY e.repository, e.workflow, e.run_id, e.run_attempt"):
    line = [l for l in q if want in l][0]
    assert line in rf, line
assert "e.event_date >= CAST(current_date - INTERVAL '17' DAY AS varchar)" in sql
assert "r.last_event_date >= CAST(current_date - INTERVAL '15' DAY AS varchar)" in sql
assert "r.last_event_date < CAST(current_date AS varchar)" in sql
assert "raw_source = 'ci'" in sql
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run bash "${REPO_ROOT}/scripts/otel-parquet.sh" render "$QUERY"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "workflow: daily after the conversion, pause-gated, one job per permission, no agent credential" {
  run python3 - "$WORKFLOW" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
on = wf.get("on", wf.get(True))
minute, hour, dom, mon, dow = on["schedule"][0]["cron"].split()
assert (dom, mon, dow) == ("*", "*", "*") and int(hour) > 4, "daily, after the 04:41 conversion"
assert int(minute) not in (0, 15, 30, 45)
assert on["workflow_dispatch"]["inputs"]["dry_run"]["type"] == "boolean"
assert wf["permissions"] == {}
a, p, f = (wf["jobs"][j] for j in ("analyse", "publish", "fleet-paused"))
assert a["environment"] == "otel-anomaly-report"
assert a["permissions"] == {"contents": "read", "id-token": "write", "actions": "read"}
assert p["permissions"] == {"contents": "read", "issues": "write"}
assert "environment" not in p and p["needs"] == "analyse"
assert a["if"] == "vars.AGENTS_PAUSED != 'true'"
# skipped with analyse, whose output is then empty
assert "needs.analyse.outputs.publish == 'true'" in p["if"]
assert f["if"] == "vars.AGENTS_PAUSED == 'true'" and f["permissions"] == {}
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q 'role-to-assume: ${{ secrets.OTEL_ANOMALY_REPORT_ROLE_ARN }}' "$WORKFLOW"
  run ! grep -Eq 'GH_PAT|arn:aws:|[0-9]{12}|uses: [^ ]+@(v[0-9]+|main)\s*$' "$WORKFLOW"
}

@test "docs: README, columns, interaction model, workflow standards, pause registry, CI list" {
  section="$(awk '/^## /{p=0} /^## Daily surge check/{p=1} p' "$README")"
  [ -n "$section" ]
  for c in "${DAILY_SURGE_COLS[@]}"; do
    grep -Eq "^\| \`${c}\` \| .+ \|$" <<< "$section" || { echo "no definition: $c"; false; }
  done
  grep -q 'otel-daily-surge.yml' "${REPO_ROOT}/docs/agentic-interaction-model.md"
  grep -q 'otel-daily-surge.yml' "${REPO_ROOT}/docs/repo-standards/workflow-files.md"
  grep -Pq '^otel-daily-surge\.yml\tjob-gate\tanalyse\t' "${REPO_ROOT}/scripts/lib/fleet-pause-registry.tsv"
  grep -q 'tests/otel_daily_surge.bats' "${REPO_ROOT}/.github/workflows/lint.yml"
}

@test "build: a nonexistent SURGE_INPUT_DIR is rejected, not read as no findings" {
  SURGE_DRY_RUN=false SURGE_INPUT_DIR="${BATS_TEST_TMPDIR}/nope" run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not a readable directory"* ]]
}

@test "build: SURGE_INPUT_DIR equal to the build directory is rejected before cleanup" {
  mkdir -p "$OUT"
  { rows 14 100 50; day 300 90; } | csv
  cp "${IN}/daily-surge.csv" "${OUT}/daily-surge.csv" 2>/dev/null || echo x > "${OUT}/daily-surge.csv"
  ln -s "$OUT" "${BATS_TEST_TMPDIR}/alias"
  SURGE_DRY_RUN=false SURGE_INPUT_DIR="${BATS_TEST_TMPDIR}/alias" run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"must differ from the build directory"* ]]
  [ -f "${OUT}/daily-surge.csv" ]
}

@test "build: a failed AWS role step is reported as an authentication failure" {
  SURGE_DRY_RUN=false SURGE_AWS_OUTCOME=failure run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"AWS authentication failed"* ]]
  [[ "$output" != *"no AWS role is configured"* ]]
}
