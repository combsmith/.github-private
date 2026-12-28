#!/usr/bin/env bats
# Tests for the prompt cache in the weekly OTel report (#3040, part of #2882):
# otel/athena/queries/prompt-cache.sql, the two cache series of
# persona-daily-series.sql and changepoints.py, scripts/otel/prompt_cache.py
# (the TTL rule and the report section), the cachettl detection, and the
# dashboard's write $ share tile and session inter-arrival panel.
#
# The queries run in SQLite (tests/otel_athena_sqlite.py). No network.
# Run:
#   scripts/test-local.sh tests/otel_prompt_cache.bats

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

section() { awk '/^## /{p=0} /^## Prompt cache/{p=1} p' "${OUT}/report.md"; }

keys() { jq -r '.candidates[].key' "${OUT}/candidates.json"; }

# plan_with <report body>: the plan for the built candidates, given last week's report.
plan_with() {
  jq -n --arg b "$1" '[{number: 5, title: "OTel anomaly report 2026-12-14", body: $b}]' > "${T}/reports.json"
  echo '[]' > "${T}/none.json"
  python3 "$PY" plan --candidates "${OUT}/candidates.json" --issues "${2:-${T}/none.json}" --reports "${T}/reports.json" \
    --prs "${T}/none.json" --week 2026-12-21 --today 2026-12-21 --repo combsmith/.github-private > "${T}/plan.json"
}

# ---------------------------------------------------------------------------
# the queries
# ---------------------------------------------------------------------------

