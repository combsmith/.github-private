#!/usr/bin/env python3
"""Apply the OTel Grafana data source and dashboards (#2714, epic #2703).

Upserts otel/grafana/datasource.json and every otel/grafana/dashboards/*.json
into a Grafana workspace. A dashboard panel target may name an "sqlFile"
(a repo-relative .sql path) instead of "rawSQL"; the file is inlined, so the
dashboards run exactly the saved Athena queries in otel/athena/queries/.
${claude_prices} in a file becomes the Claude rows of scripts/lib/model-pricing.tsv.

After a good apply it runs every panel's query once and fails on a query error
(#3003, see smoke_test): Grafana saves a dashboard without running its queries.

Environment (values are never printed):
  GRAFANA_URL    workspace URL, https://<id>.grafana-workspace.<region>.amazonaws.com
  GRAFANA_TOKEN  a workspace service-account token with the Admin role
Options:
  --render DIR   write the rendered dashboards to DIR and exit (no network)
  --claude-prices  print the ${claude_prices} SQL array and exit (scripts/otel-parquet.sh render)
"""
import argparse
import http.client
import json
import os
import pathlib
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
GRAFANA_DIR = ROOT / "otel" / "grafana"
PRICING = ROOT / "scripts" / "lib" / "model-pricing.tsv"

SMOKE_RANGE_S = 24 * 3600
# The workflow's token and its job both last 10 minutes: stop early enough to report and
# to leave time for the step that deletes the token.
SMOKE_BUDGET_S = 420
SMOKE_QUERY_TIMEOUT_S = 120
# Anchored at process start, so the apply requests before the smoke test count against it.
STARTED = time.monotonic()


def claude_prices():
    """The Claude rows of model-pricing.tsv as a SQL array, best match first: the first row
    that fits a request (model, date, prompt size) is its price, as in model-pricing.sh.
    Row: LIKE pattern, effective_from, over_prompt_tokens, input, cache_read, output."""
    rows = []
    for line in PRICING.read_text().splitlines():
        if not line.startswith("claude-"):
            continue
        try:
            glob, since, p_in, p_read, _, p_out, *over = line.split("\t")
            if not re.fullmatch(r"[a-z0-9.*?-]+", glob) or not re.fullmatch(r"\d{4}-\d\d-\d\d", since):
                raise ValueError
            # -1: a row with no tier fits a prompt of any size, 0 included
            over_val = int(over[0]) if over and over[0] else -1
            rows.append((len(re.sub(r"[*?]", "", glob)), since, over_val,
                         glob.replace("*", "%").replace("?", "_"), float(p_in), float(p_read), float(p_out)))
        except (ValueError, IndexError):
            raise SystemExit(f"{PRICING.name}: cannot use the row {line!r}")
    if not rows:
        raise SystemExit(f"{PRICING.name}: no Claude prices")
    rows.sort(key=lambda r: r[:3], reverse=True)
    return "ARRAY[" + ", ".join(
        f"ROW('{like}', '{since}', {over}, {p_in}, {p_read}, {p_out})"
        for _, since, over, like, p_in, p_read, p_out in rows) + "]"


def load_sql(rel):
    path = (ROOT / rel).resolve()
    if ROOT not in path.parents or path.suffix != ".sql":
        raise SystemExit(f"sqlFile must be a .sql file inside the repository: {rel}")
    sql = path.read_text().strip().rstrip(";").strip()
    return sql.replace("${claude_prices}", claude_prices()) if "${claude_prices}" in sql else sql


def render(dashboard, ds_uid):
    for panel in dashboard.get("panels", []):
        panel["datasource"] = {"type": "grafana-athena-datasource", "uid": ds_uid}
        for target in panel.get("targets", []):
            rel = target.pop("sqlFile", None)
            if rel:
                target["rawSQL"] = load_sql(rel)
            target["datasource"] = panel["datasource"]
            target.setdefault("connectionArgs", {
                "region": "__default", "catalog": "__default", "database": "__default",
            })
    # A query variable may also name an sqlFile.
    for var in dashboard.get("templating", {}).get("list", []):
        query = var.get("query")
        if isinstance(query, dict) and query.get("sqlFile"):
            query["rawSQL"] = load_sql(query.pop("sqlFile"))
    return dashboard


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """Never follow a redirect: urllib would resend the Authorization header to the new
    location, even over plain HTTP or to another host. A 3xx comes back as an error."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def request(method, path, body=None, timeout=30):
    url = os.environ["GRAFANA_URL"].rstrip("/") + path
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers={
        "Authorization": "Bearer " + os.environ["GRAFANA_TOKEN"],
        "Content-Type": "application/json",
    })
    try:
        with OPENER.open(req, timeout=timeout) as resp:
            return resp.status, parse_body(resp.read())
    except urllib.error.HTTPError as err:
        return err.code, parse_body(err.read())


def parse_body(raw):
    """A proxy or gateway may answer with HTML; keep its text as the message."""
    try:
        body = json.loads(raw or b"{}")
    except (json.JSONDecodeError, UnicodeDecodeError):
        return {"message": raw[:200].decode("utf-8", "replace")}
    return body if isinstance(body, dict) else {"message": str(body)[:200]}


def redact(text):
    """One line without account identifiers: the workflow log is public, and Athena and IAM
    errors quote ARNs, bucket names and account IDs."""
    text = re.sub(r"arn:[^\s\"',)]+", "<arn>", " ".join(str(text).split()))
    text = re.sub(r"s3://[^\s\"',)]+", "<s3-uri>", text)
    text = re.sub(r"[\w.-]+\.grafana-workspace\.[\w.-]+", "<workspace>", text)
    return re.sub(r"[\w-]*\d{12}[\w-]*", "<id>", text)[:500]


class Raw(str):
    """A variable's allValue: Grafana inserts it as it is, whatever the format."""


