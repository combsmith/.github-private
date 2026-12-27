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
#      0206: a merge group's run is never cancelled). The group is keyed per run
#      (github.ref, github.sha or github.run_id), since a shared group cancels a
#      pending run even with cancel-in-progress false; and cancel-in-progress is
#      absent, false, or exactly `${{ github.event_name != 'merge_group' }}`.
#   4. No `push` trigger can fire on a gh-readonly-queue/* branch: each has a
#      `branches` filter with no `**` pattern and no gh-readonly-queue pattern, or
#      only a tag filter.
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
# its current setting cannot cancel a merge-group run today. A test below fails
# once an exempt file no longer breaks the rule, so the exemption is removed.
#   nosonar-marker-gate.yml: cancel-in-progress true, but its group is keyed on
#   github.ref, which is unique per merge group. Not yet tracked upstream; the
#   fix belongs in combsmith/.github standards/workflows/nosonar-marker-gate.yml.
CONCURRENCY_EXEMPT='nosonar-marker-gate.yml'

# Workflows allowed a push trigger that can fire on a queue branch, with why.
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

SAFE_CANCEL = {"${{ github.event_name != 'merge_group' }}"}
PER_RUN_KEYS = ("github.ref", "github.sha", "github.run_id")

def concurrency_problem(conc):
    """Why this concurrency block could cancel a merge-group run, or None."""
    if conc is None:
        return None
    group = conc if isinstance(conc, str) else str((conc or {}).get("group", ""))
    if not any(k in group for k in PER_RUN_KEYS):
        # GitHub keeps one pending run per group and cancels the older pending
        # one, whatever cancel-in-progress says.
        return f"group {group!r} is not keyed per run ({', '.join(PER_RUN_KEYS)})"
    if isinstance(conc, dict):
        cip = conc.get("cancel-in-progress", False)
        if cip not in (False, None) and str(cip).strip() not in SAFE_CANCEL:
            return f"cancel-in-progress {cip!r} can be true on merge_group"
    return None

def push_can_fire_on_queue(push):
    """True when a push trigger can fire on a gh-readonly-queue/* branch."""
    if not isinstance(push, dict):
        return True                       # bare `push` or `push:` with no keys
    branches = push.get("branches")
    if branches is None:
        # tags only: never a branch push. branches-ignore or paths alone: any branch.
        return not (("tags" in push or "tags-ignore" in push) and "branches-ignore" not in push)
    if isinstance(branches, str):
        branches = [branches]
    return any("**" in b or str(b).startswith("gh-readonly-queue") for b in branches)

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
            why = concurrency_problem(conc)
            if why:
                bad.append(f"{wf} {where}: {why}, so it can cancel a merge-group run")

elif mode == "concurrency-exempt-still-needed":
    for wf in os.environ["CONCURRENCY_EXEMPT"].split():
        doc, _ = load(wf)
        blocks = [doc.get("concurrency")] + [(b or {}).get("concurrency") for b in (doc.get("jobs") or {}).values()]
        if not any(concurrency_problem(c) for c in blocks):
            bad.append(f"{wf}: no longer breaks the concurrency rule; remove it from CONCURRENCY_EXEMPT")

elif mode == "push-exempt-still-needed":
    for wf in os.environ["UNFILTERED_PUSH_ALLOWED"].split():
        _, on = load(wf)
        if "push" not in on or not push_can_fire_on_queue(on["push"]):
            bad.append(f"{wf}: its push trigger no longer fires on queue branches; remove it from UNFILTERED_PUSH_ALLOWED")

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
        if push_can_fire_on_queue(on["push"]) and name not in allowed:
            bad.append(f"{name}: push trigger has no branch filter that excludes gh-readonly-queue/* branches, so it also fires on them")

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

@test "each exception still breaks the rule it is exempt from (a fixed file loses its exemption)" {
  run _check concurrency-exempt-still-needed
  echo "$output"
  [ "$status" -eq 0 ]
  run _check push-exempt-still-needed
  echo "$output"
  [ "$status" -eq 0 ]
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
  [[ "$output" == *"bad.yml: push trigger has no branch filter"* ]]
}

@test "the checks catch a missing merge_group, a list-form on, a shared group and a job-level cancel" {
  fake="$BATS_TEST_TMPDIR/wf"
  mkdir -p "$fake"
  printf '%s\n' 'on: [push, pull_request]' 'jobs:' '  a:' '    name: A' > "$fake/list.yml"
  cat > "$fake/shared.yml" <<'YML'
on:
  pull_request:
  merge_group:
concurrency:
  group: shared
  cancel-in-progress: false
jobs:
  b:
    name: B
YML
  cat > "$fake/jobconc.yml" <<'YML'
on:
  pull_request:
  merge_group:
jobs:
  c:
    name: C
    concurrency:
      group: c-${{ github.ref }}
      cancel-in-progress: ${{ github.event_name == 'merge_group' || github.ref != '' }}
YML
  export WORKFLOWS="$fake" CONCURRENCY_EXEMPT='' UNFILTERED_PUSH_ALLOWED=''
  export INVENTORY='A|list.yml|a|name
B|shared.yml|b|name
C|jobconc.yml|c|name'
  run _check merge_group
  [ "$status" -ne 0 ]
  [[ "$output" == *"list.yml (A): no merge_group trigger"* ]]
  run _check concurrency
  [ "$status" -ne 0 ]
  [[ "$output" == *"shared.yml workflow: group 'shared' is not keyed per run"* ]]
  [[ "$output" == *"jobconc.yml job c: cancel-in-progress"* ]]
  run _check push
  [ "$status" -ne 0 ]
  [[ "$output" == *"list.yml: push trigger"* ]]
}

@test "the push check catches branch filters that still match queue branches, and passes tag-only and main" {
  fake="$BATS_TEST_TMPDIR/wf"
  mkdir -p "$fake"
  printf '%s\n' 'on:' '  push:' '    branches-ignore: [foo]' 'jobs: {}' > "$fake/ignore.yml"
  printf '%s\n' 'on:' '  push:' "    branches: ['**']" 'jobs: {}' > "$fake/all.yml"
  printf '%s\n' 'on:' '  push:' "    branches: ['gh-readonly-queue/**']" 'jobs: {}' > "$fake/queue.yml"
  printf '%s\n' 'on:' '  push:' "    tags: ['v*']" 'jobs: {}' > "$fake/tags.yml"
  printf '%s\n' 'on:' '  push:' "    branches: [main, 'releases/*']" 'jobs: {}' > "$fake/main.yml"
  export WORKFLOWS="$fake" UNFILTERED_PUSH_ALLOWED=''
  run _check push
  [ "$status" -ne 0 ]
  [[ "$output" == *"ignore.yml"* ]]
  [[ "$output" == *"all.yml"* ]]
  [[ "$output" == *"queue.yml"* ]]
  [[ "$output" != *"tags.yml"* ]]
  [[ "$output" != *"main.yml"* ]]
}

@test "a stub row checks the job id prefix and that the job calls a reusable" {
  fake="$BATS_TEST_TMPDIR/wf"
  mkdir -p "$fake"
  printf '%s\n' 'on:' '  merge_group:' 'jobs:' '  gate:' '    runs-on: ubuntu-latest' > "$fake/stub.yml"
  export WORKFLOWS="$fake" INVENTORY='other / Gate|stub.yml|gate|stub'
  run _check context
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not start with job id 'gate'"* ]]
  [[ "$output" == *"is not a caller of a reusable"* ]]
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
