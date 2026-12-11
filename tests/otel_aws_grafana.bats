#!/usr/bin/env bats
# tests/otel_aws_grafana.bats: the Grafana workspace stack, otel/aws/grafana.yaml (#2714).
# The repository is public, so the template must name no account, ARN or bucket,
# and the Grafana role must stay read-only over curated data.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  STACK="${REPO_ROOT}/otel/aws/grafana.yaml"
}

# Load the template with CloudFormation tags read as plain values.
_load='
import sys, yaml
class L(yaml.SafeLoader): pass
L.add_multi_constructor("!", lambda l, s, n: l.construct_scalar(n) if isinstance(n, yaml.ScalarNode) else l.construct_sequence(n))
doc = yaml.load(open(sys.argv[1]), Loader=L)
res = doc["Resources"]
st = res["GrafanaRole"]["Properties"]["Policies"][0]["PolicyDocument"]["Statement"]
def resources(s):
    r = s["Resource"]
    return r if isinstance(r, list) else [r]
def actions(s):
    a = s["Action"]
    return a if isinstance(a, list) else [a]
'

@test "the stack names no account ID, bucket or workspace" {
  run grep -En '[0-9]{12}|otel-agent-telemetry-[a-z0-9]|g-[0-9a-f]{10}' "$STACK"
  [ "$status" -eq 1 ]
}

@test "the workspace is private: current account, Identity Center, Athena, its own role" {
  run python3 - "$STACK" <<PY
${_load}
w = res["Workspace"]["Properties"]
assert w["AccountAccessType"] == "CURRENT_ACCOUNT", w
assert w["AuthenticationProviders"] == ["AWS_SSO"], w
assert w["PermissionType"] == "CUSTOMER_MANAGED", w
assert w["DataSources"] == ["ATHENA"], w
assert w["RoleArn"] == "GrafanaRole.Arn", w
trust = res["GrafanaRole"]["Properties"]["AssumeRolePolicyDocument"]["Statement"]
assert [t["Principal"] for t in trust] == [{"Service": "grafana.amazonaws.com"}], trust
assert all("aws:SourceAccount" in t["Condition"]["StringEquals"] for t in trust), trust
print("ok")
PY
  [ "$status" -eq 0 ]
  [ "$output" = "ok" ]
}

@test "the Grafana role reads only parquet/, raw/source=factory/ and athena-results/, and writes only athena-results/" {
  run python3 - "$STACK" <<PY
${_load}
reads, writes = [], []
for s in st:
    assert s["Effect"] == "Allow", s
    a = actions(s)
    assert not any(x.endswith("*") and x.split(":")[1] == "*" for x in a), s
    if "s3:GetObject" in a:
        reads += resources(s)
    if any(x in a for x in ("s3:PutObject", "s3:DeleteObject")):
        writes += resources(s)
    assert "s3:DeleteObject" not in a, s
suffixes = sorted(r.split("}", 1)[-1] for r in reads)
assert suffixes == ["/athena-results/*", "/parquet/*", "/raw/source=factory/*"], suffixes
assert [w.split("}", 1)[-1] for w in writes] == ["/athena-results/*"], writes
assert not any("state/" in r for s in st for r in resources(s)), "state/ must stay unreadable"
print("ok")
PY
  [ "$status" -eq 0 ]
  [ "$output" = "ok" ]
}

@test "queries run only in the otel workgroup" {
  run python3 - "$STACK" <<PY
${_load}
q = [s for s in st if "athena:StartQueryExecution" in actions(s)]
assert len(q) == 1 and resources(q[0]) == ["arn:aws:athena:\${AWS::Region}:\${AWS::AccountId}:workgroup/\${WorkGroup}"], q
assert doc["Parameters"]["WorkGroup"]["Default"] == "otel"
print("ok")
PY
  [ "$status" -eq 0 ]
  [ "$output" = "ok" ]
}