@test "prompt-cache.sql: hit ratio, write \$ share, turn-1 median, rebuilds and the 5m/1h split per persona and model" {
  run python3 - <<'PY'
import otel_athena_sqlite as q
db = q.connect()
split5, split1 = dict(cache_creation_5m_tokens=1000, cache_creation_1h_tokens=0), dict(cache_creation_5m_tokens=0, cache_creation_1h_tokens=1000)
# 20 sessions, a day's half hour apart: turn 1 writes 1000, turn 2 reads it back
for i in range(20):
    q.request(db, f"s{i}", i * 1800, wr=1000, **split5)
    q.request(db, f"s{i}", i * 1800 + 60, rd=1000)
    q.request(db, f"s{i}", i * 1800 + 61, rd=5, wr=77, agent_name="Explore")   # no part of turn 1 or the gaps
# 5m session: 6 minutes idle, then rewritten: a rebuild; a second pause that still read everything is not
q.request(db, "s0", 60 + 360, rd=0, wr=1000, **split5)
q.request(db, "s0", 60 + 360 + 400, rd=1000)
# 1h sessions: 6 minutes idle is inside the lifetime, 61 is not. The TTL is reported, or implied by the cost
q.request(db, "h1", 50000, wr=1000, ttl="1h", model="hour", **split1)
q.request(db, "h1", 50360, rd=100, wr=1000, ttl="1h", model="hour", **split1)
q.request(db, "h2", 60000, wr=1000, ttl="1h", model="hour")
q.request(db, "h2", 63700, rd=100, wr=1000, ttl="1h", model="hour")
# outside the 14 settled days, not CI, and a model with no price
q.request(db, "new", 0, wr=9999, day="2026-12-14")
q.request(db, "old", 0, wr=9999, day="2026-11-29")
q.request(db, "desk", 0, wr=9999, raw_source="laptop")
q.request(db, "u", 0, wr=100, model="unpriced", cost_usd=0.5)
rows = {r["model"]: r for r in q.run(db, "prompt-cache.sql") if r["grain"] == "persona_model"}
assert set(rows) == {"m", "hour", "unpriced"}, rows
m = rows["m"]
assert (m["requests"], m["sessions"], m["turn1_sessions"], m["p50_turn1_write_tokens"]) == (62, 20, 20, 1000), m
assert m["rebuilds_over_ttl"] == 1, m
assert (m["write_tokens"], m["write_5m_tokens"], m["write_1h_tokens"]) == (22540, 21000, 0), m
assert m["hit_ratio"] == round(21100 / 43640, 3), m
assert m["write_cost_share"] == round(22540 * 2.5 / (22540 * 2.5 + 21100 * 0.2), 3), m
h = rows["hour"]
assert h["rebuilds_over_ttl"] == 1 and h["write_1h_tokens"] == 2000, h
assert h["p50_turn1_write_tokens"] is None, h                              # under 20 sessions
assert h["write_cost_share"] == round(4000 * 4 / (4000 * 4 + 200 * 0.2), 3), h
assert rows["unpriced"]["write_cost_share"] is None and rows["unpriced"]["cost_usd"] == 0.5, rows
print("ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

@test "prompt-cache.sql: the persona row splits requests and re-read tokens by the gap before them" {
  run python3 - <<'PY'
import otel_athena_sqlite as q
db = q.connect()
q.request(db, "a", 0, wr=1000)                       # nothing before it: over 60 minutes
q.request(db, "a", 100, rd=1000, wr=200)             # under 5: 1000 re-read
q.request(db, "a", 1000, rd=0, wr=1300)              # 15 minutes: 1200 could have been re-read
q.request(db, "a", 1000 + 3700, rd=0, wr=1300)       # over 60: nothing
q.request(db, "b", 4800, rd=400, wr=600)             # another session 100 s later shares a 400-token prefix
q.request(db, "c", 4800 + 600, rd=0, wr=1000)        # 10 minutes later: the 400 would have been re-read under 1h
q.request(db, "x", 5500, rd=0, wr=50, persona="qa-lead")   # another persona's gap is its own
rows = {r["persona"]: r for r in q.run(db, "prompt-cache.sql") if r["grain"] == "persona"}
d = rows["dev-lead"]
assert (d["gaps_under_5m"], d["gaps_5_60m"], d["gaps_over_60m"]) == (2, 2, 2), d
assert (d["cacheable_tokens"], d["reread_under_5m_tokens"], d["reread_5_60m_tokens"]) == (6800, 1400, 1600), d
assert d["sessions"] == 3 and d["input_usd_per_mtok"] == 2.0, d
assert rows["qa-lead"]["gaps_over_60m"] == 1 and rows["qa-lead"]["reread_under_5m_tokens"] == 0, rows
print("ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

@test "persona-daily-series.sql: the day's cache-write \$ share and median turn-1 write tokens" {
  run python3 - <<'PY'
import otel_athena_sqlite as q
db = q.connect()
for i, wr in enumerate((1000, 2000, 9000)):
    q.request(db, f"s{i}", i * 100, wr=wr, inp=100)
    q.request(db, f"s{i}", i * 100 + 10, rd=wr, wr=50, ttl="1h")
    q.request(db, f"s{i}", i * 100 + 5, wr=7, agent_name="Explore")
q.request(db, "u", 900, wr=100, model="unpriced", cost_usd=0.5, day="2026-12-06")
rows = {r["day"]: r for r in q.run(db, "persona-daily-series.sql")}
d = rows["2026-12-05"]
assert (d["runs"], d["cache_sessions"], d["p50_turn1_write_tokens"]) == (3, 3, 2000), d
write = 12000 * 2.5 + 150 * 4 + 21 * 2.5
assert d["cache_write_cost_share"] == round(write / (write + 300 * 2 + 12000 * 0.2), 3), d
assert rows["2026-12-06"]["cache_write_cost_share"] is None and rows["2026-12-06"]["cache_sessions"] == 1, rows
print("ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

@test "render: \${claude_prices} is filled from model-pricing.tsv in both queries" {
  local q
  for q in prompt-cache persona-daily-series; do
    run bash "${REPO_ROOT}/scripts/otel-parquet.sh" render "${REPO_ROOT}/otel/athena/queries/${q}.sql"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [[ "$output" == *"CAST(ARRAY[ROW('claude-"* ]]
    [[ "$output" != *'${claude_prices}'* ]]
  done
}

# ---------------------------------------------------------------------------
# change points
# ---------------------------------------------------------------------------

@test "change points: a step in either cache series is found, with the version change beside it" {
  python3 - "${REPO_ROOT}/tests/fixtures/otel-changepoints/flat.csv" "${T}/s.csv" <<'PY'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1], newline="")))
for r in rows:
    if r["day"] >= "2026-11-14":
        r["cache_write_cost_share"] = str(float(r["cache_write_cost_share"]) + 0.2)
        r["p50_turn1_write_tokens"] = str(int(r["p50_turn1_write_tokens"]) + 9000)
        r["service_versions"] = "9.9.9"
    else:
        r["service_versions"] = "9.9.8"
with open(sys.argv[2], "w", newline="") as f:
    w = csv.DictWriter(f, list(rows[0])); w.writeheader(); w.writerows(rows)
PY
  run python3 "${REPO_ROOT}/scripts/otel/changepoints.py" "${T}/s.csv"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  local s
  for s in cache_write_cost_share p50_turn1_write_tokens; do
    grep -Pq "^change\tdev-lead\t${s}\t2026-11-14\t[0-9.]+\t[0-9.]+\tservice_version 9\.9\.8 -> 9\.9\.9 on 2026-11-14" <<< "$output" \
      || { echo "$output"; false; }
  done
}

@test "change points: a rise in either cache series files an issue; the turn-1 impact is the extra tokens' price" {
  printf 'result\tpersona\tseries\tdate\tbefore\tafter\tnearby\n' > "${IN}/changepoints.tsv"
  printf 'change\tdev-lead\tcache_write_cost_share\t2026-12-03\t0.400\t0.600\tring next -> stable on 2026-12-03\n' >> "${IN}/changepoints.tsv"
  printf 'change\tdev-lead\tp50_turn1_write_tokens\t2026-12-03\t10000\t20000\t\n' >> "${IN}/changepoints.tsv"
  build
  keys | grep -qx 'changepoint:dev-lead:cache_write_cost_share'
  keys | grep -qx 'changepoint:dev-lead:p50_turn1_write_tokens'
  # 10,000 more tokens x 200 sessions a week x $4 per MTok x 1.25 (the configured 5m rate)
  jq -e '.candidates[] | select(.key == "changepoint:dev-lead:p50_turn1_write_tokens") | .impact_usd == 10' "${OUT}/candidates.json"
  jq -r '.candidates[] | select(.key == "changepoint:dev-lead:cache_write_cost_share") | .evidence' "${OUT}/candidates.json" \
    | grep -q 'ring next -> stable on 2026-12-03'
}

# ---------------------------------------------------------------------------
# the TTL rule
# ---------------------------------------------------------------------------

@test "TTL rule: 1h above 0.65 re-read per token written, 5m below, none when almost nothing is re-read" {
  run python3 - <<'PY'
import prompt_cache as pc
def rec(total, r5, r60, sessions=20):
    return pc.recommend(dict(persona="p", sessions=str(sessions), cacheable_tokens=str(total), reread_under_5m_tokens=str(r5),
                             reread_5_60m_tokens=str(r60), gaps_under_5m="1", gaps_5_60m="1", gaps_over_60m="1",
                             input_usd_per_mtok="4"), 20)
# written under 1h = total - r5 - r60 = 1000; break-even at 1000 * 0.75 / 1.15 = 652
assert rec(1000 + 5000 + 651, 5000, 651)["ttl"] == "5m"
assert rec(1000 + 5000 + 653, 5000, 653)["ttl"] == "1h"
# no 5-60 minute reuse: caching pays when 0.9 x re-read > 0.25 x written (1000): 278
assert rec(1000 + 277, 277, 0)["ttl"] == "none"
assert rec(1000 + 279, 279, 0)["ttl"] == "5m"
# too few sessions, or no tokens: no recommendation
assert rec(5000, 4000, 0, sessions=19)["ttl"] is None
assert rec(0, 0, 0)["ttl"] is None
print("ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

@test "configured TTLs match the workflows and the policy page" {
  [ "$(jq -c '.detections.cachettl.configured_ttl' "$CONFIG")" = '{"default":"1h","dev-lead":"5m","qa-lead":"5m"}' ]
  [ "$(yq -r '.jobs.dispatch.env.CLAUDE_CODE_PROMPT_CACHE_TTL' "${REPO_ROOT}/.github/workflows/dev-lead-reusable.yml")" = 5m ]
  grep -q "inputs.persona == 'qa-lead' && '5m'" "${REPO_ROOT}/.github/workflows/persona-runner-reusable.yml"
  grep -q 'configured_ttl' "${REPO_ROOT}/docs/prompt-cache-ttl.md"
}

# ---------------------------------------------------------------------------
# the report section
# ---------------------------------------------------------------------------

@test "report: the Prompt cache section has a row per persona and model, and a TTL line per persona" {
  build
  s="$(section)"
  [ -n "$s" ] || { cat "${OUT}/report.md"; false; }
  grep -qxF '| dev-lead | claude-opus-5-6 | 92.1% | $110.00 | 55.0% | 14,800 | 12 | 75% / 25% |' <<< "$s" || { echo "$s"; false; }
  # under 20 sessions: no median; no split reported: not 0% / 0%
  grep -qxF '| dev-lead | claude-haiku-5-5 | 50.0% | $0.10 | 25.0% | n/a | 0 | not reported |' <<< "$s" || { echo "$s"; false; }
  grep -q '^- dev-lead: \*\*5m\*\*, as configured\.' <<< "$s"
  grep -q '^- pr-review: \*\*1h\*\*, as configured\.' <<< "$s"
  grep -q '^- docs-writer: no recommendation (5 sessions, under 20)\.' <<< "$s"
  [[ "$s" == *"list-price estimate"* ]]
  [ "$(tail -n 1 "${OUT}/report.md" | cut -c1-6)" = "- [ ] " ]
}

@test "report: a failed or missing prompt-cache query is said, and the rest stands" {
  rm "${IN}/prompt-cache.csv"
  build
  [[ "$(section)" == *"Not run: not in the input directory"* ]]
  grep -q '^## Summary' "${OUT}/report.md"
  [ "$(jq '.ran.cachettl' "${OUT}/candidates.json")" = false ]
}

# ---------------------------------------------------------------------------
# the investigation issue
# ---------------------------------------------------------------------------

@test "TTL issue: files in the second consecutive week the recommendation differs, not the first" {
  # dev-lead now re-reads most tokens after 5-60 minutes: 1h, configured 5m
  sed -i '/^"persona","dev-lead"/s/"980000000","1000000"/"100000000","800000000"/' "${IN}/prompt-cache.csv"
  build
  grep -q '^- dev-lead: \*\*1h\*\*, but `5m` is configured\.' <<< "$(section)" || { section; false; }
  [ "$(keys | grep '^cachettl:')" = "cachettl:dev-lead" ]
  plan_with x
  run ! jq -e '.create[] | select(.key == "cachettl:dev-lead")' "${T}/plan.json"
  jq -r .report_section "${T}/plan.json" | grep -q 'otel-anomaly-streaks .*cachettl:dev-lead=1'
  plan_with '<!-- otel-anomaly-streaks cachettl:dev-lead=1 -->'
  jq -e '.create[] | select(.key == "cachettl:dev-lead")' "${T}/plan.json" > "${T}/new.json"
  grep -q 'CLAUDE_CODE_PROMPT_CACHE_TTL' "${T}/new.json"
  # 5m costs 1.25 x 900M + 0.1 x 100M, 1h 2 x 100M + 0.1 x 900M: 845M input tokens at $4 per MTok over two weeks
  jq -e '.impact_usd == 1690' "${T}/new.json"
}

@test "TTL issue: an open one is quiet only when a recommendation was made and agrees" {
  jq -n '[{number: 9, title: "x", state: "OPEN", closedAt: null, createdAt: "2026-11-30T08:00:00Z", labels: [{name: "otel-anomaly"}],
    body: "<!-- otel-anomaly key=cachettl:dev-lead -->\n<!-- otel-anomaly-last-flagged 2026-11-30 -->"}]' > "${T}/issues.json"
  build
  plan_with '<!-- otel-anomaly-quiet cachettl:dev-lead=2 -->' "${T}/issues.json"
  [ "$(jq -c '[.close[].number]' "${T}/plan.json")" = '[9]' ]
  sed -i '/^"persona","dev-lead"/d' "${IN}/prompt-cache.csv"
  build
  plan_with '<!-- otel-anomaly-quiet cachettl:dev-lead=2 -->' "${T}/issues.json"
  [ "$(jq -c '[.close[].number]' "${T}/plan.json")" = '[]' ]
}

@test "config: a TTL that is not none, 5m or 1h exits 2" {
  jq '.detections.cachettl.configured_ttl["dev-lead"] = "10m"' "$CONFIG" > "${T}/bad.json"
  build
  run python3 "$PY" detect --dir "$OUT" --start 2026-11-30 --end 2026-12-13 --week 2026-12-21 --config "${T}/bad.json"
  [ "$status" -eq 2 ]
  [[ "$output" == *"configured_ttl"* ]]
}

# ---------------------------------------------------------------------------
# the dashboard
# ---------------------------------------------------------------------------

@test "dashboard: a cache write \$ share tile and a session inter-arrival panel, no two panels overlapping" {
  run python3 - "$REPO_ROOT" <<'PY'
import json, pathlib, re, sqlite3, sys
root = pathlib.Path(sys.argv[1])
panels = json.loads((root / "otel/grafana/dashboards/prompt-cache.json").read_text())["panels"]
tile = next(p for p in panels if p["title"] == "Cache write $ share")
assert tile["type"] == "stat" and tile["options"]["reduceOptions"]["fields"] == "/^write_cost_share$/"
assert "list-price estimate" in tile["description"]
assert "AS write_cost_share" in (root / tile["targets"][0]["sqlFile"]).read_text()
name = "otel/grafana/sql/cache-session-gaps.sql"
assert next(p for p in panels if p["targets"][0]["sqlFile"] == name)["type"] == "barchart"
cells = {}
for p in panels:
    g = p["gridPos"]
    assert g["x"] + g["w"] <= 24, p["title"]
    for x in range(g["x"], g["x"] + g["w"]):
        for y in range(g["y"], g["y"] + g["h"]):
            assert (x, y) not in cells, (p["title"], cells[(x, y)])
            cells[(x, y)] = p["title"]
# the query, in SQLite
sql = "\n".join(l for l in (root / name).read_text().splitlines() if not l.lstrip().startswith("--"))
sql = sql.replace("$__rawTimeFrom('yyyy-MM-dd')", "'2026-12-01'").replace("$__rawTimeTo('yyyy-MM-dd')", "'2026-12-02'")
sql = sql.replace("$__timeFilter(first_ts)", "first_ts >= 0")
sql = sql.replace("${source:singlequote}", "'ci'").replace("${persona:singlequote}", "'dev-lead','qa-lead'")
sql = sql.replace("otel_agent.session_events", "session_events")
assert "$" not in sql, sql
class CountIf:
    def __init__(self): self.n = 0
    def step(self, x): self.n += bool(x)
    def finalize(self): return self.n
db = sqlite3.connect(":memory:")
db.create_aggregate("count_if", 1, CountIf)
db.create_function("date_parse", 2, lambda s, f: s)
db.create_function("date_add", 3, lambda u, n, s: s)
db.create_function("date_format", 2, lambda s, f: "2026-11-24")
db.execute("CREATE TABLE session_events (session_id, raw_source, persona, event_ts, time_unix_nano, event_date, event_name)")
def ev(sid, persona, s):
    db.execute("INSERT INTO session_events VALUES (?,'ci',?,?,?,'2026-12-01','claude_code.api_request')", (sid, persona, s, s * 10**9))
ev("before", "dev-lead", -100)                 # starts before the range: only a predecessor
for sid, s in (("a", 100), ("b", 100 + 299), ("c", 399 + 300), ("d", 699 + 3600), ("e", 4299 + 3601)):
    ev(sid, "dev-lead", s); ev(sid, "dev-lead", s + 50)
ev("q", "qa-lead", 4300)                       # the first of its persona
assert db.execute(sql).fetchall() == [("dev-lead", 2, 2, 1), ("qa-lead", 0, 0, 1)], db.execute(sql).fetchall()
print("ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

@test "docs and ci: every prompt-cache.sql column is defined; the OTel job runs this suite" {
  local c s
  s="$(awk '/^## /{p=0} /^## Prompt cache/{p=1} p' "${REPO_ROOT}/otel/athena/README.md")"
  for c in $(head -n 1 "${FIX}/prompt-cache.csv" | tr -d '"' | tr , ' '); do
    grep -q "^| .*\`${c}\`.* |" <<< "$s" || { echo "no definition: $c"; false; }
  done
  # the fixture's header is the query's columns
  run python3 -c 'import otel_athena_sqlite as q
db = q.connect(); q.request(db, "s", 0, wr=1)
print(",".join(q.run(db, "prompt-cache.sql")[0]))'
  [ "$output" = "$(head -n 1 "${FIX}/prompt-cache.csv" | tr -d '"')" ] || { echo "$output"; false; }
  grep -q 'tests/otel_prompt_cache.bats' "${REPO_ROOT}/.github/workflows/lint.yml"
}
