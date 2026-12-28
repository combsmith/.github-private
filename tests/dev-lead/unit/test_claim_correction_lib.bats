#!/usr/bin/env bats
# Unit tests for scripts/lib/claim-correction.sh (#2819) — the harness side of the
# claim-correction Stop hook: whether the hook is configured, the missing-heartbeat
# warning after the hop, and the per-run record (did the hook block, how many
# sessions and continuations, and the engine verdict that followed).
#
# Run: scripts/test-local.sh tests/dev-lead/unit/test_claim_correction_lib.bats

bats_require_minimum_version 1.5.0

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
LIB="$SCRIPT_DIR/scripts/lib/claim-correction.sh"

setup() {
  # shellcheck source=/dev/null
  source "$LIB"
  HB="$BATS_TEST_TMPDIR/heartbeat.jsonl"
  INV="$BATS_TEST_TMPDIR/invocations.tsv"
  export GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary.md"
  : > "$GITHUB_STEP_SUMMARY"
  unset CLAIM_CORRECTION_RECORD CLAIM_CORRECTION_OUTCOME_FILE
}

_hb() {  # _hb <session> <decision>
  jq -nc --arg s "$1" --arg d "$2" '{session_id:$s, decision:$d}' >> "$HB"
}

# ── cc_hook_configured ─────────────────────────────────────────────────────────

@test "cc_hook_configured: the repository's canary hooks file carries the hook" {
  cc_hook_configured "$SCRIPT_DIR/config/claude-hooks.json"
}

@test "cc_hook_configured: a hooks file without the Stop hook, or no file, is not configured" {
  echo '{"hooks":{}}' > "$BATS_TEST_TMPDIR/h.json"
  run cc_hook_configured "$BATS_TEST_TMPDIR/h.json"
  [ "$status" -eq 1 ]
  run cc_hook_configured ""
  [ "$status" -eq 1 ]
  run cc_hook_configured "$BATS_TEST_TMPDIR/absent.json"
  [ "$status" -eq 1 ]
}

# ── cc_claude_served ───────────────────────────────────────────────────────────

@test "cc_claude_served: only a claude 'served' line after the offset counts" {
  printf 'claude\tserved\n' > "$INV"
  run cc_claude_served "$INV" 1
  [ "$status" -eq 1 ]
  printf 'claude\tfailed\ngemini\tserved\n' >> "$INV"
  run cc_claude_served "$INV" 1
  [ "$status" -eq 1 ]
  printf 'claude\tserved\n' >> "$INV"
  cc_claude_served "$INV" 1
  run cc_claude_served "$BATS_TEST_TMPDIR/absent" 0
  [ "$status" -eq 1 ]
}

# ── cc_after_hop: AC3 missing-heartbeat warning, AC6 per-run record ────────────

@test "cc_after_hop: Claude served and no heartbeat → ::warning::, record says missing" {
  run --separate-stderr cc_after_hop "$HB" true
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"::warning::"*"heartbeat"* ]]
  cc_after_hop "$HB" true 2>/dev/null >/dev/null
  [[ "$CLAIM_CORRECTION_RECORD" == *"heartbeat=missing"* ]]
  [[ "$CLAIM_CORRECTION_RECORD" == *"blocked=false"* ]]
}

@test "cc_after_hop: an empty heartbeat file is missing too" {
  : > "$HB"
  run --separate-stderr cc_after_hop "$HB" true
  [[ "$stderr" == *"::warning::"* ]]
}

@test "cc_after_hop: Claude did not serve → no warning (the hook could not fire)" {
  run --separate-stderr cc_after_hop "$HB" false
  [ "$status" -eq 0 ]
  [[ "$stderr" != *"::warning::"* ]] || false
  cc_after_hop "$HB" false >/dev/null 2>&1
  [[ "$CLAIM_CORRECTION_RECORD" == *"claude=false"* ]]
}

@test "cc_after_hop: a heartbeat with one block → blocked=true, blocks and sessions counted" {
  _hb s1 block
  _hb s1 allow
  _hb s2 allow
  run --separate-stderr cc_after_hop "$HB" true
  [[ "$stderr" != *"::warning::"* ]] || false
  [[ "$output" == *"::notice::"*"blocked=true"* ]]
  cc_after_hop "$HB" true >/dev/null 2>&1
  [[ "$CLAIM_CORRECTION_RECORD" == *"heartbeat=present"* ]]
  [[ "$CLAIM_CORRECTION_RECORD" == *"sessions=2"* ]]
  [[ "$CLAIM_CORRECTION_RECORD" == *"blocks=1"* ]]
  [[ "$CLAIM_CORRECTION_RECORD" == *"blocked=true"* ]]
}

@test "cc_after_hop: a heartbeat with no block → blocked=false" {
  _hb s1 allow
  cc_after_hop "$HB" true >/dev/null 2>&1
  [[ "$CLAIM_CORRECTION_RECORD" == *"blocked=false"* ]]
  [[ "$CLAIM_CORRECTION_RECORD" == *"blocks=0"* ]]
  [[ "$CLAIM_CORRECTION_RECORD" == *"sessions=1"* ]]
}