def format_value(value, fmt):
    """A variable value as Grafana writes it for ${name} or ${name:fmt}."""
    if isinstance(value, Raw):
        return value
    values = [str(v) for v in (value if isinstance(value, list) else [value])]
    if fmt == "singlequote":
        return ",".join("'" + v.replace("'", "\\'") + "'" for v in values)
    if fmt == "sqlstring":
        return ",".join("'" + v.replace("'", "''").replace('"', '\\"') + "'" for v in values)
    if fmt is None:
        return ",".join(values)
    raise ValueError(f"the smoke test does not support the variable format :{fmt}")


VARIABLE = re.compile(r"\$(?:\{(\w+)(?::(\w+))?\}|(\w+))")


def interpolate(sql, lookup):
    """Replace dashboard variables. lookup(name) returns None for a name that is not one (a
    plugin macro such as $__timeFilter), which is left for the data source."""
    def replace(match):
        value = lookup(match[1] or match[3])
        return match[0] if value is None else format_value(value, match[2])
    return VARIABLE.sub(replace, sql)


def first_column(frames):
    """A variable query's options: the "value" column, else the first one."""
    for frame in frames:
        names = [f.get("name") for f in frame.get("schema", {}).get("fields", [])]
        columns = frame.get("data", {}).get("values", [])
        if columns:
            idx = names.index("value") if "value" in names else 0
            if idx < len(columns):
                return [str(v) for v in columns[idx] if v is not None]
    return []


class QueryRunner:
    """Runs queries one at a time over one fixed range. Identical queries run once."""

    def __init__(self, ds_uid):
        self.datasource = {"type": "grafana-athena-datasource", "uid": ds_uid}
        self.to_ms = int(time.time() * 1000)
        self.from_ms = self.to_ms - SMOKE_RANGE_S * 1000
        self.deadline = STARTED + SMOKE_BUDGET_S
        self.done = {}

    def run(self, query, lookup):
        """(frames, None) on success, also when there are no rows; else (None, error)."""
        if not query.get("rawSQL"):
            return None, "the query has no rawSQL"
        try:
            sql = interpolate(query["rawSQL"], lookup)
        except ValueError as err:
            return None, str(err)
        # No meta.queryFlow "async": the plugin then waits for Athena and returns its error.
        query = {**query, "rawSQL": sql, "refId": "A", "datasource": self.datasource}
        key = json.dumps(query, sort_keys=True)
        if key not in self.done:
            left = self.deadline - time.monotonic()
            if left <= 0:
                return None, f"not checked: the smoke test used up its {SMOKE_BUDGET_S} s"
            self.done[key] = self.post(query, min(left, SMOKE_QUERY_TIMEOUT_S))
        return self.done[key]

    def post(self, query, timeout):
        body = {"from": str(self.from_ms), "to": str(self.to_ms), "queries": [query]}
        try:
            status, answer = request("POST", "/api/ds/query", body, timeout=timeout)
        except (OSError, http.client.HTTPException) as err:
            return None, f"no answer: {str(err) or type(err).__name__}"
        result = (answer.get("results") or {}).get(query["refId"]) or {}
        if result.get("error"):
            return None, result["error"]
        if status != 200:
            return None, f"HTTP {status} {answer.get('message', '')}"
        if not result:
            return None, "the answer has no result for the query"
        return result.get("frames") or [], None


