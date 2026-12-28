#!/usr/bin/env bats
# Tests for change-point detection on per-persona daily series (#2885, part of
# #2882, epic #2703): otel/athena/queries/persona-daily-series.sql and
# scripts/otel/changepoints.py.
#
# Covers:
#   - the SQL: one row per (day, persona) with exactly the columns the script
#     reads, in order; built on the run-features definitions (CI session
#     events, four-key LEFT JOIN to outcomes, event_date pruning); every rate is
#     over runs with an outcome record and NULL when there is none;
#   - the script, on the committed synthetic fixtures in
#     tests/fixtures/otel-changepoints/ (made once with a fixed seed):
#       step.csv          dev-lead cost doubles on 2026-11-16: found, with the
#                         Claude Code version change of 2026-11-15 beside it and
#                         not the ring change of 2026-11-10 (more than 2 days off)
#       flat.csv          a flat noisy series: no change point; unsettled days
#                         are left out unless --include-unsettled
#       insufficient.csv  a 10-day series: reported, not tested; and a
#                         20-day series with a day under 20 runs and a
#                         missing day: those two days left out, the rest
#                         tested, so its cost step is found (#3030)
#   - flag and input validation (exit 2);
#   - the README documents the method, the flags and how to read a result.
#
# No network, standard-library Python only. Run:
#   scripts/test-local.sh tests/otel_changepoints.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/otel/changepoints.py"
  QUERY="${REPO_ROOT}/otel/athena/queries/persona-daily-series.sql"
  README="${REPO_ROOT}/otel/athena/README.md"
  FIX="${REPO_ROOT}/tests/fixtures/otel-changepoints"
  TAB="$(printf '\t')"
}

# The persona-daily-series columns, in the order the query returns them.
SERIES_COLS=(day persona runs outcome_runs p50_cost_usd p90_cost_usd p90_model_turns
  hold_rate failure_rate fallback_rate cache_write_usd_share turn1_write_tokens_p50
  service_versions rings settled)

# ===========================================================================
# the query
# ===========================================================================

@test "query: one row per day and persona with exactly the script's columns, in order" {
  [ -f "$QUERY" ]
  run python3 - "$QUERY" "${SERIES_COLS[@]}" <<'PY'
import re, sys
sql = "\n".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
final = sql.rsplit("\nSELECT", 1)[1].split("\nFROM", 1)[0]
cols = re.findall(r"(?:AS |\.)(\w+),?\s*$", final, re.M)
assert cols == sys.argv[2:], (cols, sys.argv[2:])
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Eq "GROUP BY [a-z]+\.last_event_date, [a-z]+\.persona" "$QUERY"
  # the script's header is the query's columns
  head -1 "${FIX}/step.csv" | grep -Fxq "$(printf '"%s",' "${SERIES_COLS[@]}" | sed 's/,$//')"
}

@test "query: built on the run-features definitions, pruned on event_date" {
  grep -q "FROM otel_agent.session_events" "$QUERY"
  grep -q "raw_source = 'ci'" "$QUERY"
  grep -q "GROUP BY e.repository, e.workflow, e.run_id, e.run_attempt" "$QUERY"
  grep -q "GROUP BY o.repository, o.workflow, o.run_id, o.run_attempt" "$QUERY"
  grep -q "count_if(e.event_name = 'claude_code.api_request') AS model_turns" "$QUERY"
  grep -Eq "LEFT JOIN outcomes [a-z]+ ON [a-z]+\.repository = [a-z]+\.repository AND [a-z]+\.workflow = [a-z]+\.workflow AND [a-z]+\.run_id = [a-z]+\.run_id AND [a-z]+\.run_attempt = [a-z]+\.run_attempt" "$QUERY"
  run ! grep -Eq "(RIGHT|FULL)( OUTER)? JOIN|INNER JOIN" "$QUERY"
  grep -q "e.event_date >= CAST(current_date - INTERVAL '32' DAY AS varchar)" "$QUERY"
  grep -q "o.event_date >= CAST(current_date - INTERVAL '32' DAY AS varchar)" "$QUERY"
  grep -q "HAVING max(e.event_date) >= CAST(current_date - INTERVAL '30' DAY AS varchar)" "$QUERY"
  grep -Fq "greatest(r.last_event_date, coalesce(o.outcome_date, CAST(CAST(r.last_event_date AS date) + INTERVAL '1' DAY AS varchar)))" "$QUERY"
}

