#!/usr/bin/env bats
# Tests for scripts/lib/otel-attrs.sh — the pure OTEL_RESOURCE_ATTRIBUTES builder
# (#2707, epic #2703, ADR-0019 decision 4).
#
# Every record the collector ships carries these resource attributes, and the
# analytics join on them, so the builder must:
#   - percent-encode values per the OTel env-var format (W3C Baggage octets), so a
#     comma, '=', space or non-ASCII byte in a workflow name cannot split or break
#     the list;
#   - keep each encoded value within the 255 characters the JS SDK (Claude Code)
#     accepts, never cutting a UTF-8 sequence in half (a half sequence fails to
#     decode, and the SDK then drops EVERY resource attribute);
#   - omit an attribute whose env var is missing rather than emit "key=";
#   - derive the ring from the job_workflow_ref claim, falling back to
#     GITHUB_WORKFLOW_REF.
#
# All functions are PURE (args / env -> stdout; no network, no files). Run:
#   scripts/test-local.sh tests/otel_attrs.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  # shellcheck source=scripts/lib/otel-attrs.sh
  source "${REPO_ROOT}/scripts/lib/otel-attrs.sh"
  # Start every test from an empty GitHub env, so a variable set on the runner
  # cannot leak into an expectation.
  unset GITHUB_ACTIONS GITHUB_REPOSITORY GITHUB_WORKFLOW GITHUB_WORKFLOW_REF GITHUB_REF \
    GITHUB_RUN_ID GITHUB_RUN_ATTEMPT PR_NUMBER ISSUE_NUMBER \
    OTEL_SOURCE OTEL_PERSONA OTEL_TIER OTEL_JOB_WORKFLOW_REF OTEL_RESOURCE_ATTRIBUTES
}

# Percent-decode with Python, the reference decoder (same rules as the SDKs).
_decode() {
  python3 -I -c 'import sys, urllib.parse; sys.stdout.write(urllib.parse.unquote(sys.argv[1], errors="strict"))' "$1"
}

# ---------------------------------------------------------------------------
# sourcing
# ---------------------------------------------------------------------------

