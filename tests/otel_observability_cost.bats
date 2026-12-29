#!/usr/bin/env bats
# Tests for the cost of the observability pipeline itself (#3106):
#   - the cost allocation tag on both stacks (otel/aws/*.yaml);
#   - the bucket-policy statement for AWS Data Exports, and who reads cost/;
#   - otel/athena/ddl/70-aws_cost.sql and queries/observability-cost.sql;
#   - the weekly report's section (scripts/otel/observability_cost.py) and the
#     GitHub lookups behind it (scripts/otel-anomaly-report.sh);
#   - the Agent cost dashboard's row, and the admin steps in the docs.
#
# The query runs in SQLite (tests/otel_athena_sqlite.py). aws and gh are stubs.
# Run:
#   scripts/test-local.sh tests/otel_observability_cost.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/otel-anomaly-report.sh"
  FIX="${REPO_ROOT}/tests/fixtures/otel-anomaly-report"
  FOUNDATION="${REPO_ROOT}/otel/aws/foundation.yaml"
  GRAFANA="${REPO_ROOT}/otel/aws/grafana.yaml"
  DDL="${REPO_ROOT}/otel/athena/ddl/70-aws_cost.sql"
  T="$BATS_TEST_TMPDIR"
  IN="${T}/in"
  OUT="${T}/out"
  mkdir -p "$IN" "${T}/bin"
  cp "$FIX"/* "$IN/"
  export ANOMALY_TODAY=2026-12-21
  export PYTHONPATH="${REPO_ROOT}/tests:${REPO_ROOT}/scripts/otel" PYTHONDONTWRITEBYTECODE=1
  unset ANOMALY_DRY_RUN ANOMALY_INPUT_DIR GITHUB_REPOSITORY
}

build() {
  ANOMALY_INPUT_DIR="$IN" run bash "$SCRIPT" build "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

section() { awk '/^(## |<details>)/{p=0} /^## Observability cost/{p=1} p' "${OUT}/report.md"; }

# python for a stack, with CloudFormation's tags read as plain values
_load='
import sys, yaml
class L(yaml.SafeLoader): pass
L.add_multi_constructor("!", lambda l, s, n: l.construct_scalar(n) if isinstance(n, yaml.ScalarNode) else l.construct_sequence(n))
res = yaml.load(open(sys.argv[1]), Loader=L)["Resources"]
def lst(v): return v if isinstance(v, list) else [v]
def statements(role): return [s for p in res[role]["Properties"]["Policies"] for s in p["PolicyDocument"]["Statement"]]
'

# ---------------------------------------------------------------------------
# the stacks
# ---------------------------------------------------------------------------

@test "stacks: every resource whose type takes tags carries the cost allocation tag" {
  for stack in "$FOUNDATION" "$GRAFANA"; do
    run python3 - "$stack" <<PY
${_load}
# the property that holds the tags; None: CloudFormation gives the type no tag property.
# A new type fails here until someone looks it up.
prop = {"AWS::S3::Bucket": "Tags", "AWS::S3::BucketPolicy": None, "AWS::IAM::OIDCProvider": "Tags",
        "AWS::IAM::Role": "Tags", "AWS::Glue::Database": None, "AWS::Athena::WorkGroup": "Tags",
        "AWS::Budgets::Budget": "ResourceTags", "AWS::Grafana::Workspace": "Tags"}
for name, r in res.items():
    p = prop[r["Type"]]
    if p is None:
        assert "Tags" not in r["Properties"] and "ResourceTags" not in r["Properties"], name
    else:
        assert {"Key": "workload", "Value": "agent-observability"} in r["Properties"].get(p, []), name
print("ok")
PY
    [ "$output" = "ok" ] || { echo "$stack"; echo "$output"; false; }
  done
}

@test "bucket policy: Data Exports may only put objects under cost/ and read the policy, for this account's exports" {
  run python3 - "$FOUNDATION" <<PY
${_load}
st = res["TelemetryBucketPolicy"]["Properties"]["PolicyDocument"]["Statement"]
allow = {s["Sid"]: s for s in st if s["Effect"] == "Allow"}
assert sorted(allow) == ["DataExportsReadBucketPolicy", "DataExportsWriteCost"], allow
principals = {"Service": ["billingreports.amazonaws.com", "bcm-data-exports.amazonaws.com"]}
cond = {"StringLike": {"aws:SourceAccount": "AWS::AccountId", "aws:SourceArn": [
    "arn:aws:cur:us-east-1:\${AWS::AccountId}:definition/*",
    "arn:aws:bcm-data-exports:us-east-1:\${AWS::AccountId}:export/*"]}}
w, r = allow["DataExportsWriteCost"], allow["DataExportsReadBucketPolicy"]
for s in (w, r):
    assert s["Principal"] == principals, s
    assert s["Condition"] == cond, s
assert lst(w["Action"]) == ["s3:PutObject"], w
assert lst(w["Resource"]) == ["\${TelemetryBucket.Arn}/cost/*"], w
assert lst(r["Action"]) == ["s3:GetBucketPolicy"], r
assert lst(r["Resource"]) == ["TelemetryBucket.Arn"], r
assert any(x["Sid"] == "DenyInsecureTransport" for x in st), st
print("ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

@test "roles: only the Grafana and weekly report roles read cost/, and no role writes it" {
  run python3 - "$FOUNDATION" "$GRAFANA" <<PY
${_load}
readers = set()
for path in sys.argv[1:]:
    res = yaml.load(open(path), Loader=L)["Resources"]
    for name, r in res.items():
        if r["Type"] != "AWS::IAM::Role":
            continue
        for s in statements(name):
            acts = lst(s["Action"])
            if any("/cost/" in x for x in lst(s["Resource"])):
                assert acts == ["s3:GetObject"], (name, s)
                readers.add((name, "read"))
            if "cost/*" in lst(s.get("Condition", {}).get("StringLike", {}).get("s3:prefix", [])):
                assert acts == ["s3:ListBucket"], (name, s)
                readers.add((name, "list"))
assert readers == {(r, a) for r in ("GrafanaRole", "AnomalyReportRole") for a in ("read", "list")}, readers
print("ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

# ---------------------------------------------------------------------------
# the table and the query
# ---------------------------------------------------------------------------

@test "ddl: aws_cost reads the export's data folder, one projected partition per billing month" {
  OTEL_S3_BUCKET=example-bucket run bash "${REPO_ROOT}/scripts/otel-parquet.sh" render "$DDL"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == "CREATE EXTERNAL TABLE IF NOT EXISTS otel_agent.aws_cost ("* ]]
  [[ "$output" == *"PARTITIONED BY (billing_period string)"* ]]
  [[ "$output" == *"STORED AS PARQUET"* ]]
  [[ "$output" == *"'projection.billing_period.format' = 'yyyy-MM'"* ]]
  [[ "$output" == *"'projection.billing_period.interval.unit' = 'MONTHS'"* ]]
  [[ "$output" == *"'storage.location.template' = 's3://example-bucket/cost/otel-cost/data/BILLING_PERIOD=\${billing_period}/'"* ]]
}

@test "ddl and docs: the export in the admin steps selects exactly the table's columns" {
  run python3 - "$DDL" "${REPO_ROOT}/otel/aws/README.md" <<'PY'
import re, sys
ddl, readme = open(sys.argv[1]).read(), open(sys.argv[2]).read()
body = ddl.split("otel_agent.aws_cost (", 1)[1].split("\n)", 1)[0]
cols = re.findall(r"^  (\w+) ", body, re.M)
select = re.search(r"SELECT ([\w, ]+) FROM COST_AND_USAGE_REPORT", readme).group(1)
assert select.split(", ") == cols and len(cols) > 5, (select, cols)
print("ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

@test "observability-cost.sql: tagged spend, plus the account's Glue and Grafana, before credits and tax; credits beside it" {
  run python3 - <<'PY'
import json
import otel_athena_sqlite as q
COLS = ("billing_period", "bill_payer_account_id", "line_item_usage_account_id", "line_item_usage_start_date",
        "line_item_line_item_type", "line_item_product_code", "line_item_unblended_cost", "resource_tags")
db = q.connect()
db.execute(f"CREATE TABLE aws_cost ({', '.join(COLS)})")
def item(product, cost, day="2026-12-05", tag="agent-observability", kind="Usage", account="payer", tags=True):
    m = json.dumps({"user_workload": tag} if tag else {}) if tags else None
    db.execute("INSERT INTO aws_cost VALUES (?,?,?,?,?,?,?,?)",
               (day[:7], "payer", account, day + " 00:00:00", kind, product, cost, m))
item("AmazonS3", 0.001)
item("AmazonS3", 0.002)
item("AmazonS3", 9, tag=None)                          # another bucket
item("AmazonS3", 9, tag="something-else")
item("AmazonS3", 9, tags=False)                        # no tag map at all
item("AmazonS3", -5, kind="Credit")
item("AmazonS3", -5, kind="Refund")
item("AmazonS3", 5, kind="Tax")
item("AmazonAthena", 0.5, day="2026-12-20")
item("AmazonAthena", 9, day="2026-12-21")              # today is not complete
item("AmazonAthena", 0.25, day="2026-11-16")           # the oldest day, in an older billing month
item("AmazonAthena", 9, day="2026-11-15")
item("AWSGlue", 0.1, tag=None)
item("AWSGlue", 9, tag=None, account="member")         # another account of the organization
item("AmazonGrafana", 4, tag=None)
item("AmazonGrafana", 5)                               # tagged
item("AWSNew", 1)                                      # a tagged service without a name here
got = [tuple(r.values()) for r in q.run(db, "observability-cost.sql")]
assert got == [
    ("2026-11-16", "Amazon Athena", "tag", 0.25, 0.0),
    ("2026-12-05", "AWS Glue", "account", 0.1, 0.0),
    ("2026-12-05", "AWSNew", "tag", 1.0, 0.0),
    ("2026-12-05", "Amazon Managed Grafana", "account", 4.0, 0.0),
    ("2026-12-05", "Amazon Managed Grafana", "tag", 5.0, 0.0),
    ("2026-12-05", "Amazon S3", "tag", 0.003, -10.0),
    ("2026-12-20", "Amazon Athena", "tag", 0.5, 0.0)], got
print(",".join(q.run(db, "observability-cost.sql")[0]))
PY
  [ "$output" = "$(head -n 1 "${FIX}/observability-cost.csv" | tr -d '"')" ] || { echo "$output"; false; }
}

# ---------------------------------------------------------------------------
# the weekly report
# ---------------------------------------------------------------------------

@test "report: AWS cost by service over the window, summed before it is rounded" {
  build
  s="$(section)"
  # three S3 days of $0.004 are $0.01; the days outside the window, and their credit, are left out
  grep -qF -- '- AWS: $4.54 before credits and tax (Amazon Managed Grafana $4.50, Amazon Athena $0.03, Amazon S3 $0.01, AWS Glue $0.00). 3 of 14 days have cost data. Credits and refunds against it: $-0.02.' <<< "$s" || { echo "$s"; false; }
  # not read offline: said so, not shown as 0
  grep -q -- '^- Runner time: not read' <<< "$s"
  grep -q -- '^- Agents acting on telemetry: not read' <<< "$s"
}

@test "report: runner time, and the agent runs on telemetry issues and their PRs" {
  printf 'otel-parquet\t14\t70.5\notel-shipper\t112\t240\n' > "${IN}/observability-runs.tsv"
  # broodly PR 41 is run 7001 (315,000 tokens, $4.20); no run is on issue 999
  printf 'combsmith/broodly\tpr\t41\ncombsmith/broodly\tissue\t999\n' > "${IN}/observability-items.tsv"
  build
  s="$(section)"
  grep -qF -- '- Runner time: 311 minutes over 126 runs of the `otel-*` workflows' <<< "$s" || { echo "$s"; false; }
  grep -qF -- '- Agents acting on telemetry: $4.20 and 315,000 tokens over 1 run' <<< "$s" || { echo "$s"; false; }
  [[ "$s" == *"list-price estimate"* ]]
  # nothing worked on one: a real zero
  printf 'combsmith/broodly\tissue\t999\n' > "${IN}/observability-items.tsv"
  build
  grep -qF -- '- Agents acting on telemetry: $0.00 and 0 tokens over 0 runs' <<< "$(section)"
}

@test "report: no export yet, no tagged line item, and a failed query each say so" {
  sed -i '2,$d' "${IN}/observability-cost.csv"
  printf 'otel-parquet\t1\t5\n' > "${IN}/observability-runs.tsv"
  build
  grep -q -- '^- AWS: no cost data' <<< "$(section)" || { section; false; }
  printf '"2026-12-01","AWS Glue","account","0.0"\n' >> "${IN}/observability-cost.csv"
  build
  [[ "$(section)" == *"No line item carries the cost allocation tag"* ]] || { section; false; }
  rm "${IN}/observability-cost.csv"
  build
  grep -qF -- '- AWS: not run: not in the input directory' <<< "$(section)"
  grep -q '^## Summary' "${OUT}/report.md"
}

# gh_stub: a gh that applies --jq to canned pages, as the real one does
gh_stub() {
  export GH_LOG="${T}/gh.log"
  : > "$GH_LOG"
  cat > "${T}/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_LOG:?}"
[[ "$1" == api ]] || exit 1
q=.
for ((i = 1; i <= $#; i++)); do [[ "${!i}" != --jq ]] || { j=$((i + 1)); q="${!j}"; }; done
[[ -z "${GH_FAIL:-}" || "$*" != *"$GH_FAIL"* ]] || exit 1
case "$*" in
  *workflows/otel-shipper.yml/runs*) echo '{"workflow_runs":[
    {"status":"completed","conclusion":"success","run_started_at":"2026-12-01T00:00:00Z","updated_at":"2026-12-01T00:02:00Z"},
    {"status":"completed","conclusion":"failure","run_started_at":"2026-12-02T00:00:00Z","updated_at":"2026-12-02T00:01:30Z"},
    {"status":"completed","conclusion":"skipped","run_started_at":"2026-12-02T00:00:00Z","updated_at":"2026-12-02T01:00:00Z"},
    {"status":"in_progress","conclusion":null,"run_started_at":"2026-12-02T00:00:00Z","updated_at":"2026-12-02T01:00:00Z"}]}' ;;
  *workflows/*) echo '{"workflow_runs":[]}' ;;
  *issues\?*labels=otel-anomaly\&*) echo '[{"number":50},{"number":51,"pull_request":{}}]' ;;
  *issues\?*labels=*) echo '[]' ;;
  *pulls\?*\&page=1\ *) jq -n '[range(100) | {number: (1000 + .), updated_at: "2026-12-10T00:00:00Z", head: {ref: "x"}}]
    | .[0].head.ref = "dev-lead/issue-50-20261201-0000" | .[1].head.ref = "dev-lead/issue-5-20261201-0000"' ;;
  *pulls\?*\&page=2\ *) echo '[{"number":900,"updated_at":"2026-11-01T00:00:00Z","head":{"ref":"dev-lead/issue-50-1"}}]' ;;
  *) echo '[]' ;;
esac | jq -r "$q"
STUB
  chmod +x "${T}/bin/gh"
  export PATH="${T}/bin:${PATH}" GITHUB_REPOSITORY=combsmith/.github-private
}

# collect: the lookups alone, from the script's functions
collect() {
  mkdir -p "$OUT"
  run bash -c 'source "$1"; collect_observability "$2"' _ "$SCRIPT" "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "lookups: minutes per otel workflow in the window; telemetry issues, and the PRs opened for them" {
  gh_stub
  collect
  # every otel-*.yml workflow is asked about; a skipped or running run has no time
  [ "$(wc -l < "${OUT}/observability-runs.tsv")" -eq "$(find "${REPO_ROOT}/.github/workflows" -name 'otel-*.yml' | wc -l)" ]
  grep -qxF "$(printf 'otel-shipper\t2\t3.5')" "${OUT}/observability-runs.tsv" || { cat "${OUT}/observability-runs.tsv"; false; }
  grep -qxF "$(printf 'otel-parquet\t0\t0.0')" "${OUT}/observability-runs.tsv"
  grep -q 'created=2026-11-30..2026-12-13' "$GH_LOG"
  # PR 1000 is issue 50's; PR 1001 is issue 5's
  [ "$(sort "${OUT}/observability-items.tsv")" = "$(printf 'combsmith/.github-private\t%s\n' $'issue\t50' $'pr\t1000' $'pr\t51' $'pr\t900' | sort)" ] \
    || { cat "${OUT}/observability-items.tsv"; false; }
  # stops at the page that reaches back before the window
  run ! grep -q 'pulls?.*page=3' "$GH_LOG"
  run ! grep -Eq -- '-X|--method|-f |-F ' "$GH_LOG"
}

@test "lookups: a failed call leaves that figure out, never a partial one" {
  gh_stub
  GH_FAIL=otel-parquet.yml collect
  [ ! -e "${OUT}/observability-runs.tsv" ]
  [ -s "${OUT}/observability-items.tsv" ]
  [[ "$output" == *"::warning"* ]] || { echo "$output"; false; }
  rm -rf "$OUT"
  GH_FAIL='&page=2' collect
  [ -s "${OUT}/observability-runs.tsv" ]
  [ ! -e "${OUT}/observability-items.tsv" ]
  rm -rf "$OUT"
  unset GITHUB_REPOSITORY
  collect
  [ ! -e "${OUT}/observability-runs.tsv" ]
}

# ---------------------------------------------------------------------------
# the dashboard and the docs
# ---------------------------------------------------------------------------

@test "dashboard: Agent cost has an observability row whose panels run the saved query" {
  run python3 - "$REPO_ROOT" <<'PY'
import json, pathlib, re, sys
root = pathlib.Path(sys.argv[1])
panels = json.loads((root / "otel/grafana/dashboards/agent-cost.json").read_text())["panels"]
row = next(p for p in panels if p["type"] == "row")
assert "bservability" in row["title"], row
mine = [p for p in panels if any(t.get("sqlFile") == "otel/athena/queries/observability-cost.sql" for t in p["targets"])]
assert sorted(p["type"] for p in mine) == ["table", "timeseries"], mine
for p in mine:
    assert p["gridPos"]["y"] > row["gridPos"]["y"], p["title"]
    assert "before credits" in p["description"], p["title"]
    assert "currencyUSD" in json.dumps(p["fieldConfig"]), p["title"]
# a service can bill tagged and untagged on one day: sum them, so each series has one point a day
ts = next(p for p in mine if p["type"] == "timeseries")
ids = [x["id"] for x in ts["transformations"]]
assert ids.index("groupBy") < ids.index("prepareTimeSeries"), ids
g = next(x for x in ts["transformations"] if x["id"] == "groupBy")["options"]["fields"]
assert {k for k, v in g.items() if v["operation"] == "groupby"} == {"day", "service"}, g
assert g["cost_usd"]["aggregations"] == ["sum"], g
assert len({p["id"] for p in panels}) == len(panels)
cells = set()
for p in panels:
    g = p["gridPos"]
    for cell in ((x, y) for x in range(g["x"], g["x"] + g["w"]) for y in range(g["y"], g["y"] + g["h"])):
        assert cell not in cells, p["title"]
        cells.add(cell)
print("ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

@test "docs and ci: the admin steps, the columns and the prefix are documented; the OTel job runs this suite" {
  local c s
  s="$(awk '/^## /{p=0} /^## Observability cost/{p=1} p' "${REPO_ROOT}/otel/aws/README.md")"
  for c in 'bcm-data-exports create-export' 'update-cost-allocation-tags-status' 'otel-parquet.sh ddl' \
           'desk-otel-boundary' 'otel-grafana-apply.yml' '24 hours' 'user_workload'; do
    grep -qF -- "$c" <<< "$s" || { echo "not in the admin steps: $c"; false; }
  done
  # the export's JSON in the steps is valid
  awk '/^cat > .*JSON/{p=1; next} /^ *JSON$/{p=0} p' <<< "$(sed 's/^   //' <<< "$s")" | jq -e '.DataQuery.TableConfigurations.COST_AND_USAGE_REPORT.TIME_GRANULARITY == "DAILY"' >/dev/null
  s="$(awk '/^## /{p=0} /^## Observability cost/{p=1} p' "${REPO_ROOT}/otel/athena/README.md")"
  for c in $(head -n 1 "${FIX}/observability-cost.csv" | tr -d '"' | tr , ' '); do
    grep -q "^| \`${c}\` |" <<< "$s" || { echo "no definition: $c"; false; }
  done
  grep -q 'tests/otel_observability_cost.bats' "${REPO_ROOT}/.github/workflows/lint.yml"
  run grep -En '[0-9]{12}|otel-agent-telemetry-[a-z0-9]' "$DDL" "$FOUNDATION" "$GRAFANA" "${REPO_ROOT}/otel/aws/README.md" \
    "${REPO_ROOT}/otel/athena/queries/observability-cost.sql"
  [ "$status" -eq 1 ]
}
