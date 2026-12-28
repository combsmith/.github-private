#!/usr/bin/env bats
# Tests for laptop sessions in the weekly OTel report (#3043, part of #2882):
# otel/athena/queries/laptop-sessions.sql, scripts/otel/laptop_sessions.py (the
# section and the threshold rule) and the laptop detection, off by default.
#
# The query runs in SQLite (tests/otel_athena_sqlite.py). No network.
# Run:
#   scripts/test-local.sh tests/otel_laptop_sessions.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/otel-anomaly-report.sh"
  PY="${REPO_ROOT}/scripts/otel/anomaly_report.py"
  FIX="${REPO_ROOT}/tests/fixtures/otel-anomaly-report"
  CONFIG="${REPO_ROOT}/otel/anomaly-thresholds.json"
  T="$BATS_TEST_TMPDIR"
  IN="${T}/in"
  OUT="${T}/out"
  CSV="${IN}/laptop-sessions.csv"
  mkdir -p "$IN"
  cp "$FIX"/* "$IN/"
  export ANOMALY_TODAY=2026-12-21
  export PYTHONPATH="${REPO_ROOT}/tests:${REPO_ROOT}/scripts/otel" PYTHONDONTWRITEBYTECODE=1
  unset ANOMALY_DRY_RUN ANOMALY_INPUT_DIR
}

build() {
  ANOMALY_INPUT_DIR="$IN" run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

section() { awk '/^## /{p=0} /^## Laptop sessions/{p=1} p' "${OUT}/report.md"; }

# detect_with <jq filter over the detection's config, which is turned on first>
detect_with() {
  jq ".detections.laptop.enabled = true | .detections.laptop |= (${1:-.})" "$CONFIG" > "${T}/config.json"
  python3 "$PY" detect --dir "$OUT" --start 2026-11-30 --end 2026-12-13 --week 2026-12-21 \
    --config "${T}/config.json" > "${T}/candidates.json"
}

keys() { jq -r '.candidates[].key | select(startswith("laptop:"))' "${1:-${T}/candidates.json}" | sort; }

plan_with() {
  jq -n --arg b "$2" '[{number: 5, title: "OTel anomaly report 2026-12-14", body: $b}]' > "${T}/reports.json"
  echo '[]' > "${T}/none.json"
  python3 "$PY" plan --candidates "$1" --issues "${3:-${T}/none.json}" --reports "${T}/reports.json" \
    --prs "${T}/none.json" --week 2026-12-21 --today 2026-12-21 --repo combsmith/.github-private > "${T}/plan.json"
}

# ---------------------------------------------------------------------------
# the query
# ---------------------------------------------------------------------------

@test "laptop-sessions.sql: requests and cost per settled week, session and agent type; laptops only" {
  run python3 - <<'PY'
import hashlib
import otel_athena_sqlite as q
db = q.connect()
def lap(sid, day, **kw):
    q.request(db, sid, 0, day=day, raw_source="laptop", persona="desk:secret-repo", repository="o/secret-repo", **kw)
lap("s1", "2026-12-13", cost_usd=1.5)
lap("s1", "2026-12-07", cost_usd=2.0)
lap("s1", "2026-12-08", cost_usd=4.0, agent_name="sf-lane")
lap("s1", "2026-12-06", cost_usd=8.0)                      # the week before
lap("s2", "2026-11-30", cost_usd=None)                     # a request with no cost is still a request
lap("s2", "2026-11-09", cost_usd=3.0)                      # the oldest baseline day
lap("new", "2026-12-14", cost_usd=99)                      # not settled
lap("old", "2026-11-08", cost_usd=99)                      # before the baseline
lap("s1", "2026-12-13", cost_usd=99, event_name="claude_code.tool_result")
q.request(db, "ci", 0, day="2026-12-10", cost_usd=99)      # CI
rows = q.run(db, "laptop-sessions.sql")
h = {s: hashlib.sha256(s.encode()).hexdigest()[:10] for s in ("s1", "s2")}
got = {(r["weeks_ago"], r["session_hash"], r["agent_type"]): (r["first_day"], r["requests"], r["cost_usd"]) for r in rows}
assert got == {
    (0, h["s1"], "main"): ("2026-12-07", 2, 3.5),
    (0, h["s1"], "sf-lane"): ("2026-12-08", 1, 4.0),
    (1, h["s1"], "main"): ("2026-12-06", 1, 8.0),
    (1, h["s2"], "main"): ("2026-11-30", 1, 0),
    (4, h["s2"], "main"): ("2026-11-09", 1, 3.0),
}, got
assert "secret" not in str(rows) and "desk" not in str(rows), rows
print("ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

# ---------------------------------------------------------------------------
# the section
# ---------------------------------------------------------------------------

@test "report: cost per agent type, fan-out per session and the top sessions by cost" {
  build
  s="$(section)"
  # sf-lane: 400 + 415 + 20 over the two weeks; the newest week 815 against a median week of 20
  grep -qxF '| sf-lane | 3 | 18,700 | $835.00 | $815.00 | $20.00 |' <<< "$s" || { echo "$s"; false; }
  grep -qxF '| main | 9 | 1,250 | $170.50 | $107.50 | $60.00 |' <<< "$s" || { echo "$s"; false; }
  # costliest first
  [ "$(grep -n '^| sf-lane ' <<< "$s" | cut -d: -f1)" -lt "$(grep -n '^| main ' <<< "$s" | cut -d: -f1)" ]
  grep -qxF '| `aaaaaaaa01` | 2026-12-08 | $460.00 | 300 | 9,000 | 30.0 | sf-lane ($400.00) |' <<< "$s" || { echo "$s"; false; }
  # a session in both weeks is one row, from its first day
  grep -qxF '| `aaaaaaaa03` | 2026-12-04 | $13.00 | 100 | 40 | 0.4 | Explore ($2.50) |' <<< "$s" || { echo "$s"; false; }
  [ "$(grep '^| `' <<< "$s" | head -n 1 | cut -d'`' -f2)" = aaaaaaaa01 ]
  [[ "$s" == *"list-price estimate"* ]]
}

@test "report: a session with no main request has no fan-out ratio, and one with no subagent has 0" {
  printf '"weeks_ago","session_hash","agent_type","first_day","requests","cost_usd"\n"0","c1","sf-lane","2026-12-08","5","9"\n"0","c2","main","2026-12-08","5","3"\n' > "$CSV"
  build
  grep -qxF '| `c1` | 2026-12-08 | $9.00 | 0 | 5 | n/a | sf-lane ($9.00) |' <<< "$(section)" || { section; false; }
  grep -qxF '| `c2` | 2026-12-08 | $3.00 | 5 | 0 | 0.0 | none |' <<< "$(section)" || { section; false; }
}

@test "report: a failed or missing query is said, and no laptop session is no section" {
  rm "$CSV"
  build
  [[ "$(section)" == *"Not run: not in the input directory"* ]]
  [ "$(jq '.ran.laptop' "${OUT}/candidates.json")" = false ]
  head -n 1 "${FIX}/laptop-sessions.csv" > "$CSV"
  build
  [ -z "$(section)" ]
}

@test "privacy: an agent name that is not a plain name is folded into (other)" {
  printf '"0","c1","jane@example.com","2026-12-08","5","9"\n"0","c1","/Users/jane/x","2026-12-08","5","9"\n"0","c1","a b|c","2026-12-08","5","9"\n' >> "$CSV"
  build
  grep -qxF '| (other) | 1 | 15 | $27.00 | $27.00 | $0.00 |' <<< "$(section)" || { section; false; }
  run ! grep -rqi 'jane' "${OUT}/report.md" "${OUT}/candidates.json"
}

@test "privacy: the query reads no identity column and returns the session only as a hash" {
  sql="$(grep -v '^ *--' "${REPO_ROOT}/otel/athena/queries/laptop-sessions.sql")"
  run ! grep -Eq 'persona|repository|attributes|prompt_id|user|host|run_id' <<< "$sql"
  [ "$(grep -c 'session_id' <<< "$sql")" -eq 2 ]
  grep -q 'sha256(to_utf8(session_id))' <<< "$sql"
}

# ---------------------------------------------------------------------------
# the detection
# ---------------------------------------------------------------------------

@test "detection: off by default; the report lists what it would have filed" {
  [ "$(jq '.detections.laptop.enabled' "$CONFIG")" = false ]
  build
  [ -z "$(keys "${OUT}/candidates.json")" ]
  s="$(section)"
  [[ "$s" == *"The detection is off"* ]] || { echo "$s"; false; }
  grep -q '^- agent type `sf-lane`: \$815.00 in the newest week, 40.8x' <<< "$s" || { echo "$s"; false; }
  grep -q '^- session `aaaaaaaa01`: \$460.00 in the newest week, 46.0x' <<< "$s" || { echo "$s"; false; }
  # off is not "analysis not run"
  plan_with "${OUT}/candidates.json" x
  jq -r .report_section "${T}/plan.json" > "${T}/s.md"
  grep -q 'Off in the config, so it files nothing: Laptop sessions' "${T}/s.md"
  run ! grep -q 'not run.*Laptop sessions' "${T}/s.md"
}

@test "detection: once on, files per agent type and session, with evidence that names no CI run" {
  build
  detect_with
  [ "$(keys | tr '\n' ' ')" = "laptop:agent:sf-lane laptop:session:aaaaaaaa01 laptop:session:aaaaaaaa02 " ] || { keys; false; }
  jq -e '.candidates[] | select(.key == "laptop:agent:sf-lane") | .impact_usd == 795' "${T}/candidates.json"
  jq -r '.candidates[] | select(.key == "laptop:agent:sf-lane") | .evidence' "${T}/candidates.json" > "${T}/ev.md"
  grep -q 'aaaaaaaa02' "${T}/ev.md"
  run ! grep -q 'settled CI runs' "${T}/ev.md"
  plan_with "${T}/candidates.json" x
  jq -e '[.create[].key] | index("laptop:agent:sf-lane")' "${T}/plan.json"
  jq -r .report_section "${T}/plan.json" | grep -q '^| Laptop sessions | 0 | 0 |'
}

@test "detection: the floor and the ratio both have to be reached" {
  build
  detect_with '.min_cost_usd = 815'
  [ "$(keys)" = "laptop:agent:sf-lane" ]
  detect_with '.min_cost_usd = 815.01'
  [ -z "$(keys)" ]
  detect_with '.min_ratio_to_median = 46'                  # 460 against a median session of 10
  [ "$(keys | grep -c session)" -eq 1 ]
  detect_with '.min_ratio_to_median = 46.1'
  [ -z "$(keys)" ]
}

@test "detection: an agent type with no spend in most baseline weeks has a median of 0, so the floor decides" {
  sed -i '/"[1234]",.*"sf-lane"/d' "$CSV"
  build
  detect_with
  keys | grep -qx 'laptop:agent:sf-lane'
  grep -q '^- agent type `sf-lane`: \$815.00 in the newest week, new' <<< "$(section)" || { section; false; }
}

@test "detection: too little baseline judges nothing, and says so" {
  sed -i '/^"[34]",/d' "$CSV"                              # 2 baseline weeks, 13 sessions
  build
  detect_with
  [ -z "$(keys)" ]
  [ "$(jq -c '.unevaluated_prefixes | map(select(startswith("laptop:")))' "${T}/candidates.json")" = '["laptop:agent:","laptop:session:"]' ]
  [[ "$(section)" == *"Not judged"* ]]
}

@test "detection: an open issue goes quiet only while the detection is on" {
  jq -n '[{number: 9, title: "x", state: "OPEN", closedAt: null, createdAt: "2026-11-30T08:00:00Z", labels: [{name: "otel-anomaly"}],
    body: "<!-- otel-anomaly key=laptop:agent:Explore -->\n<!-- otel-anomaly-last-flagged 2026-11-30 -->"}]' > "${T}/issues.json"
  build
  plan_with "${OUT}/candidates.json" '<!-- otel-anomaly-quiet laptop:agent:Explore=2 -->' "${T}/issues.json"
  [ "$(jq -c '[.close[].number]' "${T}/plan.json")" = '[]' ]
  detect_with
  plan_with "${T}/candidates.json" '<!-- otel-anomaly-quiet laptop:agent:Explore=2 -->' "${T}/issues.json"
  [ "$(jq -c '[.close[].number]' "${T}/plan.json")" = '[9]' ]
}

@test "config: a missing section, a non-boolean enabled or a negative floor exits 2" {
  build
  local f
  for f in 'del(.detections.laptop)' '.detections.laptop.enabled = "no"' '.detections.laptop.min_cost_usd = -1'; do
    jq "$f" "$CONFIG" > "${T}/bad.json"
    run python3 "$PY" detect --dir "$OUT" --start 2026-11-30 --end 2026-12-13 --week 2026-12-21 --config "${T}/bad.json"
    [ "$status" -eq 2 ] || { echo "$f: $output"; false; }
    [[ "$output" == *"laptop"* ]] || { echo "$f: $output"; false; }
  done
}

# ---------------------------------------------------------------------------
# docs and ci
# ---------------------------------------------------------------------------

@test "docs and ci: every column is defined; the fixture has the query's columns; the OTel job runs this suite" {
  local c s
  s="$(awk '/^## /{p=0} /^## Laptop sessions/{p=1} p' "${REPO_ROOT}/otel/athena/README.md")"
  for c in $(head -n 1 "${FIX}/laptop-sessions.csv" | tr -d '"' | tr , ' '); do
    grep -q "^| .*\`${c}\`.* |" <<< "$s" || { echo "no definition: $c"; false; }
  done
  run python3 -c 'import otel_athena_sqlite as q
db = q.connect(); q.request(db, "s", 0, raw_source="laptop")
print(",".join(q.run(db, "laptop-sessions.sql")[0]))'
  [ "$output" = "$(head -n 1 "${FIX}/laptop-sessions.csv" | tr -d '"')" ] || { echo "$output"; false; }
  grep -q 'tests/otel_laptop_sessions.bats' "${REPO_ROOT}/.github/workflows/lint.yml"
}