@test "query: percentiles, and rates over runs with an outcome record (NULL with none)" {
  grep -Eq "approx_percentile\([a-z]+\.cost_usd, 0\.5\), 2\) AS p50_cost_usd" "$QUERY"
  grep -Eq "approx_percentile\([a-z]+\.cost_usd, 0\.9\), 2\) AS p90_cost_usd" "$QUERY"
  grep -Eq "approx_percentile\([a-z]+\.model_turns, 0\.9\)" "$QUERY"
  grep -Eq "count_if\([a-z]+\.conclusion IS NOT NULL\) AS outcome_runs" "$QUERY"
  grep -Fq "conclusion <> 'success'" "$QUERY"
  local r
  for r in hold_rate failure_rate fallback_rate; do
    grep -Eq "CASE WHEN count_if\([a-z]+\.conclusion IS NOT NULL\) > 0 THEN round\(.+\) END AS ${r},?\$" "$QUERY" \
      || { echo "unguarded: $r"; false; }
  done
  grep -q "AS service_versions" "$QUERY"
  grep -q "AS rings" "$QUERY"
  grep -q "array_distinct" "$QUERY"
}

@test "query: the cache series price each write, main-thread turn 1 per session, CI requests only (#3040)" {
  # the price list is a placeholder the render fills from model-pricing.tsv
  grep -Fq '${claude_prices}' "$QUERY"
  grep -Fq "e.event_name = 'claude_code.api_request'" "$QUERY"
  grep -Fq "min_by(c.wr, CASE WHEN c.main THEN c.time_unix_nano END) AS turn1_write" "$QUERY"
  grep -Fq "round(sum(s.write_usd) / nullif(sum(s.priced_cost), 0), 3) AS cache_write_usd_share" "$QUERY"
  grep -Fq "approx_percentile(s.turn1_write, 0.5) AS turn1_write_tokens_p50" "$QUERY"
  run bash "${REPO_ROOT}/scripts/otel-parquet.sh" render "$QUERY"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"ROW('claude-"* && "$output" != *"claude_prices"* ]]
}

@test "query: listed, registered and every column defined in the README" {
  grep -q "(./queries/persona-daily-series.sql)" "$README"
  grep -q "render otel/athena/queries/persona-daily-series.sql)" "$README"
  local c
  for c in "${SERIES_COLS[@]}"; do
    grep -Eq "^\| \`${c}\` \| .+ \|$" "$README" || { echo "no definition: $c"; false; }
  done
}

# ===========================================================================
# the script
# ===========================================================================

