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
#   - Dependabot stops tracking a lockfile directory, so its hashes go stale.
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

# The --prefix directories of every workflow `npm ci`.
npm_ci_prefixes() {
  npm_commands | awk -F'\t' '$1 == "ci" { print $3 }' | python3 -c '
import sys
for line in sys.stdin:
    w = line.split()
    for i, a in enumerate(w):
        if a == "--prefix" and i + 1 < len(w):
            print(w[i + 1])
        elif a.startswith("--prefix="):
            print(a.split("=", 1)[1])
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
