#!/usr/bin/env bats
# Tests for the model-mix check (#3044, part of #2882):
# otel/athena/queries/model-mix.sql, otel/grafana/sql/model-mix.sql and its
# panel, scripts/otel/model_mix.py (the weekly report's "Model mix" section),
# and the task tier that engine.sh puts on each Claude call's telemetry.
#
# The queries run in SQLite (tests/otel_athena_sqlite.py). No network.
# Run:
#   scripts/test-local.sh tests/otel_model_mix.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/otel-anomaly-report.sh"
  FIX="${REPO_ROOT}/tests/fixtures/otel-anomaly-report"
  T="$BATS_TEST_TMPDIR"
  IN="${T}/in"
  OUT="${T}/out"
  mkdir -p "$IN"
  cp "$FIX"/* "$IN/"
  export ANOMALY_TODAY=2026-12-21
  export PYTHONPATH="${REPO_ROOT}/tests:${REPO_ROOT}/scripts/otel" PYTHONDONTWRITEBYTECODE=1
  unset ANOMALY_DRY_RUN ANOMALY_INPUT_DIR OTEL_RESOURCE_ATTRIBUTES
}

build() {
  ANOMALY_INPUT_DIR="$IN" run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

section() { awk '/^(## |<details>)/{p=0} /^## Model mix/{p=1} p' "${OUT}/report.md"; }

# ---------------------------------------------------------------------------
# the saved query
# ---------------------------------------------------------------------------

@test "model-mix.sql: cost and turns per run and output percentiles, per persona, tier, model and work-item kind" {
  run python3 - <<'PY'
import json
import otel_athena_sqlite as q
db = q.connect()
deep, action = json.dumps({"tier": "deep"}), json.dumps({"tier": "action"})
# 30 issue runs on the small model: two turns, $0.10 each
for i in range(30):
    for t in (0, 10):
        q.request(db, f"s{i}", i * 100 + t, model="small", out=100, cost_usd=0.05, issue_number=i, attributes=action)
# 20 more also call the big model: three turns, $1.50 a run, outputs of 100, 200 and 9000 tokens
for i in range(30, 50):
    q.request(db, f"s{i}", i * 100, model="small", out=100, cost_usd=0.10, issue_number=i, attributes=action)
    for t, out in enumerate((100, 200, 9000)):
        q.request(db, f"s{i}", i * 100 + 1 + t, model="big", out=out, cost_usd=0.50, issue_number=i, attributes=deep)
# a PR run is another kind, and a PR wins over an issue, as in run-features' consumers
q.request(db, "p", 0, model="small", cost_usd=9, pr_number=7, issue_number=8)
rows = q.run(db, "model-mix.sql")
key = lambda r: (r["grain"], r["tier"], r["model"], r["work_item_kind"])
by = {key(r): r for r in rows}
assert len(by) == len(rows) == 6, sorted(map(str, by))
big = by["persona_tier_model", "deep", "big", "issue"]
assert (big["persona"], big["runs"], big["model_turns"], big["cost_usd"]) == ("dev-lead", 20, 60, 30.0), big
assert (big["cost_per_run_usd"], big["turns_per_run"]) == (1.5, 3.0), big
assert (big["p50_output_tokens"], big["p95_output_tokens"], big["p99_output_tokens"]) == (200, 9000, 9000), big
# the median is over whole runs of the persona on that kind: 30 at $0.10, 20 at $1.60
assert (big["persona_runs"], big["persona_median_run_cost_usd"], round(big["cost_ratio"], 4)) == (50, 0.1, 15.0), big
model = by["persona_model", None, "big", "issue"]
assert {k: v for k, v in model.items() if k not in ("grain", "tier")} == {k: v for k, v in big.items() if k not in ("grain", "tier")}, model
small = by["persona_tier_model", "action", "small", "issue"]
assert (small["runs"], small["cost_per_run_usd"], small["cost_ratio"]) == (50, 0.1, 1.0), small
# under 20 runs: counts and sums only. An event from before the tier was recorded says so
pr = by["persona_tier_model", "(not recorded)", "small", "pr"]
assert (pr["runs"], pr["cost_usd"], pr["persona_runs"]) == (1, 9.0, 1), pr
for c in ("cost_per_run_usd", "turns_per_run", "p50_output_tokens", "p95_output_tokens", "p99_output_tokens",
          "persona_median_run_cost_usd", "cost_ratio"):
    assert pr[c] is None, (c, pr)
print("ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

@test "model-mix.sql: a run belongs to the day it started; attempts are separate runs; laptops are left out" {
  run python3 - <<'PY'
import otel_athena_sqlite as q
db = q.connect()
# starts on the window's last day and ends after it: counted whole
q.request(db, "late", 86000, day="2026-12-13", cost_usd=1)
q.request(db, "late", 100, day="2026-12-14", cost_usd=2)
# started before the first day: left out whole
q.request(db, "early", 86000, day="2026-11-29", cost_usd=100)
q.request(db, "early", 100, day="2026-11-30", cost_usd=100)
q.request(db, "new", 0, day="2026-12-14", cost_usd=100)
q.request(db, "again", 0, cost_usd=4)
q.request(db, "again", 500, cost_usd=8, run_attempt=2)
q.request(db, "desk", 0, cost_usd=100, raw_source="laptop")
q.request(db, "tool", 0, cost_usd=None, event_name="claude_code.tool_result")
q.request(db, "anon", 0, cost_usd=16, persona=None)
rows = {r["persona"]: r for r in q.run(db, "model-mix.sql") if r["grain"] == "persona_model"}
assert set(rows) == {"dev-lead", "(no persona)"}, rows
d = rows["dev-lead"]
assert (d["runs"], d["model_turns"], d["cost_usd"], d["work_item_kind"]) == (3, 4, 15.0, "none"), d
print("ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

# ---------------------------------------------------------------------------
# the report section
# ---------------------------------------------------------------------------

@test "report: Model mix lists a model over 3x the persona median on the same kind, with its run count" {
  build
  s="$(section)"
  [ -n "$s" ] || { cat "${OUT}/report.md"; false; }
  grep -qxF '| dev-lead | claude-opus-5-6 | issue | 40 | $1.56 | $0.20 | 7.8x | 30.0 | 8,300 |' <<< "$s" || { echo "$s"; false; }
  # exactly 3x is not more than 3x
  [ "$(grep -c '^| dev-lead' <<< "$s")" -eq 1 ] || { echo "$s"; false; }
  # under 20 runs there is no rate: the count is given instead
  grep -qF 'claude-fable-5-2 on issue (dev-lead, 4 runs)' <<< "$s" || { echo "$s"; false; }
  grep -qF 'claude-opus-5-6 on pr (qa-lead, 12 runs)' <<< "$s"
  [[ "$s" == *"list-price estimate"* ]]
}

@test "report: Model mix says so when no model is over the limit, and when the query did not run" {
  sed -i '/"7.8000"/d; /"4","80"/d; /qa-lead/d' "${IN}/model-mix.csv"
  build
  [[ "$(section)" == *"No model"* ]] || { section; false; }
  run ! grep -q '^|' <<< "$(section)"
  rm "${IN}/model-mix.csv"
  build
  [[ "$(section)" == *"Not run: not in the input directory"* ]]
  grep -q '^## Summary' "${OUT}/report.md"
}

# ---------------------------------------------------------------------------
# the dashboard
# ---------------------------------------------------------------------------

@test "dashboard: Agent KPIs has a model-mix table whose query agrees with the saved one" {
  run python3 - "$REPO_ROOT" <<'PY'
import json, pathlib, re, sys
import otel_athena_sqlite as q
root = pathlib.Path(sys.argv[1])
name = "otel/grafana/sql/model-mix.sql"
panels = json.loads((root / "otel/grafana/dashboards/agent-kpis.json").read_text())["panels"]
panel = next(p for p in panels if p["targets"][0]["sqlFile"] == name)
assert panel["type"] == "table" and "list-price estimate" in panel["description"], panel
money = [o["matcher"]["options"] for o in panel["fieldConfig"]["overrides"] if {"id": "unit", "value": "currencyUSD"} in o["properties"]]
assert money and all(re.search(money[0].strip("/"), c) for c in ("cost", "cost_per_run")), money
assert len({p["id"] for p in panels}) == len(panels)
cells = set()
for p in panels:
    g = p["gridPos"]
    for cell in ((x, y) for x in range(g["x"], g["x"] + g["w"]) for y in range(g["y"], g["y"] + g["h"])):
        assert cell not in cells, p["title"]
        cells.add(cell)
sql = "\n".join(l for l in (root / name).read_text().splitlines() if not l.lstrip().startswith("--"))
sql = sql.replace("$__rawTimeFrom('yyyy-MM-dd')", "'2026-11-30'").replace("$__rawTimeTo('yyyy-MM-dd')", "'2026-12-13'")
sql = sql.replace("$__timeFilter(event_ts)", "1 = 1").replace("${persona:singlequote}", "'dev-lead','desk'")
sql = sql.replace("otel_agent.", "")
assert "$" not in sql, sql
db = q.connect()
for i in range(25):
    tier = json.dumps({"tier": "deep" if i % 5 else "triage"})
    q.request(db, f"s{i}", i * 100, out=i * 10, cost_usd=0.25, issue_number=i, attributes=tier)
    q.request(db, f"s{i}", i * 100 + 5, out=7, cost_usd=0.5, issue_number=i, attributes=tier)
q.request(db, "x", 0, cost_usd=1, persona="qa-lead")
got = [dict(r) for r in db.execute(sql)]
want = [r for r in q.run(db, "model-mix.sql") if r["grain"] == "persona_tier_model" and r["persona"] == "dev-lead"]
assert len(got) == len(want) == 2, got
names = {"cost": "cost_usd", "cost_per_run": "cost_per_run_usd"}
for g, w in zip(sorted(got, key=lambda r: r["tier"]), sorted(want, key=lambda r: r["tier"])):
    assert g == {k: w[names.get(k, k)] for k in g}, (g, w)
assert {"persona", "tier", "model", "work_item_kind", "runs", "turns_per_run", "p50_output_tokens",
        "p95_output_tokens", "p99_output_tokens"} <= set(got[0]), got[0]
print("ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

# ---------------------------------------------------------------------------
# the task tier
# ---------------------------------------------------------------------------

# engine_tier <attributes> <call...>: the OTEL_RESOURCE_ATTRIBUTES each claude call saw.
engine_tier() {
  local attrs="$1"
  shift
  mkdir -p "${T}/bin"
  printf '#!/usr/bin/env bash\ncat > /dev/null\nprintf "%%s\\n" "${OTEL_RESOURCE_ATTRIBUTES-unset}" >> "%s"\necho "{}"\n' "${T}/seen" > "${T}/bin/claude"
  chmod +x "${T}/bin/claude"
  : > "${T}/seen"
  echo hello > "${T}/prompt"
  env -u TOKEN_LOG_FILE PATH="${T}/bin:${PATH}" REVIEW_ENGINE=claude CLAUDE_CODE_OAUTH_TOKEN=x DEV_LEAD_SIDECAR_DIR="$T" \
    ${attrs:+OTEL_RESOURCE_ATTRIBUTES="$attrs"} \
    bash -c 'source "$1/scripts/engine.sh"; shift; "$@"' _ "$REPO_ROOT" "$@" > "${T}/engine.log" 2>&1 || true
  cat "${T}/seen"
}

@test "tier: each engine call adds its own tier to the telemetry attributes" {
  [ "$(engine_tier persona=p run_triage "${T}/prompt" | sort -u)" = "persona=p,tier=triage" ] || { cat "${T}/engine.log"; false; }
  [ "$(engine_tier persona=p run_agentic "${T}/prompt" claude-opus-5-6 audit | sort -u)" = "persona=p,tier=audit" ] || { cat "${T}/engine.log"; false; }
  [ "$(engine_tier persona=p run_writer "${T}/prompt" claude-opus-5-6 deep | sort -u)" = "persona=p,tier=deep" ] || { cat "${T}/engine.log"; false; }
}

@test "tier: with telemetry off, no attribute variable is set; an explicit model pin has no tier" {
  [ "$(engine_tier "" run_triage "${T}/prompt" | sort -u)" = "unset" ] || { cat "${T}/engine.log"; false; }
  [ "$(engine_tier persona=p run_writer "${T}/prompt" claude-pinned | sort -u)" = "persona=p" ] || { cat "${T}/engine.log"; false; }
}

@test "tier: the persona runner, which calls claude itself, reports the deep tier" {
  [ "$(yq -r '.jobs[].steps[] | select(.name == "Enable Claude Code telemetry (advisory)") | .env.OTEL_TIER' \
    "${REPO_ROOT}/.github/workflows/persona-runner-reusable.yml")" = "deep" ]
  run env -i PATH="$PATH" OTEL_TIER=deep OTEL_PERSONA=qa-lead bash -c 'source "$1"; otel_resource_attributes' _ "${REPO_ROOT}/scripts/lib/otel-attrs.sh"
  [ "$output" = "source=claude-code-laptop,persona=qa-lead,tier=deep" ]
}

@test "tier: the conversion keeps the resource's tier in the attributes map" {
  grep -Fq "MAP(ARRAY['tier'], ARRAY[element_at(res, 'tier')])" "${REPO_ROOT}/otel/athena/convert/session_events.sql"
}

# ---------------------------------------------------------------------------
# docs and ci
# ---------------------------------------------------------------------------

@test "docs and ci: every column is defined, the Haiku 5.5 price step is noted, and the OTel job runs this suite" {
  local c s
  s="$(awk '/^## /{p=0} /^## Model mix/{p=1} p' "${REPO_ROOT}/otel/athena/README.md")"
  for c in $(head -n 1 "${FIX}/model-mix.csv" | tr -d '"' | tr , ' '); do
    grep -q "^| .*\`${c}\`.* |" <<< "$s" || { echo "no definition: $c"; false; }
  done
  run python3 -c 'import otel_athena_sqlite as q
db = q.connect(); q.request(db, "s", 0)
print(",".join(q.run(db, "model-mix.sql")[0]))'
  [ "$output" = "$(head -n 1 "${FIX}/model-mix.csv" | tr -d '"')" ] || { echo "$output"; false; }
  grep -q 'Haiku 5.5' <<< "$s"
  grep -q '100,000 input tokens' <<< "$s"
  grep -q '107K' <<< "$s"
  # the note's 5x is the price list's
  run awk -F'\t' '$1 == "claude-haiku-5-5*" { if ($7 == 100000) hi = $3; else if ($7 == "") lo = $3 } END { printf "%.0f", hi / lo }' "${REPO_ROOT}/scripts/lib/model-pricing.tsv"
  [ "$output" = 5 ]
  grep -q 'tests/otel_model_mix.bats' "${REPO_ROOT}/.github/workflows/lint.yml"
}
