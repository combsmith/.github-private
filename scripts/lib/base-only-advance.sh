#!/usr/bin/env bash
# base-only-advance.sh — did the PR branch move during a pass only because the base
# branch was merged into it, in files the pass did not touch? (#2799)
#
# WHAT IS WRONG WITHOUT THIS
#   The push phase refuses to push when the remote head is no longer the pre-pass
#   head (#2143): push_no_clobber would rebase the pass onto the new head and push a
#   tree the test-suite job never saw. This repo requires branches to be up to date,
#   so auto-rebase merges `main` into every open PR after every merge. A pass takes
#   10-30 minutes, so on a busy day its fix is dropped, its replies are withdrawn as
#   `not-on-ref`, and the next pass meets the same race. PRs #2767 and #2975 each lost
#   correct, tested fixes this way more than once.
#
# THE RULE
#   The move is harmless when both hold:
#     1. every commit the remote gained on its first-parent line is a clean two-parent
#        merge of a commit that is already on origin/<base>, and its tree is exactly
#        what git computes for that merge, so nobody edited anything inside it;
#     2. the files those merges brought in and the files the pass changed are disjoint,
#        counting every file any commit touched. The pass is rebased commit by commit,
#        so a file that was changed and changed back still matters: a pass that added
#        and deleted a file would delete the base's copy, and git drops a pass commit
#        whose patch the base applied and then reverted.
#   The pass must also sit directly on the pre-pass head, with no merge of its own: a
#   rebase flattens merges.
#   Anything else, including anything that cannot be computed, keeps the refusal.
#
# WHAT IT DOES NOT PROVE
#   The suite's verdict is for the pass on the old base. A pass and a base change in
#   different files can still disagree. That is the same exposure auto-rebase creates
#   whenever it updates a tested branch, and it is covered the same way: the push
#   starts the PR's required checks on the combined tree, and nothing merges without
#   them.
#
# Reads git only: no network beyond git_ensure_merge_base's fetch, no gh. Sourced
# under `set -euo pipefail`; helpers only `return`, never `exit`.

# git_ensure_merge_base (#2053) — the one copy of the un-shallow logic.
if ! declare -F git_ensure_merge_base >/dev/null; then
  # shellcheck source=scripts/lib/git-history.sh
  source "$(dirname "${BASH_SOURCE[0]}")/git-history.sh"
fi

# boa_is_base_merge <merge_sha> <baseref> — true when <merge_sha> is a clean,
# unedited two-parent merge of a <baseref> commit.
boa_is_base_merge() {
  local sha="$1" baseref="$2" line p1 p2 extra expected actual
  line=$(git rev-list --parents -n 1 "$sha" 2>/dev/null) || return 1
  read -r _ p1 p2 extra <<<"$line"
  [[ -n "$p1" && -n "$p2" && -z "$extra" ]] || return 1
  git merge-base --is-ancestor "$p2" "$baseref" 2>/dev/null || return 1
  # Exits non-zero on a conflict, so a hand-resolved merge is never "clean".
  expected=$(git merge-tree --write-tree --no-messages "$p1" "$p2" 2>/dev/null) || return 1
  actual=$(git rev-parse --verify --quiet "${sha}^{tree}") || return 1
  [[ "$expected" = "$actual" ]]
}

# boa_check <pre_pass_sha> <remote_sha> <result_sha> <base_ref> [head_ref]
#   0 → the remote moved from <pre_pass_sha> to <remote_sha> only by clean merges of
#       <base_ref>, in files <pre_pass_sha>..<result_sha> does not touch.
#   1 → anything else. Prints one line either way: what happened, or why not.
boa_check() {
  local pre="${1:-}" remote="${2:-}" result="${3:-}" base="${4:-}" head_ref="${5:-}"
  if [[ -z "$pre" || -z "$remote" || -z "$result" || -z "$base" ]]; then
    echo "the pre-pass head, remote head, result or base branch is unknown"
    return 1
  fi
  local msg
  if ! msg=$(git_ensure_merge_base "$base" "$head_ref"); then
    echo "the history of ${base} could not be read${msg:+ (${msg})}"
    return 1
  fi

  # A failed rev-list must not read as "no merges".
  local pass_merges
  if ! git merge-base --is-ancestor "$pre" "$result" 2>/dev/null \
     || ! pass_merges=$(git rev-list --merges "${pre}..${result}" 2>/dev/null) || [[ -n "$pass_merges" ]]; then
    echo "the pass is not a plain series of commits on the pre-pass head"
    return 1
  fi

  local sha="$remote" merges=0 base_commits=()
  while [[ "$sha" != "$pre" ]]; do
    if ! boa_is_base_merge "$sha" "origin/${base}"; then
      echo "commit ${sha} on the branch is not a clean merge of ${base}"
      return 1
    fi
    merges=$((merges + 1))
    base_commits+=("${sha}^2")
    sha=$(git rev-parse --verify --quiet "${sha}^1") || {
      echo "the branch's history could not be followed back to the pre-pass head"
      return 1
    }
  done

  local ours theirs net overlap
  # Every file each commit touched, plus the net change of the merges, which can also
  # move a file neither side touched (a directory renamed on the base). -m lists a
  # merge on the base itself; --no-renames lists both sides of a rename; quotePath
  # keeps one name per line.
  if ! ours=$(git -c core.quotePath=true log --no-renames --name-only --format= "${pre}..${result}" 2>/dev/null) \
     || ! net=$(git -c core.quotePath=true diff --no-renames --name-only "$pre" "$remote" 2>/dev/null) \
     || ! theirs=$(git -c core.quotePath=true log -m --no-renames --name-only --format= "${base_commits[@]}" --not "$pre" 2>/dev/null); then
    echo "the changed files could not be listed"
    return 1
  fi
  theirs+=$'\n'"$net"
  # comm needs the order its inputs were sorted in, or it can miss an overlap.
  # A comparison that fails refuses, like everything else here.
  # Sort first: a sort that fails inside <( ) would read as an empty list.
  if ! ours=$(LC_ALL=C sort -u <<<"$ours") || ! theirs=$(LC_ALL=C sort -u <<<"$theirs") \
     || ! overlap=$(set -o pipefail
      LC_ALL=C comm -12 <(printf '%s\n' "$ours") <(printf '%s\n' "$theirs") \
        | sed '/^$/d' | paste -sd ',' - | sed 's/,/, /g'); then
    echo "the changed files could not be compared"
    return 1
  fi
  if [[ -n "$overlap" ]]; then
    echo "the merged ${base} changes touch files this pass also changed: ${overlap}"
    return 1
  fi
  echo "${merges} merge(s) of ${base} landed during the pass, in files it did not touch"
  return 0
}
