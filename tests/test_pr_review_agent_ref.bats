#!/usr/bin/env bats
# #2968 (code-scanning alert 42): pr-review.yml checks out combsmith/.github-private
# at `inputs.agent_ref` and runs the agent's own scripts from it. The ref must be
# validated first, as dev-lead-reusable.yml's validate-agent-ref-step does: only
# `main` or a pr-review channel/release tag, never a PR ref, a SHA or a branch, and
# fully qualified so a same-named branch cannot shadow a tag. Empty means main.
#
# The tests run the step's own `run:` script, read out of the workflow, so they
# test what CI runs rather than a copy.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  WF="${REPO_ROOT}/.github/workflows/pr-review.yml"
  STEP_SCRIPT="${BATS_TEST_TMPDIR}/validate.sh"
  python3 - "$WF" "$STEP_SCRIPT" <<'PY'
import sys, yaml
w = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
steps = w["jobs"]["review"]["steps"]
found = [s for s in steps if s.get("id") == "agent-ref"]
assert len(found) == 1, [s.get("name") for s in steps]
open(sys.argv[2], "w", encoding="utf-8").write(found[0]["run"])
PY
}

# validate <agent_ref>: run the step script the way Actions does (bash -e) with
# AGENT_REF set; prints the GITHUB_OUTPUT contents after the step's own output.
validate() {
  local out="${BATS_TEST_TMPDIR}/github_output"
  : >"$out"
  AGENT_REF="$1" GITHUB_OUTPUT="$out" bash -e -o pipefail "$STEP_SCRIPT" || return $?
  cat "$out"
}

@test "structure: the validate step runs before the agent checkout, which uses its output" {
  run python3 - "$WF" <<'PY'
import sys, yaml
w = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
steps = w["jobs"]["review"]["steps"]
names = [s.get("name") for s in steps]
v = names.index("Validate pr-review ref input")
c = names.index("Checkout agent repo")
assert v < c, names
assert steps[v]["id"] == "agent-ref"
assert steps[v]["shell"] == "bash"
assert steps[v]["env"]["AGENT_REF"] == "${{ inputs.agent_ref }}", steps[v]["env"]
co = steps[c]["with"]
assert co["repository"] == "combsmith/.github-private", co
assert co["ref"] == "${{ steps.agent-ref.outputs.ref }}", co
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "ok" ]
}

@test "structure: no step reads inputs.agent_ref directly except the validate step" {
  run python3 - "$WF" <<'PY'
import sys, yaml, json
w = yaml.safe_load(open(sys.argv[1], encoding="utf-8"))
bad = []
for jname, job in w["jobs"].items():
    for s in job.get("steps", []):
        if s.get("id") == "agent-ref":
            continue
        if "inputs.agent_ref" in json.dumps(s):
            bad.append((jname, s.get("name")))
assert not bad, bad
print("ok")
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "ok" ]
}

@test "an empty agent_ref means main, as refs/heads/main" {
  run validate ""
  [ "$status" -eq 0 ]
  [ "$output" = "ref=refs/heads/main" ]
}

@test "main is accepted as refs/heads/main" {
  run validate "main"
  [ "$status" -eq 0 ]
  [ "$output" = "ref=refs/heads/main" ]
}

@test "every pr-review channel and release tag shape in use is accepted as refs/tags/<ref>" {
  local ref
  for ref in pr-review/stable pr-review/next pr-review/ring0 pr-review/ring1 \
             pr-review/v1-stable pr-review/v1-next pr-review/v1-ring0 pr-review/v1-ring1 \
             pr-review/v1.0.0 pr-review/v1.5.5 pr-review/v1.95.0 pr-review/v2-stable \
             pr-review/v12.345.6789; do
    run validate "$ref"
    [ "$status" -eq 0 ] || { echo "rejected: $ref: $output"; false; }
    [ "$output" = "ref=refs/tags/$ref" ] || { echo "$ref -> $output"; false; }
  done
}

@test "the in-repo trigger stub's agent_ref is accepted" {
  local aref
  aref="$(sed -nE 's/^[[:space:]]*agent_ref:[[:space:]]*["'\'']?([^"'\''[:space:]#]*).*/\1/p' \
    "${REPO_ROOT}/.github/workflows/pr-review-trigger.yml" | head -n 1)"
  [ -n "$aref" ]
  run validate "$aref"
  [ "$status" -eq 0 ] || { echo "rejected: $aref: $output"; false; }
  [ "$output" = "ref=refs/tags/$aref" ]
}

@test "every local pr-review tag is accepted (skipped when the clone has none)" {
  local tags ref
  tags="$(git -C "$REPO_ROOT" tag -l 'pr-review/*' 2>/dev/null || true)"
  [ -n "$tags" ] || skip "no pr-review tags in this clone"
  while IFS= read -r ref; do
    run validate "$ref"
    [ "$status" -eq 0 ] || { echo "rejected tag: $ref: $output"; false; }
  done <<<"$tags"
}

@test "PR refs, SHAs, branches, other channels and malformed refs are rejected without output" {
  local ref out="${BATS_TEST_TMPDIR}/github_output"
  for ref in refs/pull/123/head refs/pull/123/merge pull/123/head pull/123/merge \
             0123456789abcdef0123456789abcdef01234567 0123abc deadbeef \
             feature/foo fix/issue-2968 refs/heads/main refs/tags/pr-review/stable \
             heads/main Main main/ /main " main" "main " \
             pr-review pr-review/ pr-review/v1 pr-review/v1.2 pr-review/v1.2.3.4 \
             pr-review/v1-beta pr-review/v1-stable-x pr-review/stable2 pr-review/ringx \
             pr-review/v1-next/../../main pr-review/stable/foo \
             dev-lead/v1-stable dev-lead/stable add-to-project/v1-next \
             "main;id" 'main$(id)' $'main\nrefs/pull/1/head' $'pr-review/stable\nx'; do
    run validate "$ref"
    [ "$status" -ne 0 ] || { echo "accepted: [$ref] -> $output"; false; }
    [[ "$output" == *"::error::inputs.agent_ref must be 'main' or a pr-review channel/release tag"* ]] \
      || { echo "[$ref] no error annotation: $output"; false; }
    [ ! -s "$out" ] || { echo "[$ref] wrote an output: $(cat "$out")"; false; }
  done
}
