#!/usr/bin/env bats
# Tests for the Parquet conversion, the Athena tables and the saved query
# (#2710, epic #2703, ADR-0019 decisions 3, 5 and 10): otel/athena/,
# scripts/otel-parquet.sh, .github/workflows/otel-parquet.yml and the
# conversion role in otel/aws/foundation.yaml.
#
# Covers:
#   - the SQL: no account ID, ARN or bucket literal (public repo); every
#     analytics table is Parquet and partitioned by event_date; each INSERT's
#     column list is its table's DDL columns in order, partition last; the
#     conversion reads only the raw dt window and writes only the event-date
#     window; the saved query joins skill_activated events and cost.usage to
#     held dev-lead outcomes on run_id and orders skills by session, timestamp
#     and event.sequence; the cost-tail queries (#2791) rank CI run attempts by
#     cost with their drivers, and give per-persona cost by day with no share
#     under 20 runs; run-features (#2883) has one row per CI run attempt with
#     its column list, four-key LEFT JOIN to outcomes, partition pruning and the
#     unsettled marker, each column defined in the README; run-outliers-mad
#     (#2884) embeds run-features word for word and flags robust z-scores on
#     ln(1 + x) (#2914) per persona and per persona and ring, with no z-score under 20 runs or when
#     the MAD is 0, and says in the README why MAD; every saved query is
#     listed and registered in the README;
#     unsettled marker, each column defined in the README; cost-per-outcome
#     (#2887) reuses the run-features CTEs, counts success (no hold), held,
#     failed and fallback attempts, gives no ratio under 20 attempts, prices
#     each work item up to its first success, and folds private repositories
#     into one 'private' row; the tool-loop query (#2886) orders each session
#     by event_sequence with parameterised floors, each also gated on the
#     persona's p99 from 20 sessions up (#2914); hooks-soak (#3131), run in
#     SQLite, counts a handoff once, keeps an unknown block count out of the
#     rate, and gives no share or hook p95 (#3172) under 20; every saved query is
#     listed and registered in the README;
#   - the script: the window maths, input validation (date, bucket), dry-run
#     (no aws call at all), the live call order (drop partitions, delete only
#     under parquet/<table>/event_date=<date>/, insert), a failed or stuck query,
#     and the cost line;
#   - the workflow's shape and the conversion role's scope.
#
# No network: aws is a stub. Run:
#   scripts/test-local.sh tests/otel_parquet.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/otel-parquet.sh"
  ATHENA="${REPO_ROOT}/otel/athena"
  WORKFLOW="${REPO_ROOT}/.github/workflows/otel-parquet.yml"
  FOUNDATION="${REPO_ROOT}/otel/aws/foundation.yaml"
  T="$BATS_TEST_TMPDIR"

  export AWS_LOG="${T}/aws.log"
  export ATHENA_DDL="${ATHENA}/ddl"
  export AWS_Q="${T}/queries"
  mkdir -p "$AWS_Q" "${T}/bin"
  : > "$AWS_LOG"

  # aws stub. start-query-execution saves the SQL to $AWS_Q/<n>.sql and prints
  # the id q<n>; get-query-execution reports SUCCEEDED with 1 MiB scanned, or
  # FAILED when the query holds $AWS_FAIL_MATCH, or RUNNING forever when it
  # holds $AWS_HANG_MATCH. Every call is logged on one line.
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
case "$1 $2" in
  "athena start-query-execution")
    n=$(( $(find "$AWS_Q" -name '*.sql' | wc -l) + 1 ))
    printf '%s' "$sql" > "${AWS_Q}/${n}.sql"
    echo "q${n}" ;;
  "athena get-query-execution")
    q="$(cat "${AWS_Q}/${id#q}.sql")"
    state=SUCCEEDED reason=""
    if [[ -n "${AWS_FAIL_MATCH:-}" && "$q" == *"$AWS_FAIL_MATCH"* ]]; then
      state=FAILED reason="${AWS_REASON:-SYNTAX_ERROR: line 1}"
    fi
    if [[ -n "${AWS_HANG_MATCH:-}" && "$q" == *"$AWS_HANG_MATCH"* ]]; then
      state=RUNNING
    fi
    if [[ -n "${AWS_CANCEL_MATCH:-}" && "$q" == *"$AWS_CANCEL_MATCH"* ]]; then
      state=CANCELLED reason="cancelled"
    fi
    printf '{"QueryExecution":{"QueryExecutionId":"%s","Status":{"State":"%s","StateChangeReason":"%s"},"Statistics":{"DataScannedInBytes":1048576}}}\n' \
      "$id" "$state" "$reason" ;;
  "athena stop-query-execution") : ;;
  # The live table has its DDL's columns, less those named in $GLUE_MISSING.
  "glue get-table")
    [[ -z "${GLUE_FAIL:-}" ]] || { echo "AccessDenied for arn:aws:iam::x" >&2; exit 254; }
    name=""
    for ((i = 0; i < ${#args[@]}; i++)); do
      [[ "${args[$i]}" == --name ]] && name="${args[$((i + 1))]}"
    done
    cat "$ATHENA_DDL"/*.sql | sed -n "/ otel_agent\.${name} (/,/^)/p" | sed -nE 's/^  `?([a-z0-9_]+)`? .*/\1/p' \
      | grep -vxE "${GLUE_MISSING:-none}" | paste -sd'\t' - ;;
  "s3 rm") : ;;
  *) exit 2 ;;
esac
EOF
  chmod +x "${T}/bin/aws"
  export PATH="${T}/bin:${PATH}"
  export ATHENA_POLL_SECONDS=0
  unset OTEL_S3_BUCKET PARQUET_DRY_RUN PARQUET_EVENT_DATE PARQUET_TODAY \
    PARQUET_LOOKBACK_DAYS PARQUET_LATE_DAYS AWS_FAIL_MATCH AWS_HANG_MATCH ATHENA_MAX_POLLS \
    GLUE_MISSING GLUE_FAIL
}

PARQUET_TABLES=(session_events metrics run_outcomes)

