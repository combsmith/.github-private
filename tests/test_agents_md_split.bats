#!/usr/bin/env bats
# AGENTS.md stays a core under 16 KB; topic detail lives in docs/repo-standards/
# and is read on demand (#2838, part of #1733). CLAUDE.md is a one-line import.
#
# These tests keep the split honest: the size bound, the import line, links and
# anchors that resolve, and a pointer heading in AGENTS.md for every section that
# prompts, scripts, tests or workflows cite by name.
#
# Run with: bats tests/test_agents_md_split.bats

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
AGENTS="$REPO_ROOT/AGENTS.md"
TOPIC_DIR="$REPO_ROOT/docs/repo-standards"

# Print "file: link" for every relative link in the given markdown files whose
# target file or #anchor does not resolve. Anchors use GitHub's slug rule.
_broken_links() {
  python3 - "$REPO_ROOT" "$@" <<'PY'
import os, re, sys

root, files = sys.argv[1], sys.argv[2:]

def slug(text):
    text = re.sub(r"[^\w\- ]", "", text.strip().lower())
    return text.replace(" ", "-")

def anchors(path):
    found, fence = set(), False
    for line in open(path, encoding="utf-8"):
        if line.lstrip().startswith("```"):
            fence = not fence
            continue
        m = None if fence else re.match(r"^#{1,6} (.*)", line)
        if m:
            found.add(slug(m.group(1)))
    return found

bad = []
for f in files:
    text = open(f, encoding="utf-8").read()
    text = re.sub(r"```.*?```", "", text, flags=re.S)
    for target in re.findall(r"\]\(([^)\s]+)\)", text):
        if re.match(r"^[a-z]+:", target):
            continue
        path, _, anchor = target.partition("#")
        dest = os.path.normpath(os.path.join(os.path.dirname(f), path)) if path else f
        if not os.path.exists(dest):
            bad.append(f"{os.path.relpath(f, root)}: {target} (no such file)")
        elif anchor and dest.endswith(".md") and anchor not in anchors(dest):
            bad.append(f"{os.path.relpath(f, root)}: {target} (no such anchor)")
print("\n".join(bad))
PY
}

@test "AGENTS.md is under 16 KB" {
  local size
  size="$(wc -c < "$AGENTS")"
  [ "$size" -lt 16384 ] || { echo "AGENTS.md is $size bytes; move detail into docs/repo-standards/"; return 1; }
}

@test "CLAUDE.md is the single line @AGENTS.md" {
  [ "$(cat "$REPO_ROOT/CLAUDE.md")" = "@AGENTS.md" ]
  [ "$(wc -l < "$REPO_ROOT/CLAUDE.md")" -eq 1 ]
}

@test "AGENTS.md carries the repository facts CLAUDE.md used to hold" {
  grep -q 'repository is \*\*public\*\*, on purpose' "$AGENTS"
  grep -qF 'scripts/test-local.sh [test paths...]' "$AGENTS"
  grep -qF 'SHAs for action pinning must be looked up via the GitHub API' "$AGENTS"
  grep -qF '**`prompts/`**' "$AGENTS"
}

@test "every topic doc exists and AGENTS.md points to it" {
  local doc
  [ -d "$TOPIC_DIR" ]
  for doc in "$TOPIC_DIR"/*.md; do
    grep -qF "](docs/repo-standards/$(basename "$doc")" "$AGENTS" \
      || { echo "AGENTS.md has no pointer to $(basename "$doc")"; return 1; }
  done
}

@test "relative links and anchors in AGENTS.md and the topic docs resolve" {
  run _broken_links "$AGENTS" "$TOPIC_DIR"/*.md
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "$output"; return 1; }
}

@test "sections cited by name elsewhere keep a heading in AGENTS.md" {
  local heading
  while IFS= read -r heading; do
    grep -qxF -- "$heading" "$AGENTS" || { echo "AGENTS.md lost the cited heading: $heading"; return 1; }
  done <<'EOF'
### Workflow Files
### Template drift guard (`repo-template`)
### Reusable caller-input contract (`validate-caller-inputs`)
### Ring-0 caller-stub freeze (`caller-stub-freeze`)
### Agentic interaction model
### Scheduled workflows
### Bats tests — a negated command must be able to fail
### Scripts (`scripts/`)
### Model selection — name a family, never pin a version
### Agent identity & credential secrets
### Pausing the agent fleet (`AGENTS_PAUSED`)
#### Setting a pause by hand: three calls, a wait, then a check (#2251)
#### Which workflows honour the pause (#2249)
#### Budget breaker (`budget-breaker.yml`, #2153, slice 3b of #1565)
### Gemini availability per task tier (#2041)
### Initiative Planner — blocking open-questions gate
### Oversized PRs (> 300 changed files)
### Review artifact contract & rubric registry
### Cost reporting
### Release channel tags & the mutable-ref exception
#### Release automation — who cuts and moves tags
#### Caller-stub input forwarding across channel pins
EOF
}

@test "every moved section heading appears in exactly one topic doc" {
  local heading n
  for heading in \
    'Operating the fleet — delivery rules learned from epic #1643' \
    'Workflow Files' \
    'Template drift guard (`repo-template`)' \
    'Pausing the agent fleet (`AGENTS_PAUSED`)' \
    'Setting a pause by hand: three calls, a wait, then a check (#2251)' \
    'Budget breaker (`budget-breaker.yml`, #2153, slice 3b of #1565)' \
    'Gemini quota metering & per-key cooldown (#2030)' \
    'Release channel tags & the mutable-ref exception' \
    'Caller-stub input forwarding across channel pins'; do
    n="$(cat "$TOPIC_DIR"/*.md | grep -cE "^#{2,4} $(printf '%s' "$heading" | sed 's/[][\.*^$()+?{}|]/\\&/g')\$" || true)"
    [ "$n" -eq 1 ] || { echo "'$heading' appears $n times in the topic docs"; return 1; }
  done
}
