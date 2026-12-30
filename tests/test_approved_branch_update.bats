#!/usr/bin/env bats
# After approving a BEHIND PR, post-pr-review.sh asks GitHub to update its branch.
# Under a merge queue that update is not needed (the queue tests the PR on the
# latest base) and it dismisses the approval just posted (dismiss_stale_reviews_on_push
# and require_last_push_approval are true). So it is skipped when the base has a
# merge_queue rule or its rules cannot be read (merge-queue ruling, 2026-12-27).

bats_require_minimum_version 1.5.0

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
LIB="$REPO_ROOT/scripts/lib/approved-branch-update.sh"
POST_SCRIPT="$REPO_ROOT/scripts/post-pr-review.sh"

setup() {
  STUB_BIN_DIR="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN_DIR"
  export PATH="$STUB_BIN_DIR:$PATH"
  export GH_CALLS="$BATS_TEST_TMPDIR/gh-calls"
  : > "$GH_CALLS"
  export PR_URL="https://github.com/owner/repo/pull/42" SHA="abc123"
  export PR_UPDATE_RETRY_DELAY_SEC=0 PR_UPDATE_POLL_DELAY_SEC=0
  # The live PR and its base's rules, as the gh stub reports them.
  #   MERGE_STATE   — mergeStateStatus before the update (after it: CLEAN)
  #   PR_BASE       — baseRefName
  #   RULES         — the rules/branches/<base> response; RULES_RC its exit code
  #   UPDATE_RC     — exit code of PUT update-branch
  export MERGE_STATE="BEHIND" PR_BASE="main" RULES='[]' RULES_RC=0 UPDATE_RC=0
  export UPDATE_RCS="" UPDATE_BODY="" RULES_FAIL_ONCE=0
  cat > "$STUB_BIN_DIR/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >> "${GH_CALLS:-/dev/null}"
case "$*" in
  "pr view "*"--json mergeStateStatus,baseRefName"*)
    printf '{"mergeStateStatus":"%s","baseRefName":"%s"}' "$MERGE_STATE" "$PR_BASE" ;;
  "pr view "*"--json mergeStateStatus --jq"*)
    # STAY_BEHIND=1: an accepted update never lands within the polls.
    if [ "${STAY_BEHIND:-0}" != 1 ] && grep -q 'update-branch' "$GH_CALLS"; then echo CLEAN; else echo "$MERGE_STATE"; fi ;;
  *"rules/branches/"*)
    # RULES_FAIL_ONCE=1: only the first rules read fails.
    if [ "${RULES_FAIL_ONCE:-0}" = 1 ] && [ "$(grep -c 'rules/branches' "$GH_CALLS")" -eq 1 ]; then
      echo "gh: HTTP 502" >&2; exit 1
    fi
    [ "${RULES_RC:-0}" = "0" ] || { echo "gh: HTTP 502" >&2; exit "$RULES_RC"; }
    printf '%s' "$RULES" ;;
  *"-X PUT"*"update-branch"*)
    # UPDATE_RCS: space-separated exit codes for successive PUTs (last repeats);
    # UPDATE_BODY: what a failed PUT prints.
    n=$(grep -c 'update-branch' "$GH_CALLS")
    read -r -a rcs <<< "${UPDATE_RCS:-${UPDATE_RC:-0}}"
    [ "$n" -gt "${#rcs[@]}" ] && n=${#rcs[@]}
    rc=${rcs[$((n - 1))]}
    [ "$rc" = 0 ] || printf '%s' "${UPDATE_BODY:-}"
    exit "$rc" ;;
  *) echo "{}" ;;
esac
EOF
  chmod +x "$STUB_BIN_DIR/gh"
}

# ── base_has_merge_queue ──────────────────────────────────────────────────────

@test "base_has_merge_queue: 0 with a merge_queue rule, 1 without, 2 when unreadable" {
  source "$LIB"
  RULES='[{"type":"pull_request"},{"type":"merge_queue","parameters":{"merge_method":"SQUASH"}}]'
  run base_has_merge_queue owner/repo main
  [ "$status" -eq 0 ]
  RULES='[{"type":"pull_request"},{"type":"required_status_checks"}]'
  run base_has_merge_queue owner/repo main
  [ "$status" -eq 1 ]
  RULES_RC=1
  run base_has_merge_queue owner/repo main
  [ "$status" -eq 2 ]
}

@test "base_has_merge_queue: a non-array or garbled response is unreadable, not 'no queue'" {
  source "$LIB"
  RULES='{"message":"Not Found"}'
  run base_has_merge_queue owner/repo main
  [ "$status" -eq 2 ]
  RULES='not json'
  run base_has_merge_queue owner/repo main
  [ "$status" -eq 2 ]
  # A null or false body is not a rules list either.
  RULES='null'
  run base_has_merge_queue owner/repo main
  [ "$status" -eq 2 ]
  RULES='false'
  run base_has_merge_queue owner/repo main
  [ "$status" -eq 2 ]
  # A null page among array pages is not dropped as if it were an empty page.
  RULES='null[{"type":"pull_request"}]'
  run base_has_merge_queue owner/repo main
  [ "$status" -eq 2 ]
  run base_has_merge_queue owner/repo ""
  [ "$status" -eq 2 ]
}

