#!/usr/bin/env bats
# tests/otel_grafana_apply_workflow.bats: .github/workflows/otel-grafana-apply.yml,
# the deploy-on-merge of the OTel Grafana dashboards (#2841). The repository is
# public: identifiers are secrets read by name, the minted key is masked, and the
# token is always deleted.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  WORKFLOW="${REPO_ROOT}/.github/workflows/otel-grafana-apply.yml"
}

_load='
import sys, yaml
w = yaml.safe_load(open(sys.argv[1]))
on = w[True] if True in w else w["on"]
job = w["jobs"]["apply"]
steps = job["steps"]
def step(name):
    found = [s for s in steps if s.get("name") == name]
    assert len(found) == 1, (name, [s.get("name") for s in steps])
    return found[0]
'

@test "triggers: push to main on the Grafana, saved-query and apply-script paths, and manual dispatch" {
  run python3 - "$WORKFLOW" <<PY
${_load}
assert sorted(on) == ["push", "workflow_dispatch"], list(on)
assert on["push"]["branches"] == ["main"], on["push"]
assert sorted(on["push"]["paths"]) == sorted([
    "otel/grafana/**", "otel/athena/queries/**", "scripts/otel-grafana-apply.py",
    "scripts/lib/model-pricing.tsv",
]), on["push"]["paths"]
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "ok" ]
}

@test "one apply job: Environment otel-grafana, id-token write, 10-minute timeout, serialized" {
  run python3 - "$WORKFLOW" <<PY
${_load}
assert w["permissions"] == {}, w["permissions"]
assert list(w["jobs"]) == ["apply"], list(w["jobs"])
assert job["permissions"] == {"contents": "read", "id-token": "write"}, job["permissions"]
# The role trusts only the subject of this Environment (main only).
assert job["environment"] == "otel-grafana", job.get("environment")
assert job["timeout-minutes"] == 10, job.get("timeout-minutes")
assert w["concurrency"]["cancel-in-progress"] is False, w["concurrency"]
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "ok" ]
}

@test "skips with a notice when a secret or the region is unset, and every AWS step is gated" {
  run python3 - "$WORKFLOW" <<PY
${_load}
cfg = step("Check the live configuration")
assert steps.index(cfg) == 0, "the configuration check runs first"
env = cfg["env"]
for name in ("OTEL_GRAFANA_ROLE_ARN", "OTEL_GRAFANA_WORKSPACE_ID", "OTEL_GRAFANA_SA_ID"):
    assert any("secrets." + name + " != ''" in v for v in env.values()), name
assert any("vars.OTEL_AWS_REGION != ''" in v for v in env.values()), env
assert "::notice" in cfg["run"] and "live=false" in cfg["run"], cfg["run"]
for s in steps[1:]:
    cond = str(s.get("if", ""))
    assert "steps.cfg.outputs.live == 'true'" in cond or "steps.mint.outputs.token_id" in cond, (s["name"], cond)
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "ok" ]
}

@test "the gate skips: with any value unset it reports live=false" {
  run python3 - "$WORKFLOW" <<'PY'
import sys, yaml, subprocess, os, tempfile
w = yaml.safe_load(open(sys.argv[1]))
cfg = w["jobs"]["apply"]["steps"][0]
keys = list(cfg["env"])
for unset in [None] + keys:
    env = {k: ("false" if k == unset else "true") for k in keys}
    with tempfile.NamedTemporaryFile("r", delete=False) as out:
        env.update(PATH=os.environ["PATH"], GITHUB_OUTPUT=out.name)
        subprocess.run(["bash", "-c", cfg["run"]], env=env, check=True, capture_output=True)
        got = open(out.name).read().strip()
    os.unlink(out.name)
    want = "live=true" if unset is None else "live=false"
    assert got == want, (unset, got)
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "ok" ]
}

@test "assumes the deploy role by secret with a pinned action; identifiers are never literals or variables" {
  grep -Eq 'uses: aws-actions/configure-aws-credentials@[0-9a-f]{40}( |$)' "$WORKFLOW"
  grep -q 'role-to-assume: ${{ secrets.OTEL_GRAFANA_ROLE_ARN }}' "$WORKFLOW"
  grep -q 'aws-region: ${{ vars.OTEL_AWS_REGION }}' "$WORKFLOW"
  grep -q 'mask-aws-account-id: true' "$WORKFLOW"
  run grep -Eq 'vars\.OTEL_GRAFANA_|arn:aws:|[0-9]{12}|grafana-workspace\.[a-z]' "$WORKFLOW"
  [ "$status" -eq 1 ]
}

@test "mints a 10-minute token, masks the endpoint and the key, and keeps the key out of GITHUB_ENV and files" {
  run python3 - "$WORKFLOW" <<PY
${_load}
run = step("Mint a 10-minute token and apply")["run"]
assert "--seconds-to-live 600" in run, run
assert step("Mint a 10-minute token and apply")["env"]["TOKEN_NAME"] == "ci-\${{ github.run_id }}-\${{ github.run_attempt }}"
lines = [l.strip() for l in run.splitlines()]
key_at = next(i for i, l in enumerate(lines) if l.startswith("key=\$("))
mask_at = next(i for i, l in enumerate(lines) if '::add-mask::\$key' in l)
assert mask_at == key_at + 1, "the key is masked on the line after it is read"
endpoint_at = next(i for i, l in enumerate(lines) if l.startswith("endpoint=\$("))
assert any('::add-mask::\$endpoint' in l for l in lines[endpoint_at:endpoint_at + 3]), lines
assert "GITHUB_ENV" not in run, "the key must not go through GITHUB_ENV"
assert not any("\$key" in l and (">" in l.split("\$key", 1)[1]) for l in lines if "add-mask" not in l), "no file write of the key"
assert 'GRAFANA_TOKEN="\$key"' in run and "python3 scripts/otel-grafana-apply.py" in run, run
assert 'GRAFANA_URL="https://' in run, run
# The token ID reaches the cleanup step before the script runs.
assert run.index("token_id=\$token_id") < run.index("otel-grafana-apply.py"), run
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "ok" ]
  run grep -Eq 'set -x|echo "\$key"|echo "\$token_json"' "$WORKFLOW"
  [ "$status" -eq 1 ]
}

@test "the token is deleted by ID in an always() step, last" {
  run python3 - "$WORKFLOW" <<PY
${_load}
d = step("Delete the token")
assert steps[-1] is d, "deletion is the last step"
assert "always()" in str(d["if"]), d["if"]
assert d["env"]["TOKEN_ID"] == "\${{ steps.mint.outputs.token_id }}", d["env"]
assert "aws grafana delete-workspace-service-account-token" in d["run"], d["run"]
assert '--token-id "\$TOKEN_ID"' in d["run"], d["run"]
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "ok" ]
}
