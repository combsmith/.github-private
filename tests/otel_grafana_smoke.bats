#!/usr/bin/env bats
# Tests for the panel-query smoke test in scripts/otel-grafana-apply.py (#3003):
# after the apply, every panel's query runs once through POST /api/ds/query.
#
# A stub HTTP server stands in for Grafana. It records every request, and fails
# a query whose SQL contains BROKEN the way Grafana does (HTTP 400 with the
# error under results.<refId>).

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export APPLY="$REPO/scripts/otel-grafana-apply.py"
  # Python puts the script's directory first on sys.path, so `from stub import *` finds this.
  cat > "$BATS_TEST_TMPDIR/stub.py" <<'PY'
import contextlib, http.server, importlib.util, io, json, os, threading, time
spec = importlib.util.spec_from_file_location("apply", os.environ["APPLY"])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

seen = []            # (method, path, authorization, body)
rows = {}            # SQL substring -> list of (field, values)
error_text = ["line 1:8: Column 'nope' cannot be resolved"]
inflight, peak, lock = [0], [0], threading.Lock()

class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        with lock:
            inflight[0] += 1; peak[0] = max(peak[0], inflight[0])
        time.sleep(0.02)
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        seen.append((self.command, self.path, self.headers.get("Authorization"), body))
        status, results = 200, {}
        for q in body["queries"]:
            sql = q["rawSQL"]
            if "GATEWAY" in sql:
                with lock: inflight[0] -= 1
                self.send_response(504); self.end_headers(); self.wfile.write(b"<html>Gateway Timeout</html>")
                return
            if "MISSING" in sql:
                continue
            if "BROKEN" in sql:
                status = 400
                results[q["refId"]] = {"error": error_text[0], "status": 400, "frames": []}
                continue
            cols = next((c for k, c in rows.items() if k in sql), [])
            results[q["refId"]] = {"status": 200, "frames": [{
                "schema": {"fields": [{"name": n} for n, _ in cols]},
                "data": {"values": [v for _, v in cols]}}]}
        with lock: inflight[0] -= 1
        self.send_response(status); self.end_headers()
        self.wfile.write(json.dumps({"results": results}).encode())
    def log_message(self, *a): pass

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
threading.Thread(target=srv.serve_forever, daemon=True).start()
os.environ["GRAFANA_URL"] = "http://127.0.0.1:%d" % srv.server_port
os.environ["GRAFANA_TOKEN"] = "apply-token"

def dash(panels, variables=(), uid="d1"):
    return {"uid": uid, "templating": {"list": list(variables)}, "panels": [
        {"title": t, "targets": [{"refId": "A", "format": 1, "rawSQL": s}]} for t, s in panels]}

def smoke(*dashboards):
    """(failure count, everything printed)"""
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
        failed = m.smoke_test(list(dashboards), "otel-athena")
    return failed, out.getvalue()

def sqls():
    return [b["queries"][0]["rawSQL"] for _, _, _, b in seen]
PY
}

py() { # runs stdin as a script beside stub.py
  cat > "$BATS_TEST_TMPDIR/case.py"
  run python3 "$BATS_TEST_TMPDIR/case.py"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "${lines[-1]}" = "ok" ]
}

@test "each panel's query is posted alone to the otel-athena data source, with the apply token and one fixed range" {
  py <<'PY'
from stub import *
failed, out = smoke(dash([("P1", "SELECT 1"), ("P2", "SELECT 2"), ("P3", "SELECT 3")]))
assert failed == 0, out
assert sqls() == ["SELECT 1", "SELECT 2", "SELECT 3"], sqls()
assert peak[0] == 1, peak
assert {(meth, p, a) for meth, p, a, _ in seen} == {("POST", "/api/ds/query", "Bearer apply-token")}, seen
assert all(len(b["queries"]) == 1 for *_, b in seen)
assert all(b["queries"][0]["datasource"]["uid"] == "otel-athena" for *_, b in seen)
ranges = {(b["from"], b["to"]) for *_, b in seen}
assert len(ranges) == 1, ranges
start, end = map(int, ranges.pop())
assert end - start == 24 * 3600 * 1000, (start, end)
# An asynchronous query would answer "started" before Athena reports the error.
assert all("meta" not in b["queries"][0] for *_, b in seen)
assert "d1" in out, out
print("ok")
PY
}

