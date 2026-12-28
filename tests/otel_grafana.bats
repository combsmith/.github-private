#!/usr/bin/env bats
# Tests for the private Grafana dashboards (#2714, epic #2703):
# otel/grafana/ and scripts/otel-grafana-apply.py.
#
# Covers:
#   - nothing account-specific is committed (public repo): no 12-digit account
#     ID, ARN, workspace endpoint or bucket name under otel/grafana/;
#   - every dashboard is valid JSON and every sqlFile names an existing .sql
#     file inside the repository;
#   - --render inlines each sqlFile (panels and query variables) as rawSQL (no trailing semicolon), points
#     every panel and target at the otel-athena data source, and makes no
#     network call;
#   - a sqlFile outside the repository, or not a .sql file, is refused;
#   - without GRAFANA_URL or GRAFANA_TOKEN the apply refuses to run.

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  APPLY="$REPO/scripts/otel-grafana-apply.py"
  OUT="$BATS_TEST_TMPDIR/render"
}

@test "no account ID, ARN, endpoint or bucket name under otel/grafana or in the apply script" {
  run grep -rEn '[0-9]{12}|arn:aws:|grafana-workspace\.|otel-agent-telemetry-' "$REPO/otel/grafana"
  [ "$status" -eq 1 ]
  # the apply script names the workspace host pattern on purpose, but never a real ID, ARN or bucket
  run grep -En '[0-9]{12}|arn:aws:|otel-agent-telemetry-|g-[0-9a-f]{10}' "$REPO/scripts/otel-grafana-apply.py"
  [ "$status" -eq 1 ]
}

@test "dashboards are valid JSON and every sqlFile exists" {
  run python3 - "$REPO" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
n = 0
for p in sorted((root / "otel/grafana/dashboards").glob("*.json")):
    d = json.loads(p.read_text())
    queries = [t for panel in d["panels"] for t in panel.get("targets", [])]
    queries += [v["query"] for v in d.get("templating", {}).get("list", []) if isinstance(v.get("query"), dict)]
    for t in queries:
        f = t.get("sqlFile")
        if f:
            assert f.endswith(".sql") and (root / f).is_file(), f
            n += 1
assert n >= 30, n
print("ok", n)
PY
  [ "$status" -eq 0 ]
  [[ "$output" == ok* ]]
}

@test "--render inlines the SQL and wires the data source without network" {
  run env -u GRAFANA_URL -u GRAFANA_TOKEN python3 "$APPLY" --render "$OUT"
  [ "$status" -eq 0 ]
  run python3 - "$OUT/otel-agent-cost.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
for panel in d["panels"]:
    assert panel["datasource"]["uid"] == "otel-athena"
    for t in panel["targets"]:
        assert "sqlFile" not in t
        assert t["rawSQL"].lstrip().startswith(("--", "WITH", "SELECT")), t["rawSQL"][:40]
        assert not t["rawSQL"].rstrip().endswith(";")
        assert "otel_agent." in t["rawSQL"]
        assert t["datasource"]["uid"] == "otel-athena"
print("ok")
PY
  [ "$status" -eq 0 ]
}

@test "--render inlines a query variable's sqlFile too" {
  run python3 "$APPLY" --render "$OUT"
  [ "$status" -eq 0 ]
  run python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); v=[x for x in d["templating"]["list"] if x["name"]=="session"][0]["query"]; assert "sqlFile" not in v and "value" in v["rawSQL"]; print("ok")' "$OUT/otel-session.json"
  [ "$status" -eq 0 ]
}

@test "time-picker dashboards prune partitions with the range macros" {
  run python3 - "$REPO" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
for name in ("agent-kpis", "tools-flows", "outcomes", "prompt-cache"):
    d = json.loads((root / f"otel/grafana/dashboards/{name}.json").read_text())
    for panel in d["panels"]:
        for t in panel["targets"]:
            sql = (root / t["sqlFile"]).read_text()
            assert "$__rawTimeFrom('yyyy-MM-dd')" in sql, (name, t["sqlFile"])
print("ok")
PY
  [ "$status" -eq 0 ]
}

