#!/usr/bin/env bats
# #3012: dev-lead enabled auto-merge on stacked PRs whose base is an unprotected
# feature branch. GitHub had nothing to wait for and merged them at once, with no
# review (#3004, #3005, #3008 on 2026-12-27). Auto-merge is now enabled, restored
# or repaired only when the PR's base is the repository's default branch, and
# never when either name cannot be read.

bats_require_minimum_version 1.5.0

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
GATE_LIB="$SCRIPT_DIR/scripts/lib/pr-merge-gate.sh"
AM_LIB="$SCRIPT_DIR/scripts/lib/auto-merge.sh"
FIX_REVIEWS_SCRIPT="$SCRIPT_DIR/scripts/dev-lead-fix-reviews.sh"
REPAIR_SCRIPT="$SCRIPT_DIR/scripts/repair-pr-approvals.sh"

setup() {
  STUB_BIN_DIR="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN_DIR"
  export PATH="$STUB_BIN_DIR:$PATH"
  export GH_CALLS="$BATS_TEST_TMPDIR/gh-calls"
  : > "$GH_CALLS"
  export PR_NUMBER=77 REPO="owner/repo" DEV_LEAD_DRY_RUN=false
  # The live PR the gh stub reports. PR_READ_FAIL=1 fails the pulls/77 read;
  # AM_JSON is its .auto_merge; COMMENTS is the issue-comment bodies.
  export PR_BASE="main" REPO_DEFAULT="main" PR_READ_FAIL=0 AM_JSON=null
  export PR_STATE="open" HEAD_SHA_API="abc123" COMMENTS=""

  cat > "$STUB_BIN_DIR/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >> "${GH_CALLS:-/dev/null}"
pr_json() {
  printf '{"state":"%s","head":{"sha":"%s"},"base":{"ref":"%s","repo":{"default_branch":"%s"}},"auto_merge":%s}' \
    "$PR_STATE" "$HEAD_SHA_API" "$PR_BASE" "$REPO_DEFAULT" "$AM_JSON"
}
case "$*" in
  "api repos/owner/repo/pulls/77")
    [ "${PR_READ_FAIL:-0}" = "1" ] && { echo "gh: HTTP 502" >&2; exit 1; }
    pr_json ;;
  *"pr merge"*)            exit 0 ;;
  *"pr comment"*)          exit 0 ;;
  *"issues/77/comments"*)  printf '%s' "$COMMENTS" ;;
  *"--jq .state"*)         printf '%s' "$PR_STATE" ;;
  *"--jq .head.sha"*)      printf '%s' "$HEAD_SHA_API" ;;
  *"--jq .auto_merge // empty"*)
    [ "$AM_JSON" = null ] || printf '%s' "$AM_JSON" ;;
  *)                       echo "{}" ;;
esac
EOF
  chmod +x "$STUB_BIN_DIR/gh"
}

load_try_enable() {
  source "$AM_LIB"
  eval "$(sed -n '/^try_enable_auto_merge()/,/^}/p' "$FIX_REVIEWS_SCRIPT")"
}

pr_json() {
  printf '{"base":{"ref":"%s","repo":{"default_branch":"%s"}}}' "$1" "$2"
}

# ── auto_merge_base_gate (pure) ───────────────────────────────────────────────