@test "a query error fails, naming the dashboard uid, the panel title and the error; the other panels still run" {
  py <<'PY'
from stub import *
failed, out = smoke(dash([("Bad panel", "SELECT BROKEN"), ("Good panel", "SELECT 1")], uid="otel-x"))
assert failed == 1, (failed, out)
line = [l for l in out.splitlines() if "Bad panel" in l]
assert len(line) == 1 and "otel-x" in line[0] and "Column 'nope' cannot be resolved" in line[0], out
assert "Good panel" not in out, out
assert sqls() == ["SELECT BROKEN", "SELECT 1"], sqls()
print("ok")
PY
}

@test "an empty result is not an error" {
  py <<'PY'
from stub import *
rows["zero rows"] = [("a", [])]
failed, out = smoke(dash([("No frames", "SELECT 1"), ("Zero rows", "SELECT 'zero rows'")]))
assert failed == 0, out
print("ok")
PY
}

@test "a gateway error, an answer without the query's result and a refused connection are failures, not a crash" {
  py <<'PY'
from stub import *
failed, out = smoke(dash([("Gateway", "SELECT GATEWAY"), ("No result", "SELECT MISSING")]))
assert failed == 2, out
assert "HTTP 504" in out and "Gateway Timeout" in out, out
assert "No result" in out, out
srv.shutdown(); srv.server_close()
failed, out = smoke(dash([("Down", "SELECT 1")]))
assert failed == 1 and "Down" in out, out
print("ok")
PY
}

@test "variables: All expands to every option, a stored default wins, and with neither the first option is used" {
  py <<'PY'
from stub import *
rows["PERSONAS"] = [("persona", ["desk", "o'brien", None])]
rows["SESSIONS"] = [("text", ["newest", "older"]), ("value", ["s-1", "s-2"])]
all_ = {"text": ["All"], "value": ["$__all"]}
q = lambda sql: {"refId": "v", "format": 1, "rawSQL": sql}
variables = [
    {"name": "source", "type": "custom", "query": "ci,laptop", "includeAll": True, "multi": True, "current": all_,
     "options": [{"value": "$__all"}, {"value": "ci"}, {"value": "laptop"}]},
    {"name": "persona", "type": "query", "includeAll": True, "multi": True, "current": all_, "query": q("SELECT PERSONAS")},
    {"name": "session", "type": "query", "query": q("SELECT SESSIONS WHERE s IN (${source:singlequote}) AND p IN (${persona:singlequote})")},
    {"name": "prompt", "type": "query", "current": {"value": "all"}, "query": q("SELECT PROMPTS")},
    {"name": "unused", "type": "query", "query": q("SELECT UNUSED")},
    {"name": "pattern", "type": "query", "includeAll": True, "allValue": ".*", "current": all_, "query": q("SELECT PATTERNS")},
]
failed, out = smoke(dash([("P", "SELECT ${session:sqlstring}, ${persona:sqlstring}, ${prompt:sqlstring}, '${pattern}', "
                                "${__from}, ${__to}, $__timeFilter(ts), $__rawTimeFrom('yyyy-MM-dd')")], variables))
assert failed == 0, out
body = seen[-1][3]
want = ("SELECT 's-1', 'desk','o''brien', 'all', '.*', %s, %s, $__timeFilter(ts), $__rawTimeFrom('yyyy-MM-dd')"
        % (body["from"], body["to"]))
assert sqls()[-1] == want, sqls()[-1]
# The session query itself gets the variables before it, and only the queries that are needed run.
assert sqls()[:-1] == ["SELECT PERSONAS",
    "SELECT SESSIONS WHERE s IN ('ci','laptop') AND p IN ('desk','o\\'brien')"], sqls()
print("ok")
PY
}

