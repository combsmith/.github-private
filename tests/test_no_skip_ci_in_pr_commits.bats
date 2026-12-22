#!/usr/bin/env bats
# Scripts whose commits land on a pull-request branch must not put a GitHub
# skip-CI marker in the commit message (#2931). The pr-body-markers check
# (combsmith/.github#1571) refuses a PR whose commit messages carry one, because
# the marker would end up in the squash message and skip the push checks on main.
# `[skip ci-relay]` is the dev-lead relay marker, not a GitHub one, and is allowed.
#
# Run: bats tests/test_no_skip_ci_in_pr_commits.bats

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
MARKER_RE='\[(skip ci|ci skip|no ci|skip actions|actions skip)\]|\*\*\*NO_CI\*\*\*'

# Print each `git ... commit` line in $1 that carries a GitHub skip-CI marker.
marked_commit_lines() {
  grep -nE "git( -C ('[^']*'|\"[^\"]*\"|[^ ]+))? commit" "$1" | grep -E "$MARKER_RE" || true
}

# Count the `git ... commit` lines in $1, so a test can prove the scan saw one.
commit_line_count() {
  grep -cE "git( -C ('[^']*'|\"[^\"]*\"|[^ ]+))? commit" "$1" || true
}

@test "aw-readme-refresh.sh: refresh commit carries no skip-CI marker" {
  [ "$(commit_line_count "$REPO_ROOT/scripts/aw-readme-refresh.sh")" -ge 1 ]
  run marked_commit_lines "$REPO_ROOT/scripts/aw-readme-refresh.sh"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "release-notes.sh: changelog commit carries no skip-CI marker" {
  [ "$(commit_line_count "$REPO_ROOT/scripts/release-notes.sh")" -ge 1 ]
  run marked_commit_lines "$REPO_ROOT/scripts/release-notes.sh"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "marker pattern catches [skip ci] and ignores [skip ci-relay]" {
  local f="$BATS_TEST_TMPDIR/s.sh"
  printf '%s\n' 'git commit -m "a [skip ci]"' 'git commit -m "b [skip ci-relay]"' > "$f"
  run marked_commit_lines "$f"
  [ "$status" -eq 0 ]
  [[ "$output" == *"a [skip ci]"* ]]
  [[ "$output" != *"ci-relay"* ]]
}

@test "marker pattern catches [skip ci] in quoted -C paths" {
  local f="$BATS_TEST_TMPDIR/s.sh"
  printf '%s\n' 'git -C "/my repo" commit -m "[skip ci]"' 'git -C '"'"'/another path'"'"' commit -m "[skip ci]"' > "$f"
  run marked_commit_lines "$f"
  [ "$status" -eq 0 ]
  [[ "$output" == *"/my repo"* ]]
  [[ "$output" == *"/another path"* ]]
}