@test "auto_merge_base_gate: allows a PR into the default branch" {
  source "$GATE_LIB"
  run auto_merge_base_gate "$(pr_json main main)" 77
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "auto_merge_base_gate: refuses a stacked PR and names its base (#3012)" {
  source "$GATE_LIB"
  run auto_merge_base_gate "$(pr_json fix/issue-2830-redact-posts main)" 3005
  [ "$status" -eq 1 ]
  [[ "$output" == "::notice::PR #3005: base \`fix/issue-2830-redact-posts\` is not the default branch \`main\`"* ]]
  [[ "$output" == *"#3012"* ]]
}

@test "auto_merge_base_gate: the default branch is read, not assumed to be main" {
  source "$GATE_LIB"
  run auto_merge_base_gate "$(pr_json trunk trunk)" 77
  [ "$status" -eq 0 ]
  run auto_merge_base_gate "$(pr_json main trunk)" 77
  [ "$status" -eq 1 ]
}

@test "auto_merge_base_gate: an empty name or bad JSON fails closed" {
  source "$GATE_LIB"
  run auto_merge_base_gate "$(pr_json '' '')" 77
  [ "$status" -eq 2 ]
  [[ "$output" == "::warning::"* ]]
  run auto_merge_base_gate "$(pr_json feat/x '')" 77
  [ "$status" -eq 2 ]
  run auto_merge_base_gate "not json" 77
  [ "$status" -eq 2 ]
  run auto_merge_base_gate "" 77
  [ "$status" -eq 2 ]
}

# ── try_enable_auto_merge (dev-lead-fix-reviews.sh) ───────────────────────────

@test "try_enable_auto_merge: a PR whose base is not the default branch gets no gh pr merge call and says why (#3012)" {
  load_try_enable
  PR_BASE="fix/issue-2830-redact-posts"
  run try_enable_auto_merge
  [ "$status" -eq 0 ]
  [[ "$output" == *"is not the default branch"* ]]
  run ! grep -q 'pr merge' "$GH_CALLS"
}

@test "try_enable_auto_merge: strict mode refuses a non-default base as a notice, not a failure (#3012)" {
  load_try_enable
  PR_BASE="feat/stack"
  run try_enable_auto_merge true
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::"*"is not the default branch"* ]]
  run ! grep -q 'pr merge' "$GH_CALLS"
}

@test "try_enable_auto_merge: enables auto-merge on a PR into the default branch, from one PR read" {
  load_try_enable
  run try_enable_auto_merge
  [ "$status" -eq 0 ]
  grep -q -- 'pr merge 77 --repo owner/repo --auto --squash' "$GH_CALLS"
  [ "$(grep -c '^gh api repos/owner/repo/pulls/77' "$GH_CALLS")" -eq 1 ]
}

@test "try_enable_auto_merge: keeps the subject and body (T4) and the head pin" {
  load_try_enable
  _AM_COMMIT_TITLE="feat: x (#77)" _AM_COMMIT_MESSAGE="body text" HEAD_SHA=""
  # The pin comes from `git rev-parse HEAD`, not from the PR JSON.
  printf '%s\n' '#!/usr/bin/env bash' \
    '[ "$*" = "rev-parse HEAD" ] && { echo 1111111111111111111111111111111111111111; exit 0; }' \
    'exit 1' > "$STUB_BIN_DIR/git"
  chmod +x "$STUB_BIN_DIR/git"
  run try_enable_auto_merge
  [ "$status" -eq 0 ]
  grep -q -- '--subject feat: x (#77) --body body text' "$GH_CALLS"
  grep -q -- '--match-head-commit 1111111111111111111111111111111111111111$' "$GH_CALLS"
}

@test "try_enable_auto_merge: already enabled is a no-op" {
  load_try_enable
  AM_JSON='{"merge_method":"squash"}'
  run try_enable_auto_merge
  [ "$status" -eq 0 ]
  [[ "$output" == *"already enabled"* ]]
  run ! grep -q 'pr merge' "$GH_CALLS"
}

@test "try_enable_auto_merge: an unreadable PR is not armed; strict mode fails" {
  load_try_enable
  PR_READ_FAIL=1
  run try_enable_auto_merge
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::"* ]]
  run ! grep -q 'pr merge' "$GH_CALLS"
  run try_enable_auto_merge true
  [ "$status" -ne 0 ]
  run ! grep -q 'pr merge' "$GH_CALLS"
}

# ── restore_auto_merge (auto-merge.sh) ────────────────────────────────────────

@test "restore_auto_merge: re-arms a held PR into the default branch" {
  source "$AM_LIB"
  _AM_NEEDS_RESTORE=1
  run restore_auto_merge
  [ "$status" -eq 0 ]
  grep -q -- 'pr merge 77 --repo owner/repo --auto --squash' "$GH_CALLS"
}

@test "restore_auto_merge: does not re-arm a PR whose base is not the default branch, and says so once on the PR (#3012)" {
  source "$AM_LIB"
  _AM_NEEDS_RESTORE=1
  PR_BASE="feat/stack"
  run restore_auto_merge
  [ "$status" -eq 0 ]
  run ! grep -q -- 'pr merge .*--auto' "$GH_CALLS"
  grep -q -- 'pr comment 77 --repo owner/repo --body' "$GH_CALLS"
  grep -qF -- 'auto-merge-not-restored' "$GH_CALLS"
}

@test "restore_auto_merge: no second comment when the marker is already on the PR" {
  source "$AM_LIB"
  _AM_NEEDS_RESTORE=1
  PR_BASE="feat/stack"
  COMMENTS='<!-- dev-lead auto-merge-not-restored -->'
  run restore_auto_merge
  [ "$status" -eq 0 ]
  run ! grep -q 'pr comment' "$GH_CALLS"
}

@test "restore_auto_merge: an unreadable base is not re-armed and posts nothing (fail closed)" {
  source "$AM_LIB"
  _AM_NEEDS_RESTORE=1
  PR_READ_FAIL=1
  run restore_auto_merge
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::"* ]]
  run ! grep -q -- 'pr merge .*--auto' "$GH_CALLS"
  run ! grep -q 'pr comment' "$GH_CALLS"
}

@test "restore_auto_merge: two failed PR reads under errexit still warn and let the rest of the EXIT trap run" {
  # The real callers run it from an EXIT trap under set -euo pipefail.
  export AM_READ_RETRY_DELAY_SEC=0 PR_READ_FAIL=1
  run bash -c 'set -euo pipefail; source "$1"; _AM_NEEDS_RESTORE=1
    trap '"'"'restore_auto_merge; echo trap-continued'"'"' EXIT; exit 0' _ "$AM_LIB"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::"* ]]
  [[ "$output" == *"trap-continued"* ]]
  run ! grep -q -- 'pr merge .*--auto' "$GH_CALLS"
}

# ── repair-pr-approvals.sh ────────────────────────────────────────────────────

@test "repair-pr-approvals: gates its auto-merge enable on the default-branch check" {
  # Anchored on the condition itself, not on a comment mentioning the gate.
  gate_line=$(grep -n '! auto_merge_base_gate "\$pr_json" "\$pr_num"' "$REPAIR_SCRIPT" | head -1 | cut -d: -f1)
  merge_line=$(grep -n 'gh pr merge "\$pr_url" --auto' "$REPAIR_SCRIPT" | head -1 | cut -d: -f1)
  [ -n "$gate_line" ]
  [ -n "$merge_line" ]
  [ "$gate_line" -lt "$merge_line" ]
  # The enable sits in the gate's else branch, behind the merge-queue gate, so a
  # refused base never reaches it.
  run sed -n "${gate_line},${merge_line}p" "$REPAIR_SCRIPT"
  [[ "$output" == *'else'*'mq_auto_merge_gate "$repo" "$pr_num" "$head_sha" || mq_rc=$?'*'if [[ "$mq_rc" -ne 0 ]]; then'*'else'* ]]
}

@test "restore_auto_merge: retries one failed PR read before giving up" {
  source "$AM_LIB"
  _AM_NEEDS_RESTORE=1
  export AM_READ_RETRY_DELAY_SEC=0
  # The first bare PR read fails, the second succeeds.
  mv "$STUB_BIN_DIR/gh" "$STUB_BIN_DIR/gh-real"
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [ "$*" = "api repos/owner/repo/pulls/77" ] && [ ! -f "$ONCE" ]; then' \
    '  : > "$ONCE"; echo "gh $*" >> "$GH_CALLS"; exit 1' \
    'fi' \
    'exec "$(dirname "$0")/gh-real" "$@"' > "$STUB_BIN_DIR/gh"
  chmod +x "$STUB_BIN_DIR/gh"
  export ONCE="$BATS_TEST_TMPDIR/read-once"
  run restore_auto_merge
  [ "$status" -eq 0 ]
  [ -f "$ONCE" ]
  grep -q -- 'pr merge 77 --repo owner/repo --auto --squash' "$GH_CALLS"
}

@test "restore_auto_merge: a crafted base name cannot leave the code span or mention anyone" {
  source "$AM_LIB"
  _AM_NEEDS_RESTORE=1
  PR_BASE='x`@someone<b>'
  run restore_auto_merge
  [ "$status" -eq 0 ]
  run ! grep -qF -- '@someone' "$GH_CALLS"
  grep -qF -- 'x??someone?b?' "$GH_CALLS"
}