@test "a variable with no options becomes an empty string; a broken variable query is a failure that names it" {
  py <<'PY'
from stub import *
var = lambda sql: [{"name": "session", "type": "query", "query": {"refId": "v", "rawSQL": sql}}]
failed, out = smoke(dash([("P", "SELECT ${session:sqlstring}")], var("SELECT NOTHING")))
assert failed == 0 and sqls()[-1] == "SELECT ''", (out, sqls())
failed, out = smoke(dash([("P", "SELECT ${session:sqlstring}")], var("SELECT BROKEN")))
assert failed == 1 and "d1" in out and "variable session" in out and "cannot be resolved" in out, out
assert sqls()[-1] == "SELECT ''", sqls()
print("ok")
PY
}

@test "panels with the same query share one Athena run, and each is reported when it fails" {
  py <<'PY'
from stub import *
failed, out = smoke(dash([("One", "SELECT BROKEN"), ("Two", "SELECT BROKEN")]), dash([("Three", "SELECT BROKEN")], uid="d2"))
assert failed == 3, out
assert len(seen) == 1, sqls()
assert all(t in out for t in ("One", "Two", "Three")), out
print("ok")
PY
}

@test "error text is one line with account IDs, ARNs, buckets and workspace hosts removed" {
  py <<'PY'
from stub import *
acct = "1234" * 3
error_text[0] = ("denied\n::error::x arn:" + "aws:iam::" + acct + ":role/r on s3://bucket-" + acct + "/k and "
                 "g-abc.grafana-" + "workspace.us-east-1.amazonaws.com for " + acct)
failed, out = smoke(dash([("P", "SELECT BROKEN")]))
assert failed == 1, out
line = [l for l in out.splitlines() if "denied" in l]
assert len(line) == 1 and "::error::x" in line[0], out
for secret in (acct, "role/r", "bucket-", "g-abc", "us-east-1"):
    assert secret not in out, (secret, out)
print("ok")
PY
}

@test "panels left when the time budget runs out are failures, and send no query" {
  py <<'PY'
from stub import *
m.SMOKE_BUDGET_S = 0
failed, out = smoke(dash([("P1", "SELECT 1"), ("P2", "SELECT 2")]))
assert failed == 2 and "P1" in out and "P2" in out and "not checked" in out, out
assert seen == [], seen
print("ok")
PY
}

@test "every committed panel and variable resolves: no dashboard variable reaches the data source" {
  py <<'PY'
from stub import *
import re
paths = sorted((m.GRAFANA_DIR / "dashboards").glob("*.json"))
dashboards = [m.render(json.loads(p.read_text()), "otel-athena") for p in paths]
failed, out = smoke(*dashboards)
assert failed == 0, out
assert all(d["uid"] in out for d in dashboards), out
want = {t["rawSQL"] for d in dashboards for p in d["panels"] for t in p.get("targets", [])}
assert len(seen) >= len(want), (len(seen), len(want))
left = [s for s in sqls() if re.search(r"\$\{", s)]
assert left == [], left[0]
print("ok")
PY
}

@test "main runs the smoke test after a good apply, and its failure is the exit code; a failed apply skips it" {
  py <<'PY'
from stub import *
import sys
calls = []
answers = {}
def fake(method, path, body=None, timeout=30):
    calls.append(path)
    if path in answers:
        return answers[path]
    if path == "/api/ds/query":
        return 200, {"results": {body["queries"][0]["refId"]: {"frames": []}}}
    return 200, {}
m.request = fake
os.environ["GRAFANA_URL"] = "https://example.invalid"
sys.argv = ["apply"]
assert m.main() == 0
first = calls.index("/api/ds/query")
assert "/api/dashboards/db" in calls[:first] and set(calls[first:]) == {"/api/ds/query"}, calls
answers["/api/ds/query"] = (400, {"results": {}, "message": "bad"})
assert m.main() == 1
answers.clear(); calls.clear()
answers["/api/dashboards/db"] = (500, {"message": "no"})
assert m.main() == 1
assert "/api/ds/query" not in calls, calls
print("ok")
PY
}
