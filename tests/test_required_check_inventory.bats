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
#      0206: a merge group's run is never cancelled). The group is keyed per ref:
#      some `${{ }}` expression in it is exactly github.ref, github.ref_name,
#      github.sha or github.run_id, optionally after `||` fallbacks that are empty
#      on merge_group (github.head_ref, github.event.pull_request.number). Each
#      merge group has its own gh-readonly-queue/* ref, while a shared group
#      cancels a pending run even with cancel-in-progress false. Any other
#      expression fails closed.
#      And cancel-in-progress is absent, false, or exactly
#      `${{ github.event_name != 'merge_group' }}`. A per-ref key is enough only
#      because no push trigger fires on a queue branch (rule 4). The concurrency
#      of the reusables the caller stubs call is not visible here.
#   4. No `push` trigger can fire on a gh-readonly-queue/* branch, decided from
#      the patterns themselves, not from sample names: no `branches` pattern
#      (GitHub's glob rules) can match any name starting gh-readonly-queue/,
#      unless a later `!` pattern matches every such name; or the trigger
#      filters tags only.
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

# Template-managed stubs whose cancel-in-progress is owned by combsmith/.github
# (their SOURCE OF TRUTH header); a local edit would be drift. Each is listed with
# why its current setting cannot cancel a merge-group run today. The exemption
# covers cancel-in-progress only: the group must still be keyed per ref. A test
# below fails once an exempt file no longer breaks the rule, so the exemption is
# removed.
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
import glob, os, re, sys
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
PER_REF_KEYS = ("github.ref", "github.ref_name", "github.sha", "github.run_id")
# Contexts that are empty on a merge_group event, so `X || <per-ref key>` falls
# through to the key there.
EMPTY_ON_MERGE_GROUP = ("github.head_ref", "github.event.pull_request.number")

def expr_is_per_ref(expr):
    """True only for `<key>` or `<empty-on-merge_group> || ... || <key>`, with
    <key> one of PER_REF_KEYS as a whole token. Fail closed on anything else: a
    literal, a comparison, `&&`, a call, vars/inputs, or a key that is not last
    (`a && 'shared' || github.ref` is 'shared' whenever a holds)."""
    operands = [o.strip() for o in expr.split("||")]
    return (operands[-1] in PER_REF_KEYS
            and all(o in EMPTY_ON_MERGE_GROUP for o in operands[:-1]))

def group_is_per_ref(group):
    """True when some `${{ }}` expression in the group is per-ref (above); the
    rest of the group may be literals or other expressions, since one per-ref
    part already makes the whole value unique per merge group."""
    exprs = re.findall(r"\$\{\{(.*?)\}\}", group, re.S)
    # A `}}` inside a quoted literal splits an expression wrongly; an odd number of
    # quotes in any piece means the split cannot be trusted, so fail closed.
    if any(e.count("'") % 2 for e in exprs):
        return False
    return any(expr_is_per_ref(e) for e in exprs)

def concurrency_problem(conc, allow_cancel=False):
    """Why this concurrency block could cancel a merge-group run, or None.
    allow_cancel skips the cancel-in-progress rule (an exempt file), never the
    group rule."""
    if conc is None:
        return None
    group = conc if isinstance(conc, str) else str((conc or {}).get("group", ""))
    if not group_is_per_ref(group):
        # GitHub keeps one pending run per group and cancels the older pending
        # one, whatever cancel-in-progress says.
        return f"group {group!r} is not keyed per ref ({', '.join(PER_REF_KEYS)})"
    if isinstance(conc, dict) and not allow_cancel:
        cip = conc.get("cancel-in-progress", False)
        if cip not in (False, None) and str(cip).strip() not in SAFE_CANCEL:
            return f"cancel-in-progress {cip!r} can be true on merge_group"
    return None

# Every branch a merge queue pushes starts with this (gh-readonly-queue/<base>/pr-<n>-<sha>).
QUEUE_PREFIX = "gh-readonly-queue/"