class Variables:
    """A dashboard's variables, each resolved when a query first uses it, so an unused one
    costs no Athena query. The value is the stored default, else the first option."""

    def __init__(self, dashboard, runner, report):
        self.defs = {v["name"]: v for v in dashboard.get("templating", {}).get("list", [])}
        self.runner = runner
        self.report = report
        self.values = {"__from": str(runner.from_ms), "__to": str(runner.to_ms)}

    def lookup(self, name):
        if name not in self.values and name in self.defs:
            self.values[name] = ""  # what a variable that refers to itself would see
            self.values[name] = self.resolve(self.defs[name])
        return self.values.get(name)

    def resolve(self, var):
        current = (var.get("current") or {}).get("value")
        is_all = current in ("$__all", ["$__all"])
        if current and not is_all:
            return current
        if is_all and var.get("allValue"):
            return Raw(var["allValue"])
        if isinstance(var.get("query"), dict):
            frames, error = self.runner.run(var["query"], self.lookup)
            if error:
                self.report(f"variable {var['name']}", error)
            options = first_column(frames or [])
        else:
            options = [o["value"] for o in var.get("options", []) if o["value"] != "$__all"]
        if not options:
            return ""  # valid SQL that matches nothing
        return options if is_all else options[0]


def all_panels(panels):
    for panel in panels:
        yield panel
        yield from all_panels(panel.get("panels", []))  # a collapsed row holds its panels


def smoke_test(dashboards, ds_uid):
    """Run every panel's query through the data source; return the number of failures. It
    only reads. An empty result is fine: the check is that the query runs."""
    runner = QueryRunner(ds_uid)
    failures = 0
    for dash in dashboards:
        before = failures

        def report(what, error, uid=dash["uid"]):
            nonlocal failures
            failures += 1
            print(f"smoke test {uid}: {what}: {redact(error)}", file=sys.stderr)

        variables = Variables(dash, runner, report)
        count = 0
        for panel in all_panels(dash.get("panels", [])):
            for target in panel.get("targets", []):
                count += 1
                _, error = runner.run(target, variables.lookup)
                if error:
                    report(f'panel "{panel.get("title", "")}"', error)
        if failures == before:
            print(f"smoke test {dash['uid']}: ok ({count} panel queries)")
    return failures


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--render", metavar="DIR")
    parser.add_argument("--claude-prices", action="store_true")
    args = parser.parse_args()

    if args.claude_prices:
        print(claude_prices())
        return 0

    datasource = json.loads((GRAFANA_DIR / "datasource.json").read_text())
    dashboards = [
        render(json.loads(p.read_text()), datasource["uid"])
        for p in sorted((GRAFANA_DIR / "dashboards").glob("*.json"))
    ]

    if args.render:
        out = pathlib.Path(args.render)
        out.mkdir(parents=True, exist_ok=True)
        for dash in dashboards:
            (out / f"{dash['uid']}.json").write_text(json.dumps(dash, indent=2) + "\n")
        print(f"rendered {len(dashboards)} dashboard(s) to {out}")
        return 0

    for var in ("GRAFANA_URL", "GRAFANA_TOKEN"):
        if not os.environ.get(var):
            raise SystemExit(f"{var} is not set")
    url = os.environ["GRAFANA_URL"]
    # The Admin token goes in a header: never send it over plain HTTP.
    if not url.startswith("https://"):
        raise SystemExit("GRAFANA_URL must start with https://")
    # The Athena workgroup lives in the workspace's region: take it from the workspace URL.
    host = urllib.parse.urlparse(url).hostname or ""
    parts = host.split(".grafana-workspace.")
    if len(parts) == 2 and "." in parts[1]:
        datasource.setdefault("jsonData", {})["defaultRegion"] = parts[1].split(".")[0]
    else:
        print(f"warning: no region in {host or url!r}; the data source keeps the plugin's default region",
              file=sys.stderr)

    status, body = request("GET", f"/api/datasources/uid/{datasource['uid']}")
    if status == 200:
        status, body = request("PUT", f"/api/datasources/uid/{datasource['uid']}", datasource)
    elif status == 404:
        status, body = request("POST", "/api/datasources", datasource)
    # Any other answer (5xx, 401, 403) is an error, never a reason to create.
    if status not in (200, 201):
        print(f"data source {datasource['uid']}: HTTP {status} {body.get('message', '')}", file=sys.stderr)
        return 1
    print(f"data source {datasource['uid']}: ok")

    failed = 0
    for dash in dashboards:
        status, body = request("POST", "/api/dashboards/db", {"dashboard": dash, "overwrite": True})
        if status == 200:
            print(f"dashboard {dash['uid']}: ok ({body.get('url', '')})")
        else:
            failed += 1
            print(f"dashboard {dash['uid']}: HTTP {status} {body.get('message', '')}", file=sys.stderr)
    if failed:
        return 1
    return 1 if smoke_test(dashboards, datasource["uid"]) else 0


if __name__ == "__main__":
    sys.exit(main())
