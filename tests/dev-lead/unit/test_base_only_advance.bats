#!/usr/bin/env bats
# boa_check's refusals, called directly (#2799). The push phase that uses it is
# covered in test_fix_reviews.bats.

setup() {
  # shellcheck source=scripts/lib/base-only-advance.sh
  source "$BATS_TEST_DIRNAME/../../../scripts/lib/base-only-advance.sh"
  export GIT_AUTHOR_NAME=T GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=T GIT_COMMITTER_EMAIL=t@t
  git init -q --bare -b main "$BATS_TEST_TMPDIR/origin.git"
  git init -q -b main "$BATS_TEST_TMPDIR/w"
  cd "$BATS_TEST_TMPDIR/w" || return 1
  git remote add origin "file://$BATS_TEST_TMPDIR/origin.git"
  _commit shared.txt "line one"
  git push -q origin main
  git checkout -q -b pr
  _commit pr.txt pr
  PRE=$(git rev-parse HEAD)
  # The pass's own commit, on the pre-pass head.
  git checkout -q -b pass
  _commit fix.txt fixed
  RESULT=$(git rev-parse HEAD)
}

_commit() { printf '%s\n' "$2" > "$1"; git add -A; git commit -q -m "$1"; }

# _main_gains <command> — run <command> on main and publish it; leaves `pr` checked out.
_main_gains() { git checkout -q main; eval "$1"; git push -q origin main; git checkout -q pr; }

@test "boa_check: a clean merge of the base in other files is accepted" {
  _main_gains "_commit other.txt x"
  git merge -q --no-ff -m m main
  run boa_check "$PRE" "$(git rev-parse HEAD)" "$RESULT" main
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 merge(s) of main"* ]]
}

@test "boa_check: a missing argument or an unknown base branch is refused" {
  run boa_check "$PRE" "" "$RESULT" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"is unknown"* ]]
  run boa_check "$PRE" "$PRE" "$RESULT" no-such-branch
  [ "$status" -eq 1 ]
  [[ "$output" == *"history of no-such-branch could not be read"* ]]
}

@test "boa_check: a rewritten branch is refused" {
  git checkout -q pr
  git commit -q --amend -m rewritten
  run boa_check "$PRE" "$(git rev-parse HEAD)" "$RESULT" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"is not a clean merge of main"* ]]
}

@test "boa_check: a merge whose conflict was resolved by hand is refused" {
  git checkout -q pr
  _commit shared.txt "from the pr"
  PRE=$(git rev-parse HEAD)
  git checkout -q -b pass2
  _commit fix.txt again
  RESULT=$(git rev-parse HEAD)
  _main_gains "_commit shared.txt 'from main'"
  run git merge -q --no-ff -m m main
  [ "$status" -ne 0 ]
  _commit shared.txt resolved
  [ "$(git rev-list --parents -n 1 HEAD | wc -w)" -eq 3 ]
  run boa_check "$PRE" "$(git rev-parse HEAD)" "$RESULT" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"is not a clean merge of main"* ]]
}

@test "boa_check: the base renamed a file the pass edited — refused" {
  git checkout -q pass
  _commit shared.txt "line one, edited by the pass"
  RESULT=$(git rev-parse HEAD)
  _main_gains "git mv shared.txt renamed.txt; git commit -q -m rename"
  git merge -q --no-ff -m m main
  run boa_check "$PRE" "$(git rev-parse HEAD)" "$RESULT" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"files this pass also changed: shared.txt"* ]]
}

@test "boa_check: the changed files cannot be compared — refused, not read as no overlap" {
  _main_gains "_commit other.txt x"
  git merge -q --no-ff -m m main
  comm() { return 2; }
  export -f comm
  run boa_check "$PRE" "$(git rev-parse HEAD)" "$RESULT" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not be compared"* ]]
}

@test "boa_check: a sort that fails is refused, not read as an empty list" {
  git checkout -q pr
  _main_gains "_commit fix.txt 'from main'"
  git merge -q --no-ff -m m main
  sort() { return 2; }
  export -f sort
  run boa_check "$PRE" "$(git rev-parse HEAD)" "$RESULT" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not be compared"* ]]
}

@test "boa_check: a file the pass added and then deleted, which the base also added — refused" {
  git checkout -q pass
  _commit both.txt same
  git rm -q both.txt; git commit -q -m "drop both.txt"
  RESULT=$(git rev-parse HEAD)
  _main_gains "_commit both.txt same"
  git merge -q --no-ff -m m main
  run boa_check "$PRE" "$(git rev-parse HEAD)" "$RESULT" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"files this pass also changed: both.txt"* ]]
}

@test "boa_check: the base applied and reverted a change to a file of the pass — refused" {
  _main_gains "_commit fix.txt fixed; git revert --no-edit HEAD >/dev/null"
  # The merge itself changes nothing, so only the commits show the overlap.
  git merge -q --no-ff -m m main
  [ -z "$(git diff --name-only "$PRE" HEAD)" ]
  run boa_check "$PRE" "$(git rev-parse HEAD)" "$RESULT" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"files this pass also changed: fix.txt"* ]]
}

@test "boa_check: a pass with a merge of its own, or not built on the pre-pass head, is refused" {
  _main_gains "_commit other.txt x"
  git merge -q --no-ff -m m main
  local remote; remote=$(git rev-parse HEAD)
  git checkout -q -b side "$PRE"; _commit side.txt x
  git checkout -q pass; git merge -q --no-ff -m own side
  run boa_check "$PRE" "$remote" "$(git rev-parse HEAD)" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"not a plain series of commits"* ]]
  git checkout -q -b rebuilt "$PRE^"; _commit fix.txt fixed
  run boa_check "$PRE" "$remote" "$(git rev-parse HEAD)" main
  [ "$status" -eq 1 ]
  [[ "$output" == *"not a plain series of commits"* ]]
}