def ANY(ch):
    return True

# A class the check understands: letters and digits, and ascending ranges of them.
PLAIN_CLASS_RE = re.compile(r"(?:[A-Za-z0-9]-[A-Za-z0-9]|[A-Za-z0-9])+")

def NOTHING(ch):
    return False

def class_test(body, over):
    """Test for a `[body]` class. Anything but a plain class (negation, `/`,
    escapes, an empty or reversed range) is unknown: it matches any character when
    over-approximating (a positive pattern) and none when under-approximating (a
    `!` pattern), so either way the check fails closed."""
    if PLAIN_CLASS_RE.fullmatch(body):
        ranges = re.findall(r"([A-Za-z0-9])-([A-Za-z0-9])", body)
        if all(lo <= hi and (lo.isdigit(), lo.islower()) == (hi.isdigit(), hi.islower()) for lo, hi in ranges):
            rx = re.compile("[" + body + "]")
            return lambda ch: bool(rx.fullmatch(ch))
    return ANY if over else NOTHING

def glob_atoms(pat, over=True):
    """GitHub's filter-pattern rules as atoms (test, min, max): ** any characters,
    * any but '/', ? zero or one of the preceding character, + one or more of it,
    [...] a class, \\x a literal x. max None means unbounded. `over` picks how an
    unknown class is read (see class_test)."""
    atoms, i = [], 0
    while i < len(pat):
        c = pat[i]
        if pat.startswith("**", i):
            atoms.append((ANY, 0, None)); i += 2; continue
        if c == "*":
            atoms.append((lambda ch: ch != "/", 0, None))
        elif c in "?+" and atoms:
            t, lo, hi = atoms[-1]
            atoms[-1] = (t, 0, hi) if c == "?" else (t, lo, None)
        elif c == "[" and pat.find("]", i + 1) != -1:
            j = pat.find("]", i + 1)
            t = class_test(pat[i + 1:j], over)
            # Over-approximated, an unknown class may stand for anything, even
            # where `]` really belongs to it: read it as `**`.
            atoms.append((ANY, 0, None) if t is ANY else (t, 1, 1)); i = j + 1; continue
        elif c == "[":
            # An unclosed `[`: unknown, so fail closed the same way.
            atoms.append((ANY, 0, None) if over else (NOTHING, 1, 1))
        else:
            if c == "\\" and i + 1 < len(pat):
                i += 1; c = pat[i]
            atoms.append((lambda ch, c=c: ch == c, 1, 1))
        i += 1
    return atoms

def _prefix_states(atoms, prefix):
    """States (atom index, count matched in it) the pattern can be in after
    consuming exactly `prefix` from the start of a name."""
    def close(states):
        # Skip any atom whose minimum is already met.
        out, todo = set(), list(states)
        while todo:
            i, n = todo.pop()
            if (i, n) in out:
                continue
            out.add((i, n))
            if i < len(atoms) and n >= atoms[i][1]:
                todo.append((i + 1, 0))
        return out
    states = close({(0, 0)})
    for ch in prefix:
        nxt = set()
        for i, n in states:
            if i < len(atoms):
                t, lo, hi = atoms[i]
                if t(ch) and (hi is None or n < hi):
                    nxt.add((i, n + 1))
        states = close(nxt)
    return states

def can_match_queue_branch(pat):
    """Structural, not sample-based: can this pattern match any name that starts
    with gh-readonly-queue/? After that prefix every atom can still match some
    suffix, so any live state means yes (fail closed)."""
    return bool(_prefix_states(glob_atoms(pat), QUEUE_PREFIX))

def covers_every_queue_branch(pat):
    """Does this pattern match EVERY name that starts with gh-readonly-queue/?
    Yes only if, after the prefix, all that is left is `**` (any characters)."""
    atoms = glob_atoms(pat, over=False)
    for i, _ in _prefix_states(atoms, QUEUE_PREFIX):
        if i < len(atoms) and all(t is ANY for t, _, _ in atoms[i:]):
            return True
    return False