# The DDL file that creates table $1 (exactly one).
_ddl_for() {
  grep -l "CREATE EXTERNAL TABLE IF NOT EXISTS otel_agent\.$1 " "${ATHENA}"/ddl/*.sql
}

# ===========================================================================
# static: the SQL
# ===========================================================================

@test "sql: no account ID, ARN, AWS host or bucket literal anywhere under otel/athena" {
  [ -d "$ATHENA" ]
  run ! grep -rEn 'arn:aws|[0-9]{12}|amazonaws\.com|otel-agent-telemetry' "$ATHENA"
  # every S3 location is built from the bucket placeholder
  run grep -rhoE "s3://[^/']*" "${ATHENA}/ddl"
  [ "$status" -eq 0 ]
  [ -z "$(printf '%s\n' "$output" | grep -v '^s3://\${OTEL_S3_BUCKET}$')" ]
}

@test "ddl: session events, metrics and outcome records are Parquet tables partitioned by event_date" {
  local t f
  for t in "${PARQUET_TABLES[@]}"; do
    f="$(_ddl_for "$t")"
    [ -n "$f" ] || { echo "no DDL for $t"; false; }
    grep -q "PARTITIONED BY (event_date string)" "$f"
    grep -q "STORED AS PARQUET" "$f"
    grep -q "LOCATION 's3://\${OTEL_S3_BUCKET}/parquet/${t}/'" "$f"
  done
}

@test "ddl: the raw table reads raw/ by source and upload date with partition projection" {
  f="$(_ddl_for raw_otlp)"
  [ -n "$f" ]
  grep -q "PARTITIONED BY (source string, dt string)" "$f"
  grep -q "'projection.enabled' *= *'true'" "$f"
  grep -q "'projection.source.values' *= *'ci,laptop'" "$f"
  grep -q "'projection.dt.type' *= *'date'" "$f"
  grep -q "'storage.location.template' *= *'s3://\${OTEL_S3_BUCKET}/raw/source=\${source}/dt=\${dt}/'" "$f"
}

@test "convert: each INSERT lists its table's DDL columns in order, event_date last, and aliases each one" {
  run python3 - "$ATHENA" "${PARQUET_TABLES[@]}" <<'PY'
import re, sys, pathlib
root = pathlib.Path(sys.argv[1])
ddl_text = {p: p.read_text() for p in (root / "ddl").glob("*.sql")}
for t in sys.argv[2:]:
    ddl = next(v for v in ddl_text.values() if f"otel_agent.{t} (" in v)
    body = ddl.split(f"otel_agent.{t} (", 1)[1].split("\n)", 1)[0]
    cols = [m.group(1) for m in re.finditer(r"^\s+`?(\w+)`?\s+\w", body, re.M)]
    cols.append("event_date")
    conv = (root / "convert" / f"{t}.sql").read_text()
    m = re.search(rf"INSERT INTO otel_agent\.{t} \((.*?)\)", conv, re.S)
    assert m, f"{t}: no INSERT INTO otel_agent.{t} (...)"
    listed = [c.strip() for c in m.group(1).split(",")]
    assert listed == cols, f"{t}: INSERT columns {listed} != DDL columns {cols}"
    for c in cols:
        assert re.search(rf"\bAS {c}\b", conv), f"{t}: no 'AS {c}' in the SELECT"
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "convert: reads only the raw dt window and writes only the event-date window" {
  local t f
  for t in "${PARQUET_TABLES[@]}"; do
    f="${ATHENA}/convert/${t}.sql"
    grep -q "r.dt BETWEEN '\${RAW_START}' AND '\${RAW_END}'" "$f"
    grep -q "event_date BETWEEN '\${START_DATE}' AND '\${END_DATE}'" "$f"
    # one statement per file: Athena runs one per execution
    [ "$(grep -c ';' "$f")" -le 1 ]
  done
  # outcome records go to run_outcomes only; session_events leaves them out
  grep -q "'dev_lead.run_outcome'" "${ATHENA}/convert/run_outcomes.sql"
  grep -q "IS DISTINCT FROM 'dev_lead.run_outcome'" "${ATHENA}/convert/session_events.sql"
}

@test "run_outcomes: the intent and hook fields are typed columns, NULL when absent (#3114)" {
  local ddl c col
  ddl="$(_ddl_for run_outcomes)"
  c="${ATHENA}/convert/run_outcomes.sql"
  grep -Eq '^  cc_blocks int,?$' "$ddl"
  grep -Fq "try_cast(element_at(att, 'dev_lead.cc_blocks') AS integer) AS cc_blocks," "$c"
  for col in intent cc_verdict rate_limit_source; do
    grep -Eq "^  ${col} string,?$" "$ddl" || { echo "no $col string"; false; }
    grep -Fq "    element_at(att, 'dev_lead.${col}') AS ${col}," "$c" || { echo "no $col"; false; }
  done
}

@test "session_events: the api_request cache and latency fields are typed columns, NULL when absent (#3039)" {
  local ddl c col
  ddl="$(_ddl_for session_events)"
  c="${ATHENA}/convert/session_events.sql"
  for col in cache_creation_5m_tokens cache_creation_1h_tokens ttft_ms; do
    grep -Eq "^  ${col} bigint,?$" "$ddl" || { echo "no $col bigint"; false; }
    # element_at and try_cast give NULL for a missing key or a bad value, never an error
    grep -Fq "try_cast(try_cast(element_at(att, '${col}') AS double) AS bigint) AS ${col}," "$c" || { echo "no $col"; false; }
  done
  for col in query_source effort speed request_status; do
    grep -Eq "^  ${col} string,?$" "$ddl" || { echo "no $col string"; false; }
    grep -Fq "    element_at(att, '${col}') AS ${col}," "$c" || { echo "no $col"; false; }
  done
  # New columns go last: ALTER TABLE ADD COLUMNS appends, so a new and an upgraded table match.
  [ "$(sed -n '/^  raw_dt string,$/,/^)/p' "$ddl" | grep -c '^  ')" -eq 8 ]
}

@test "session_events: the hook timing stays in the attributes map, and the readme says how to read it (#3172)" {
  local c="${ATHENA}/convert/session_events.sql" key
  # the whole record map is written, with or without the resource tier
  grep -Fq "CASE WHEN element_at(res, 'tier') IS NULL THEN att" "$c"
  grep -Fq "ELSE map_concat(coalesce(att, " "$c"
  for key in hook_event total_duration_ms; do
    grep -Fq "element_at(attributes, '${key}')" "${ATHENA}/README.md" || { echo "readme lacks $key"; false; }
  done
}

@test "convert: session_events takes skill_name from skill.name or skill_name and prefixes the event name (#2790)" {
  c="${ATHENA}/convert/session_events.sql"
  # Claude Code 2.1.341 puts the name on skill_activated as skill.name; the
  # collector lifts skill_name onto the Skill tool's records. Both must land.
  grep -Fq "coalesce(element_at(att, 'skill.name'), element_at(att, 'skill_name')) AS skill_name" "$c"
  # event.name arrives bare (skill_activated); the saved query filters on the
  # claude_code. form
  grep -Fq "coalesce(element_at(att, 'event.name'), record_event_name, body) AS ev" "$c"
  grep -Fq "CASE WHEN starts_with(ev, 'claude_code.') THEN ev ELSE concat('claude_code.', ev) END AS event_name" "$c"
}

@test "run_outcomes: how the last stage ended has its own typed columns, defined in the README (#3151)" {
  ddl="${ATHENA}/ddl/40-run_outcomes.sql" conv="${ATHENA}/convert/run_outcomes.sql"
  grep -qx '  termination string,' "$ddl"
  grep -qx '  stage_tier string,' "$ddl"
  grep -qx '  stage_budget_sec int,' "$ddl"
  grep -Eqx '  stage_elapsed_sec int,?' "$ddl"
  for c in termination stage_tier; do
    grep -qF "element_at(att, 'dev_lead.${c}') AS ${c}" "$conv"
  done
  for c in stage_budget_sec stage_elapsed_sec; do
    grep -qF "try_cast(element_at(att, 'dev_lead.${c}') AS integer) AS ${c}" "$conv"
  done
  for v in completed timeout killed error job_timeout; do
    grep -Eq "^\\| \`${v}\` \\| .+ \\|$" "${ATHENA}/README.md" || { echo "no definition: $v"; false; }
  done
}

@test "saved query: held dev-lead runs, skill_activated in session order, cost.usage, joined on run_id" {
  q="${ATHENA}/queries/held-runs-skills-cost.sql"
  [ -f "$q" ]
  grep -q "FROM otel_agent.run_outcomes" "$q"
  grep -q "hold_applied = true" "$q"
  grep -q "persona = 'dev-lead'" "$q"
  grep -q "event_name = 'claude_code.skill_activated'" "$q"
  grep -q "metric_name = 'claude_code.cost.usage'" "$q"
  grep -q "aggregation_temporality = 'delta'" "$q"
  grep -Eq "ON [a-z]+\.run_id = [a-z]+\.run_id" "$q"
  # skills in order: session first, then the event timestamp, then event.sequence
  grep -Eq "array_agg\(.*skill_name ORDER BY .*session_id, .*time_unix_nano, .*event_sequence\)" "$q"
  # cost rounded to cents (AGENTS.md#cost-reporting)
  grep -Eq "round\(.*cost_usd.*, 2\)" "$q"
  # a run with no Claude session (a full engine fallback) still appears
  grep -q "LEFT JOIN" "$q"
  # partition pruning on every table
  [ "$(grep -c "event_date >=" "$q")" -ge 3 ]
}

@test "saved query: expensive runs, one row per CI run attempt with its cost drivers (#2791)" {
  q="${ATHENA}/queries/expensive-runs.sql"
  [ -f "$q" ]
  # cost from the delta cost.usage points, CI runs only
  grep -q "FROM otel_agent.metrics" "$q"
  grep -q "metric_name = 'claude_code.cost.usage'" "$q"
  grep -q "aggregation_temporality = 'delta'" "$q"
  [ "$(grep -c "raw_source = 'ci'" "$q")" -ge 2 ]
  grep -q "GROUP BY m.run_id, m.run_attempt" "$q"
  # API requests, tool calls and the Bash share come from the session events
  grep -q "FROM otel_agent.session_events" "$q"
  grep -q "event_name = 'claude_code.api_request'" "$q"
  grep -q "event_name = 'claude_code.tool_result'" "$q"
  grep -q "tool_name = 'Bash'" "$q"
  # hold applied from the outcome records, LEFT JOINed so non-dev-lead runs stay
  grep -q "FROM otel_agent.run_outcomes" "$q"
  grep -Eq "LEFT JOIN [a-z_]+ [a-z]+ ON [a-z]+\.run_id = [a-z]+\.run_id AND [a-z]+\.run_attempt = [a-z]+\.run_attempt" "$q"
  # top decile within the persona's runs for the period
  grep -Eq "row_number\(\) OVER \(PARTITION BY [a-z]+\.persona ORDER BY [a-z]+\.cost_usd DESC, [a-z]+\.run_id DESC" "$q"
  grep -Eq "cost_rank <= ceil\(" "$q"
  run ! grep -q "cume_dist" "$q"
  # complete run cost: read wider than the window, then filter on the last cost date
  grep -q "HAVING max(m.event_date) >= CAST(current_date - INTERVAL '30' DAY" "$q"
  # every column the issue asks for, under one name each
  run python3 - "$q" <<'PY'
import re, sys
sql = "\n".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
final = sql.rsplit("\nSELECT", 1)[1].split("\nFROM", 1)[0]
cols = re.findall(r"(?:AS |\.)(\w+),?\s*$", final, re.M)
want = ["repository", "workflow", "persona", "run_id", "run_attempt", "pr_number",
        "issue_number", "cost_usd", "api_requests", "tool_calls", "bash_share_pct",
        "sessions", "hold_applied", "top_decile", "settled"]
missing = [c for c in want if c not in cols]
assert not missing, (missing, cols)
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # a share of no tool calls is NULL, not a division by zero
  grep -Eq "CASE WHEN [a-z]+\.tool_calls > 0 THEN round\(100\.0 \* [a-z]+\.bash_calls / [a-z]+\.tool_calls, 1\) END AS bash_share_pct" "$q"
  # cost rounded to cents; rows in the 7-day rewrite window are unsettled
  grep -Eq "round\(.*cost_usd, 2\)" "$q"
  grep -q "< CAST(current_date - INTERVAL '7' DAY AS varchar) AS settled" "$q"
  # partition pruning on every table
  [ "$(grep -c "event_date >=" "$q")" -ge 3 ]
  run bash "$SCRIPT" render "$q"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "saved query: persona cost by day, median, p90, top-decile share under the 20-run rule, held average (#2791)" {
  q="${ATHENA}/queries/persona-cost-by-day.sql"
  [ -f "$q" ]
  grep -q "FROM otel_agent.metrics" "$q"
  grep -q "metric_name = 'claude_code.cost.usage'" "$q"
  grep -q "aggregation_temporality = 'delta'" "$q"
  grep -q "raw_source = 'ci'" "$q"
  grep -q "FROM otel_agent.run_outcomes" "$q"
  grep -q "LEFT JOIN" "$q"
  grep -Eq "GROUP BY [a-z]+\.day, [a-z]+\.persona" "$q"
  grep -Eq "approx_percentile\([a-z]+\.cost_usd, 0\.5\)" "$q"
  grep -Eq "approx_percentile\([a-z]+\.cost_usd, 0\.9\)" "$q"
  grep -Eq "row_number\(\) OVER \(PARTITION BY [a-z]+\.day, [a-z]+\.persona ORDER BY [a-z]+\.cost_usd DESC, [a-z]+\.run_id DESC" "$q"
  grep -Eq "cost_rank <= ceil\(" "$q"
  run ! grep -q "cume_dist" "$q"
  grep -q "HAVING max(m.event_date) >= CAST(current_date - INTERVAL '30' DAY" "$q"
  grep -Eq "avg\(CASE WHEN [a-z]+\.hold_applied THEN [a-z]+\.cost_usd END\)" "$q"
  grep -q "AS held_avg_cost_usd" "$q"
  grep -q "AS settled" "$q"
  # every share is computed under the 20-run guard: no ratio appears outside a
  # CASE WHEN count(*) >= 20 THEN
  run python3 - "$q" <<'PY'
import re, sys
sql = "".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
shares = re.findall(r"AS (\w*share\w*)", sql)
assert shares, "no share column"
for col in shares:
    # the column's whole expression: from the previous select-list line to AS
    expr = re.split(r"AS " + col + r"\b", sql)[0].rsplit(",\n", 1)[1].strip()
    assert expr.startswith("CASE WHEN count(*) >= 20 THEN"), (col, expr)
    assert "/" in expr, (col, expr)
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(grep -c "event_date >=" "$q")" -ge 2 ]
  run bash "$SCRIPT" render "$q"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

# The run-features columns (#2883), in the order the query returns them.
RUN_FEATURES_COLS=(persona ring service_version repository workflow run_id run_attempt
  pr_number issue_number cost_usd model_turns tool_calls tool_failures distinct_tools
  bash_share subagent_runs compactions sessions max_context input_tokens output_tokens
  cache_read_tokens duration_min first_event_ts conclusion hold_applied fallback unsettled
  edit_calls termination stage_tier stage_budget_sec stage_elapsed_sec)

@test "run-features: one row per CI run attempt with exactly the issue's columns, in order (#2883)" {
  q="${ATHENA}/queries/run-features.sql"
  [ -f "$q" ]
  run python3 - "$q" "${RUN_FEATURES_COLS[@]}" <<'PY'
import re, sys
sql = "\n".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
final = sql.rsplit("\nSELECT", 1)[1].split("\nFROM", 1)[0]
cols = re.findall(r"(?:AS |\.)(\w+),?\s*$", final, re.M)
assert cols == sys.argv[2:], (cols, sys.argv[2:])
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # CI session events, grouped by the four run keys: one row per run attempt
  grep -q "FROM otel_agent.session_events" "$q"
  grep -q "raw_source = 'ci'" "$q"
  grep -q "GROUP BY e.repository, e.workflow, e.run_id, e.run_attempt" "$q"
  # the measures, from the event names the other queries use
  grep -q "count_if(e.event_name = 'claude_code.api_request') AS model_turns" "$q"
  grep -q "count_if(e.event_name = 'claude_code.tool_result') AS tool_calls" "$q"
  grep -q "count_if(e.event_name = 'claude_code.tool_result' AND e.success = false) AS tool_failures" "$q"
  grep -q "count_if(e.event_name = 'claude_code.subagent_completed') AS subagent_runs" "$q"
  grep -q "count_if(e.event_name = 'claude_code.compaction') AS compactions" "$q"
  # Edit and Write tool results, for the churn detection (#3037)
  grep -Fq "count_if(e.event_name = 'claude_code.tool_result' AND e.tool_name IN ('Edit', 'Write')) AS edit_calls" "$q"
  # max_context as in otel/grafana/sql/prompt-outliers.sql
  grep -Fq "coalesce(e.input_tokens, 0) + coalesce(e.cache_read_tokens, 0) + coalesce(e.cache_creation_tokens, 0) END) AS max_context" "$q"
  # a share of no tool calls is NULL, not a division by zero; cost in cents
  grep -Eq "CASE WHEN [a-z]+\.tool_calls > 0 THEN round\([a-z0-9.]+ \* [a-z]+\.bash_calls / [a-z]+\.tool_calls, [0-9]\) END AS bash_share" "$q"
  grep -Eq "round\([a-z]+\.cost_usd, 2\) AS cost_usd" "$q"
  grep -Eq "date_diff\('millisecond', min\(e\.event_ts\), max\(e\.event_ts\)\)" "$q"
  run bash "$SCRIPT" render "$q"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "run-features: outcomes are LEFT JOINed on all four run keys; no session events, no row (#2883)" {
  q="${ATHENA}/queries/run-features.sql"
  grep -q "FROM otel_agent.run_outcomes" "$q"
  # outcomes are reduced to one row per run before the join, so a run never doubles
  grep -q "GROUP BY o.repository, o.workflow, o.run_id, o.run_attempt" "$q"
  # the run comes from the events; the outcome is optional
  grep -Eq "FROM run_events [a-z]+$" "$q"
  grep -Eq "LEFT JOIN outcomes [a-z]+ ON [a-z]+\.repository = [a-z]+\.repository AND [a-z]+\.workflow = [a-z]+\.workflow AND [a-z]+\.run_id = [a-z]+\.run_id AND [a-z]+\.run_attempt = [a-z]+\.run_attempt" "$q"
  # never an inner join or a right/full join, which would drop or invent runs
  run ! grep -Eq "^\s*(INNER |RIGHT |FULL )?JOIN " "$q"
  run ! grep -Eq "(RIGHT|FULL)( OUTER)? JOIN" "$q"
}

@test "run-features: every table prunes partitions on event_date; the rewrite window is unsettled (#2883)" {
  q="${ATHENA}/queries/run-features.sql"
  # both tables filtered on event_date, the same last-30-days window as the
  # other saved queries: read wider, keep runs whose last event is in the window
  [ "$(grep -c "event_date >= CAST(current_date - INTERVAL '[0-9]*' DAY AS varchar)" "$q")" -ge 2 ]
  grep -q "e.event_date >= CAST(current_date - INTERVAL '32' DAY AS varchar)" "$q"
  grep -q "o.event_date >= CAST(current_date - INTERVAL '32' DAY AS varchar)" "$q"
  grep -q "HAVING max(e.event_date) >= CAST(current_date - INTERVAL '30' DAY AS varchar)" "$q"
  # unsettled: the run's newest partition (events or outcome) is in the 7-day window
  grep -Fq ">= CAST(current_date - INTERVAL '7' DAY AS varchar) AS unsettled" "$q"
  # ... and a run with no outcome record yet is assumed to get one the next day
  grep -Fq "greatest(r.last_event_date, coalesce(o.outcome_date, CAST(CAST(r.last_event_date AS date) + INTERVAL '1' DAY AS varchar)))" "$q"
}

@test "run-features: the README defines every column in one line (#2883)" {
  local c
  for c in "${RUN_FEATURES_COLS[@]}"; do
    grep -Eq "^\| \`${c}\` \| .+ \|$" "${ATHENA}/README.md" || { echo "no definition: $c"; false; }
  done
}

# The run-outliers-mad columns (#2884), in the order the query returns them.
RUN_OUTLIERS_COLS=(row_type baseline persona ring run_kind group_runs repository workflow run_id
  run_attempt pr_number first_event_ts flagged_metrics metric value median mad log_median
  log_mad z_score conclusion hold_applied unsettled)

@test "run-outliers-mad: built on run-features, embedded word for word (#2884)" {
  q="${ATHENA}/queries/run-outliers-mad.sql"
  [ -f "$q" ]
  run python3 - "${ATHENA}/queries/run-features.sql" "$q" <<'PY'
import sys
def body(p):
    return "\n".join(l for l in open(p).read().splitlines() if not l.lstrip().startswith("--"))
rf, mad = body(sys.argv[1]), body(sys.argv[2])
assert rf.startswith("WITH "), rf[:40]
rf = rf[len("WITH "):].rsplit("\nORDER BY", 1)[0]
ctes, final = rf.split("\nSELECT\n", 1)
# run-features' CTEs as they are, then its final SELECT as the run_features CTE
assert ctes + ",\nrun_features AS (\nSELECT\n" + final + "\n)," in mad, "run-features is not embedded verbatim"
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run bash "$SCRIPT" render "$q"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

# The cost-per-outcome columns (#2887), in the order the query returns them.
COST_PER_OUTCOME_COLS=(grain persona repository work_item_kind work_item_number work_items
  attempts successful_attempts held_attempts failed_attempts fallback_attempts
  cost_usd successful_cost_usd cost_per_success_usd cost_to_first_success_usd unsettled)

# _sql_body <file>: the SQL without its full-line -- comments.
_sql_body() {
  grep -v '^[[:space:]]*--' "$1"
}

@test "cost-per-outcome: exactly the issue's columns, in order, at four grains (#2887)" {
  q="${ATHENA}/queries/cost-per-outcome.sql"
  [ -f "$q" ]
  run python3 - "$q" "${COST_PER_OUTCOME_COLS[@]}" <<'PY'
import re, sys
sql = "\n".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
final = sql.rsplit("\nSELECT", 1)[1].split("\nFROM", 1)[0]
cols = re.findall(r"(?:AS |\.)(\w+),?\s*$", final, re.M)
assert cols == sys.argv[2:], (cols, sys.argv[2:])
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # one row per persona, per persona and repository, per work item that
  # reached a success, and per work item that did not (reported separately)
  grep -q "'persona' AS grain" "$q"
  grep -q "'persona_repository' AS grain" "$q"
  grep -q "THEN 'work_item' ELSE 'work_item_no_success' END AS grain" "$q"
  grep -q "GROUP BY u.persona$" "$q"
  grep -q "GROUP BY u.persona, u.repository$" "$q"
  run bash "$SCRIPT" render "$q"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "run-outliers-mad: trailing window parameter, six metrics, persona and persona-and-ring baselines (#2884)" {
  q="${ATHENA}/queries/run-outliers-mad.sql"
  # the window and the z threshold are parameters, default 14 days and 5.0 (#2935)
  grep -Eq "^WITH params AS \(SELECT 14 AS window_days, 5\.0 AS z_threshold\),$" "$q"
  grep -Fq "CAST(f.first_event_ts AS date) >= date_add('day', -p.window_days, current_date)" "$q"
  # the six metrics, each by name and by value
  local m
  for m in cost_usd model_turns tool_calls tool_failures duration_min max_context; do
    grep -Fq "'${m}'" "$q" || { echo "metric name missing: $m"; false; }
    grep -Fq "CAST(w.${m} AS double)" "$q" || { echo "metric value missing: $m"; false; }
  done
  # two baselines: the persona, and the persona with its ring
  grep -Fq "UNNEST(ARRAY['persona', 'persona_ring']) AS g(baseline)" "$q"
  grep -Fq "CASE WHEN g.baseline = 'persona_ring' THEN w.ring END AS ring" "$q"
  # median, then the median of the absolute deviations, over the same group:
  # on the raw value (kept for reading) and on ln(1 + value), which is scored
  # (#2914; the metrics are right-skewed, so a raw-scale z flags the long tail)
  grep -Fq "ln(1 + m.value) AS log_value" "$q"
  grep -Fq "approx_percentile(l.value, 0.5) OVER (PARTITION BY l.baseline, l.persona, l.ring, l.run_kind, l.metric) AS median" "$q"
  grep -Fq "approx_percentile(l.log_value, 0.5) OVER (PARTITION BY l.baseline, l.persona, l.ring, l.run_kind, l.metric) AS log_median" "$q"
  grep -Fq "approx_percentile(abs(c.value - c.median), 0.5) OVER (PARTITION BY c.baseline, c.persona, c.ring, c.run_kind, c.metric) AS mad" "$q"
  grep -Fq "approx_percentile(abs(c.log_value - c.log_median), 0.5) OVER (PARTITION BY c.baseline, c.persona, c.ring, c.run_kind, c.metric) AS log_mad" "$q"
  # mean and standard deviation are not used: a skewed tail drags both
  run ! grep -Eqi "stddev|avg\(" "$q"
}

@test "run-outliers-mad: log-scale robust z-score with a zero-MAD guard and the z_threshold param (#2884, #2914, #2935)" {
  q="${ATHENA}/queries/run-outliers-mad.sql"
  grep -Fq "0.6745 * (s.log_value - s.log_median) / s.log_mad" "$q"
  # the raw median and MAD are for reading only: nothing is divided by them
  run ! grep -Fq "(s.value - s.median)" "$q"
  # both flag conditions (run_flags and the flagged rows) read params.z_threshold;
  # no literal cut-off is left in the SQL
  [ "$(grep -c "abs(z.z_score) >= p.z_threshold" "$q")" -eq 2 ]
  run ! grep -Eq "z_score\) >= [0-9]" "$q"
  [ "$(_sql_body "$q" | grep -c "CROSS JOIN params p")" -eq 3 ]
  # every division by the MAD sits under a guard that the MAD is above 0: when
  # it is 0 there is no z-score, and nothing is divided
  run python3 - "$q" <<'PY'
import re, sys
sql = "\n".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
divs = [m for m in re.finditer(r"/ [a-z]+\.((?:log_)?mad)\b", sql)]
assert divs, "no division by the MAD"
for m in divs:
    line = sql[:m.start()].rsplit("\n", 1)[1]
    assert re.search(r"CASE WHEN .*[a-z]+\." + m.group(1) + r" > 0 .*THEN", line), line
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "run-outliers-mad: both baselines are split by run kind, derived here and not in run-features (#2935)" {
  q="${ATHENA}/queries/run-outliers-mad.sql"
  # pr when the run has a PR, issue when it has only an issue, none otherwise
  grep -Fq "CASE WHEN w.pr_number IS NOT NULL THEN 'pr' WHEN w.issue_number IS NOT NULL THEN 'issue' ELSE 'none' END AS run_kind" "$q"
  # run-features stays as it is: the drift test above holds it verbatim
  run ! grep -q "run_kind" "${ATHENA}/queries/run-features.sql"
  # every baseline window (median, MAD, the run counts) partitions by run kind,
  # so the 20-run minimum is per persona + run kind and persona + ring + run kind
  run python3 - "$q" <<'PY'
import re, sys
sql = "\n".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
parts = re.findall(r"OVER \(PARTITION BY ([^)]*)\)", sql)
assert len(parts) == 6, parts
for p in parts:
    a = p.split(".")[0]
    assert p == f"{a}.baseline, {a}.persona, {a}.ring, {a}.run_kind, {a}.metric", p
small = sql.split("'too_few_runs' AS row_type", 1)[1]
assert "GROUP BY s.baseline, s.persona, s.ring, s.run_kind\n" in small, small
for side in sql.split("\nUNION ALL\n"):
    sel = side.rsplit("\nSELECT\n", 1)[1].split("\nFROM", 1)[0]
    assert re.search(r"^  [sz]\.run_kind,$", sel, re.M), sel
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "run-outliers-mad: the run_flags join is null-safe on every run key (#2884)" {
  q="${ATHENA}/queries/run-outliers-mad.sql"
  for k in repository workflow run_id run_attempt; do
    grep -Fq "r.${k} IS NOT DISTINCT FROM z.${k}" "$q"
  done
  # no plain equality left between the run_flags alias and the scored rows
  ! grep -Eq "r\.(repository|workflow|run_id|run_attempt) = z\." "$q" || false
}

@test "run-outliers-mad: a group under 20 runs flags nothing and reports its run count only (#2884)" {
  q="${ATHENA}/queries/run-outliers-mad.sql"
  # the run count is per baseline group, the same partition as the median
  grep -Fq "count(*) OVER (PARTITION BY l.baseline, l.persona, l.ring, l.run_kind, l.metric) AS group_runs" "$q"
  # no z-score at all under 20 runs, so no flag can come from a small group
  run python3 - "$q" <<'PY'
import re, sys
sql = "\n".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
expr = re.split(r"AS z_score\b", sql)[0].rsplit("\n", 1)[1]
assert "s.group_runs >= 20" in expr and expr.strip().startswith("CASE WHEN"), expr
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # a small group gets one row: its key and run count, nothing about any run
  run python3 - "$q" <<'PY'
import sys
sql = "\n".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
small = sql.split("'too_few_runs' AS row_type", 1)[1].split("\nUNION ALL", 1)[0]
assert "HAVING max(s.group_runs) < 20" in small, small
sel = small.split("\nFROM", 1)[0]
# every column after group_runs is NULL: no run, metric or outcome leaks out
after = sel.split("AS group_runs,", 1)[1]
items = [i.strip() for i in after.split(",") if i.strip()]
assert items and all(i.startswith("NULL AS ") for i in items), items
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "run-outliers-mad: output columns, in order, on both row types (#2884)" {
  q="${ATHENA}/queries/run-outliers-mad.sql"
  run python3 - "$q" "${RUN_OUTLIERS_COLS[@]}" <<'PY'
import re, sys
sql = "\n".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
parts = sql.split("\nUNION ALL\n")
assert len(parts) == 2, len(parts)
for p in parts:
    # the last top-level SELECT of each side of the UNION
    sel = p.rsplit("\nSELECT\n", 1)[1].split("\nFROM", 1)[0]
    cols = re.findall(r"(?:AS |\.)(\w+),?\s*$", sel, re.M)
    assert cols == sys.argv[2:], (cols, sys.argv[2:])
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # unsettled, conclusion and hold_applied are run-features' own
  grep -Fq "w.conclusion, w.hold_applied, w.unsettled" "$q"
}

@test "run-outliers-mad: the README registers it and says why MAD, not mean and standard deviation (#2884)" {
  local r="${ATHENA}/README.md" c
  grep -q "(./queries/run-outliers-mad.sql)" "$r"
  grep -q "render otel/athena/queries/run-outliers-mad.sql)" "$r"
  grep -q "^## Run outliers (median and MAD)$" "$r"
  grep -q "top 10% of runs carried 49% of the cost" "$r"
  grep -q "#2791" "$r"
  # the z-score is on ln(1 + x), and the README says so (#2914)
  section="$(awk '/^## Run outliers \(median and MAD\)$/{p=1; next} /^## /{p=0} p' "$r")"
  grep -Fq 'ln(1 + x)' <<< "$section"
  grep -Eq '^\| `z_score` \| .*log scale' <<< "$section"
  # the run-kind split and the threshold, with the measured shares (#2935)
  grep -Fq 'z_threshold' <<< "$section"
  grep -Fq '`|z| ≥ 5.0`' <<< "$section"
  grep -Fq '| PR runs (`pr_number` set) | 1200 | 0.43 | 2.4 | $0.16 | $0.36 | 5 |' <<< "$section"
  grep -Fq '| Issue runs (`issue_number` only) | 243 | 1.3 | 20.1 | $0.35 | $2.33 | 10 |' <<< "$section"
  grep -Fq '| **persona + run kind** | **5.0** | **57** | **3.8%** |' <<< "$section"
  grep -Eq '^\| `run_kind` \| .*`pr`.*`issue`.*`none`' <<< "$section"
  run ! grep -Fq '≥ 3.5' <<< "$section"
  for c in "${RUN_OUTLIERS_COLS[@]}"; do
    grep -Eq "^\| \`${c}\` \| .+ \|$" "$r" || { echo "no definition: $c"; false; }
  done
}

@test "cost-per-outcome: built on the run-features definitions, line for line (#2887)" {
  q="${ATHENA}/queries/cost-per-outcome.sql"
  # the run_events and outcomes CTEs are run-features' own, trimmed to the
  # columns this query needs: every line of them appears in run-features.sql
  run python3 - "$q" "${ATHENA}/queries/run-features.sql" <<'PY'
import sys
sql = [l.rstrip() for l in open(sys.argv[1]) if not l.lstrip().startswith("--")]
rf = {l.rstrip() for l in open(sys.argv[2])}
start = sql.index("WITH run_events AS (")
end = sql.index("),", sql.index("outcomes AS (")) + 1
shared = [l for l in sql[start:end] if l.strip()]
assert len(shared) > 20, shared
missing = [l for l in shared if l not in rf]
assert not missing, missing
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q "FROM otel_agent.session_events e" "$q"
  grep -q "FROM otel_agent.run_outcomes o" "$q"
  grep -Eq "LEFT JOIN outcomes o ON o.repository = r.repository AND o.workflow = r.workflow AND o.run_id = r.run_id AND o.run_attempt = r.run_attempt" "$q"
  run ! grep -Eq "(RIGHT|FULL)( OUTER)? JOIN|INNER JOIN" "$q"
  # the same unsettled rule as run-features
  grep -Fq "greatest(r.last_event_date, coalesce(o.outcome_date, CAST(CAST(r.last_event_date AS date) + INTERVAL '1' DAY AS varchar)))" "$q"
  grep -Fq ">= CAST(current_date - INTERVAL '7' DAY AS varchar) AS unsettled" "$q"
}

@test "cost-per-outcome: success is conclusion success with no hold; held, failed and fallback counted apart (#2887)" {
  q="${ATHENA}/queries/cost-per-outcome.sql"
  grep -Fq "coalesce(o.conclusion = 'success' AND o.hold_applied = false, false) AS success" "$q"
  grep -Fq "coalesce(o.hold_applied, false) AS held" "$q"
  grep -Fq "coalesce(o.conclusion <> 'success', false) AS failed" "$q"
  grep -Fq "coalesce(o.fallback, false) AS fallback" "$q"
  grep -q "count_if(u.success) AS successful_attempts" "$q"
  grep -q "count_if(u.held) AS held_attempts" "$q"
  grep -q "count_if(u.failed) AS failed_attempts" "$q"
  grep -q "count_if(u.fallback) AS fallback_attempts" "$q"
  grep -q "sum(CASE WHEN u.success THEN u.cost_usd END) AS successful_cost_usd" "$q"
}

@test "cost-per-outcome: no ratio for a group under 20 attempts (#2882 rule) (#2887)" {
  q="${ATHENA}/queries/cost-per-outcome.sql"
  grep -Fq "CASE WHEN g.attempts >= 20 THEN round(g.cost_usd / nullif(g.successful_attempts, 0), 2) END AS cost_per_success_usd" "$q"
  # that is the only division in the query: no other ratio escapes the guard
  [ "$(_sql_body "$q" | grep -c ' / ')" -eq 1 ]
  # a sum over too few runs is fine; a share, rate or percentile is not
  run ! grep -Eiq "approx_percentile|avg\(|share|_rate" <(_sql_body "$q")
}

@test "cost-per-outcome: work items count every attempt and the cost up to the first success (#2887)" {
  q="${ATHENA}/queries/cost-per-outcome.sql"
  # a work item is the PR, else the issue, within a repository
  grep -Fq "CASE WHEN r.pr_number IS NOT NULL THEN 'pr' WHEN r.issue_number IS NOT NULL THEN 'issue' END AS work_item_kind" "$q"
  grep -Fq "coalesce(r.pr_number, r.issue_number) AS work_item_number" "$q"
  # attempts in the order they ran; the cost to reach the first success
  # includes that attempt and every one before it
  grep -Fq "row_number() OVER (PARTITION BY u.work_item_key ORDER BY u.first_event_ts, u.run_id, u.run_attempt) AS attempt_no" "$q"
  grep -Fq "min(CASE WHEN a.success THEN a.attempt_no END) OVER (PARTITION BY a.work_item_key) AS first_success_attempt" "$q"
  grep -Fq "sum(CASE WHEN a.attempt_no <= a.first_success_attempt THEN a.cost_usd END) AS cost_to_first_success_usd" "$q"
  grep -Fq "WHEN w.successful_attempts > 0 THEN 'work_item' ELSE 'work_item_no_success' END AS grain" "$q"
  # a run with no PR and no issue is in the persona rows only
  grep -q "WHERE u.work_item_key IS NOT NULL" "$q"
}

@test "cost-per-outcome: a private repository is one 'private' row, never a name or number (#2887)" {
  q="${ATHENA}/queries/cost-per-outcome.sql"
  # fail closed: only a listed public repository keeps its name; any other,
  # a NULL one, and every -ghsa- advisory fork read 'private'
  grep -Fq "CASE WHEN contains(p.names, r.repository) AND NOT regexp_like(r.repository, '-ghsa-') THEN r.repository ELSE 'private' END AS repository" "$q"
  run python3 - "$q" <<'PY'
import re, sys
sql = "\n".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
m = re.search(r"public_repositories AS \(\s*SELECT ARRAY\[(.*?)\] AS names", sql, re.S)
assert m, "no public_repositories allowlist"
names = re.findall(r"'([^']*)'", m.group(1))
assert names, "empty allowlist"
assert len(names) == len(set(names)), "duplicate"
for n in names:
    assert re.fullmatch(r"combsmith/[A-Za-z0-9._-]+", n), n
    assert "-ghsa-" not in n, n
# the raw repository leaves the runs CTE only inside the internal work-item key
runs = sql.split("\nruns AS (", 1)[1].split("\n),", 1)[0]
raw = [l.strip() for l in runs.splitlines()
       if "r.repository" in l and not l.lstrip().startswith("LEFT JOIN outcomes")]
assert len(raw) == 2, raw
assert any("AS repository" in l for l in raw), raw
assert any("AS work_item_key" in l for l in raw), raw
rest = sql.split("\nruns AS (", 1)[1].split("\n),", 1)[1]
assert "r.repository" not in rest, "raw repository used after runs"
# the key groups attempts; it is never returned
final = sql.rsplit("\nSELECT", 1)[1].split("\nFROM", 1)[0]
assert "work_item_key" not in final
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # a private work item's kind and number are dropped, so all of them fold
  # into one row per grain
  grep -Fq "CASE WHEN w.repository <> 'private' THEN w.work_item_kind END AS work_item_kind" "$q"
  grep -Fq "CASE WHEN w.repository <> 'private' THEN w.work_item_number END AS work_item_number" "$q"
  grep -q "GROUP BY w.grain, w.repository, w.work_item_kind, w.work_item_number" "$q"
}

@test "cost-per-outcome: the README defines every column and the private rule (#2887)" {
  local c section
  section="$(awk '/^## /{on = ($0 ~ /^## Cost per successful outcome/)} on' "${ATHENA}/README.md")"
  [ -n "$section" ]
  for c in "${COST_PER_OUTCOME_COLS[@]}"; do
    grep -Eq "^\| \`${c}\` \| .+ \|$" <<< "$section" || { echo "no definition: $c"; false; }
  done
  grep -q "public_repositories" <<< "$section"
  grep -q "list-price estimate" <<< "$section"
}

@test "saved query: tool loops, failure streaks and retries per session, ordered by event_sequence (#2886)" {
  q="${ATHENA}/queries/tool-loops.sql"
  [ -f "$q" ]
  # session_events only: every FROM a table reads it, never metrics or outcomes
  grep -q "FROM otel_agent.session_events" "$q"
  run ! grep -Eq "otel_agent\.(metrics|run_outcomes|raw_otlp|factory_runs)" "$q"
  # the floors are parameters with the issue's defaults, and a session is
  # reported when it reaches any one of them (and that measure's persona p99:
  # see the persona-relative test below)
  grep -Eq "^  SELECT 8 AS min_same_tool_run, 4 AS min_failure_streak, 6 AS min_retries_after_failure, 20 AS min_persona_sessions$" "$q"
  grep -Eq "longest_same_tool_run >= [a-z]+\.min_same_tool_run" "$q"
  grep -Eq "OR \([a-z]+\.longest_failure_streak >= [a-z]+\.min_failure_streak" "$q"
  grep -Eq "OR \([a-z]+\.retries_after_failure >= [a-z]+\.min_retries_after_failure" "$q"
  run ! grep -Eq "\b(8|4|6) (AND|OR)\b|>= (8|4|6)\b" "$q"
  # every window runs over one session in time_unix_nano, event_sequence order, and nothing else
  run python3 - "$q" <<'PY'
import re, sys
sql = "\n".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
overs = re.findall(r"OVER \((.*?)\)(?:\s|,|$)", sql, re.S)
assert len(overs) >= 7, overs
for o in overs:
    o = " ".join(o.split())
    assert re.match(r"PARTITION BY [a-z]+\.session_id(, [a-z_.()]+)? ORDER BY [a-z]+\.time_unix_nano, [a-z]+\.event_sequence( ROWS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING)?$", o), o
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # an event with no sequence number has no place in the order: left out
  grep -q "e.event_sequence IS NOT NULL" "$q"
  # (a) same-tool runs and (b) failure streaks are gaps-and-islands over
  # consecutive tool_result events; (c) looks back exactly 3 events for a failed
  # tool result and counts the model turn when its next tool call is that tool
  grep -q "event_name = 'claude_code.tool_result'" "$q"
  grep -q "event_name = 'claude_code.api_request'" "$q"
  grep -Eq "GROUP BY [a-z]+\.session_id, [a-z]+\.tool_name, [a-z]+\.result_rn - [a-z]+\.tool_rn" "$q"
  grep -Eq "GROUP BY [a-z]+\.session_id, [a-z]+\.result_rn - [a-z]+\.outcome_rn" "$q"
  grep -Eq "success = false" "$q"
  for n in 1 2 3; do
    grep -Eq "lag\([a-z]+\.failed_tool, ${n}\) OVER" "$q"
  done
  run ! grep -Eq "lag\([a-z]+\.failed_tool, [4-9]\)" "$q"
  grep -Eq "next_tool IN \(([a-z]+\.failed_[123]_back(, |\))){3}" "$q"
  # names, flags, order and timing only: no command text or tool input (the
  # collector drops them; otel/collector.yaml)
  run ! grep -Eiq "attributes|full_command|bash_command|tool_parameters|tool_input|command" \
    <(grep -v '^ *--' "$q")
  # every column the issue asks for
  run python3 - "$q" <<'PY'
import re, sys
sql = "\n".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
final = sql.rsplit("\nSELECT", 1)[1].split("\nFROM", 1)[0]
cols = re.findall(r"(?:AS |\.)(\w+),?\s*$", final, re.M)
want = ["raw_source", "repository", "workflow", "persona", "run_id", "run_attempt",
        "session_id", "longest_same_tool_run", "longest_failure_streak",
        "retries_after_failure", "cost_usd", "model_turns", "loop_tool_names",
        "failure_streak_tool_names", "retry_tool_names"]
missing = [c for c in want if c not in cols]
assert not missing, (missing, cols)
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # cost rounded to cents (AGENTS.md#cost-reporting); partition pruning
  grep -Eq "round\(.*cost_usd, 2\)" "$q"
  grep -q "event_date >= CAST(current_date - INTERVAL '31' DAY" "$q"
  run bash "$SCRIPT" render "$q"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "tool-loops: each threshold is the fixed floor and the persona's p99; under 20 sessions the floor only (#2914)" {
  q="${ATHENA}/queries/tool-loops.sql"
  local m
  for m in longest_same_tool_run longest_failure_streak retries_after_failure; do
    # the persona's p99 of the measure over every session in the window
    grep -Fq "approx_percentile(x.${m}, 0.99) AS ${m}_p99" "$q" || { echo "no p99: $m"; false; }
    # the run kind's p99, else the persona's, else NULL (floor only) under
    # min_persona_sessions substantive sessions (#3026)
    grep -Fq "CASE WHEN k.kind_sessions >= p.min_persona_sessions THEN k.${m}_p99" "$q" \
      || { echo "no kind baseline: $m"; false; }
    grep -Fq "WHEN b.persona_sessions >= p.min_persona_sessions THEN b.${m}_p99 END AS ${m}_p99" "$q" \
      || { echo "no 20-session rule: $m"; false; }
    # flagged at or above both the floor and the persona p99
    grep -Fq "(x.${m} >= p.min_${m#longest_}" "$q" || { echo "no floor: $m"; false; }
    grep -Fq "AND x.${m} >= coalesce(x.${m}_p99, 0))" "$q" || { echo "no p99 condition: $m"; false; }
  done
  # the baseline is per persona and ingest source, joined null-safe (a laptop session can have no persona)
  grep -Fq "GROUP BY x.raw_source, x.persona" "$q"
  grep -Fq "GROUP BY x.raw_source, x.persona, x.run_kind" "$q"
  grep -Fq "k.raw_source IS NOT DISTINCT FROM x.raw_source" "$q"
  # only substantive sessions make the baseline: both groupings filter on it (#3026)
  [ "$(grep -Fc "WHERE x.tool_results >= p.min_same_tool_run" "$q")" -eq 2 ]
  grep -Fq "b.raw_source IS NOT DISTINCT FROM x.raw_source" "$q"
  grep -Fq "b.persona IS NOT DISTINCT FROM x.persona" "$q"
  # each p99 is output next to its measure, then the persona's session count
  run python3 - "$q" <<'PY2'
import re, sys
sql = "\n".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
final = sql.rsplit("\nSELECT", 1)[1].split("\nFROM", 1)[0]
cols = re.findall(r"(?:AS |\.)(\w+),?\s*$", final, re.M)
for m in ("longest_same_tool_run", "longest_failure_streak", "retries_after_failure"):
    i = cols.index(m)
    assert cols[i + 1] == m + "_p99", (m, cols)
assert "persona_sessions" in cols, cols
assert "run_kind" in cols and "tool_results" in cols, cols
PY2
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run bash "$SCRIPT" render "$q"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "tool-loops: the README documents the persona-relative thresholds and the p99 columns (#2914)" {
  local r="${ATHENA}/README.md" c
  section="$(awk '/^## Tool loops$/{p=1; next} /^## /{p=0} p' "$r")"
  [ -n "$section" ] || { echo "no Tool loops section"; false; }
  grep -q "p99" <<< "$section"
  grep -q "20 sessions" <<< "$section"
  for c in longest_same_tool_run longest_same_tool_run_p99 longest_failure_streak longest_failure_streak_p99 \
    retries_after_failure retries_after_failure_p99 persona_sessions run_kind tool_results; do
    grep -Eq "^\| \`${c}\` \| .+ \|$" <<< "$section" || { echo "no definition: $c"; false; }
  done
}

# The work-item-churn columns (#3037), in the order the query returns them.
WORK_ITEM_CHURN_COLS=(week_start repository work_item_kind work_item_number runs cost_usd
  no_edit_runs no_edit_share short_runs short_run_share unsettled)

@test "work-item-churn: per work item and 7-day week, runs, cost and the two shares, in order (#3037)" {
  q="${ATHENA}/queries/work-item-churn.sql"
  [ -f "$q" ]
  run python3 - "$q" "${WORK_ITEM_CHURN_COLS[@]}" <<'PY'
import re, sys
sql = "\n".join(l for l in open(sys.argv[1]) if not l.lstrip().startswith("--"))
final = sql.rsplit("\nSELECT", 1)[1].split("\nFROM", 1)[0]
cols = re.findall(r"(?:AS |\.)(\w+),?\s*$", final, re.M)
assert cols == sys.argv[2:], (cols, sys.argv[2:])
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # a run is a run-features row: the same keys and the same measures
  run python3 - "$q" "${ATHENA}/queries/run-features.sql" <<'PY'
import sys
churn, rf = (open(p).read().splitlines() for p in sys.argv[1:3])
for want in ("AS pr_number", "AS issue_number", "AS cost_usd", "AS model_turns", "AS edit_calls",
             "GROUP BY e.repository, e.workflow, e.run_id, e.run_attempt"):
    line = [l for l in churn if want in l][0]
    assert line in rf, line
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # a 7-day week from Monday, by the run's first event
  grep -Fq "date_trunc('week', r.first_event_ts)" "$q"
  grep -Fq "count_if(w.edit_calls = 0)" "$q"
  grep -Fq "count_if(w.model_turns <= 2)" "$q"
  # the PR the run carries, else its issue; a run with neither is no work item
  grep -Fq "coalesce(r.pr_number, r.issue_number) IS NOT NULL" "$q"
  grep -Eq "round\(.*cost_usd.*, 2\) AS cost_usd" "$q"
  grep -q "raw_source = 'ci'" "$q"
  grep -q "e.event_date >= CAST(" "$q"
  run bash "$SCRIPT" render "$q"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "work-item-churn: the README defines every column (#3037)" {
  local c section
  section="$(awk '/^## /{p=0} /^## Work-item churn/{p=1} p' "${ATHENA}/README.md")"
  [ -n "$section" ]
  for c in "${WORK_ITEM_CHURN_COLS[@]}"; do
    grep -Eq "^\| \`${c}\` \| .+ \|$" <<< "$section" || { echo "no definition: $c"; false; }
  done
}

# ---------------------------------------------------------------------------
# hooks-soak.sql (#3131): run in SQLite, on days taken from the query's own window
# ---------------------------------------------------------------------------

# _hooks_soak: run the Python on stdin with q (the SQLite harness), START and END
# (the query's two dates), add(), hook(), rows() and hooks() defined. It must print ok.
_hooks_soak() {
  { cat <<'PY'
import datetime
import re
import otel_athena_sqlite as q
START, END = re.search(r"event_date BETWEEN '(\d{4}-\d\d-\d\d)' AND '(\d{4}-\d\d-\d\d)'", q.translate("hooks-soak.sql")).groups()
day = lambda d, n: str(datetime.date.fromisoformat(d) + datetime.timedelta(days=n))
db = q.connect()
def add(run_id, date=START, **kw):
    q.outcome(db, run_id, date, **{"intent": "fix-reviews", **kw})
def hook(ms, event="Stop", n=1, date=START, **kw):
    attrs = {k: v for k, v in (("hook_event", event), ("total_duration_ms", ms)) if v is not None}
    for _ in range(n):
        q.request(db, "s", 0, **{"day": date, "ring": "stable", "attributes": q.json.dumps(attrs),
                                 "event_name": "claude_code.hook_execution_complete", **kw})
def hooks():
    return {(r["ring"], r["hook_event"]): (r["hook_executions"], r["hook_p95_ms"]) for r in q.run(db, "hooks-soak.sql")}
def rows():
    got = q.run(db, "hooks-soak.sql")
    by = {r["ring"]: r for r in got}
    assert len(by) == len(got), got
    return by
PY
    cat
    echo 'print("ok")'
  } > "${T}/hooks_soak.py"
  PYTHONPATH="${REPO_ROOT}/tests" PYTHONDONTWRITEBYTECODE=1 run python3 "${T}/hooks_soak.py"
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

@test "hooks-soak.sql: a handoff's two rows are one pass; a re-run attempt is its own; one row per ring and one overall" {
  _hooks_soak <<'PY'
# the dispatch row has the engine facts, the push row the hook's: either order
add(1, rate_limit_source="structured", time_unix_nano=1)
add(1, cc_blocks=1, cc_verdict="applied", time_unix_nano=2)
add(1, run_attempt=2, cc_blocks=0, cc_verdict="no-changes")
add(2, ring="ring0", cc_blocks=2, cc_verdict="partial")
add(3, ring=None, cc_blocks=0, cc_verdict="applied")
by = rows()
assert set(by) == {"(all)", "stable", "ring0", "(none)"}, by
s, a = by["stable"], by["(all)"]
assert (s["fix_reviews_passes"], s["blocked_passes"], s["self_corrected_passes"], s["unknown_block_passes"]) == (2, 1, 1, 0), s
assert (s["rate_limited_runs"], s["structured_only_runs"]) == (1, 1), s
assert (a["fix_reviews_passes"], a["blocked_passes"], a["self_corrected_passes"], a["rate_limited_runs"]) == (4, 2, 1, 1), a
PY
}

@test "hooks-soak.sql: a null cc_blocks is unknown, not 0, and stays out of the rate and the mean" {
  _hooks_soak <<'PY'
# 20 blocked passes: 9 applied, 11 not (one with no verdict); 4 of them blocked twice
for i in range(20):
    add(i, cc_blocks=2 if i < 4 else 1, cc_verdict="applied" if i < 9 else None if i == 9 else "not-applied")
add(100, cc_blocks=0, cc_verdict="applied")
for i in range(200, 205):
    add(i, cc_verdict="applied")
# the claim-correction hook runs on fix-reviews only
add(300, intent="fix-ci", cc_blocks=5, cc_verdict="applied")
add(301, intent=None)
s = rows()["stable"]
assert (s["fix_reviews_passes"], s["blocked_passes"], s["unknown_block_passes"]) == (26, 20, 5), s
assert (s["self_corrected_passes"], s["self_correction_rate"]) == (9, 0.45), s
assert s["continuations_per_blocked_pass"] == 1.2, s
PY
}

@test "hooks-soak.sql: a share needs a denominator of 20, per row; the counts are always shown" {
  _hooks_soak <<'PY'
for i in range(19):
    add(i, cc_blocks=1, cc_verdict="applied", rate_limit_source="structured")
shares = ("self_correction_rate", "continuations_per_blocked_pass", "structured_share")
s = rows()["stable"]
assert (s["blocked_passes"], s["self_corrected_passes"], s["rate_limited_runs"]) == (19, 19, 19), s
assert [s[c] for c in shares] == [None] * 3, s
# the twentieth is on another ring: only the overall row has enough
add(19, ring="ring1", cc_blocks=1, cc_verdict="failed", rate_limit_source="regex")
by = rows()
assert [by["(all)"][c] for c in shares] == [0.95, 1.0, 0.95], by
for ring in ("stable", "ring1"):
    assert [by[ring][c] for c in shares] == [None] * 3, by
PY
}

@test "hooks-soak.sql: structured share is (structured + both) / all, over every intent" {
  _hooks_soak <<'PY'
sources = ["structured"] * 15 + ["both"] * 4 + ["regex"] * 6
for i, source in enumerate(sources):
    add(i, intent=("issue", "fix-ci", "fix-reviews")[i % 3], rate_limit_source=source)
add(100)
s = rows()["stable"]
assert (s["rate_limited_runs"], s["structured_only_runs"], s["both_runs"], s["regex_only_runs"]) == (25, 15, 4, 6), s
assert s["structured_share"] == 0.76, s
PY
}

@test "hooks-soak.sql: only dev-lead records in the window count, both dates included; settled follows the window end for every row" {
  _hooks_soak <<'PY'
add(1, day(START, -1))
add(2, START)
add(3, END, ring="next")
add(4, day(END, 1))
add(5, persona="pr-review")
q.TODAY = datetime.date.fromisoformat(day(END, 7))
by = rows()
assert (by["(all)"]["fix_reviews_passes"], by["stable"]["fix_reviews_passes"], by["next"]["fix_reviews_passes"]) == (2, 1, 1), by
# every row waits for the window end; END is still the oldest day the daily conversion rewrites
assert [bool(by[r]["settled"]) for r in ("(all)", "stable", "next")] == [False, False, False], by
q.TODAY = datetime.date.fromisoformat(day(END, 8))
assert all(r["settled"] for r in rows().values())
PY
}

@test "hooks-soak.sql: p95 hook overhead per ring and hook event, null under 20 timed events (#3172)" {
  _hooks_soak <<'PY'
add(1)
hook("100", n=19)
assert hooks() == {(r, e): (19, None) for r in ("(all)", "stable") for e in ("(all)", "Stop")}, hooks()
# text sorts "900" above "3000"; the values must compare as numbers
hook("3000")
hook("900", "StopFailure", n=20, ring="next")
hook("5", None, ring=None)
got = hooks()
assert got[("stable", "Stop")] == (20, 100), got
assert got[("next", "StopFailure")] == got[("next", "(all)")] == (20, 900), got
assert got[("(none)", "(none)")] == (1, None), got
assert got[("(all)", "(all)")] == (41, 900), got
hook("3000", n=20)
assert hooks()[("stable", "Stop")] == (40, 3000), hooks()
# the run measures are on the ring's own row only
by = {(r["ring"], r["hook_event"]): r for r in q.run(db, "hooks-soak.sql")}
assert by[("stable", "(all)")]["fix_reviews_passes"] == 1, by
for key in (("stable", "Stop"), ("next", "(all)")):
    assert by[key]["fix_reviews_passes"] is None, by
assert [k for k in by][:2] == [("(all)", "(all)"), ("(all)", "(none)")], list(by)
PY
}

@test "hooks-soak.sql: only dev-lead's timed hook events in the window count toward the overhead (#3172)" {
  _hooks_soak <<'PY'
add(1)
assert hooks() == {(r, "(all)"): (0, None) for r in ("(all)", "stable")}, hooks()
hook("7", date=START)
hook("7", date=END)
hook("9", date=day(START, -1))
hook("9", date=day(END, 1))
hook("9", persona="pr-review")
hook("9", event_name="claude_code.hook_execution_start")
hook(None, n=30)  # collected before the collector kept the timing
hook("x")
assert hooks() == {(r, e): (2, None) for r in ("(all)", "stable") for e in ("(all)", "Stop")}, hooks()
PY
}

@test "hooks-soak.sql: prunes on event_date, divides as double, and names the thresholds and the overhead source" {
  local q="${ATHENA}/queries/hooks-soak.sql" header
  run bash "$SCRIPT" render "$q"
  [ "$status" -eq 0 ]
  # each table is read once, on the same literal window (#3172 added session_events)
  [ "$(grep -c "FROM otel_agent\." <<< "$output")" -eq 2 ]
  [ "$(grep -Ec "WHERE [oe]\.event_date BETWEEN '[0-9-]{10}' AND '[0-9-]{10}'" <<< "$output")" -eq 2 ]
  [ "$(grep -Eo "BETWEEN '[0-9-]{10}' AND '[0-9-]{10}'" <<< "$output" | sort -u | wc -l)" -eq 1 ]
  # five date literals: start and end twice, and the same end in the settled test
  [ "$(grep -Eo "'[0-9]{4}-[0-9]{2}-[0-9]{2}'" <<< "$(grep -v '^--' "$q")" | wc -l)" -eq 5 ]
  [ "$(grep -Eo "AND '[0-9-]{10}'" <<< "$output" | grep -Eo "[0-9-]{10}" | sort -u)" = "$(grep -Eo "'[0-9-]{10}' < CAST" <<< "$output" | grep -Eo "[0-9-]{10}")" ]
  # In Trino 1.0 * a / b on bigints is a decimal with ONE digit: 0.95 would read 0.9 or 1.0
  run ! grep -Eq "1\.0 \*" <<< "$output"
  header="$(grep '^--' "$q")"
  for t in "#2820" "40%" "15%" "1.2" "95%" "2 s" total_duration_ms; do
    grep -qF -- "$t" <<< "$header" || { echo "header does not name: $t"; false; }
  done
}

@test "readme: the hooks-soak columns are the query's, in order, each with a definition" {
  local section want got
  section="$(awk '/^## /{p=0} /^## Hooks soak/{p=1} p' "${ATHENA}/README.md")"
  got="$(sed -nE 's/^\| `([a-z0-9_]+)` \| .+ \|$/\1/p' <<< "$section")"
  want="$(PYTHONPATH="${REPO_ROOT}/tests" PYTHONDONTWRITEBYTECODE=1 python3 -c '
import otel_athena_sqlite as q
print("\n".join(c[0] for c in q.connect().execute(q.translate("hooks-soak.sql")).description))')"
  [ -n "$want" ]
  [ "$got" = "$want" ] || { diff <(echo "$want") <(echo "$got"); false; }
}

@test "readme: every saved query is listed and registered" {
  local q name
  for q in "${ATHENA}"/queries/*.sql; do
    name="$(basename "$q")"
    grep -q "(./queries/${name})" "${ATHENA}/README.md" || { echo "not listed: $name"; false; }
    grep -q "render otel/athena/queries/${name})" "${ATHENA}/README.md" || { echo "not registered: $name"; false; }
  done
}

# ===========================================================================
# script: window, validation, dry-run
# ===========================================================================

@test "script: the daily window is the previous 7 event dates, raw dt one day before to 7 days after" {
  export PARQUET_TODAY=2026-12-10
  run bash "$SCRIPT" convert
  [ "$status" -eq 0 ]
  [[ "$output" == *"event dates 2026-12-03 .. 2026-12-09"* ]]
  [[ "$output" == *"raw dt 2026-12-02 .. 2026-12-16"* ]]
}

@test "script: a named event date rewrites that one partition" {
  export PARQUET_TODAY=2026-12-10 PARQUET_EVENT_DATE=2026-11-01
  run bash "$SCRIPT" convert
  [ "$status" -eq 0 ]
  [[ "$output" == *"event dates 2026-11-01 .. 2026-11-01"* ]]
  [[ "$output" == *"raw dt 2026-10-31 .. 2026-11-08"* ]]
}

@test "script: the window crosses a month and a year boundary" {
  export PARQUET_TODAY=2027-01-02
  run bash "$SCRIPT" convert
  [ "$status" -eq 0 ]
  [[ "$output" == *"event dates 2026-12-26 .. 2027-01-01"* ]]
}

@test "script: rejects an event date that is not a real YYYY-MM-DD" {
  local d
  for d in "2026-13-01" "2026-12-1" "2026-12-01' OR '1'='1" "yesterday"; do
    PARQUET_EVENT_DATE="$d" run bash "$SCRIPT" convert
    [ "$status" -eq 2 ] || { echo "accepted: $d"; false; }
  done
  [ ! -s "$AWS_LOG" ]
}

@test "script: rejects a bucket name that is not a plain S3 bucket name" {
  local b
  for b in "Bad_Bucket" "b'; DROP TABLE x; --" "a/b" "ab"; do
    OTEL_S3_BUCKET="$b" PARQUET_DRY_RUN=false run bash "$SCRIPT" convert
    [ "$status" -eq 2 ] || { echo "accepted: $b"; false; }
  done
  [ ! -s "$AWS_LOG" ]
}

@test "script: rejects a lookback outside 1..31 days" {
  PARQUET_LOOKBACK_DAYS=0 run bash "$SCRIPT" convert
  [ "$status" -eq 2 ]
  PARQUET_LOOKBACK_DAYS=32 run bash "$SCRIPT" convert
  [ "$status" -eq 2 ]
  PARQUET_LOOKBACK_DAYS=x run bash "$SCRIPT" convert
  [ "$status" -eq 2 ]
}

@test "script: dry-run is the default and makes no aws call" {
  export OTEL_S3_BUCKET=example-bucket PARQUET_TODAY=2026-12-10
  run bash "$SCRIPT" convert
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY-RUN"* ]]
  [[ "$output" == *"session_events"*"metrics"*"run_outcomes"* ]]
  [ ! -s "$AWS_LOG" ]
}

@test "script: live without a bucket falls back to dry-run" {
  export PARQUET_DRY_RUN=false
  run bash "$SCRIPT" convert
  [ "$status" -eq 0 ]
  [[ "$output" == *"DRY-RUN"* ]]
  [ ! -s "$AWS_LOG" ]
}

@test "script: render substitutes every upper-case placeholder and keeps the projection template" {
  export OTEL_S3_BUCKET=example-bucket
  run bash "$SCRIPT" render "$(_ddl_for raw_otlp)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"s3://example-bucket/raw/source=\${source}/dt=\${dt}/"* ]]
  run ! grep -Eq '\$\{[A-Z_]+\}' <<< "$output"
}

@test "script: render refuses a file outside otel/athena" {
  export OTEL_S3_BUCKET=example-bucket
  printf 'SELECT 1\n' > "${T}/x.sql"
  run bash "$SCRIPT" render "${T}/x.sql"
  [ "$status" -eq 2 ]
}

# ===========================================================================
# script: live
# ===========================================================================

@test "script: live drops, deletes and re-inserts each table's 7 partitions, in that order" {
  export OTEL_S3_BUCKET=example-bucket PARQUET_DRY_RUN=false PARQUET_TODAY=2026-12-10
  run bash "$SCRIPT" convert
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # 3 tables x (1 drop + 1 insert) queries
  [ "$(find "$AWS_Q" -name '*.sql' | wc -l)" -eq 6 ]
  local t n=0 d
  for t in "${PARQUET_TABLES[@]}"; do
    n=$((n + 1)); drop="$(cat "${AWS_Q}/${n}.sql")"
    [[ "$drop" == "ALTER TABLE otel_agent.${t} DROP IF EXISTS PARTITION (event_date = '2026-12-03')"* ]]
    [[ "$drop" == *"PARTITION (event_date = '2026-12-09')" ]]
    n=$((n + 1)); ins="$(cat "${AWS_Q}/${n}.sql")"
    [[ "$ins" == *"INSERT INTO otel_agent.${t} ("* ]]
    [[ "$ins" == *"r.dt BETWEEN '2026-12-02' AND '2026-12-16'"* ]]
    [[ "$ins" == *"event_date BETWEEN '2026-12-03' AND '2026-12-09'"* ]]
    run ! grep -Eq '\$\{[A-Z_]+\}' "${AWS_Q}/${n}.sql"
    for d in 2026-12-03 2026-12-04 2026-12-05 2026-12-06 2026-12-07 2026-12-08 2026-12-09; do
      grep -qxF "s3 rm s3://example-bucket/parquet/${t}/event_date=${d}/ --recursive --only-show-errors" "$AWS_LOG"
    done
  done
  # the deletes for a table come after its drop and before its insert
  run python3 - "$AWS_LOG" <<'PY'
import sys
lines = open(sys.argv[1]).read().splitlines()
starts = [i for i, l in enumerate(lines) if l.startswith("athena start-query-execution")]
assert len(starts) == 6, starts
for k, t in enumerate(["session_events", "metrics", "run_outcomes"]):
    drop, ins = starts[2 * k], starts[2 * k + 1]
    rms = [i for i, l in enumerate(lines) if l.startswith(f"s3 rm s3://example-bucket/parquet/{t}/")]
    assert len(rms) == 7 and all(drop < i < ins for i in rms), (t, drop, ins, rms)
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # every delete stays under parquet/<table>/event_date=<date>/
  run bash -c "grep '^s3 rm' '$AWS_LOG' | grep -Ev '^s3 rm s3://example-bucket/parquet/(session_events|metrics|run_outcomes)/event_date=[0-9]{4}-[0-9]{2}-[0-9]{2}/ --recursive --only-show-errors$'"
  [ -z "$output" ]
  # every query runs in the workgroup
  [ "$(grep -c -- '--work-group otel ' "$AWS_LOG")" -eq 6 ]
}

@test "script: live reports bytes scanned and the Athena cost in cents (10 MB minimum per query)" {
  export OTEL_S3_BUCKET=example-bucket PARQUET_DRY_RUN=false PARQUET_TODAY=2026-12-10
  run bash "$SCRIPT" convert
  [ "$status" -eq 0 ]
  [[ "$output" == *"session_events: scanned 1048576 bytes"* ]]
  # 3 INSERTs billed at the 10 MB minimum each; the DDL drops are not billed
  [[ "$output" == *"billed 31457280 bytes"* ]]
  [[ "$output" =~ Athena\ scan\ cost\ this\ run:\ \$0\.00 ]]
}

@test "script: the cost prints in cents and keeps the byte totals and rate" {
  export OTEL_S3_BUCKET=example-bucket PARQUET_DRY_RUN=false PARQUET_TODAY=2026-12-10
  run bash "$SCRIPT" convert
  [ "$status" -eq 0 ]
  [[ "$output" =~ Athena\ scan\ cost\ this\ run:\ \$[0-9]+\.[0-9]{2}\ \(scanned\ 3145728\ bytes,\ billed\ 31457280\ bytes\ at\ \$[0-9.]+\ per\ TB\) ]]
}

# A copy of the script and otel/athena under $T/repo, so a template can be broken.
_broken_copy() {
  mkdir -p "${T}/repo/scripts"
  cp "$SCRIPT" "${T}/repo/scripts/"
  cp -r "${REPO_ROOT}/otel" "${T}/repo/otel"
}

@test "script: an unreadable template stops the run before any partition is dropped" {
  _broken_copy
  # a directory in place of the file: grep exits 2 for every user, root included
  rm "${T}/repo/otel/athena/convert/metrics.sql"
  mkdir "${T}/repo/otel/athena/convert/metrics.sql"
  export OTEL_S3_BUCKET=example-bucket PARQUET_DRY_RUN=false PARQUET_TODAY=2026-12-10
  run bash "${T}/repo/scripts/otel-parquet.sh" convert
  [ "$status" -eq 2 ]
  [[ "$output$stderr" != *"ALTER TABLE"* ]]
  [ ! -s "$AWS_LOG" ]
}

@test "script: a template that renders empty stops the run before any partition is dropped" {
  _broken_copy
  printf -- '-- only a comment\n' > "${T}/repo/otel/athena/convert/run_outcomes.sql"
  export OTEL_S3_BUCKET=example-bucket PARQUET_DRY_RUN=false PARQUET_TODAY=2026-12-10
  run bash "${T}/repo/scripts/otel-parquet.sh" convert
  [ "$status" -eq 2 ]
  [ ! -s "$AWS_LOG" ]
}

@test "script: a cancelled INSERT's scanned bytes are counted in the cost" {
  export OTEL_S3_BUCKET=example-bucket PARQUET_DRY_RUN=false PARQUET_TODAY=2026-12-10
  export AWS_CANCEL_MATCH="INSERT INTO otel_agent.metrics"
  run bash "$SCRIPT" convert
  [ "$status" -eq 1 ]
  [[ "$output" == *"metrics: FAILED (insert): CANCELLED"* ]]
  # three INSERTs at the 10 MB minimum: two succeeded, one cancelled
  [[ "$output" == *"billed 31457280 bytes"* ]]
  [[ "$output" != *"cost is incomplete"* ]]
}

@test "script: a failed INSERT fails the run, names the table, and the other tables still run" {
  export OTEL_S3_BUCKET=example-bucket PARQUET_DRY_RUN=false PARQUET_TODAY=2026-12-10
  export AWS_FAIL_MATCH="INSERT INTO otel_agent.metrics"
  run bash "$SCRIPT" convert
  [ "$status" -eq 1 ]
  [[ "$output" == *"metrics: FAILED"*"SYNTAX_ERROR"* ]]
  [ "$(find "$AWS_Q" -name '*.sql' | wc -l)" -eq 6 ]
  grep -q 'INSERT INTO otel_agent.run_outcomes' "${AWS_Q}/6.sql"
}

@test "script: a denial message is printed scrubbed of account IDs, ARNs and S3 URIs" {
  export OTEL_S3_BUCKET=example-bucket PARQUET_DRY_RUN=false PARQUET_TODAY=2026-12-10
  export AWS_FAIL_MATCH="INSERT INTO otel_agent.metrics"
  export AWS_REASON="AccessDenied: arn:aws:sts::123456789012:assumed-role/otel-parquet/x cannot read s3://secret-bucket/raw/a"
  run bash "$SCRIPT" convert
  [ "$status" -eq 1 ]
  [[ "$output" == *"metrics: FAILED"*"AccessDenied"* ]]
  [[ "$output" == *"<arn>"* ]]
  [[ "$output" == *"s3://<bucket>/..."* ]]
  [[ "$output" != *"123456789012"* ]]
  [[ "$output" != *"secret-bucket"* ]]
}

@test "script: a failed drop skips that table's delete and insert" {
  export OTEL_S3_BUCKET=example-bucket PARQUET_DRY_RUN=false PARQUET_TODAY=2026-12-10
  export AWS_FAIL_MATCH="ALTER TABLE otel_agent.session_events"
  run bash "$SCRIPT" convert
  [ "$status" -eq 1 ]
  run ! grep -q 'parquet/session_events/' "$AWS_LOG"
  run ! grep -rq 'INSERT INTO otel_agent.session_events' "$AWS_Q"
}

@test "script: a query that never finishes is stopped and fails the run" {
  export OTEL_S3_BUCKET=example-bucket PARQUET_DRY_RUN=false PARQUET_TODAY=2026-12-10
  export AWS_HANG_MATCH="INSERT INTO otel_agent.run_outcomes" ATHENA_MAX_POLLS=3
  run bash "$SCRIPT" convert
  [ "$status" -eq 1 ]
  grep -q '^athena stop-query-execution --query-execution-id q6' "$AWS_LOG"
  [[ "$output" == *"run_outcomes: FAILED"*"timed out"* ]]
}

@test "script: ddl runs every DDL file, in name order, with the bucket substituted" {
  export OTEL_S3_BUCKET=example-bucket PARQUET_DRY_RUN=false
  run bash "$SCRIPT" ddl
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  n_files="$(find "${ATHENA}/ddl" -name '*.sql' | wc -l)"
  [ "$(find "$AWS_Q" -name '*.sql' | wc -l)" -eq "$n_files" ]
  grep -q 'CREATE DATABASE IF NOT EXISTS otel_agent' "${AWS_Q}/1.sql"
  run ! grep -rEq '\$\{[A-Z_]+\}' "$AWS_Q"
  grep -rq "s3://example-bucket/parquet/" "$AWS_Q"
}

@test "script: ddl adds the columns an existing table lacks, with their types, and nothing else (#3039)" {
  export OTEL_S3_BUCKET=example-bucket PARQUET_DRY_RUN=false
  GLUE_MISSING='ttft_ms|effort' run bash "$SCRIPT" ddl
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run grep -rhF 'ALTER TABLE' "$AWS_Q"
  [ "$output" = 'ALTER TABLE otel_agent.session_events ADD COLUMNS (ttft_ms bigint, effort string)' ]
  # a failed look-up is a failure, not "nothing missing"
  GLUE_FAIL=1 run bash "$SCRIPT" ddl
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAILED"* && "$output" != *"arn:aws"* ]]
}

@test "script: convert touches no partition of a table that lacks a column, and says how to add it (#3039)" {
  export OTEL_S3_BUCKET=example-bucket PARQUET_DRY_RUN=false PARQUET_TODAY=2026-12-10
  GLUE_MISSING='ttft_ms' run bash "$SCRIPT" convert
  [ "$status" -eq 1 ]
  [[ "$output" == *"session_events: FAILED"*"ttft_ms"*"otel-parquet.sh ddl"* ]]
  run ! grep -rq 'otel_agent.session_events' "$AWS_Q"
  run ! grep -q 'parquet/session_events/' "$AWS_LOG"
  # the other tables are still converted
  grep -rq 'INSERT INTO otel_agent.metrics' "$AWS_Q"
  : > "$AWS_LOG"
  GLUE_FAIL=1 run bash "$SCRIPT" convert
  [ "$status" -eq 1 ]
  run ! grep -q '^s3 rm' "$AWS_LOG"
}

# ===========================================================================
# workflow and role
# ===========================================================================

@test "workflow: one daily convert job, environment otel-parquet, id-token only there, off the hour" {
  run python3 - "$WORKFLOW" <<'PY'
import sys, yaml
w = yaml.safe_load(open(sys.argv[1]))
assert w["permissions"] == {}, w["permissions"]
jobs = w["jobs"]
assert list(jobs) == ["convert"], list(jobs)
j = jobs["convert"]
assert j["environment"] == "otel-parquet", j.get("environment")
assert j["permissions"] == {"contents": "read", "id-token": "write"}, j["permissions"]
on = w[True] if True in w else w["on"]
assert "workflow_dispatch" in on
crons = [c["cron"] for c in on["schedule"]]
assert len(crons) == 1, crons
minute, hour, dom, mon, dow = crons[0].split()
assert minute not in ("0", "00") and minute.isdigit(), crons
assert hour.isdigit() and (dom, mon, dow) == ("*", "*", "*"), crons  # once a day
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "workflow: pinned credentials action, role and bucket as secrets, dispatch inputs only via env" {
  grep -Eq 'uses: aws-actions/configure-aws-credentials@[0-9a-f]{40}( |$)' "$WORKFLOW"
  grep -q 'role-to-assume: ${{ secrets.OTEL_PARQUET_ROLE_ARN }}' "$WORKFLOW"
  grep -q 'OTEL_S3_BUCKET: ${{ secrets.OTEL_S3_BUCKET }}' "$WORKFLOW"
  grep -q 'mask-aws-account-id: true' "$WORKFLOW"
  run ! grep -Eq 'vars\.OTEL_PARQUET_ROLE_ARN|vars\.OTEL_S3_BUCKET|arn:aws:|[0-9]{12}' "$WORKFLOW"
  # the event_date input reaches the script through env, never spliced into run:
  run ! grep -Eq '^\s*run:.*inputs\.' "$WORKFLOW"
  grep -q 'PARQUET_EVENT_DATE: ${{ inputs.event_date }}' "$WORKFLOW"
  grep -q 'bash scripts/otel-parquet.sh convert' "$WORKFLOW"
}

@test "foundation: the otel-parquet role trusts its own Environment subject, not the shipper's, and cannot write raw/" {
  [ "$(yq '.Resources.ParquetRole.Properties.RoleName' "$FOUNDATION")" = "otel-parquet" ]
  # a second OIDC principal, separated by trust: the two subjects differ
  parquet_sub="$(yq '.Resources.ParquetRole.Properties.AssumeRolePolicyDocument.Statement[0].Condition.StringEquals."token.actions.githubusercontent.com:sub"' "$FOUNDATION")"
  shipper_sub="$(yq '.Resources.ShipperRole.Properties.AssumeRolePolicyDocument.Statement[0].Condition.StringEquals."token.actions.githubusercontent.com:sub"' "$FOUNDATION")"
  [[ "$parquet_sub" == *'${ParquetEnvironment}'* ]]
  [[ "$shipper_sub" == *'${ShipperEnvironment}'* ]]
  [ "$parquet_sub" != "$shipper_sub" ]
  [ "$(yq '.Parameters.ParquetEnvironment.Default' "$FOUNDATION")" = "otel-parquet" ]
  [ "$(yq '.Parameters.ParquetEnvironment.Default' "$FOUNDATION")" != "$(yq '.Parameters.ShipperEnvironment.Default' "$FOUNDATION")" ]
  yq '.Resources.ParquetRole.Properties.PermissionsBoundary' "$FOUNDATION" | grep -q 'desk-otel-boundary'
  run python3 - <<PY
import json, subprocess
doc = json.loads(subprocess.check_output(["yq", "-o=json",
    ".Resources.ParquetRole.Properties.Policies", "$FOUNDATION"]))
stmts = [s for p in doc for s in p["PolicyDocument"]["Statement"]]
def res(s):
    r = s["Resource"]; r = r if isinstance(r, list) else [r]
    return [str(x) for x in r]
writes = ("s3:PutObject", "s3:DeleteObject")
for s in stmts:
    acts = s["Action"] if isinstance(s["Action"], list) else [s["Action"]]
    if any(a in writes for a in acts):
        for r in res(s):
            assert "/parquet/" in r or "/athena-results/" in r, (s["Sid"], r)
    assert "*" not in acts, s["Sid"]
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "foundation: the Athena workgroup enforces its result location and a per-query scan cap" {
  wg='.Resources.AthenaWorkGroup.Properties'
  [ "$(yq "${wg}.Name" "$FOUNDATION")" = "otel" ]
  [ "$(yq "${wg}.WorkGroupConfiguration.EnforceWorkGroupConfiguration" "$FOUNDATION")" = "true" ]
  cap="$(yq "${wg}.WorkGroupConfiguration.BytesScannedCutoffPerQuery" "$FOUNDATION")"
  [[ "$cap" =~ ^[0-9]+$ ]] && [ "$cap" -ge 10485760 ]
  yq "${wg}.WorkGroupConfiguration.ResultConfiguration.OutputLocation" "$FOUNDATION" | grep -q 'athena-results/'
  [ "$(yq '.Resources.GlueDatabase.Properties.DatabaseInput.Name' "$FOUNDATION")" = "otel_agent" ]
}