@test "sourcing the lib defines the functions and runs nothing" {
  run bash -c 'set +e; before="$-"; source "$1/scripts/lib/otel-attrs.sh" > "$2" 2>&1; [ ! -s "$2" ] && [ "$-" = "$before" ] && declare -F otel_resource_attributes otel_attr_escape otel_ring_from_ref otel_attrs_encode >/dev/null' _ "$REPO_ROOT" "${BATS_TEST_TMPDIR}/source.out"
  [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# otel_attr_escape <value>
# ---------------------------------------------------------------------------

@test "escape: a plain repository slug is unchanged" {
  run otel_attr_escape "combsmith/.github-private"
  [ "$status" -eq 0 ]
  [ "$output" = "combsmith/.github-private" ]
}

@test "escape: list delimiters, space and '%' are percent-encoded" {
  run otel_attr_escape 'a,b=c;d e%f'
  [ "$output" = 'a%2Cb%3Dc%3Bd%20e%25f' ]
}

@test "escape: quote, backslash and control characters are percent-encoded" {
  run otel_attr_escape $'"q"\\x\ty\nz'
  [ "$output" = '%22q%22%5Cx%09y%0Az' ]
}

@test "escape: non-ASCII is encoded byte by byte as UTF-8" {
  run otel_attr_escape 'café ✓'
  [ "$output" = 'caf%C3%A9%20%E2%9C%93' ]
}

@test "escape: every encoded value decodes back to the original" {
  local v
  for v in 'Dev Lead, v2' 'x=y;z' '100% "done"' 'naïve/ü' $'tab\there' 'a\b'; do
    run otel_attr_escape "$v"
    [ "$status" -eq 0 ]
    [ "$(_decode "$output")" = "$v" ]
    # nothing that splits the list or the pair survives unencoded
    [[ "$output" != *[,\;=\ \"\\]* ]]
  done
}

@test "escape: an empty value is empty" {
  run otel_attr_escape ""
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "escape: an encoded value is capped at 255 characters" {
  run otel_attr_escape "$(printf 'a%.0s' {1..300})"
  [ "${#output}" -eq 255 ]
  [ "$output" = "$(printf 'a%.0s' {1..255})" ]
}

@test "escape: the cap never splits a percent-escape or a UTF-8 sequence" {
  # 252 ASCII + 'é' (%C3%A9, 6 chars) would need 258: the whole character goes.
  run otel_attr_escape "$(printf 'a%.0s' {1..252})é"
  [ "$output" = "$(printf 'a%.0s' {1..252})" ]
  # 250 ASCII + ',' (%2C) + 'é': ',' fits (253), 'é' does not.
  run otel_attr_escape "$(printf 'a%.0s' {1..250}),é"
  [ "$output" = "$(printf 'a%.0s' {1..250})%2C" ]
  [ "$(_decode "$output")" = "$(printf 'a%.0s' {1..250})," ]
}

# ---------------------------------------------------------------------------
# otel_ring_from_ref <workflow_ref>
# ---------------------------------------------------------------------------

@test "ring: a major-scoped channel tag yields its tier" {
  local wf="combsmith/.github-private/.github/workflows/dev-lead-reusable.yml"
  run otel_ring_from_ref "${wf}@refs/tags/dev-lead/v1-stable"
  [ "$output" = "stable" ]
  run otel_ring_from_ref "${wf}@refs/tags/pr-review/v2-next"
  [ "$output" = "next" ]
  run otel_ring_from_ref "${wf}@refs/tags/dev-lead/v1-ring0"
  [ "$output" = "ring0" ]
  run otel_ring_from_ref "${wf}@refs/tags/dev-lead/v1-ring1"
  [ "$output" = "ring1" ]
}

@test "ring: a legacy bare-tier channel tag yields its tier" {
  run otel_ring_from_ref "o/r/.github/workflows/x.yml@refs/tags/pr-review/next"
  [ "$output" = "next" ]
}

@test "ring: an immutable release tag yields release" {
  run otel_ring_from_ref "o/r/.github/workflows/x.yml@refs/tags/dev-lead/v1.4.2"
  [ "$output" = "release" ]
}

@test "ring: main, other branches, pull refs and SHAs are classified" {
  run otel_ring_from_ref "o/r/.github/workflows/x.yml@refs/heads/main"
  [ "$output" = "main" ]
  run otel_ring_from_ref "o/r/.github/workflows/x.yml@refs/heads/feature/ring-ish"
  [ "$output" = "branch" ]
  run otel_ring_from_ref "o/r/.github/workflows/x.yml@refs/pull/12/merge"
  [ "$output" = "pr" ]
  run otel_ring_from_ref "o/r/.github/workflows/x.yml@0123456789abcdef0123456789abcdef01234567"
  [ "$output" = "sha" ]
}

@test "ring: an unknown tier, a ref without '@' or an odd tag is unknown" {
  run otel_ring_from_ref "o/r/.github/workflows/x.yml@refs/tags/dev-lead/v1-canary"
  [ "$output" = "unknown" ]
  run otel_ring_from_ref "not-a-ref"
  [ "$output" = "unknown" ]
  run otel_ring_from_ref "o/r/.github/workflows/x.yml@refs/tags/random"
  [ "$output" = "unknown" ]
}

@test "ring: an empty ref prints nothing" {
  run otel_ring_from_ref ""
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# ---------------------------------------------------------------------------
# otel_attrs_encode <key> <value> [<key> <value> ...]
# ---------------------------------------------------------------------------

@test "encode: joins pairs in order, escapes values, skips empty values" {
  run otel_attrs_encode a "1" b "" c "x,y" d "z"
  [ "$status" -eq 0 ]
  [ "$output" = "a=1,c=x%2Cy,d=z" ]
}

@test "encode: no non-empty value prints nothing" {
  run otel_attrs_encode a "" b ""
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "encode: an odd number of arguments is a usage error" {
  run otel_attrs_encode a 1 b
  [ "$status" -eq 2 ]
}

# ---------------------------------------------------------------------------
# otel_resource_attributes   (reads the GitHub env)
# ---------------------------------------------------------------------------

@test "resource attributes: the full CI env, in the documented key order" {
  export GITHUB_ACTIONS=true GITHUB_REPOSITORY=combsmith/widget GITHUB_WORKFLOW=Dev-Lead \
    GITHUB_RUN_ID=123456789 GITHUB_RUN_ATTEMPT=2 PR_NUMBER=42 ISSUE_NUMBER=41 \
    OTEL_PERSONA=dev-lead \
    OTEL_JOB_WORKFLOW_REF="combsmith/.github-private/.github/workflows/dev-lead-reusable.yml@refs/tags/dev-lead/v1-ring0"
  run otel_resource_attributes
  [ "$status" -eq 0 ]
  [ "$output" = "source=claude-code-ci,persona=dev-lead,ring=ring0,github.repository=combsmith/widget,github.workflow=Dev-Lead,github.run_id=123456789,github.run_attempt=2,github.pr_number=42,github.issue_number=41" ]
}

@test "resource attributes: github.pr_number falls back to GITHUB_REF when PR_NUMBER is unset" {
  export GITHUB_REF=refs/pull/7/merge
  run otel_resource_attributes
  [ "$status" -eq 0 ]
  [ "$output" = "source=claude-code-laptop,github.pr_number=7" ]
}

@test "resource attributes: a direct call leaves the caller's BASH_REMATCH untouched" {
  GITHUB_REF="refs/pull/7/merge"
  [[ "keep-me" =~ (keep)-(me) ]]
  otel_resource_attributes > /dev/null
  [ "${BASH_REMATCH[0]}" = "keep-me" ]
  [ "${BASH_REMATCH[1]}" = "keep" ]
  [ "${BASH_REMATCH[2]}" = "me" ]
}

@test "resource attributes: an explicit PR_NUMBER wins over GITHUB_REF" {
  export GITHUB_REF=refs/pull/7/merge PR_NUMBER=42
  run otel_resource_attributes
  [ "$output" = "source=claude-code-laptop,github.pr_number=42" ]
}

@test "ring: malformed tags are unknown" {
  run otel_ring_from_ref "o/r/.github/workflows/x.yml@refs/tags/dev-lead/v1-preview-stable"
  [ "$output" = "unknown" ]
  run otel_ring_from_ref "o/r/.github/workflows/x.yml@refs/tags/dev-lead/v1beta.2.3"
  [ "$output" = "unknown" ]
}

@test "resource attributes: an empty env yields only the laptop source" {
  run otel_resource_attributes
  [ "$status" -eq 0 ]
  [ "$output" = "source=claude-code-laptop" ]
}

@test "resource attributes: GITHUB_ACTIONS=true selects the CI source" {
  export GITHUB_ACTIONS=true
  run otel_resource_attributes
  [ "$output" = "source=claude-code-ci" ]
}

@test "resource attributes: OTEL_SOURCE overrides the derived source" {
  export GITHUB_ACTIONS=true OTEL_SOURCE=claude-code-antigravity
  run otel_resource_attributes
  [ "$output" = "source=claude-code-antigravity" ]
}

@test "resource attributes: missing and empty env vars are omitted, never 'key='" {
  export GITHUB_ACTIONS=true GITHUB_REPOSITORY=combsmith/widget PR_NUMBER="" GITHUB_RUN_ID=7
  run otel_resource_attributes
  [ "$output" = "source=claude-code-ci,github.repository=combsmith/widget,github.run_id=7" ]
  [[ "$output" != *"=,"* ]]
  [[ "$output" != *"=" ]]
}

@test "resource attributes: values needing escaping are encoded" {
  export GITHUB_ACTIONS=true GITHUB_WORKFLOW='Dev Lead, v2 = "new"; ü' OTEL_PERSONA='qa lead'
  run otel_resource_attributes
  [ "$output" = 'source=claude-code-ci,persona=qa%20lead,github.workflow=Dev%20Lead%2C%20v2%20%3D%20%22new%22%3B%20%C3%BC' ]
  # the list still splits into exactly three key=value pairs
  local IFS=,
  read -r -a pairs <<< "$output"
  [ "${#pairs[@]}" -eq 3 ]
}

@test "resource attributes: ring prefers the job_workflow_ref claim over GITHUB_WORKFLOW_REF" {
  export OTEL_JOB_WORKFLOW_REF="o/.github-private/.github/workflows/dev-lead-reusable.yml@refs/tags/dev-lead/v1-stable"
  export GITHUB_WORKFLOW_REF="o/widget/.github/workflows/dev-lead.yml@refs/heads/main"
  run otel_resource_attributes
  [ "$output" = "source=claude-code-laptop,ring=stable" ]
}

@test "resource attributes: ring falls back to GITHUB_WORKFLOW_REF when the claim is absent" {
  export GITHUB_WORKFLOW_REF="o/widget/.github/workflows/dev-lead.yml@refs/heads/main"
  run otel_resource_attributes
  [ "$output" = "source=claude-code-laptop,ring=main" ]
}

@test "resource attributes: prints the value and does not export or modify the env" {
  export GITHUB_REPOSITORY=combsmith/widget
  otel_resource_attributes > /dev/null
  [ -z "${OTEL_RESOURCE_ATTRIBUTES+set}" ]
  [ "$GITHUB_REPOSITORY" = "combsmith/widget" ]
}

@test "resource attributes: every key the builder emits is on the collector allowlist" {
  export GITHUB_ACTIONS=true GITHUB_REPOSITORY=r GITHUB_WORKFLOW=w GITHUB_RUN_ID=1 \
    GITHUB_RUN_ATTEMPT=1 PR_NUMBER=1 ISSUE_NUMBER=1 OTEL_PERSONA=p OTEL_TIER=deep \
    GITHUB_WORKFLOW_REF="o/r/.github/workflows/x.yml@refs/heads/main"
  run otel_resource_attributes
  [ "$status" -eq 0 ]
  local allowed key pair
  allowed="$(yq -r '.processors.redaction.allowed_keys[]' "${REPO_ROOT}/otel/collector.yaml")"
  [ -n "$allowed" ]
  local IFS=,
  for pair in $output; do
    key="${pair%%=*}"
    grep -qxF -- "$key" <<< "$allowed" || { echo "not allowlisted: $key"; false; }
  done
}