@test "a sqlFile outside the repository or not .sql is refused" {
  fake="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$fake/scripts" "$fake/otel/grafana/dashboards"
  cp "$APPLY" "$fake/scripts/"
  cp "$REPO/otel/grafana/datasource.json" "$fake/otel/grafana/"
  printf '{"uid":"x","panels":[{"targets":[{"sqlFile":"../../etc/passwd"}]}]}' \
    > "$fake/otel/grafana/dashboards/x.json"
  run python3 "$fake/scripts/otel-grafana-apply.py" --render "$OUT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"inside the repository"* ]]
  printf 'x' > "$fake/notes.txt"
  printf '{"uid":"x","panels":[{"targets":[{"sqlFile":"notes.txt"}]}]}' \
    > "$fake/otel/grafana/dashboards/x.json"
  run python3 "$fake/scripts/otel-grafana-apply.py" --render "$OUT"
  [ "$status" -ne 0 ]
}

@test "apply refuses without GRAFANA_URL or GRAFANA_TOKEN" {
  run env -u GRAFANA_URL -u GRAFANA_TOKEN python3 "$APPLY"
  [ "$status" -ne 0 ]
  [[ "$output" == *"GRAFANA_URL is not set"* ]]
  run env -u GRAFANA_TOKEN GRAFANA_URL=https://example.invalid python3 "$APPLY"
  [ "$status" -ne 0 ]
  [[ "$output" == *"GRAFANA_TOKEN is not set"* ]]
}

@test "apply refuses a GRAFANA_URL that is not https, before sending the token" {
  run env GRAFANA_URL=http://example.invalid GRAFANA_TOKEN=t python3 "$APPLY"
  [ "$status" -ne 0 ]
  [[ "$output" == *"must start with https://"* ]]
}

