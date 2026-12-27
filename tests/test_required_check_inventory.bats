#!/usr/bin/env bats
# Inventory of the workflows behind this repo's required status checks, checked
# against what a merge queue needs (merge-queue ruling, 2026-12-27):
#
#   1. Each one has a top-level `merge_group:` trigger with no keys, so its check
#      reports on the queue's gh-readonly-queue/* ref (#1871). A required check
#      that never reports there stalls the queue for the full timeout.
#   2. Its job still resolves to the required context string: the ruleset
#      matches by name, so a rename silently un-requires the check.
#   3. No concurrency setting can cancel a merge-group run (Factory decision
#      0206: a merge group's run is never cancelled): cancel-in-progress is
#      absent, false, or an expression that is false on merge_group.
#   4. No workflow has a `push` trigger without a branch or tag filter: one
#      would also fire on every gh-readonly-queue/* branch the queue creates.
#
# INVENTORY is the live required set, read from
# GET repos/combsmith/.github-private/rules/branches/main on 2026-12-27
# (rulesets code-quality and duplicate-decl-gate). This repo declares no further
# checks (.github/required-checks.json does not exist; the test below pins that).
# When a ruleset adds a required context here, add its row.
#
# Columns: context | workflow file | job id | how the context resolves
#   name    the job's `name:` (or its id, when it has no name) is the context
#   stub    a caller stub: the context is "<job id> / <the reusable's job name>"

bats_require_minimum_version 1.5.0

INVENTORY='SonarCloud|sonarcloud.yml|sonarcloud|name
CodeQL|codeql.yml|CodeQL|name
duplicate-decl-gate|duplicate-decl-gate.yml|duplicate-decl-gate|name
agent-shield / AgentShield|agent-shield.yml|agent-shield|stub
dependency-audit / Audit gate|dependency-audit.yml|dependency-audit|stub
nosonar-marker-gate / nosonar-marker-gate|nosonar-marker-gate.yml|nosonar-marker-gate|stub'

# Template-managed stubs whose concurrency is owned by combsmith/.github (their
# SOURCE OF TRUTH header); a local edit would be drift. Each is listed with why
# its current setting cannot cancel a merge-group run today.
#   nosonar-marker-gate.yml: group is keyed on github.ref, which is unique per
#   merge group; fix tracked upstream with the merge-queue prerequisites.
CONCURRENCY_EXEMPT='nosonar-marker-gate.yml'

# Workflows allowed a push trigger with no branch filter, with why.
#   copilot-setup-steps.yml: template-managed (SOURCE OF TRUTH combsmith/.github),
#   paths-filtered to its own file, not a required check.
UNFILTERED_PUSH_ALLOWED='copilot-setup-steps.yml'

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  export WORKFLOWS="$REPO_ROOT/.github/workflows"
  export INVENTORY CONCURRENCY_EXEMPT UNFILTERED_PUSH_ALLOWED
}