def branches_match(patterns):
    """Can a `branches` list include a queue branch? Patterns apply in order: a
    positive pattern includes when it can match some queue branch; a later
    `!pattern` excludes only when it matches every queue branch."""
    included = False
    for p in patterns:
        p = str(p)
        if p.startswith("!"):
            if covers_every_queue_branch(p[1:]):
                included = False
        elif can_match_queue_branch(p):
            included = True
    return included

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
    return branches_match(branches)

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
            # A caller's `name:` replaces its job id as the check-name prefix.
            prefix = jobs[job].get("name", job)
            if not ctx.startswith(f"{prefix} / "):
                what = "caller job name" if "name" in jobs[job] else "job id"
                bad.append(f"{wf}: context {ctx!r} does not start with {what} {prefix!r}")
            if "uses" not in jobs[job]:
                bad.append(f"{wf}: job {job!r} is not a caller of a reusable")

elif mode == "concurrency":
    exempt = set(os.environ["CONCURRENCY_EXEMPT"].split())
    for ctx, wf, job, kind in rows:
        doc, _ = load(wf)
        blocks = [("workflow", doc.get("concurrency"))]
        blocks += [(f"job {j}", (b or {}).get("concurrency")) for j, b in (doc.get("jobs") or {}).items()]
        for where, conc in blocks:
            why = concurrency_problem(conc, allow_cancel=wf in exempt)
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
  [[ "$output" == *"bad.yml workflow: cancel-in-progress True can be true on merge_group"* ]]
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
  [[ "$output" == *"shared.yml workflow: group 'shared' is not keyed per ref"* ]]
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

@test "an exempt file is exempt from the cancel rule only: a shared group still fails" {
  fake="$BATS_TEST_TMPDIR/wf"
  mkdir -p "$fake"
  cat > "$fake/ex.yml" <<'YML'
on:
  pull_request:
  merge_group:
concurrency:
  group: ex-shared
  cancel-in-progress: true
jobs:
  ex:
    name: Ex
YML
  export WORKFLOWS="$fake" INVENTORY='Ex|ex.yml|ex|name' CONCURRENCY_EXEMPT='ex.yml'
  run _check concurrency
  [ "$status" -ne 0 ]
  [[ "$output" == *"ex.yml workflow: group 'ex-shared' is not keyed per ref"* ]]
  # Keyed per ref, the exempt cancel-in-progress passes.
  sed -i.bak 's/group: ex-shared/group: ex-${{ github.ref }}/' "$fake/ex.yml"
  run _check concurrency
  [ "$status" -eq 0 ]
}

@test "the group key must be a whole per-ref token (github.ref_type is not github.ref)" {
  fake="$BATS_TEST_TMPDIR/wf"
  mkdir -p "$fake"
  for key in 'github.ref_type' 'github.refs' 'github.sha_x' 'github.run_idx'; do
    printf '%s\n' 'on:' '  merge_group:' 'concurrency:' "  group: g-\${{ $key }}" 'jobs:' '  t:' '    name: T' > "$fake/t.yml"
    export WORKFLOWS="$fake" INVENTORY='T|t.yml|t|name' CONCURRENCY_EXEMPT=''
    run _check concurrency
    [ "$status" -ne 0 ]
    [[ "$output" == *"not keyed per ref"* ]]
  done
  for key in 'github.ref' 'github.ref_name' 'github.sha' 'github.run_id' 'github.head_ref || github.ref'; do
    printf '%s\n' 'on:' '  merge_group:' 'concurrency:' "  group: g-\${{ $key }}" 'jobs:' '  t:' '    name: T' > "$fake/t.yml"
    run _check concurrency
    [ "$status" -eq 0 ]
  done
}

