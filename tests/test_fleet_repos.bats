#!/usr/bin/env bats
# scripts/lib/fleet-repos.sh: the one list of repositories fleet automation reads
# (ADR-0027, #3185). gh is mocked: it serves $REPOS_JSON as `gh repo list --json`.

LIB="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/scripts/lib/fleet-repos.sh"

setup() {
  bats_require_minimum_version 1.5.0
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_CALLS"
printf '%s' "$REPOS_JSON"
exit "${GH_RC:-0}"
GH
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH" GH_CALLS="$BATS_TEST_TMPDIR/calls" REPOS_JSON='[]' GH_RC=0
  # shellcheck source=../scripts/lib/fleet-repos.sh
  source "$LIB"
}

# repo <name> <isArchived> <isPrivate> <hasIssuesEnabled>
repo() {
  jq -nc --arg n "acme/$1" --argjson a "$2" --argjson p "$3" --argjson i "$4" \
    '{nameWithOwner: $n, isArchived: $a, isPrivate: $p, hasIssuesEnabled: $i}'
}
repos() { REPOS_JSON="$(printf '%s\n' "$@" | jq -sc '.')"; }

@test "fleet_repos: archived and security-advisory repositories are left out and logged" {
  repos "$(repo app false false true)" "$(repo old true false true)" \
    "$(repo app-ghsa-pc5f-cw67-7cmm false true false)" "$(repo web false true true)"
  run --separate-stderr fleet_repos acme
  [ "$status" -eq 0 ]
  [ "$output" = $'acme/app\nacme/web' ]
  [[ "$stderr" == *"::notice::"*"acme/old"*"archived"* ]]
  [[ "$stderr" == *"::notice::"*"acme/app-ghsa-pc5f-cw67-7cmm"*"ghsa-temporary-private-fork"* ]]
}

@test "fleet_repos: the fork flag is not asked for, so it cannot decide anything" {
  repos "$(repo adopted false false true | jq -c '.isFork = true')"
  run --separate-stderr fleet_repos acme
  [ "$status" -eq 0 ]
  [ "$output" = "acme/adopted" ]
  [ -z "$stderr" ]
  grep -q '^repo list acme ' "$GH_CALLS"
  run ! grep -qi 'fork' "$GH_CALLS"
}

@test "fleet_repos: an advisory-shaped name alone never leaves a repository out" {
  # Each misses one signal: public; issues on; no such parent; not a GHSA id.
  repos "$(repo app false true false)" \
    "$(repo app-ghsa-pc5f-cw67-7cmm false false false)" \
    "$(repo app-ghsa-rw84-v39h-45cp false true true)" \
    "$(repo gone-ghsa-fx78-wx9r-525p false true false)" \
    "$(repo app-ghsa-aaaa-bbbb-aaaa false true false)"
  run --separate-stderr fleet_repos acme
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 5 ]
  [ -z "$stderr" ]
}

@test "fleet_repos: an advisory fork of an archived repository is still recognized" {
  repos "$(repo old true false true)" "$(repo old-ghsa-pc5f-cw67-7cmm false true false)"
  run --separate-stderr fleet_repos acme
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "fleet_repos: a failed or unreadable listing is an error, never an empty list" {
  local payload
  GH_RC=1
  run --separate-stderr fleet_repos acme
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [ -n "$stderr" ]
  GH_RC=0
  for payload in '' '   ' 'not json' '{}' '[] []'; do
    REPOS_JSON="$payload"
    run --separate-stderr fleet_repos acme
    [ "$status" -eq 1 ] || { echo "accepted: '$payload'"; false; }
    [ -z "$output" ]
  done
  run --separate-stderr fleet_repos
  [ "$status" -eq 1 ]
}

@test "fleet_repos: an owner that really has no repositories succeeds with no output" {
  run --separate-stderr fleet_repos acme
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -z "$stderr" ]
}