@test "apply never follows a redirect, so the token cannot be resent elsewhere" {
  run python3 - "$APPLY" <<'PY'
import http.server, importlib.util, os, sys, threading
spec = importlib.util.spec_from_file_location("apply", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
seen = []
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        seen.append((self.path, self.headers.get("Authorization")))
        if self.path.startswith("/api/"):
            self.send_response(302); self.send_header("Location", "/stolen"); self.end_headers()
        else:
            self.send_response(200); self.end_headers(); self.wfile.write(b"{}")
    def log_message(self, *a): pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
threading.Thread(target=srv.serve_forever, daemon=True).start()
os.environ["GRAFANA_URL"] = "http://127.0.0.1:%d" % srv.server_port
os.environ["GRAFANA_TOKEN"] = "t"
status, _ = m.request("GET", "/api/datasources/uid/x")
srv.shutdown()
assert status == 302, status
assert [p for p, _ in seen] == ["/api/datasources/uid/x"], seen
print("ok")
PY
  [ "$status" -eq 0 ]
  [ "$output" = "ok" ]
}

@test "session queries pass the session variable through sqlstring escaping" {
  run grep -rlF "'\${session}'" "$REPO/otel/grafana/sql"
  [ "$status" -eq 1 ]
  run grep -rlF '${session:sqlstring}' "$REPO/otel/grafana/sql"
  [ "$status" -eq 0 ]
}

@test "the dashboard hides the time picker (queries use a fixed 30-day window)" {
  run python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["timepicker"]["hidden"] is True; print("ok")' \
    "$REPO/otel/grafana/dashboards/agent-cost.json"
  [ "$status" -eq 0 ]
}

@test "a non-JSON error answer is reported, and only a 404 creates the data source" {
  run python3 - "$APPLY" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("apply", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
assert m.parse_body(b"<html>502 Bad Gateway</html>")["message"].startswith("<html>")
assert m.parse_body(b"") == {}
calls = []
def fake(method, path, body=None):
    calls.append(method)
    return (503, {"message": "unavailable"}) if method == "GET" else (200, {})
m.request = fake
import os
os.environ.update(GRAFANA_URL="https://example.invalid", GRAFANA_TOKEN="t")
sys.argv = ["apply"]
assert m.main() == 1
assert calls == ["GET"], calls
print("ok")
PY
  [ "$status" -eq 0 ]
  [[ "$output" == *ok* ]]
}

@test "the anomalies dashboard runs the #2882 saved queries over their own windows (#2906)" {
  dash="$REPO/otel/grafana/dashboards/anomalies.json"
  [ -f "$dash" ]
  run python3 - "$REPO" "$dash" <<'PY'
import json, pathlib, re, sys
root, path = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
d = json.loads(path.read_text())
assert d["uid"] == "otel-anomalies", d["uid"]
assert d["title"] == "Anomalies (OTel)", d["title"]
assert "otel" in d["tags"], d["tags"]
assert any(l.get("type") == "dashboards" and "otel" in l.get("tags", []) for l in d["links"])
# shown since #2907: it selects the stored weekly results by run_date; the saved
# queries below keep their own windows (tests/otel_anomaly_report.bats covers the rest)
assert d["timepicker"].get("hidden") is not True
names = [v["name"] for v in d["templating"]["list"]]
assert "persona" in names, names
files = []
for panel in d["panels"]:
    if panel.get("type") == "row":
        continue
    assert panel["type"] == "table", panel["title"]
    # the stored-results panels (#2907) read otel/grafana/sql/anomaly-*.sql
    if all(t["sqlFile"].startswith("otel/grafana/sql/anomaly-") for t in panel["targets"]):
        assert "list-price estimate" in panel.get("description", ""), panel["title"]
        continue
    desc = panel.get("description", "")
    assert "list-price estimate" in desc, panel["title"]
    for t in panel["targets"]:
        assert "rawSQL" not in t, panel["title"]
        f = t["sqlFile"]
        assert f.startswith("otel/athena/queries/") and (root / f).is_file(), f
        files.append(f)
    # money: the queries with *_usd columns show them with no currency suffix
    # and the $ unit (run-outliers-mad has none: value/median/mad mix units)
    if not panel["targets"][0]["sqlFile"].endswith("run-outliers-mad.sql"):
        renames = [x["options"] for x in panel.get("transformations", []) if x["id"] == "renameByRegex"]
        assert {"regex": "(.*)_usd$", "renamePattern": "$1"} in renames, panel["title"]
        money = [o["matcher"]["options"] for o in panel["fieldConfig"]["overrides"]
                 if {"id": "unit", "value": "currencyUSD"} in o["properties"]]
        assert money and all(re.search(m.strip("/"), "cost") for m in money), panel["title"]
    # a session column opens the drill-down
    for o in panel["fieldConfig"]["overrides"]:
        for p in o["properties"]:
            if p["id"] == "links":
                assert all(l["url"].startswith("/d/otel-session?var-session=${__data.fields.session_id}") for l in p["value"])
base = sorted(pathlib.Path(f).name for f in files)
assert base.count("run-outliers-mad.sql") == 2, base
# both run-outliers panels show run_kind and describe the persona + run kind
# baselines and the z_threshold default of 5.0 (#2935)
for p in d["panels"]:
    if not any(t["sqlFile"].endswith("run-outliers-mad.sql") for t in p.get("targets", [])):
        continue
    hidden = [x["options"].get("excludeByName", {}) for x in p.get("transformations", []) if x["id"] == "organize"]
    assert all(not h.get("run_kind") for h in hidden), p["title"]
    assert "run_kind" in p["description"] and "|z_score| >= 5.0" in p["description"], p["title"]
    assert "3.5" not in p["description"], p["title"]
assert base.count("tool-loops.sql") == 1, base
assert base.count("cost-per-outcome.sql") == 4, base
loops = [p for p in d["panels"] if any(t["sqlFile"].endswith("tool-loops.sql") for t in p.get("targets", []))][0]
assert "otel-session" in json.dumps(loops["fieldConfig"])
grains = set(re.findall(r'"value": "(persona|persona_repository|work_item|work_item_no_success)"', path.read_text()))
assert grains == {"persona", "persona_repository", "work_item", "work_item_no_success"}, grains
text = path.read_text()
assert not re.search(r"[0-9]{12}|arn:aws:|grafana-workspace\.|amazonaws\.com|https?://|g-[0-9a-f]{10}", text)
print("ok")
PY
  [ "$status" -eq 0 ]
  [ "$output" = "ok" ]
}

@test "the prompt-cache dashboard reads API requests only, links sessions, and states its estimate" {
  run python3 - "$REPO" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
d = json.loads((root / "otel/grafana/dashboards/prompt-cache.json").read_text())
assert d["uid"] == "otel-prompt-cache"
for panel in d["panels"]:
    for t in panel["targets"]:
        sql = (root / t["sqlFile"]).read_text()
        assert "event_name = 'claude_code.api_request'" in sql, t["sqlFile"]
        assert "${source:singlequote}" in sql and "${persona:singlequote}" in sql, t["sqlFile"]
sessions = next(p for p in d["panels"] if p["targets"][0]["sqlFile"].endswith("cache-poor-sessions.sql"))
links = [pr for o in sessions["fieldConfig"]["overrides"] if o["matcher"]["options"] == "session_id"
         for pr in o["properties"] if pr["id"] == "links"]
assert links and "/d/otel-session?var-session=" in links[0]["value"][0]["url"]
kpis = (root / "otel/grafana/sql/cache-kpis.sql").read_text()
assert "0.9 * sum(rd) - 0.25 * sum(wr)" in kpis and "estimate" in kpis
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "cache-poor-sessions counts gaps over the cache lifetime in force: 5 minutes or 60 (#3041)" {
  # The query runs in SQLite, with the Trino functions and Grafana macros it uses stubbed.
  run python3 - "$REPO" <<'PY'
import json, pathlib, re, sqlite3, sys
root = pathlib.Path(sys.argv[1])
sql = (root / "otel/grafana/sql/cache-poor-sessions.sql").read_text()
sql = "\n".join(l for l in sql.splitlines() if not l.lstrip().startswith("--"))
sql = sql.replace("$__rawTimeFrom('yyyy-MM-dd')", "'2026-12-01'").replace("$__rawTimeTo('yyyy-MM-dd')", "'2026-12-02'")
sql = sql.replace("$__timeFilter(event_ts)", "1 = 1")
sql = sql.replace("${source:singlequote}", "'ci','laptop'").replace("${persona:singlequote}", "'dev-lead'")
sql = sql.replace("otel_agent.session_events", "session_events")
sql = re.sub(r"\btry_cast\(", "CAST(", sql)
assert "$" not in sql, sql

class CountIf:
    def __init__(self): self.n = 0
    def step(self, x): self.n += bool(x)
    def finalize(self): return self.n
db = sqlite3.connect(":memory:")
db.row_factory = sqlite3.Row
db.create_aggregate("count_if", 1, CountIf)
db.create_function("element_at", 2, lambda m, k: json.loads(m).get(k))
db.create_function("date_parse", 2, lambda s, f: s)
db.create_function("date_add", 3, lambda u, n, s: s)
db.create_function("date_format", 2, lambda s, f: "2026-11-24")
db.create_function("to_unixtime", 1, lambda t: t)
db.execute("""CREATE TABLE session_events (session_id, raw_source, persona, repository, event_ts, cost_usd, agent_name,
  input_tokens, cache_read_tokens, cache_creation_tokens, time_unix_nano, event_sequence, attributes, event_date, event_name)""")
# every session: six main-thread requests, gaps of 1, 6, 6, 1 and 61 minutes
MINUTES = [0, 1, 7, 13, 14, 75]
def session(sid, split, agent=None, source="ci"):
    for i, m in enumerate(MINUTES):
        db.execute("INSERT INTO session_events VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                   (sid, source, "dev-lead", "r", m * 60, 0.1, agent, 10, 1000, 100, m * 60 * 10**9, i,
                    json.dumps(split), "2026-12-01", "claude_code.api_request"))
FIVE = {"cache_creation_5m_tokens": "100", "cache_creation_1h_tokens": "0"}
HOUR = {"cache_creation_5m_tokens": "0", "cache_creation_1h_tokens": "100"}
session("five", FIVE)
session("hour", HOUR)
session("nosplit", {})                                                             # before #3039
session("zeros", {"cache_creation_5m_tokens": "0", "cache_creation_1h_tokens": "0"})  # API did not report it
session("desk", FIVE, source="laptop")
session("subagent", HOUR)
session("subagent", FIVE, agent="Explore")   # subagents' 5-minute writes say nothing of the main thread
session("subagent", FIVE, agent="Plan")
got = {r["session_id"]: (r["cache_ttl_min"], r["gaps_over_ttl"]) for r in db.execute(sql)}
want = {"five": (5, 3), "desk": (5, 3), "hour": (60, 1), "nosplit": (60, 1), "zeros": (60, 1), "subagent": (60, 1)}
assert got == want, got
panels = json.loads((root / "otel/grafana/dashboards/prompt-cache.json").read_text())["panels"]
desc = next(p for p in panels if p["targets"][0]["sqlFile"].endswith("cache-poor-sessions.sql"))["description"]
assert "gaps_over_ttl" in desc and "cache_ttl_min" in desc and "gaps_over_5m" not in desc, desc
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "ok" ]
}

@test "the outcomes dashboard ranks work items by runs, with the no-edit and short-run shares (#3037)" {
  run python3 - "$REPO" <<'PY'
import json, pathlib, re, sys
root = pathlib.Path(sys.argv[1])
d = json.loads((root / "otel/grafana/dashboards/outcomes.json").read_text())
ids = [p["id"] for p in d["panels"]]
assert len(ids) == len(set(ids)), ids
panel = next(p for p in d["panels"] if p["targets"][0]["sqlFile"].endswith("work-item-churn.sql"))
assert panel["type"] == "table" and "list-price estimate" in panel["description"], panel
sql = (root / panel["targets"][0]["sqlFile"]).read_text()
final = sql.rsplit("\nSELECT", 1)[1]
cols = re.findall(r"(?:AS |\.)(\w+),?\s*$", final.split("\nFROM", 1)[0], re.M)
assert cols == ["repository", "item", "runs", "cost", "no_edit_share", "short_run_share"], cols
assert "ORDER BY runs DESC" in final, final
assert "tool_name IN ('Edit', 'Write')" in sql and "model_turns <= 2" in sql
assert "${persona:singlequote}" in sql and "raw_source = 'ci'" in sql
units = {o["matcher"]["options"]: pr["value"] for o in panel["fieldConfig"]["overrides"]
         for pr in o["properties"] if pr["id"] == "unit"}
assert any(re.search(k.strip("/"), "no_edit_share") and re.search(k.strip("/"), "short_run_share")
           and v == "percentunit" for k, v in units.items()), units
# no two panels overlap
cells = {}
for p in d["panels"]:
    g = p["gridPos"]
    for x in range(g["x"], g["x"] + g["w"]):
        for y in range(g["y"], g["y"] + g["h"]):
            assert (x, y) not in cells, (p["title"], cells[(x, y)])
            cells[(x, y)] = p["title"]
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "prompt-cache: a cache write cost share tile and a session inter-arrival panel (#3040)" {
  run python3 "$APPLY" --render "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run python3 - "$REPO" "$OUT/otel-prompt-cache.json" <<'PY'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
panels = json.loads((root / "otel/grafana/dashboards/prompt-cache.json").read_text())["panels"]
by_file = {p["targets"][0]["sqlFile"].rsplit("/", 1)[1]: p for p in panels}
tile, arrivals = by_file["cache-write-cost.sql"], by_file["session-interarrival.sql"]
assert tile["type"] == "stat" and tile["title"] == "Cache write $ share", tile["title"]
assert "list-price" in tile["description"]
# no two panels overlap, and none runs off the 24-column grid
cells = set()
for p in panels:
    g = p["gridPos"]
    assert g["x"] + g["w"] <= 24, p["title"]
    here = {(x, y) for x in range(g["x"], g["x"] + g["w"]) for y in range(g["y"], g["y"] + g["h"])}
    assert not cells & here, p["title"]
    cells |= here
assert len({p["id"] for p in panels}) == len(panels)
sql = (root / "otel/grafana/sql/session-interarrival.sql").read_text()
for col in ("under_5m", "from_5_to_60m", "over_60m"):
    assert f" AS {col}" in sql, col
assert "PARTITION BY persona ORDER BY" in sql
# the price list is filled in from model-pricing.tsv
rendered = [t["rawSQL"] for p in json.load(open(sys.argv[2]))["panels"] for t in p["targets"]]
cost = next(s for s in rendered if "write_usd_share" in s)
assert "claude_prices" not in cost.split("WITH", 1)[1] and "ROW('claude-" in cost
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "--claude-prices: the first matching row is the price model-pricing.sh picks (#3040)" {
  run python3 - "$REPO" "$APPLY" <<'PY'
import re, subprocess, sys
repo, apply = sys.argv[1:]
sql = subprocess.run([sys.executable, apply, "--claude-prices"], text=True, check=True, capture_output=True).stdout
rows = [(m[1], m[2], int(m[3]), *map(float, m.group(4, 5, 6))) for m in re.finditer(
    r"ROW\('([^']+)', '([\d-]+)', (-?\d+), ([\d.e-]+), ([\d.e-]+), ([\d.e-]+)\)", sql)]
globs = {l.split("\t")[0] for l in open(f"{repo}/scripts/lib/model-pricing.tsv") if l.startswith("claude-")}
def first(model, day, prompt):
    for pat, since, over, *rates in rows:
        rx = "".join(".*" if c == "%" else "." if c == "_" else re.escape(c) for c in pat)
        if re.fullmatch(rx, model) and since <= day and prompt > over:
            return rates
    return []
cases = [(g.strip("*") + s, day, n) for g in globs for s in ("", "-20991231")
         for day in ("2025-06-01", "2026-10-08", "2026-12-27") for n in (1, 100001)]
script = 'source "$1"; while read -r m d n; do printf "%s\n" "$(price_for "$m" "$d" "$n")"; done'
out = subprocess.run(["bash", "-c", script, "_", f"{repo}/scripts/lib/model-pricing.sh"], text=True, check=True,
                     capture_output=True, input="".join("%s %s %d\n" % c for c in cases)).stdout.splitlines()
for case, line in zip(cases, out, strict=True):
    want = [float(x) for x in line.split()]
    assert first(*case) == ([want[0], want[1], want[3]] if want else []), (case, want)
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}
