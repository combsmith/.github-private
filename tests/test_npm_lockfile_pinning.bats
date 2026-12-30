#!/usr/bin/env bats
# Regression guard for issue #2559 (OpenSSF Scorecard: Pinned-Dependencies, npm).
#
# Scorecard counts every `npm install` in a workflow as unpinned. Only `npm ci`
# is pinned, because it installs exactly what a committed lockfile lists and
# checks each package against the lockfile's `integrity` hash. So a CI tool
# with a fixed version is installed from its own lockfile directory:
#
#   npm ci --ignore-scripts --prefix requirements/ci/npm/<tool>
#
# These tests fail when:
#   - a workflow runs `npm install` on a package with a literal version
#     (`pkg@1.2.3`). Those must move to a lockfile directory. Installs whose
#     version is resolved at runtime (`pkg@${VAR}`) or that take the latest
#     version are not covered here, because a lockfile would remove that runtime
#     choice (see #2559);
#   - a workflow `npm ci --prefix <dir>` leaves out --ignore-scripts, or points at
#     a directory without a committed package.json and package-lock.json;
#   - a lockfile lists a package without an `integrity` hash, or the
#     package.json uses a version range instead of an exact version;
#   - Dependabot stops tracking a lockfile directory, so its hashes go stale;
#   - a workflow installs the Gemini CLI any other way than from its lockfile, holds a
#     Google key while it installs it, or stops a Claude run when the install fails (#3143).
#
# Run with: bats tests/test_npm_lockfile_pinning.bats

setup() {
  cd "$(dirname "$BATS_TEST_FILENAME")/.." || return 1
  python3 -c 'import yaml' 2>/dev/null || skip "PyYAML is required"
}

# Prints one line per workflow npm command: "<kind>\t<path>\t<args...>", where
# kind is "install" or "ci" and args are the words after the subcommand.
npm_commands() {
  python3 - <<'PY'
import glob, re, shlex
import yaml

NPM = re.compile(r'(?:^|[\s;&|(])npm\s+(install|i|add|ci)(?=\s|$)')
for path in sorted(glob.glob(".github/workflows/*.yml") + glob.glob(".github/workflows/*.yaml")):
    with open(path) as fh:
        doc = yaml.safe_load(fh) or {}
    for job in (doc.get("jobs") or {}).values():
        for step in (job or {}).get("steps") or []:
            if not (isinstance(step, dict) and isinstance(step.get("run"), str)):
                continue
            logical = re.sub(r'\\\n', ' ', step["run"])
            for line in logical.splitlines():
                stripped = line.strip()
                if not stripped or stripped.startswith("#"):
                    continue
                m = NPM.search(stripped)
                if not m:
                    continue
                kind = "ci" if m.group(1) == "ci" else "install"
                try:
                    toks = shlex.split(stripped[m.end():], comments=True)
                except ValueError:
                    toks = ["<unparseable>"]
                args = []
                for t in toks:
                    if t in (";", "&&", "||", "|", ")") or t.startswith((";", "&", "|")):
                        break
                    args.append(t)
                print(kind + "\t" + path + "\t" + " ".join(args))
PY
}

# The --prefix directories of every workflow `npm ci`, relative to this repository.
# Two workflows check this repository out to a subdirectory, next to the target
# repository (#3143). For those the subdirectory is removed, and a prefix outside it is
# marked, because it would install from the target repository's checkout.
npm_ci_prefixes() {
  npm_commands | awk -F'\t' '$1 == "ci" { print $2 "\t" $3 }' | python3 -c '
import os, sys
CHECKOUT = {"dev-lead-reusable.yml": ".dev-lead/", "gh-aw-cross-org.yml": "dotgithub-private/"}
def show(path, d):
    root = CHECKOUT.get(os.path.basename(path), "")
    print(d[len(root):] if d.startswith(root) else "target-checkout:" + d)
for line in sys.stdin:
    path, args = line.rstrip("\n").split("\t", 1)
    w = args.split()
    for i, a in enumerate(w):
        if a == "--prefix" and i + 1 < len(w):
            show(path, w[i + 1])
        elif a.startswith("--prefix="):
            show(path, a.split("=", 1)[1])
'
}

@test "no workflow npm install takes a literal-version package (#2559)" {
  run bash -c "$(declare -f npm_commands); npm_commands"
  [ "$status" -eq 0 ]
  bad=""
  while IFS=$'\t' read -r kind path args; do
    [ "$kind" = "install" ] || continue
    for a in $args; do
      case "$a" in
        -*|*'$'*) continue ;;
      esac
      # Strip a leading @scope/ so the version separator is the remaining @.
      name="${a#@*/}"
      if [[ "$name" == *@[0-9]* ]]; then
        bad="${bad}${path}: npm install ${a}"$'\n'
      fi
    done
  done <<<"$output"
  if [ -n "$bad" ]; then
    printf 'FAIL: install fixed-version npm tools with npm ci from requirements/ci/npm/<tool>:\n%s' "$bad"
    return 1
  fi
}