@test "script: standard library only" {
  run python3 - "$SCRIPT" <<'PY'
import ast, sys
mods = set()
for node in ast.walk(ast.parse(open(sys.argv[1]).read())):
    if isinstance(node, ast.Import):
        mods |= {a.name.split(".")[0] for a in node.names}
    elif isinstance(node, ast.ImportFrom):
        mods.add(node.module.split(".")[0])
extra = mods - set(sys.stdlib_module_names)
assert not extra, extra
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "step change: found on its day, with levels before and after and the version change beside it" {
  run python3 -I "$SCRIPT" "${FIX}/step.csv"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  out="$output"
  echo "$out"
  [ "$(head -1 <<<"$out")" = "result${TAB}persona${TAB}series${TAB}date${TAB}before${TAB}after${TAB}nearby" ]
  line="$(grep -P "^change\tdev-lead\tp50_cost_usd\t" <<<"$out")"
  [ "$(grep -c . <<<"$line")" -eq 1 ]
  IFS="$TAB" read -r _ _ _ date before after nearby <<<"$line"
  [ "$date" = "2026-11-16" ]
  awk -v b="$before" -v a="$after" 'BEGIN { exit !(b > 0.9 && b < 1.1 && a > 1.9 && a < 2.1) }'
  [ "$nearby" = "service_version 2.1.40 -> 2.1.40;2.1.41 on 2026-11-15; service_version 2.1.40;2.1.41 -> 2.1.41 on 2026-11-16" ]
  # the ring change on 2026-11-10 is 6 days off and is not named
  run ! grep -q "ring" <<<"$line"
  # the p90 cost moved too; the flat series did not
  grep -Pq "^change\tdev-lead\tp90_cost_usd\t2026-11-16\t" <<<"$out"
  local s
  for s in p90_model_turns hold_rate failure_rate fallback_rate; do
    grep -Pq "^no change\tdev-lead\t${s}\t2026-11-01\.\.2026-11-30\t" <<<"$out" || { echo "not flat: $s"; false; }
  done
}

@test "cache series: a jump in write cost share or turn-1 writes is found, with the version change beside it (#3040)" {
  run python3 -I "$SCRIPT" "${FIX}/step.csv"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  local v='service_version 2\.1\.40 -> 2\.1\.40;2\.1\.41 on 2026-11-15'
  # a share to 3 decimals, tokens as whole numbers
  grep -Pq "^change\tdev-lead\tcache_write_usd_share\t2026-11-16\t0\.4\d\d\t0\.(59|60)\d\t${v}" <<<"$output" || { echo "$output"; false; }
  grep -Pq "^change\tdev-lead\tturn1_write_tokens_p50\t2026-11-16\t1[56]\d{3}\t2[34]\d{3}\t${v}" <<<"$output" || { echo "$output"; false; }
}

@test "flat noisy series: no change point; unsettled days left out unless asked" {
  run python3 -I "$SCRIPT" "${FIX}/flat.csv"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  out="$output"
  echo "$out"
  run ! grep -q "^change" <<<"$out"
  # eight series tested, each over the 23 settled days only
  [ "$(grep -cP "^no change\tdev-lead\t[a-z0-9_]+\t2026-11-01\.\.2026-11-23\t" <<<"$out")" -eq 8 ]
  run python3 -I "$SCRIPT" --include-unsettled "${FIX}/flat.csv"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  out="$output"
  run ! grep -q "^change" <<<"$out"
  [ "$(grep -cP "^no change\tdev-lead\t[a-z0-9_]+\t2026-11-01\.\.2026-11-30\t" <<<"$out")" -eq 8 ]
}

@test "insufficient data: fewer than 14 days is reported and not tested" {
  run python3 -I "$SCRIPT" "${FIX}/insufficient.csv"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  out="$output"
  echo "$out"
  [ "$(grep -cP "^insufficient data\tqa-lead\t" <<<"$out")" -eq 8 ]
  grep -Pq "^insufficient data\tqa-lead\tp50_cost_usd\t2026-11-01\.\.2026-11-10\t\t\t10 days, fewer than 14$" <<<"$out"
  run ! grep -Pq "^(change|no change)\tqa-lead\t" <<<"$out"
  # no outcome record on any day: no rate series at all, not "insufficient"
  run ! grep -Pq "\tpr-review\t(hold|failure|fallback)_rate\t" <<<"$out"
}

@test "a day under 20 runs is left out and the rest is tested: one thin day no longer blanks a series (#3030)" {
  # pr-review: 20 calendar days, 2026-11-08 has 12 runs and 2026-11-12 is missing
  run python3 -I "$SCRIPT" "${FIX}/insufficient.csv"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  out="$output"
  run ! grep -Pq "^insufficient data\tpr-review\t" <<<"$out"
  grep -Pq "^change\tpr-review\tp50_cost_usd\t2026-11-11\t0\.50\t1\.45\t$" <<<"$out"
  grep -Pq "^change\tpr-review\tp90_cost_usd\t2026-11-11\t" <<<"$out"
  grep -Pq "^no change\tpr-review\tp90_model_turns\t2026-11-01\.\.2026-11-20\t" <<<"$out"
}

@test "too many thin days, or under 14 left, is still insufficient data (#3030)" {
  local f="${BATS_TEST_TMPDIR}/thin.csv"
  # 2026-11-08 and 2026-11-12 are thin already. 3 more: 5 of 20, a quarter,
  # is tested; 4 more: 6 of 20, over a quarter, is not
  awk -F, 'BEGIN{OFS=","} /pr-review/ && $1 ~ /2026-11-0[1-3]"/ {$3="\"5\""} {print}' \
    "${FIX}/insufficient.csv" > "$f"
  run python3 -I "$SCRIPT" "$f"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Pq "^(change|no change)\tpr-review\tp50_cost_usd\t" <<<"$output"
  awk -F, 'BEGIN{OFS=","} /pr-review/ && $1 ~ /2026-11-0[1-4]"/ {$3="\"5\""} {print}' \
    "${FIX}/insufficient.csv" > "$f"
  run python3 -I "$SCRIPT" "$f"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Pq "^insufficient data\tpr-review\tp50_cost_usd\t2026-11-01,2026-11-02,2026-11-03,2026-11-04,2026-11-08,2026-11-12\t\t\t6 of 20 days under 20 runs$" <<<"$output"
  run ! grep -Pq "^(change|no change)\tpr-review\t" <<<"$output"
  # 15 calendar days, 2 thin: 13 left, under 14
  awk -F, '!/pr-review/ || $1 <= "\"2026-11-15\""' "${FIX}/insufficient.csv" > "$f"
  run python3 -I "$SCRIPT" "$f"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Pq "^insufficient data\tpr-review\tp50_cost_usd\t2026-11-08,2026-11-12\t\t\t2 of 15 days under 20 runs$" <<<"$output"
}

@test "flags: threshold and drift are honoured" {
  # a threshold far above the step's CUSUM finds nothing
  run python3 -I "$SCRIPT" --threshold 1000 "${FIX}/step.csv"
  [ "$status" -eq 0 ]
  run ! grep -q "^change" <<<"$output"
  # no drift and a tiny threshold: the flat series' noise alone raises alarms
  run python3 -I "$SCRIPT" --threshold 0.5 --drift 0 "${FIX}/flat.csv"
  [ "$status" -eq 0 ]
  grep -q "^change" <<<"$output"
  # explicit textbook values still find the step on its day
  run python3 -I "$SCRIPT" --threshold 5 --drift 0.5 --baseline-days 7 "${FIX}/step.csv"
  [ "$status" -eq 0 ]
  grep -Pq "^change\tdev-lead\tp50_cost_usd\t2026-11-16\t" <<<"$output"
  # a baseline as long as the series leaves no day to test
  run python3 -I "$SCRIPT" --baseline-days 30 "${FIX}/step.csv"
  [ "$status" -eq 0 ]
  run ! grep -q "^change" <<<"$output"
}

@test "input validation: bad flags, a missing column or a bad value exit 2" {
  run python3 -I "$SCRIPT" --threshold 0 "${FIX}/step.csv"
  [ "$status" -eq 2 ]
  run python3 -I "$SCRIPT" --drift -1 "${FIX}/step.csv"
  [ "$status" -eq 2 ]
  run python3 -I "$SCRIPT" "${BATS_TEST_TMPDIR}/missing.csv"
  [ "$status" -eq 2 ]
  cut -d, -f1-14 "${FIX}/step.csv" >"${BATS_TEST_TMPDIR}/short.csv"
  run python3 -I "$SCRIPT" "${BATS_TEST_TMPDIR}/short.csv"
  [ "$status" -eq 2 ]
  [[ "$output" == *"settled"* ]]
  sed '2s/"1\.04"/"lots"/' "${FIX}/step.csv" >"${BATS_TEST_TMPDIR}/bad.csv"
  run python3 -I "$SCRIPT" "${BATS_TEST_TMPDIR}/bad.csv"
  [ "$status" -eq 2 ]
  [[ "$output" == *"lots"* ]]
  sed '2s/"1\.04"/"nan"/' "${FIX}/step.csv" >"${BATS_TEST_TMPDIR}/nan.csv"
  run python3 -I "$SCRIPT" "${BATS_TEST_TMPDIR}/nan.csv"
  [ "$status" -eq 2 ]
  [[ "$output" == *"nan"* ]]
  # stdin works
  run python3 -I "$SCRIPT" - <"${FIX}/step.csv"
  [ "$status" -eq 0 ]
}

# ===========================================================================
# the README
# ===========================================================================

@test "README: documents the method, its flags and how to read a result" {
  grep -q "scripts/otel/changepoints.py" "$README"
  grep -qi "CUSUM" "$README"
  local f
  for f in --threshold --drift --baseline-days --include-unsettled; do
    grep -q -- "\`${f}" "$README" || { echo "undocumented flag: $f"; false; }
  done
  grep -q "insufficient data" "$README"
  grep -q "no change" "$README"
}
