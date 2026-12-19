#!/usr/bin/env bats
# Tests for scripts/otel/run_anomalies.py (#2888, part of #2882, epic #2703):
# a per-persona Isolation Forest over the run-features query's CSV
# (otel/athena/queries/run-features.sql, #2883).
#
# The fixture, tests/fixtures/otel-run-anomalies/run-features.csv, is synthetic:
#   - dev-lead: 243 settled runs whose measures move together (turns, tool
#     calls, time, context and cost all scale with the turn count), three of
#     them planted outliers (run_id 7770001..7770003) whose every value is
#     inside the normal range but whose combination is not; plus 20 unsettled
#     runs, which must not be counted or modelled;
#   - pr-review: 150 settled runs and 80 unsettled ones, so it is under 200
#     settled runs (but over 200 if unsettled ones were counted) and must be
#     skipped as "skipped: 150 runs".
#
# Needs python3 with requirements/ci/otel-anomaly.txt installed (the `otel`
# job in lint.yml installs it). A missing scikit-learn fails the suite; it
# never skips. Run:
#   scripts/test-local.sh tests/otel_run_anomalies.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/otel/run_anomalies.py"
  FIXTURE="${REPO_ROOT}/tests/fixtures/otel-run-anomalies/run-features.csv"
  REQS="${REPO_ROOT}/requirements/ci/otel-anomaly.txt"
  README="${REPO_ROOT}/otel/athena/README.md"
  TAB=$'\t'
}

# The rows of one persona's section: from its "## <persona>" heading to the next.
section() {
  awk -v p="## $1 " 'index($0, p) == 1 {on = 1; next} /^## / {on = 0} on' <<<"$output"
}

@test "scikit-learn is importable (requirements/ci/otel-anomaly.txt installed)" {
  run python3 -c 'import sklearn, numpy'
  if [ "$status" -ne 0 ]; then
    echo "install: pip install --require-hashes --only-binary :all: -r requirements/ci/otel-anomaly.txt"
  fi
  [ "$status" -eq 0 ]
}

@test "the planted multivariate outliers are in dev-lead's top 10" {
  run python3 "$SCRIPT" "$FIXTURE"
  echo "$output"
  [ "$status" -eq 0 ]
  rows="$(section dev-lead)"
  for id in 7770001 7770002 7770003; do
    grep -qE "^[0-9]+${TAB}[0-9.]+${TAB}combsmith/sample${TAB}Dev Lead${TAB}${id}${TAB}" <<<"$rows"
  done
}

@test "the default top N is 10 data rows per persona" {
  run python3 "$SCRIPT" "$FIXTURE"
  [ "$status" -eq 0 ]
  n="$(section dev-lead | grep -cE '^[0-9]+'"$TAB"'')"
  [ "$n" -eq 10 ]
}

@test "--top sets N; the planted outliers still rank in the top 3" {
  run python3 "$SCRIPT" --top 3 "$FIXTURE"
  echo "$output"
  [ "$status" -eq 0 ]
  rows="$(section dev-lead | grep -E '^[0-9]+'"$TAB"'')"
  [ "$(wc -l <<<"$rows")" -eq 3 ]
  for id in 7770001 7770002 7770003; do
    grep -qE "${TAB}${id}${TAB}" <<<"$rows"
  done
}

@test "a persona under 200 settled runs is skipped with its settled count, not modelled" {
  run python3 "$SCRIPT" "$FIXTURE"
  [ "$status" -eq 0 ]
  grep -qx '## pr-review: skipped: 150 runs' <<<"$output"
  run ! grep -qE '^## pr-review \(' <<<"$output"
}

@test "only settled runs are counted and modelled" {
  run python3 "$SCRIPT" "$FIXTURE"
  [ "$status" -eq 0 ]
  grep -qx '## dev-lead (243 settled runs, top 10)' <<<"$output"
}

@test "each listed run names its three most deviant features with a robust z-score" {
  run python3 "$SCRIPT" "$FIXTURE"
  [ "$status" -eq 0 ]
  rows="$(section dev-lead | grep -E '^[0-9]+'"$TAB"'')"
  while IFS= read -r line; do
    why="${line##*${TAB}}"
    [ "$(grep -oE '[a-z_]+ z=[+-][0-9]+\.[0-9]' <<<"$why" | wc -l)" -eq 3 ]
  done <<<"$rows"
  # The first planted outlier has few tool calls but a big context and a high
  # cost for its turns: those three are named.
  line="$(grep -E ''"$TAB"'7770001'"$TAB"'' <<<"$rows")"
  [[ "$line" == *"tool_calls z=-"* ]]
  [[ "$line" == *"max_context z=+"* ]]
  [[ "$line" == *"cost_usd z=+"* ]]
}

@test "the output is deterministic (fixed random_state)" {
  run python3 "$SCRIPT" "$FIXTURE"
  [ "$status" -eq 0 ]
  first="$output"
  run python3 "$SCRIPT" "$FIXTURE"
  [ "$status" -eq 0 ]
  [ "$output" = "$first" ]
}

@test "reads the CSV from stdin with -" {
  run python3 "$SCRIPT" --top 3 - <"$FIXTURE"
  [ "$status" -eq 0 ]
  grep -qE ''"$TAB"'7770002'"$TAB"'' <<<"$output"
}

@test "a bad --top or a CSV without the feature columns fails with a message" {
  run python3 "$SCRIPT" --top 0 "$FIXTURE"
  [ "$status" -ne 0 ]
  printf '"persona","unsettled"\n"dev-lead","false"\n' >"${BATS_TEST_TMPDIR}/bad.csv"
  run python3 "$SCRIPT" "${BATS_TEST_TMPDIR}/bad.csv"
  [ "$status" -ne 0 ]
  [[ "$output" == *"missing column"* ]]
}

@test "requirements/ci/otel-anomaly.txt pins scikit-learn and its dependencies with hashes" {
  for pkg in scikit-learn numpy scipy joblib threadpoolctl; do
    grep -qE "^${pkg}==[0-9][^ ]* \\\\$" "$REQS"
  done
  grep -q -- '--hash=sha256:' "$REQS"
}

@test "the README says when to trust it: beside the MAD baselines, as a triage list" {
  grep -q 'scripts/otel/run_anomalies.py' "$README"
  grep -qi 'MAD baseline' "$README"
  grep -qi 'triage' "$README"
}

@test "the lint workflow installs the set and runs this suite" {
  grep -q 'requirements/ci/otel-anomaly.txt' "${REPO_ROOT}/.github/workflows/lint.yml"
  grep -q 'tests/otel_run_anomalies.bats' "${REPO_ROOT}/.github/workflows/lint.yml"
}

@test "est_cost_usd is printed to two decimals" {
  run python3 "$SCRIPT" --top 3 "$FIXTURE"
  [ "$status" -eq 0 ]
  rows="$(section dev-lead | grep -E '^[0-9]+'"$TAB")"
  while IFS= read -r line; do
    cost="$(cut -f7 <<<"$line")"
    [[ "$cost" =~ ^([0-9]+\.[0-9]{2})?$ ]]
  done <<<"$rows"
}
