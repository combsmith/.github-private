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

@test "the Grafana role reads only parquet/, cost/, raw/source=factory/ and athena-results/, and writes only athena-results/" {
  run python3 - "$STACK" <<PY
${_load}
reads, writes = [], []
for s in st:
    assert s["Effect"] == "Allow", s
    a = actions(s)
    assert not any(x == "*" or x.endswith(":*") for x in a), s
    if "s3:GetObject" in a:
        reads += resources(s)
    if any(x in a for x in ("s3:PutObject", "s3:DeleteObject")):
        writes += resources(s)
    assert "s3:DeleteObject" not in a, s
suffixes = sorted(r.split("}", 1)[-1] for r in reads)
assert suffixes == ["/athena-results/*", "/cost/*", "/parquet/*", "/raw/source=factory/*"], suffixes
assert [w.split("}", 1)[-1] for w in writes] == ["/athena-results/*"], writes
assert not any("state/" in r for s in st for r in resources(s)), "state/ must stay unreadable"
print("ok")
PY
  [ "$status" -eq 0 ]
  [ "$output" = "ok" ]
}

@test "the bucket root lists one level only, and catalog metadata is limited to the Athena data catalog" {
  run python3 - "$STACK" <<PY
${_load}
for s in st:
    if "s3:ListBucket" not in actions(s):
        continue
    c = s.get("Condition", {})
    prefixes = c.get("StringLike", {}).get("s3:prefix") or [c.get("StringEquals", {}).get("s3:prefix")]
    prefixes = prefixes if isinstance(prefixes, list) else [prefixes]
    assert None not in prefixes, s
    if "" in prefixes:
        assert c["StringEquals"].get("s3:delimiter") == "/", s
star = [s for s in st if "*" in resources(s)]
assert sorted(a for s in star for a in actions(s)) == ["athena:ListDataCatalogs", "athena:ListWorkGroups"], star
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

# ---------------------------------------------------------------------------
# The deploy-on-merge role (#2841)
# ---------------------------------------------------------------------------

@test "the deploy role trusts only GitHub OIDC from this repository's otel-grafana Environment" {
  run python3 - "$STACK" <<PY
${_load}
role = res["GrafanaDeployerRole"]["Properties"]
assert role["RoleName"] == "otel-grafana-deployer", role
trust = role["AssumeRolePolicyDocument"]["Statement"]
assert len(trust) == 1, trust
t = trust[0]
assert t["Effect"] == "Allow" and t["Action"] == "sts:AssumeRoleWithWebIdentity", t
# The provider foundation.yaml creates, by its derived ARN: no second provider.
assert t["Principal"] == {"Federated": "arn:aws:iam::\${AWS::AccountId}:oidc-provider/token.actions.githubusercontent.com"}, t
assert not any(r["Type"] == "AWS::IAM::OIDCProvider" for r in res.values())
assert list(t["Condition"]) == ["StringEquals"], t
c = t["Condition"]["StringEquals"]
assert c == {
    "token.actions.githubusercontent.com:aud": "sts.amazonaws.com",
    "token.actions.githubusercontent.com:sub": "\${GithubSubjectPrefix}:environment:\${DeployEnvironment}",
}, c
# Its own Environment, never a storage role's, and no ref pin.
assert doc["Parameters"]["DeployEnvironment"]["Default"] == "otel-grafana", doc["Parameters"]["DeployEnvironment"]
assert "ref:refs/heads" not in str(t), t
# The prefix parameter admits only this repository (plain or immutable format).
import re
pat = re.compile(doc["Parameters"]["GithubSubjectPrefix"]["AllowedPattern"])
for ok in ("repo:combsmith/.github-private", "repo:combsmith@1/.github-private@2"):
    assert pat.fullmatch(ok), ok
for bad in ("repo:combsmith/.github", "repo:combsmith/.github-privateX", "repo:other/.github-private",
            "repo:combsmith/.github-private:ref:refs/heads/x", "repo:combsmith/*", "repo:combsmith/.github-private*"):
    assert not pat.fullmatch(bad), bad
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "ok" ]
}

@test "the deploy role holds exactly the five token and describe actions, on the workspace only" {
  run python3 - "$STACK" <<PY
${_load}
role = res["GrafanaDeployerRole"]["Properties"]
assert "ManagedPolicyArns" not in role, role
pols = role["Policies"]
assert len(pols) == 1, pols
stmts = pols[0]["PolicyDocument"]["Statement"]
assert all(s["Effect"] == "Allow" for s in stmts), stmts
acts = sorted(a for s in stmts for a in actions(s))
assert acts == sorted([
    "grafana:DescribeWorkspace",
    "grafana:ListWorkspaceServiceAccounts",
    "grafana:CreateWorkspaceServiceAccountToken",
    "grafana:DeleteWorkspaceServiceAccountToken",
    "grafana:ListWorkspaceServiceAccountTokens",
]), acts
rs = [r for s in stmts for r in resources(s)]
assert set(rs) == {"arn:aws:grafana:\${AWS::Region}:\${AWS::AccountId}:/workspaces/\${Workspace}"}, rs
assert not any("*" in r for r in rs), rs
out = doc["Outputs"]["GrafanaDeployerRoleArn"]["Value"]
assert out == "GrafanaDeployerRole.Arn", out
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "ok" ]
}