@test "the push check applies GitHub's glob rules: wildcards that reach a queue branch fail, negation excludes" {
  fake="$BATS_TEST_TMPDIR/wf"
  mkdir -p "$fake"
  printf '%s\n' 'on:' '  push:' "    branches: ['*/*/*']" 'jobs: {}' > "$fake/three.yml"
  printf '%s\n' 'on:' '  push:' "    branches: ['g*/**']" 'jobs: {}' > "$fake/gstar.yml"
  printf '%s\n' 'on:' '  push:' "    branches: ['gh-readonly-queue/main/*']" 'jobs: {}' > "$fake/q.yml"
  printf '%s\n' 'on:' '  push:' "    branches: ['**', '!gh-readonly-queue/**']" 'jobs: {}' > "$fake/negated.yml"
  printf '%s\n' 'on:' '  push:' "    branches: ['!gh-readonly-queue/**', '**']" 'jobs: {}' > "$fake/renegated.yml"
  printf '%s\n' 'on:' '  push:' "    branches: ['*']" 'jobs: {}' > "$fake/onelevel.yml"
  printf '%s\n' 'on:' '  push:' "    branches: ['feature/*', 'main']" 'jobs: {}' > "$fake/feature.yml"
  export WORKFLOWS="$fake" UNFILTERED_PUSH_ALLOWED=''
  run _check push
  [ "$status" -ne 0 ]
  [[ "$output" == *"three.yml"* ]]
  [[ "$output" == *"gstar.yml"* ]]
  [[ "$output" == *"q.yml"* ]]
  [[ "$output" == *"renegated.yml"* ]]
  # negated.yml excludes queue branches after including everything.
  [[ $'\n'"$output" != *$'\n'"negated.yml:"* ]]
  [[ "$output" != *"onelevel.yml"* ]]
  [[ "$output" != *"feature.yml"* ]]
}

@test "the group key must interpolate a per-ref value: a shared constant or comparison fails" {
  fake="$BATS_TEST_TMPDIR/wf"
  mkdir -p "$fake"
  export WORKFLOWS="$fake" INVENTORY='T|t.yml|t|name' CONCURRENCY_EXEMPT=''
  for group in 'shared-github.ref' "g-\${{ github.ref != '' }}" "g-\${{ github.ref == 'x' }}" "g-\${{ 'github.ref' }}" 'github.ref'; do
    printf '%s\n' 'on:' '  merge_group:' 'concurrency:' "  group: \"$group\"" '  cancel-in-progress: false' 'jobs:' '  t:' '    name: T' > "$fake/t.yml"
    run _check concurrency
    [ "$status" -ne 0 ]
    [[ "$output" == *"not keyed per ref"* ]]
  done
}

@test "the push check fails closed on a filter that may overlap the queue namespace" {
  fake="$BATS_TEST_TMPDIR/wf"
  mkdir -p "$fake"
  printf '%s\n' 'on:' '  push:' "    branches: ['gh-readonly-queue/main/pr-2-*']" 'jobs: {}' > "$fake/partial.yml"
  printf '%s\n' 'on:' '  push:' "    branches: ['**', '!gh-readonly-queue/main/**']" 'jobs: {}' > "$fake/narrowneg.yml"
  export WORKFLOWS="$fake" UNFILTERED_PUSH_ALLOWED=''
  run _check push
  [ "$status" -ne 0 ]
  [[ "$output" == *"partial.yml"* ]]
  [[ "$output" == *"narrowneg.yml"* ]]
}

@test "a stub row compares the context with the caller's effective job name" {
  fake="$BATS_TEST_TMPDIR/wf"
  mkdir -p "$fake"
  printf '%s\n' 'on:' '  merge_group:' 'jobs:' '  gate:' '    name: Renamed' '    uses: o/r/.github/workflows/x.yml@v1' > "$fake/named.yml"
  export WORKFLOWS="$fake" INVENTORY='gate / Audit|named.yml|gate|stub'
  run _check context
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not start with caller job name 'Renamed'"* ]]
}

