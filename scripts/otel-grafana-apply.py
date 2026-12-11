#!/usr/bin/env python3
"""Apply the OTel Grafana data source and dashboards (#2714, epic #2703).

Upserts otel/grafana/datasource.json and every otel/grafana/dashboards/*.json
into a Grafana workspace. A dashboard panel target may name an "sqlFile"
(a repo-relative .sql path) instead of "rawSQL"; the file is inlined, so the
dashboards run exactly the saved Athena queries in otel/athena/queries/.

Environment (values are never printed):
  GRAFANA_URL    workspace URL, https://<id>.grafana-workspace.<region>.amazonaws.com
  GRAFANA_TOKEN  a workspace service-account token with the Admin role
Options:
  --render DIR   write the rendered dashboards to DIR and exit (no network)
"""
import argparse
import json
import os
import pathlib
import sys
import urllib.error
import urllib.parse
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
GRAFANA_DIR = ROOT / "otel" / "grafana"


def load_sql(rel):
    path = (ROOT / rel).resolve()
    if ROOT not in path.parents or path.suffix != ".sql":
        raise SystemExit(f"sqlFile must be a .sql file inside the repository: {rel}")
    return path.read_text().strip().rstrip(";").strip()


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


def request(method, path, body=None):
    url = os.environ["GRAFANA_URL"].rstrip("/") + path
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers={
        "Authorization": "Bearer " + os.environ["GRAFANA_TOKEN"],
        "Content-Type": "application/json",
    })
    try:
        with OPENER.open(req, timeout=30) as resp:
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


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--render", metavar="DIR")
    args = parser.parse_args()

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
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