@test "workflows install fixed-version npm tools with npm ci (#2559)" {
  run bash -c "$(declare -f npm_commands npm_ci_prefixes); npm_ci_prefixes"
  [ "$status" -eq 0 ]
  [[ "$output" == *"requirements/ci/npm/markdownlint-cli2"* ]]
}

@test "every workflow npm ci uses --ignore-scripts and --prefix (#2559)" {
  run bash -c "$(declare -f npm_commands); npm_commands"
  [ "$status" -eq 0 ]
  found=0
  while IFS=$'\t' read -r kind path args; do
    [ "$kind" = "ci" ] || continue
    found=$((found + 1))
    [[ " $args " == *" --ignore-scripts "* ]] || { echo "FAIL: $path: npm ci without --ignore-scripts"; return 1; }
    [[ " $args " == *" --prefix "* || " $args " == *" --prefix="* ]] || { echo "FAIL: $path: npm ci without --prefix"; return 1; }
  done <<<"$output"
  [ "$found" -gt 0 ]
}

@test "every npm ci prefix has an exact-pinned, integrity-hashed lockfile (#2559)" {
  run bash -c "$(declare -f npm_commands npm_ci_prefixes); npm_ci_prefixes"
  [ "$status" -eq 0 ]
  [ -n "$output" ]
  run python3 - $output <<'PY'
import json, os, re, sys

problems = []
for d in sys.argv[1:]:
    if not re.fullmatch(r'requirements/ci/npm/[A-Za-z0-9._-]+', d):
        problems.append(f"{d}: npm ci prefix is not requirements/ci/npm/<tool>")
        continue
    pkg_path, lock_path = os.path.join(d, "package.json"), os.path.join(d, "package-lock.json")
    if not (os.path.isfile(pkg_path) and os.path.isfile(lock_path)):
        problems.append(f"{d}: missing package.json or package-lock.json")
        continue
    pkg, lock = json.load(open(pkg_path)), json.load(open(lock_path))
    deps = pkg.get("dependencies") or {}
    if not deps:
        problems.append(f"{pkg_path}: no dependencies")
    for name, ver in deps.items():
        if not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+', str(ver)):
            problems.append(f"{pkg_path}: {name} is {ver!r}, not an exact version")
    if lock.get("lockfileVersion", 0) < 2:
        problems.append(f"{lock_path}: lockfileVersion < 2")
    packages = {k: v for k, v in (lock.get("packages") or {}).items() if k}
    if not packages:
        problems.append(f"{lock_path}: no packages")
    for key, meta in packages.items():
        if meta.get("link"):
            continue
        if not str(meta.get("integrity", "")).startswith("sha512-"):
            problems.append(f"{lock_path}: {key} has no sha512 integrity hash")
for p in problems:
    print("FAIL: " + p)
sys.exit(1 if problems else 0)
PY
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "dependabot tracks every npm ci lockfile directory (#2559)" {
  run bash -c "$(declare -f npm_commands npm_ci_prefixes); npm_ci_prefixes"
  [ "$status" -eq 0 ]
  prefixes="$output"
  [ -n "$prefixes" ]
  run python3 -c 'import yaml; doc = yaml.safe_load(open(".github/dependabot.yml")) or {}; print("\n".join(u["directory"] for u in doc.get("updates", []) if u.get("package-ecosystem") == "npm" and u.get("directory") is not None))'
  [ "$status" -eq 0 ]
  tracked="$output"
  for d in $prefixes; do
    grep -qxF "/$d" <<<"$tracked" || { echo "FAIL: dependabot npm does not track /$d"; return 1; }
  done
}

# ── Gemini CLI (#3143) ───────────────────────────────────────────────────────

GEMINI_DIR="requirements/ci/npm/gemini-cli"

# _gemini_steps <mode> — checks over the parsed workflows; prints one FAIL per problem.
_gemini_steps() {
  python3 - "$1" "$GEMINI_DIR" <<'PY'
import glob, os, re, sys
import yaml

mode, gemini_dir = sys.argv[1:]
KEY = re.compile(r'^(GOOGLE_API_KEY(_\d+)?|GEMINI_API_KEY)$')
# Where each workflow checks this repository out, and the steps that call Gemini.
WORKFLOWS = {
    "pr-review.yml": ("", ["Review each PR (cascade)"]),
    "model-ab.yml": ("", ["Liveness & effort probe", "Run model A/B (retry infra only)"]),
    "gh-aw-cross-org.yml": ("dotgithub-private/", ["Run issue triage", "Run CI failure analyst"]),
    "dev-lead-reusable.yml": (".dev-lead/", ["Run fix-ci"]),
}
problems = []

def steps():
    for path in sorted(glob.glob(".github/workflows/*.yml") + glob.glob(".github/workflows/*.yaml")):
        with open(path) as fh:
            doc = yaml.safe_load(fh) or {}
        for job in (doc.get("jobs") or {}).values():
            for step in (job or {}).get("steps") or []:
                env = {**(doc.get("env") or {}), **(job.get("env") or {}), **(step.get("env") or {})}
                code = "\n".join(l for l in str(step.get("run") or "").replace("\\\n", " ").splitlines()
                                 if not l.strip().startswith("#"))
                yield os.path.basename(path), step.get("name"), env, code

def keys(env):
    return sorted(k for k, v in env.items() if KEY.match(k) and v)

installs, callers = {}, set()
for wf, name, env, code in steps():
    if mode == "unpinned":
        # Any use of the package name as an argument: npm, npx or a wrapper function.
        # A path (.../node_modules/@google/gemini-cli) is not one.
        for line in code.splitlines():
            if re.search(r'(?<![\w/])@google/gemini-cli', line):
                problems.append(f"{wf}: {name}: {line.strip()}")
    for m in re.finditer(r'npm ci\s[^\n]*--prefix[ =](\S+)', code):
        if m.group(1).endswith(gemini_dir):
            installs.setdefault(wf, []).append((name, env, m.group(1), code))
    if wf in WORKFLOWS and name in WORKFLOWS[wf][1]:
        callers.add((wf, name))
        if mode == "keys":
            for want in ("GOOGLE_API_KEY", "GEMINI_API_KEY"):
                if want not in keys(env):
                    problems.append(f"{wf}: {name}: calls Gemini without {want}")

if mode != "unpinned":
    for wf, (root, names) in WORKFLOWS.items():
        for name in names:
            if (wf, name) not in callers:
                problems.append(f"{wf}: no step named {name!r}; update this test")
        if wf not in installs:
            problems.append(f"{wf}: no step installs the Gemini CLI from {gemini_dir}")
        for name, env, prefix, code in installs.get(wf, []):
            if mode == "source" and prefix != root + gemini_dir:
                problems.append(f"{wf}: {name}: installs from {prefix}, not {root + gemini_dir}")
            if mode == "keys" and keys(env):
                problems.append(f"{wf}: {name}: installs the CLI with {', '.join(keys(env))} in its environment")
for p in problems:
    print("FAIL: " + p)
sys.exit(1 if problems else 0)
PY
}

@test "no workflow names @google/gemini-cli in an install command (#3143)" {
  _gemini_steps unpinned
}

@test "all four workflows install the Gemini CLI from this repository's lockfile (#3143)" {
  _gemini_steps source
}

@test "the Gemini install step holds no Google key, the steps that call Gemini do (#3143)" {
  _gemini_steps keys
}

@test "the dev-lead sparse checkout includes the Gemini CLI lockfile (#3143)" {
  python3 - "$GEMINI_DIR" <<'PY'
import sys, yaml
doc = yaml.safe_load(open(".github/workflows/dev-lead-reusable.yml"))
step = next(s for s in doc["jobs"]["dispatch"]["steps"] if s.get("name") == "Checkout dev-lead scripts")
sys.exit(0 if sys.argv[1] in step["with"]["sparse-checkout"].split() else 1)
PY
}

# _run_install <workflow> <step name> <checkout dir> <lockfile: yes|no> — run the real
# install step with stubs, in a clean sandbox. The stub npm "installs" gemini on `npm ci`,
# or fails it when NPM_CI_FAILS is set. An unpinned gemini from an old CLI cache is
# already in place.
_run_install() {
  local wf="$1" step="$2" root="$3" lockfile="$4"
  T="$(mktemp -d "$BATS_TEST_TMPDIR/run.XXXXXX")"
  mkdir -p "$T/bin" "$T/ws/$root" "$T/home/.npm-global/bin"
  if [ "$lockfile" = yes ]; then
    mkdir -p "$T/ws/$root$GEMINI_DIR"
    cp "$GEMINI_DIR/package.json" "$GEMINI_DIR/package-lock.json" "$T/ws/$root$GEMINI_DIR/"
  fi
  printf '#!/bin/sh\necho unpinned\n' > "$T/home/.npm-global/bin/gemini"
  cat > "$T/bin/npm" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$NPM_LOG"
[ "$1" = ci ] || exit 0
[ -z "${NPM_CI_FAILS:-}" ] || exit 1
while [ $# -gt 0 ] && [ "$1" != --prefix ]; do shift; done
if [ "${1:-}" = --prefix ] && [ $# -gt 1 ]; then
  mkdir -p "$2/node_modules/.bin"
  printf '#!/bin/sh\necho pinned\n' > "$2/node_modules/.bin/gemini"
  chmod +x "$2/node_modules/.bin/gemini"
fi
STUB
  printf '#!/bin/sh\necho 1.0\n' > "$T/bin/claude"
  printf '#!/bin/sh\nexit 0\n' > "$T/bin/gh"
  printf '#!/bin/sh\nexit 0\n' > "$T/bin/sleep"
  chmod +x "$T/bin/"* "$T/home/.npm-global/bin/gemini"
  : > "$T/github_path"; : > "$T/npm.log"
  python3 - "$wf" "$step" > "$T/step.sh" <<'PY'
import sys, yaml
doc = yaml.safe_load(open(".github/workflows/" + sys.argv[1]))
print(next(s["run"] for j in doc["jobs"].values() for s in j.get("steps") or [] if s.get("name") == sys.argv[2]))
PY
  # Leave out any directory with a real gemini, so the host's own CLI cannot answer.
  local d path="$T/bin" dirs
  IFS=: read -ra dirs <<<"$PATH"
  for d in "${dirs[@]}"; do [ -x "$d/gemini" ] || path="$path:$d"; done
  run env -C "$T/ws" HOME="$T/home" PATH="$path" NPM_LOG="$T/npm.log" NPM_CI_FAILS="${NPM_CI_FAILS:-}" \
    GITHUB_WORKSPACE="$T/ws" GITHUB_PATH="$T/github_path" CLAUDE_CODE_VERSION=1.0 COPILOT_GITHUB_TOKEN="" \
    REVIEW_ENGINE="${ENGINE:-claude}" DEV_LEAD_ENGINE="${ENGINE:-claude}" bash -e "$T/step.sh"
  echo "$wf: $output"
}

# The gemini a later step finds: GITHUB_PATH's last line comes first on PATH.
_later_gemini() {
  local p found=none
  while IFS= read -r p; do
    if [ -x "$p/gemini" ]; then found="$("$p/gemini")"; fi
  done < "$T/github_path"
  echo "$found"
}

# Runs <callback> <workflow> <step> <checkout> for each best-effort install.
_each_best_effort() {
  "$1" pr-review.yml "Install review engine CLIs" ""
  "$1" gh-aw-cross-org.yml "Install engine CLIs" dotgithub-private/
  "$1" dev-lead-reusable.yml "Install engine CLIs" .dev-lead/
}

_check_installed() {
  _run_install "$1" "$2" "$3" yes
  [ "$status" -eq 0 ]
  grep -q '^ci .*--ignore-scripts' "$T/npm.log"
  [ "$(_later_gemini)" = pinned ]
}

_check_missing_lockfile() {
  _run_install "$1" "$2" "$3" no
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::"*lockfile* ]]
  [ "$(grep -c '^ci ' "$T/npm.log")" -eq 0 ]
  [ "$(_later_gemini)" = none ]
}

_check_failed_install() {
  local want=1
  NPM_CI_FAILS=1 _run_install "$1" "$2" "$3" yes
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::"*"emini CLI"* ]]
  [ "$(_later_gemini)" = none ]
  # Only pr-review retries: three attempts, as before.
  if [ "$1" = pr-review.yml ]; then want=3; fi
  [ "$(grep -c '^ci ' "$T/npm.log")" -eq "$want" ]
}

@test "install steps put the pinned gemini on PATH, not a cached unpinned one (#3143)" {
  _each_best_effort _check_installed
}

@test "a missing Gemini lockfile warns and leaves a Claude run working (#3143)" {
  _each_best_effort _check_missing_lockfile
}

@test "a failed Gemini install warns and leaves a Claude run working (#3143)" {
  _each_best_effort _check_failed_install
}

@test "pr-review on Gemini: a missing lockfile does not fail the job, a failed install does (#3143)" {
  ENGINE=gemini _run_install pr-review.yml "Install review engine CLIs" "" no
  [ "$status" -eq 0 ]
  ENGINE=gemini NPM_CI_FAILS=1 _run_install pr-review.yml "Install review engine CLIs" "" yes
  [ "$status" -ne 0 ]
}

@test "model-ab installs the pinned gemini, and a Gemini run stops when it cannot (#3143)" {
  _run_install model-ab.yml "Install Gemini CLI" "" yes
  [ "$status" -eq 0 ]
  [ "$(_later_gemini)" = pinned ]
  NPM_CI_FAILS=1 _run_install model-ab.yml "Install Gemini CLI" "" yes
  [ "$status" -ne 0 ]
}