@test "base_has_merge_queue: an empty 200 body reads as no rules (no queue)" {
  source "$LIB"
  RULES=''
  run base_has_merge_queue owner/repo main
  [ "$status" -eq 1 ]
}

@test "base_has_merge_queue: reads every page (a merge_queue rule on page two counts)" {
  source "$LIB"
  RULES='[{"type":"pull_request"}][{"type":"merge_queue"}]'
  run base_has_merge_queue owner/repo main
  [ "$status" -eq 0 ]
  grep -q -- '--paginate repos/owner/repo/rules/branches/main' "$GH_CALLS"
}

# ── update_behind_branch_after_approval ───────────────────────────────────────

@test "a BEHIND PR whose base has a merge queue is not updated" {
  source "$LIB"
  RULES='[{"type":"merge_queue"}]'
  run update_behind_branch_after_approval "$PR_URL" "$SHA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"has a merge queue"* ]]
  run ! grep -q 'update-branch' "$GH_CALLS"
}

@test "a BEHIND PR whose base rules cannot be read is not updated, and the run warns" {
  source "$LIB"
  RULES_RC=1
  run update_behind_branch_after_approval "$PR_URL" "$SHA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::"*"could not be read"* ]]
  run ! grep -q 'update-branch' "$GH_CALLS"
}

@test "a BEHIND PR whose base has no merge queue is updated, pinned to the reviewed head" {
  source "$LIB"
  run update_behind_branch_after_approval "$PR_URL" "$SHA"
  [ "$status" -eq 0 ]
  grep -q -- '-X PUT repos/owner/repo/pulls/42/update-branch -f expected_head_sha=abc123' "$GH_CALLS"
  [[ "$output" != *"still BEHIND"* ]]
}

@test "a PR that is not BEHIND reads no rules and is not updated" {
  source "$LIB"
  MERGE_STATE="CLEAN"
  run update_behind_branch_after_approval "$PR_URL" "$SHA"
  [ "$status" -eq 0 ]
  run ! grep -qE 'rules/branches|update-branch' "$GH_CALLS"
}

@test "an accepted update that is still BEHIND after every poll warns and never fails the run" {
  source "$LIB"
  export STAY_BEHIND=1
  run update_behind_branch_after_approval "$PR_URL" "$SHA"
  [ "$status" -eq 0 ]
  [ "$(grep -c -- '--json mergeStateStatus --jq' "$GH_CALLS")" -eq 6 ]
  [[ "$output" == *"::warning::still BEHIND"* ]]
}

@test "a failed update never fails the run" {
  source "$LIB"
  UPDATE_RC=1
  run update_behind_branch_after_approval "$PR_URL" "$SHA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"still BEHIND"* ]]
  [ "$(grep -c 'update-branch' "$GH_CALLS")" -eq 3 ]
}

@test "the rules are read for the PR's own base branch" {
  source "$LIB"
  PR_BASE="release/v2"
  run update_behind_branch_after_approval "$PR_URL" "$SHA"
  [ "$status" -eq 0 ]
  grep -q -- 'rules/branches/release/v2' "$GH_CALLS"
}

@test "reserved characters in the base branch are percent-encoded, slashes kept" {
  source "$LIB"
  run base_has_merge_queue owner/repo 'release#v2'
  [ "$status" -eq 1 ]
  grep -q -- 'rules/branches/release%23v2?' "$GH_CALLS"
  run ! grep -q 'rules/branches/release#' "$GH_CALLS"
}

@test "a client error (4xx) on the update stops after one attempt" {
  source "$LIB"
  UPDATE_RC=1 UPDATE_BODY='{"message":"merge conflict","status":"422"}'
  run update_behind_branch_after_approval "$PR_URL" "$SHA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"rejected (client error)"* ]]
  [ "$(grep -c 'update-branch' "$GH_CALLS")" -eq 1 ]
}

@test "a server error on the update is retried, and a later success is used" {
  source "$LIB"
  UPDATE_RCS="1 0"
  run update_behind_branch_after_approval "$PR_URL" "$SHA"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'update-branch' "$GH_CALLS")" -eq 2 ]
  [[ "$output" != *"still BEHIND"* ]]
}

@test "one failed rules read is retried before the update is skipped" {
  source "$LIB"
  RULES_FAIL_ONCE=1
  run update_behind_branch_after_approval "$PR_URL" "$SHA"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'rules/branches' "$GH_CALLS")" -eq 2 ]
  grep -q 'update-branch' "$GH_CALLS"
}

@test "a caller under set -euo pipefail survives every outcome" {
  for rules in '[{"type":"merge_queue"}]' '[]' 'garbled'; do
    : > "$GH_CALLS"
    RULES="$rules" run bash -c 'set -euo pipefail; source "$1"; update_behind_branch_after_approval "$2" "$3"; echo survived' _ "$LIB" "$PR_URL" "$SHA"
    [ "$status" -eq 0 ]
    [[ "$output" == *"survived"* ]]
  done
}

# ── post-pr-review.sh wiring ──────────────────────────────────────────────────

@test "post-pr-review.sh updates a BEHIND branch only through the gated helper" {
  grep -q 'lib/approved-branch-update.sh' "$POST_SCRIPT"
  grep -q 'update_behind_branch_after_approval "\$PR_URL" "\$PR_HEAD_SHA"' "$POST_SCRIPT"
  run ! grep -q 'update-branch"' "$POST_SCRIPT"
}