# _check <mode> — run one inventory check in Python over the workflow YAML.
# Prints one line per violation; exits non-zero when there is any.
_check() {
  MODE="$1" python3 - <<'PY'
import glob, os, sys
import yaml

wf_dir = os.environ["WORKFLOWS"]
mode = os.environ["MODE"]

def load(name):
    with open(os.path.join(wf_dir, name), encoding="utf-8") as fh:
        doc = yaml.safe_load(fh)
    on = doc.get("on", doc.get(True))   # PyYAML reads a bare `on:` as True
    if isinstance(on, str):
        on = {on: None}
    elif isinstance(on, list):
        on = {k: None for k in on}
    return doc, on or {}

rows = [l.split("|") for l in os.environ["INVENTORY"].splitlines() if l.strip()]
bad = []

def cancels_merge_group(conc):
    """True when this concurrency block could cancel a merge-group run."""
    if not isinstance(conc, dict):
        return False          # a bare group string queues, never cancels
    cip = conc.get("cancel-in-progress", False)
    if cip is False or cip is None:
        return False
    if isinstance(cip, str) and "merge_group" in cip and "!=" in cip:
        return False          # e.g. ${{ github.event_name != 'merge_group' }}
    return True

if mode == "merge_group":
    for ctx, wf, job, kind in rows:
        _, on = load(wf)
        if "merge_group" not in on:
            bad.append(f"{wf} ({ctx}): no merge_group trigger")
        elif on["merge_group"] not in (None, {}):
            bad.append(f"{wf} ({ctx}): merge_group has keys {on['merge_group']!r}; it must be bare")

elif mode == "context":
    for ctx, wf, job, kind in rows:
        doc, _ = load(wf)
        jobs = doc.get("jobs") or {}
        if job not in jobs:
            bad.append(f"{wf}: job id {job!r} missing (context {ctx!r})")
            continue
        if kind == "name":
            name = jobs[job].get("name", job)
            if name != ctx:
                bad.append(f"{wf}: job {job!r} reports {name!r}, not {ctx!r}")
        else:
            if not ctx.startswith(job + " / "):
                bad.append(f"{wf}: context {ctx!r} does not start with job id {job!r}")
            if "uses" not in jobs[job]:
                bad.append(f"{wf}: job {job!r} is not a caller of a reusable")

elif mode == "concurrency":
    exempt = set(os.environ["CONCURRENCY_EXEMPT"].split())
    for ctx, wf, job, kind in rows:
        if wf in exempt:
            continue
        doc, _ = load(wf)
        blocks = [("workflow", doc.get("concurrency"))]
        blocks += [(f"job {j}", (b or {}).get("concurrency")) for j, b in (doc.get("jobs") or {}).items()]
        for where, conc in blocks:
            if cancels_merge_group(conc):
                bad.append(f"{wf} {where}: cancel-in-progress {conc.get('cancel-in-progress')!r} can cancel a merge-group run")

elif mode == "push":
    allowed = set(os.environ["UNFILTERED_PUSH_ALLOWED"].split())
    for path in sorted(glob.glob(os.path.join(wf_dir, "*.yml")) + glob.glob(os.path.join(wf_dir, "*.yaml"))):
        name = os.path.basename(path)
        try:
            _, on = load(name)
        except Exception as exc:   # an unparseable workflow is someone else's test
            continue
        if "push" not in on:
            continue
        push = on["push"] or {}
        if any(k in push for k in ("branches", "branches-ignore", "tags", "tags-ignore")):
            continue
        if name not in allowed:
            bad.append(f"{name}: push trigger has no branch or tag filter, so it also fires on gh-readonly-queue/* branches")

for b in bad:
    print(b)
sys.exit(1 if bad else 0)
PY
}

@test "every required-check workflow has a bare top-level merge_group trigger" {
  run _check merge_group
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "every required-check workflow still reports its required context name" {
  run _check context
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "no required-check workflow can cancel a merge-group run (decision 0206)" {
  run _check concurrency
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "no push trigger without a branch filter, outside the named exceptions" {
  run _check push
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "this repo declares no extra required checks (else they need inventory rows)" {
  [ ! -e "$REPO_ROOT/.github/required-checks.json" ]
}

@test "the concurrency and push exceptions still exist (a stale exception is removed)" {
  for f in $CONCURRENCY_EXEMPT $UNFILTERED_PUSH_ALLOWED; do
    [ -f "$WORKFLOWS/$f" ]
  done
}

# ── the checks can fail ───────────────────────────────────────────────────────

@test "the checks fail on a workflow that breaks each rule" {
  fake="$BATS_TEST_TMPDIR/wf"
  mkdir -p "$fake"
  cat > "$fake/bad.yml" <<'YML'
on:
  push:
    paths: [x]
  merge_group:
    types: [checks_requested]
concurrency:
  group: bad-${{ github.ref }}
  cancel-in-progress: true
jobs:
  renamed:
    name: Something else
YML
  export WORKFLOWS="$fake"
  export INVENTORY='Bad|bad.yml|renamed|name' CONCURRENCY_EXEMPT='' UNFILTERED_PUSH_ALLOWED=''
  run _check merge_group
  [ "$status" -ne 0 ]
  [[ "$output" == *"must be bare"* ]]
  run _check context
  [ "$status" -ne 0 ]
  [[ "$output" == *"reports 'Something else'"* ]]
  run _check concurrency
  [ "$status" -ne 0 ]
  run _check push
  [ "$status" -ne 0 ]
  [[ "$output" == *"bad.yml: push trigger has no branch or tag filter"* ]]
}

@test "the concurrency check accepts a cancel that is off on merge_group" {
  fake="$BATS_TEST_TMPDIR/wf"
  mkdir -p "$fake"
  cat > "$fake/ok.yml" <<'YML'
on:
  pull_request:
  merge_group:
concurrency:
  group: ok-${{ github.ref }}
  cancel-in-progress: ${{ github.event_name != 'merge_group' }}
jobs:
  ok:
    name: Ok
YML
  export WORKFLOWS="$fake"
  export INVENTORY='Ok|ok.yml|ok|name' CONCURRENCY_EXEMPT=''
  run _check concurrency
  [ "$status" -eq 0 ]
  run _check merge_group
  [ "$status" -eq 0 ]
}
