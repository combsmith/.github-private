#!/usr/bin/env bash
set -euo pipefail
# test_sonar_s7637_exemption.sh — regression guard for issues #943, #2690 and #2828.
#
# SonarCloud's githubactions:S7637 ("pin actions to a full-length commit SHA")
# fires on the first-party combsmith/.github(-private) reusable refs in our
# thin caller stubs. Those refs are intentionally pinned to a moving channel/tag
# (@<name>/stable, @v1/@v2) by org standard — NOT SHA-pinned.
#
# Canonical mechanism (org SonarCloud suppression policy): the channel-pinned
# first-party `uses:` line of each caller stub carries the inline S7637
# suppression marker naming the rule and giving a reason. The legacy
# `sonar.issue.ignore.*` criteria in sonar-project.properties are deprecated and
# must be absent (compliance check `sonar-issue-ignore-deprecated`, #2690).
#
# Standards: standards/ci-standards.md#sonarcloud-suppression-policy
#            standards/ci-standards.md#sonarcloud-exemption-first-party-reusable-ref-s7637

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PROPS="${ROOT_DIR}/sonar-project.properties"
WORKFLOWS_DIR="${ROOT_DIR}/.github/workflows"
RULE="githubactions:S7637"
# Built from parts so this file's own comments never carry the marker keyword.
MARKER_KEYWORD="NO""SONAR"
fail=0

# Canonical first-party reusable-ref caller stubs (standards/ci-standards.md).
# Only the stubs this repo actually carries are checked.
CANONICAL_STUBS=(
  agent-shield.yml
  pr-review-mention.yml
  pr-auto-review.yml
  auto-rebase.yml
  dependabot-rebase.yml
  dependabot-automerge.yml
  dependency-audit.yml
  feature-ideation.yml
  add-to-project.yml
  dev-lead.yml
  agent-ingress.yml
)

if [[ ! -f "$PROPS" ]]; then
  echo "FAIL: $PROPS not found"
  exit 1
fi

# 1) No deprecated sonar.issue.ignore.* key may remain in sonar-project.properties.
legacy_keys="$(grep -nE '^[[:space:]]*sonar\.issue\.ignore\.' "$PROPS" || true)"
if [[ -n "$legacy_keys" ]]; then
  count="$(printf '%s\n' "$legacy_keys" | wc -l | tr -d ' ')"
  echo "FAIL: $PROPS carries ${count} deprecated sonar.issue.ignore.* key(s):"
  while IFS= read -r key; do printf '  %s\n' "$key"; done <<<"$legacy_keys"
  echo "  Suppress each finding with an inline marker on its line instead — see"
  echo "  standards/ci-standards.md#sonarcloud-suppression-policy"
  fail=1
fi

# 2) Every channel-pinned first-party reusable ref in a present canonical stub
#    must carry the inline S7637 marker, with a reason, on the same line.
#    A full 40-hex SHA pin already satisfies S7637 and needs no marker.
marker_re="#[[:space:]]*${MARKER_KEYWORD}[(]${RULE}[)][[:space:]]+[^[:space:]]"
first_party_re="^[[:space:]]*(-[[:space:]]+)?[\"']?uses[\"']?:[[:space:]]*[\"']?combsmith/\\.github(-private)?/[^@[:space:]\"']+@"
checked=0

# check_refs <path> <label> — check every first-party reusable ref in one file.
# Sets found_ref=1 when the file carries at least one such ref.
check_refs() {
  local path="$1" label="$2" entry lineno line ref quotes="\"'"
  found_ref=0
  while IFS= read -r entry; do
    lineno="${entry%%:*}"
    line="${entry#*:}"
    found_ref=1
    ref="${line#*@}"
    ref="${ref%%[[:space:]]*}"
    ref="${ref#["$quotes"]}"
    ref="${ref%["$quotes"]}"
    if [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
      continue
    fi
    checked=$((checked + 1))
    if ! [[ "$line" =~ $marker_re ]]; then
      echo "FAIL: ${label}:${lineno} channel-pinned first-party ref '@${ref}' lacks the inline"
      echo "  '# ${MARKER_KEYWORD}(${RULE}) <reason>' marker"
      fail=1
    fi
  done < <(grep -nE "$first_party_re" "$path" || true)
}

for stub in "${CANONICAL_STUBS[@]}"; do
  path="${WORKFLOWS_DIR}/${stub}"
  [[ -f "$path" ]] || continue
  check_refs "$path" "$stub"
  if [[ "$found_ref" -eq 0 ]]; then
    echo "FAIL: canonical caller stub '${stub}' has no first-party combsmith reusable 'uses:' ref"
    fail=1
  fi
done

# 3) Every other workflow file too (#2828). The compliance audit
#    (sonar-s7637-exemption-missing) scans all of .github/workflows, not just the
#    canonical stubs, so a self-host stub such as pr-review-trigger.yml or
#    ci-failure-analyst.lock.yml without the marker raises the finding.
shopt -s nullglob
for path in "${WORKFLOWS_DIR}"/*.yml "${WORKFLOWS_DIR}"/*.yaml; do
  [[ -f "$path" ]] || continue
  wf="$(basename "$path")"
  is_canonical=0
  for stub in "${CANONICAL_STUBS[@]}"; do
    [[ "$wf" == "$stub" ]] && is_canonical=1 && break
  done
  [[ "$is_canonical" -eq 1 ]] && continue
  check_refs "$path" "$wf"
done
shopt -u nullglob

if [[ "$fail" -eq 0 ]]; then
  echo "PASS: no sonar.issue.ignore.* keys; ${RULE} inline marker present on all ${checked} channel-pinned first-party workflow ref(s)"
fi
exit "$fail"