# ── cc_record_verdict: the record joined to the engine gate's verdict ──────────

@test "cc_record_verdict: emits the record with the verdict, for fix-reviews only" {
  CLAIM_CORRECTION_RECORD="hook=on claude=true heartbeat=present sessions=1 blocks=1 blocked=true"
  PR_NUMBER=42
  run cc_record_verdict fix-reviews applied
  [[ "$output" == *"::notice::"*"blocked=true"*"verdict=applied"* ]]
  grep -q "verdict=applied" "$GITHUB_STEP_SUMMARY"
  : > "$GITHUB_STEP_SUMMARY"
  run cc_record_verdict review-changes applied
  [ -z "$output" ]
  [ ! -s "$GITHUB_STEP_SUMMARY" ]
}

@test "cc_record_verdict: no record (hook off) → silent" {
  run cc_record_verdict fix-reviews applied
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -s "$GITHUB_STEP_SUMMARY" ]
}

# ── cc_note_verdict / cc_note_exit: the outcome record's sidecar (#3114) ────────

_note_env() {
  export CLAIM_CORRECTION_OUTCOME_FILE="$BATS_TEST_TMPDIR/outcome"
  CLAIM_CORRECTION_RECORD="hook=on claude=true heartbeat=present sessions=2 blocks=1 blocked=true"
}

@test "cc_record_verdict: writes the block count and the terminal status (#3114)" {
  _note_env
  cc_record_verdict review-changes applied
  [ ! -e "$CLAIM_CORRECTION_OUTCOME_FILE" ]
  cc_record_verdict fix-reviews partial >/dev/null
  [ "$(cat "$CLAIM_CORRECTION_OUTCOME_FILE")" = "$(printf 'cc_blocks=1\ncc_verdict=partial')" ]
}

@test "cc_note_verdict: hook off or no heartbeat → the status, and an unknown block count (#3114)" {
  _note_env
  CLAIM_CORRECTION_RECORD=""
  cc_record_verdict fix-reviews applied
  [ "$(cat "$CLAIM_CORRECTION_OUTCOME_FILE")" = "$(printf 'cc_blocks=\ncc_verdict=applied')" ]
  _CC_NOTED=""
  CLAIM_CORRECTION_RECORD="hook=on claude=true heartbeat=missing sessions=0 blocks=0 blocked=false"
  cc_note_verdict fix-reviews applied
  [ "$(cat "$CLAIM_CORRECTION_OUTCOME_FILE")" = "$(printf 'cc_blocks=\ncc_verdict=applied')" ]
}

@test "cc_note_verdict: the first status wins, over a later one and over a pre-written file (#3114)" {
  _note_env
  printf 'cc_blocks=0\ncc_verdict=applied\n' > "$CLAIM_CORRECTION_OUTCOME_FILE"
  cc_note_verdict fix-reviews not-applied
  cc_note_verdict fix-reviews blocked
  cc_note_exit fix-reviews 1
  [ "$(cat "$CLAIM_CORRECTION_OUTCOME_FILE")" = "$(printf 'cc_blocks=1\ncc_verdict=not-applied')" ]
}

@test "cc_note_exit: a failed pass is failed; exit 0 and 2 leave no verdict (#3114)" {
  local rc want
  for rc in 0 1 2 124; do
    _note_env
    _CC_NOTED=""
    case "$rc" in 0|2) want="" ;; *) want="failed" ;; esac
    cc_note_exit fix-reviews "$rc"
    [ "$(cat "$CLAIM_CORRECTION_OUTCOME_FILE")" = "$(printf 'cc_blocks=1\ncc_verdict=%s' "$want")" ]
  done
}