@test "the group key fails closed unless a per-ref token is the only discriminator left on merge_group" {
  fake="$BATS_TEST_TMPDIR/wf"
  mkdir -p "$fake"
  export WORKFLOWS="$fake" INVENTORY='T|t.yml|t|name' CONCURRENCY_EXEMPT=''
  # Each of these evaluates to a value shared by every merge group (or may).
  for key in "github.event_name == 'merge_group' && 'shared' || github.ref" \
             "'shared' || github.ref" 'vars.GROUP || github.ref' 'inputs.key || github.ref' \
             'github.head_ref' 'github.ref && github.workflow' 'github.ref || github.workflow' \
             "'x}}\${{ github.ref }}' && 'shared'" 'GitHub.Ref'; do
    printf '%s\n' 'on:' '  merge_group:' 'concurrency:' "  group: \"g-\${{ $key }}\"" '  cancel-in-progress: false' 'jobs:' '  t:' '    name: T' > "$fake/t.yml"
    run _check concurrency
    echo "key: $key -> $output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"not keyed per ref"* ]]
  done
  # Fallbacks that are empty on merge_group leave the per-ref token as the value.
  for key in 'github.head_ref || github.ref' 'github.event.pull_request.number || github.ref' \
             ' github.ref_name ' 'github.head_ref || github.run_id'; do
    printf '%s\n' 'on:' '  merge_group:' 'concurrency:' "  group: \"g-\${{ $key }}\"" '  cancel-in-progress: false' 'jobs:' '  t:' '    name: T' > "$fake/t.yml"
    run _check concurrency
    echo "key: $key -> $output"
    [ "$status" -eq 0 ]
  done
}

@test "the push check is structural: any pattern that can match a gh-readonly-queue/ branch fails, whatever its base" {
  fake="$BATS_TEST_TMPDIR/wf"
  mkdir -p "$fake"
  w() { printf '%s\n' 'on:' '  push:' "    branches: $2" 'jobs: {}' > "$fake/$1.yml"; }
  # Can match some queue branch.
  w partial "['gh-readonly-queue/main/pr-2-*']"
  w develop "['gh-readonly-queue/develop/**']"
  w slashclass "['gh-readonly-queue[/]**']"
  w optional "['gh-readonly-queuex?/**']"
  w plus "['gh-readonly-queue/m+ain/*']"
  w escaped "['gh\\-readonly-queue/**']"
  w deep "['*/*/*/*/*']"
  # A negation that covers the samples but not every base.
  w partialneg "['**', '!gh-readonly-queue/[mrap]**']"
  w baseneg "['**', '!gh-readonly-queue/main/**']"
  # Classes other than plain letters, digits and ranges fail closed.
  w negclass "['gh-readonly-queue[^/]**']"
  w bangclass "['[!x]h-readonly-queue/**']"
  w rxclass "['**', '![^x]h-readonly-queue/**']"
  w badclass "['gh[]-readonly-queue/**']"
  w revclass "['**', '![z-a]h-readonly-queue/**']"
  w okclass "['**', '![a-z]h-readonly-queue/**']"
  # Cannot match any queue branch, or every queue branch is negated after.
  w main "[main, 'releases/*', 'feature/*']"
  w onelevel "['*']"
  w prefix "['gh-readonly-queue']"
  w star "['gh-readonly-queue*']"
  w fullneg "['**', '!gh-readonly-queue/**']"
  w gneg "['**', '!g*/**']"
  w dashneg "['**', '!gh-**']"
  export WORKFLOWS="$fake" UNFILTERED_PUSH_ALLOWED=''
  run _check push
  echo "$output"
  [ "$status" -ne 0 ]
  for f in partialneg partial develop slashclass optional plus escaped deep baseneg negclass bangclass rxclass badclass revclass; do
    [[ $'\n'"$output" == *$'\n'"$f.yml:"* ]] || { echo "missed $f"; false; }
  done
  for f in main onelevel prefix star fullneg gneg dashneg okclass; do
    [[ $'\n'"$output" != *$'\n'"$f.yml:"* ]] || { echo "flagged $f"; false; }
  done
}
