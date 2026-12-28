#!/usr/bin/env bats
# Prompt contract for #3101: a fix pass must not rewrite commits that are already
# on the PR branch. On combsmith/.github#1677 two passes rewrote history to drop
# `[skip ci]` from a pushed commit message. The push guard keeps commits dev-lead
# has no record of writing (#1607), so it rebased onto the originals and the
# rewrite was lost.

PROMPTS_DIR="$(cd "$BATS_TEST_DIRNAME"/../../.. && pwd)/prompts/dev-lead"

FIX_PROMPTS=(fix-bot-comment.md fix-reviews.md review-changes.md fix-ci.md)

# The rule is one bullet, so every part of it must be on the same line.
rule_line() {
  grep -F 'Never rewrite commits that are already on the PR branch' "$PROMPTS_DIR/$1"
}

@test "history rewrite: each PR-fix prompt forbids rewriting pushed commits (#3101)" {
  for p in "${FIX_PROMPTS[@]}"; do
    run rule_line "$p"
    [ "$status" -eq 0 ] || { echo "prompts/dev-lead/$p lacks the rule"; return 1; }
    [[ "$output" == *'git filter-branch'* ]] || { echo "$p does not name filter-branch"; return 1; }
  done
}

@test "history rewrite: each PR-fix prompt says to report a rewrite-only blocker, not claim it fixed (#3101)" {
  for p in "${FIX_PROMPTS[@]}"; do
    run rule_line "$p"
    [ "$status" -eq 0 ] || { echo "prompts/dev-lead/$p lacks the rule"; return 1; }
    [[ "$output" == *'needs a person'* ]] || { echo "$p does not hand the blocker to a person"; return 1; }
    [[ "$output" == *'do not claim it fixed'* ]] || { echo "$p does not forbid the fixed claim"; return 1; }
  done
}
