#!/usr/bin/env bats
# Tests for scripts/check-merge-queue-trial-sentinel.sh — the TEMPORARY merge-queue
# trial T5 hook (fails a merge group that adds the sentinel file; passes otherwise,
# and fails open). Remove with the hook.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  HOOK="$REPO_ROOT/scripts/check-merge-queue-trial-sentinel.sh"
  WORKFLOW="$REPO_ROOT/.github/workflows/duplicate-decl-gate.yml"
  SENTINEL='docs/initiatives/merge-queue-trial/t5-eject-me'
  R="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$R"
  git -C "$R" init -q
  git -C "$R" config user.email t@example.invalid
  git -C "$R" config user.name t
  git -C "$R" config commit.gpgsign false
  echo base > "$R/README.md"
  git -C "$R" add README.md
  git -C "$R" commit -q -m base
}

# commit_file <path> [content]: add or change one file in the test repo, commit.
commit_file() {
  mkdir -p "$R/$(dirname "$1")"
  printf '%s\n' "${2:-x}" > "$R/$1"
  git -C "$R" add "$1"
  git -C "$R" commit -q -m "add $1"
}

@test "merge group that adds the sentinel fails" {
  commit_file "$SENTINEL"
  run bash "$HOOK" merge_group "$R"
  [ "$status" -eq 1 ]
  [[ "$output" == *"fails on purpose"* ]]
}

@test "pull_request and push runs pass even when the commit adds the sentinel" {
  commit_file "$SENTINEL"
  run bash "$HOOK" pull_request "$R"
  [ "$status" -eq 0 ]
  run bash "$HOOK" push "$R"
  [ "$status" -eq 0 ]
  run bash "$HOOK" "" "$R"
  [ "$status" -eq 0 ]
}

@test "merge group without the sentinel passes" {
  commit_file docs/initiatives/merge-queue-trials.md
  run bash "$HOOK" merge_group "$R"
  [ "$status" -eq 0 ]
}

@test "near-miss paths do not trigger (exact path only, no glob, no prefix)" {
  # The hook reads only HEAD^1..HEAD, so each near miss is its own commit, checked at once.
  local p
  for p in "${SENTINEL}.md" "${SENTINEL}x" "${SENTINEL}-not" "other/${SENTINEL}" \
           "docs/initiatives/merge-queue-trial/t5-eject-m?" "${SENTINEL}/inner"; do
    commit_file "$p"
    run bash "$HOOK" merge_group "$R"
    [ "$status" -eq 0 ] || { echo "near miss triggered: $p"; return 1; }
  done
  # The same harness does trigger on the exact path, so the loop above is not vacuous.
  commit_file "docs/initiatives/merge-queue-trial-other/keep"
  git -C "$R" rm -q -r "${SENTINEL}" "${SENTINEL}.md" "${SENTINEL}x" "${SENTINEL}-not"
  git -C "$R" commit -q -m "clear near misses"
  commit_file "$SENTINEL"
  run bash "$HOOK" merge_group "$R"
  [ "$status" -eq 1 ]
}

@test "shallow clones: depth 2 (the workflow's checkout) fires, depth 1 fails open" {
  commit_file "$SENTINEL"
  git clone -q --depth 2 "file://$R" "$BATS_TEST_TMPDIR/d2"
  run bash "$HOOK" merge_group "$BATS_TEST_TMPDIR/d2"
  [ "$status" -eq 1 ]
  git clone -q --depth 1 "file://$R" "$BATS_TEST_TMPDIR/d1"
  run bash "$HOOK" merge_group "$BATS_TEST_TMPDIR/d1"
  [ "$status" -eq 0 ]
  [[ "$output" == *"fail open"* ]]
}

@test "only the group commit's own diff counts: a sentinel added earlier and only changed now passes" {
  commit_file "$SENTINEL" one
  commit_file "$SENTINEL" two
  run bash "$HOOK" merge_group "$R"
  [ "$status" -eq 0 ]
}

@test "a bystander entry queued behind the trial PR passes (its own commit does not add the sentinel)" {
  commit_file "$SENTINEL"
  commit_file docs/unrelated.md
  run bash "$HOOK" merge_group "$R"
  [ "$status" -eq 0 ]
}

@test "a group that deletes the sentinel passes" {
  commit_file "$SENTINEL"
  git -C "$R" rm -q "$SENTINEL"
  git -C "$R" commit -q -m "remove sentinel"
  run bash "$HOOK" merge_group "$R"
  [ "$status" -eq 0 ]
}

@test "fails open when HEAD^1 is not available (root commit)" {
  R2="$BATS_TEST_TMPDIR/root"
  mkdir -p "$R2/$(dirname "$SENTINEL")"
  git -C "$R2" init -q
  git -C "$R2" config user.email t@example.invalid
  git -C "$R2" config user.name t
  git -C "$R2" config commit.gpgsign false
  echo x > "$R2/$SENTINEL"
  git -C "$R2" add -A
  git -C "$R2" commit -q -m root
  run bash "$HOOK" merge_group "$R2"
  [ "$status" -eq 0 ]
  [[ "$output" == *"fail open"* ]]
}

@test "fails open outside a git repository" {
  run bash "$HOOK" merge_group "$BATS_TEST_TMPDIR/not-a-repo"
  [ "$status" -eq 0 ]
  [[ "$output" == *"fail open"* ]]
}

@test "workflow wiring: the step runs only on merge_group, passes the event via env, and fetches depth 2" {
  grep -q 'run: bash scripts/check-merge-queue-trial-sentinel.sh "\$EVENT_NAME"' "$WORKFLOW"
  grep -q "if: github.event_name == 'merge_group'" "$WORKFLOW"
  grep -q 'EVENT_NAME: \${{ github.event_name }}' "$WORKFLOW"
  grep -q 'fetch-depth: 2' "$WORKFLOW"
  # The required job keeps its id (the context name) and the duplicate-decl scan.
  grep -q '^  duplicate-decl-gate:$' "$WORKFLOW"
  grep -q 'run: bash scripts/check-duplicate-decls.sh' "$WORKFLOW"
}