@test "cc_note_verdict: an unset or unwritable file is silent and never fails (#3114)" {
  unset CLAIM_CORRECTION_OUTCOME_FILE
  run cc_note_verdict fix-reviews applied
  [ "$status" -eq 0 ] && [ -z "$output" ]
  export CLAIM_CORRECTION_OUTCOME_FILE="$BATS_TEST_TMPDIR/no-such-dir/outcome"
  run cc_note_verdict fix-reviews applied
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "dev-lead-fix-reviews.sh: the exit trap, the guard refusals and the blocked markers note a status (#3114)" {
  local src="$SCRIPT_DIR/scripts/dev-lead-fix-reviews.sh"
  grep -q "trap 'rc=\$?; cc_note_exit \"\$INTENT_TYPE\" \"\$rc\"; restore_auto_merge;" "$src"
  [ "$(grep -c 'cc_note_verdict "fix-reviews" "failed"' "$src")" -eq 2 ]
  # each place that posts a status=blocked marker for fix-reviews notes it first
  grep -B1 'post_reviews_rate_limited "fix-reviews" "blocked"' "$src" | grep -q 'cc_note_verdict "fix-reviews" "blocked"'
  grep -B1 'post_reviews_rate_limited "$intent" "resolve-failed"' "$src" | grep -q 'cc_note_verdict "$intent" "blocked"'
}

# ── build_and_run wiring in dev-lead-fix-reviews.sh ────────────────────────────
#
# build_and_run is extracted from the script and run against a stubbed writer.
# The stub stands in for one Claude hop: it records "claude served" in the engine
# invocation log and, unless told not to, runs the hooks file's Stop command the
# way Claude Code would, with a fix claim and no change in a throwaway repo.

FIX_REVIEWS_SCRIPT="$SCRIPT_DIR/scripts/dev-lead-fix-reviews.sh"

_setup_build_and_run() {
  export DEV_LEAD_SIDECAR_DIR="$BATS_TEST_TMPDIR"
  DEV_LEAD_DRY_RUN=false
  PASS_REPLY_RECORD=""
  PROMPTS_DIR="$BATS_TEST_TMPDIR/prompts"
  mkdir -p "$PROMPTS_DIR"
  printf 'prompt\n' > "$PROMPTS_DIR/fix-reviews.md"
  printf 'prompt\n' > "$PROMPTS_DIR/fix-bot-comment.md"
  unset ENGINE_INVOCATION_LOG_FILE

  REPO_DIR="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$REPO_DIR"
  (
    cd "$REPO_DIR" && export GIT_CONFIG_GLOBAL=/dev/null &&
      git init -q . && printf 'a\n' > f.sh && git add -A &&
      git -c user.name=t -c user.email=t@invalid -c commit.gpgsign=false commit -q -m base
  )
  RESOLUTION_BASE_SHA="$(git -C "$REPO_DIR" rev-parse HEAD)"
  ENV_SEEN="$BATS_TEST_TMPDIR/env_seen"
  export REPO_DIR ENV_SEEN

  _claude_hooks_settings_file() { printf '%s\n' "$SCRIPT_DIR/config/claude-hooks.json"; }
  run_writer_with_fallback() {
    printf '%s\n' "${CLAIM_CORRECTION_HOOK_SCRIPT:-<unset>}" > "$ENV_SEEN"
    [[ -n "${ENGINE_INVOCATION_LOG_FILE:-}" ]] && printf 'claude\tserved\n' >> "$ENGINE_INVOCATION_LOG_FILE"
    if [[ "${STUB_RUN_HOOK:-true}" = "true" ]]; then
      local cmd
      cmd="$(jq -r '.hooks.Stop[0].hooks[0].command' "$SCRIPT_DIR/config/claude-hooks.json")"
      jq -nc --arg cwd "$REPO_DIR" \
        '{session_id:"s1", stop_hook_active:false, cwd:$cwd, last_assistant_message:"Fixed in f.sh"}' \
        | sh -c "$cmd" > "$BATS_TEST_TMPDIR/hook_out"
    fi
    return 0
  }

  sed -n '/^build_and_run() {/,/^}/p' "$FIX_REVIEWS_SCRIPT" > "$BATS_TEST_TMPDIR/build_and_run.sh" || return 1
  source "$BATS_TEST_TMPDIR/build_and_run.sh"
}

@test "build_and_run fix-reviews: the hook runs, blocks once, and the run records blocked=true" {
  _setup_build_and_run
  run --separate-stderr build_and_run fix-reviews
  [ "$status" -eq 0 ]
  [ "$(cat "$ENV_SEEN")" = "$CC_HOOK_SCRIPT" ]
  [ "$(jq -r .decision "$BATS_TEST_TMPDIR/hook_out")" = "block" ]
  [[ "$output" == *"::notice::claim-correction"*"claude=true"*"heartbeat=present"*"blocked=true"* ]]
  [[ "$stderr" != *"wrote no heartbeat"* ]] || false
  # The record survives the call, for the terminal status to be logged with it.
  build_and_run fix-reviews >/dev/null 2>&1
  [[ "$CLAIM_CORRECTION_RECORD" == *"blocked=true"* ]]
}

@test "build_and_run fix-reviews: Claude served but the hook wrote nothing → ::warning::" {
  _setup_build_and_run
  export STUB_RUN_HOOK=false
  run --separate-stderr build_and_run fix-reviews
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"::warning::claim-correction Stop hook was configured but wrote no heartbeat"* ]]
  [[ "$output" == *"heartbeat=missing"* ]]
}

@test "build_and_run: another template gets no hook env and no record" {
  _setup_build_and_run
  run --separate-stderr build_and_run fix-bot-comment
  [ "$status" -eq 0 ]
  [ "$(cat "$ENV_SEEN")" = "<unset>" ]
  [ ! -s "$BATS_TEST_TMPDIR/hook_out" ]
  [[ "$output" != *"claim-correction"* ]] || false
}

@test "build_and_run fix-reviews: a hooks file without the hook → no hook env, no warning" {
  _setup_build_and_run
  _claude_hooks_settings_file() { :; }
  run --separate-stderr build_and_run fix-reviews
  [ "$status" -eq 0 ]
  [ "$(cat "$ENV_SEEN")" = "<unset>" ]
  [[ "$stderr" != *"claim-correction"* ]] || false
}
