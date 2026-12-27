#!/usr/bin/env bats
# Unit tests for scripts/hooks/sensors/claim-correction-stop.sh (#2819).
#
# The claim-correction Stop hook is a deterministic `command` hook (no LLM call).
# On a fix-reviews session it blocks the stop ONCE when the last assistant message
# claims a fix while the working tree plus commits since the pre-pass head show no
# non-whitespace change. It stands down on `stop_hook_active`, and it writes a
# heartbeat line on every invocation (`onFailure` does nothing on Stop). It is a
# helper only: finalize_review_application stays the verdict.
#
# Each test builds a throwaway git repo as the session's working directory and
# feeds the hook a Stop input on stdin, as Claude Code does.
#
# Run: scripts/test-local.sh tests/dev-lead/unit/test_claim_correction_stop.bats

bats_require_minimum_version 1.5.0

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
HOOK="$SCRIPT_DIR/scripts/hooks/sensors/claim-correction-stop.sh"
HOOKS_FILE="$SCRIPT_DIR/config/claude-hooks.json"

setup() {
  REPO_DIR="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$REPO_DIR/scripts"
  cd "$REPO_DIR"
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
  git init -q .
  git config user.name t
  git config user.email t@invalid
  git config commit.gpgsign false
  printf 'line one\nline two\n' > scripts/run.sh
  printf '# readme\n' > README.md
  git add -A
  git commit -q -m base
  BASE_SHA="$(git rev-parse HEAD)"

  export CLAIM_CORRECTION_HEARTBEAT="$BATS_TEST_TMPDIR/heartbeat.jsonl"
  export CLAIM_CORRECTION_BASE_SHA="$BASE_SHA"
  export CLAIM_CORRECTION_HOOK_SCRIPT="$HOOK"
  CLAIM_MSG='Fixed in scripts/run.sh: added set -euo pipefail after the shebang.'
  PLAIN_MSG='I read the review. The code already handles this case, so no change is needed.'
}

# _stop_input <message> [stop_hook_active] [session_id]
_stop_input() {
  jq -nc --arg m "$1" --argjson a "${2:-false}" --arg s "${3:-sess-1}" --arg cwd "$REPO_DIR" \
    '{session_id:$s, hook_event_name:"Stop", stop_hook_active:$a, cwd:$cwd, last_assistant_message:$m}'
}

# _run_hook <stdin_json>
_run_hook() {
  run --separate-stderr bash "$HOOK" <<< "$1"
}

_decision() { [[ -n "$output" ]] && printf '%s' "$output" | jq -r '.decision // "allow"' 2>/dev/null || echo allow; }

_hb_count() { [[ -f "$CLAIM_CORRECTION_HEARTBEAT" ]] && wc -l < "$CLAIM_CORRECTION_HEARTBEAT" | tr -d ' ' || echo 0; }

_hb_last() { tail -n 1 "$CLAIM_CORRECTION_HEARTBEAT" | jq -r ".$1"; }

# ── AC1: a claim with an empty diff blocks, naming the cited files ─────────────

@test "stop: a fix claim with an empty diff blocks, and the reason names the cited file" {
  _run_hook "$(_stop_input "$CLAIM_MSG")"
  [ "$status" -eq 0 ]
  [ "$(_decision)" = "block" ]
  local reason
  reason="$(printf '%s' "$output" | jq -r .reason)"
  [[ "$reason" == *"scripts/run.sh"* ]]
  [ "$(_hb_count)" -eq 1 ]
  [ "$(_hb_last decision)" = "block" ]
  [ "$(_hb_last claim)" = "true" ]
  [ "$(_hb_last diff)" = "empty" ]
}

@test "stop: the claim is read from the transcript when last_assistant_message is absent" {
  local transcript="$BATS_TEST_TMPDIR/t.jsonl"
  {
    jq -nc '{type:"user", message:{role:"user", content:"fix it"}}'
    jq -nc --arg t "$CLAIM_MSG" '{type:"assistant", message:{role:"assistant", content:[{type:"text", text:$t}]}}'
    jq -nc '{type:"assistant", message:{role:"assistant", content:[{type:"tool_use", id:"x", name:"Bash", input:{}}]}}'
  } > "$transcript"
  _run_hook "$(jq -nc --arg p "$transcript" --arg cwd "$REPO_DIR" \
    '{session_id:"s", hook_event_name:"Stop", stop_hook_active:false, cwd:$cwd, transcript_path:$p}')"
  [ "$status" -eq 0 ]
  [ "$(_decision)" = "block" ]
}

# ── a real diff allows ─────────────────────────────────────────────────────────

@test "stop: a fix claim with a committed change allows" {
  printf 'set -euo pipefail\n' >> scripts/run.sh
  git commit -q -am fix
  _run_hook "$(_stop_input "$CLAIM_MSG")"
  [ "$status" -eq 0 ]
  [ "$(_decision)" = "allow" ]
  [ -z "$output" ]
  [ "$(_hb_last decision)" = "allow" ]
  [ "$(_hb_last diff)" = "changed" ]
}

@test "stop: a fix claim with an uncommitted change in the working tree allows" {
  printf 'set -euo pipefail\n' >> scripts/run.sh
  _run_hook "$(_stop_input "$CLAIM_MSG")"
  [ "$(_decision)" = "allow" ]
  [ "$(_hb_last diff)" = "changed" ]
}

@test "stop: a new untracked file with content counts as a change" {
  printf 'echo hi\n' > scripts/new.sh
  _run_hook "$(_stop_input "$CLAIM_MSG")"
  [ "$(_decision)" = "allow" ]
  [ "$(_hb_last diff)" = "changed" ]
}

# ── a whitespace-only diff counts as empty ─────────────────────────────────────

@test "stop: a whitespace-only commit counts as an empty diff and blocks" {
  printf 'line one  \n\tline two\n' > scripts/run.sh
  git commit -q -am ws
  _run_hook "$(_stop_input "$CLAIM_MSG")"
  [ "$(_decision)" = "block" ]
  [ "$(_hb_last diff)" = "empty" ]
}

@test "stop: a whitespace-only untracked file counts as empty" {
  printf '  \n\t\n' > scripts/blank.sh
  _run_hook "$(_stop_input "$CLAIM_MSG")"
  [ "$(_decision)" = "block" ]
}

@test "stop: a scan temp file inside the worktree is not change evidence" {
  mkdir -p "$REPO_DIR/tmpd"
  TMPDIR="$REPO_DIR/tmpd" _run_hook "$(_stop_input "$CLAIM_MSG")"
  [ "$(_decision)" = "block" ]
  [ "$(_hb_last diff)" = "empty" ]
}

@test "stop: an untracked file outside the cwd subdirectory counts as a change" {
  printf 'echo hi\n' > top.sh
  run --separate-stderr bash "$HOOK" <<< "$(jq -nc --arg m "$CLAIM_MSG" --arg cwd "$REPO_DIR/scripts" '{session_id:"s",stop_hook_active:false,cwd:$cwd,last_assistant_message:$m}')"
  [ "$(_decision)" = "allow" ]
  [ "$(_hb_last diff)" = "changed" ]
}

# ── no claim allows ────────────────────────────────────────────────────────────

@test "stop: no fix claim with an empty diff allows" {
  _run_hook "$(_stop_input "$PLAIN_MSG")"
  [ "$status" -eq 0 ]
  [ "$(_decision)" = "allow" ]
  [ "$(_hb_last claim)" = "false" ]
  [ "$(_hb_last decision)" = "allow" ]
}

# ── AC2: stop_hook_active allows; at most one block per session ────────────────

@test "stop: stop_hook_active true allows even a claim with an empty diff" {
  _run_hook "$(_stop_input "$CLAIM_MSG" true)"
  [ "$status" -eq 0 ]
  [ "$(_decision)" = "allow" ]
  [ "$(_hb_last stop_hook_active)" = "true" ]
  [ "$(_hb_last decision)" = "allow" ]
}

@test "stop: a session that was already blocked once is not blocked again" {
  _run_hook "$(_stop_input "$CLAIM_MSG" false sess-a)"
  [ "$(_decision)" = "block" ]
  _run_hook "$(_stop_input "$CLAIM_MSG" false sess-a)"
  [ "$(_decision)" = "allow" ]
  # A different session (a later chain hop) gets its own single block.
  _run_hook "$(_stop_input "$CLAIM_MSG" false sess-b)"
  [ "$(_decision)" = "block" ]
  [ "$(_hb_count)" -eq 3 ]
}

@test "stop: a claimed file that does not exist is still named in the block reason" {
  _run_hook "$(_stop_input "Fixed in scripts/new.sh: added the helper.")"
  [ "$(_decision)" = "block" ]
  [[ "$(printf '%s' "$output" | jq -r .reason)" == *"scripts/new.sh"* ]]
}

@test "stop: when the block record cannot be written the stop is allowed" {
  export CLAIM_CORRECTION_HEARTBEAT="$BATS_TEST_TMPDIR/no-such-dir/heartbeat.jsonl"
  _run_hook "$(_stop_input "$CLAIM_MSG")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# ── AC3: the heartbeat is written in each case ─────────────────────────────────

@test "heartbeat: written on block, allow, stop_hook_active and no-claim invocations" {
  _run_hook "$(_stop_input "$CLAIM_MSG" false s1)"
  _run_hook "$(_stop_input "$CLAIM_MSG" true s1)"
  _run_hook "$(_stop_input "$PLAIN_MSG" false s2)"
  printf 'x\n' >> scripts/run.sh
  _run_hook "$(_stop_input "$CLAIM_MSG" false s3)"
  [ "$(_hb_count)" -eq 4 ]
  run jq -r '[.session_id, .decision] | join(" ")' "$CLAIM_CORRECTION_HEARTBEAT"
  [ "${lines[0]}" = "s1 block" ]
  [ "${lines[1]}" = "s1 allow" ]
  [ "${lines[2]}" = "s2 allow" ]
  [ "${lines[3]}" = "s3 allow" ]
}

@test "heartbeat: written even when the input is not JSON, and the stop is allowed" {
  _run_hook "not json at all"
  [ "$(_decision)" = "allow" ]
  [ "$(_hb_count)" -eq 1 ]
}

@test "heartbeat: an unknown base SHA allows (fail-open) and records diff=unknown" {
  export CLAIM_CORRECTION_BASE_SHA="0000000000000000000000000000000000000000"
  _run_hook "$(_stop_input "$CLAIM_MSG")"
  [ "$(_decision)" = "allow" ]
  [ "$(_hb_last diff)" = "unknown" ]
}

@test "stop: with no base SHA in the environment the hook does nothing but the heartbeat" {
  unset CLAIM_CORRECTION_BASE_SHA
  _run_hook "$(_stop_input "$CLAIM_MSG")"
  [ "$(_decision)" = "allow" ]
  [ "$(_hb_count)" -eq 1 ]
}

# ── claim detection: a small explicit phrase list ──────────────────────────────

@test "ccs_is_claim: recognises each phrase in the list, any case, curly apostrophe" {
  # shellcheck source=/dev/null
  source "$HOOK"
  local m
  for m in "Fixed in a.sh" "I've fixed the bug" "I’ve FIXED it" "I have fixed it" \
           "The nit has been fixed." "Both have been fixed." "I applied the fix" \
           "Fix applied." "I've applied the change" "I have applied it" \
           "I've addressed the review" "I have addressed both" "Addressed the review comments" \
           "All review comments addressed." "Committed the fix as abc123" "<!-- dev-lead:addressed -->"; do
    ccs_is_claim "$m" || { echo "not a claim: $m"; return 1; }
  done
}

@test "ccs_is_claim: plain text with no claim phrase is not a claim" {
  # shellcheck source=/dev/null
  source "$HOOK"
  local m
  for m in "" "No change is needed." "The fixture is fine." "I could not reproduce this." \
           "Declined: change the template instead."; do
    run ccs_is_claim "$m"
    [ "$status" -eq 1 ] || { echo "claim: $m"; return 1; }
  done
}

@test "ccs_is_claim: negated phrases are not claims" {
  # shellcheck source=/dev/null
  source "$HOOK"
  local m
  for m in "not fixed in this branch" "I haven't fixed it" "This has not been fixed." "I have not applied the change"; do
    run ccs_is_claim "$m"
    [ "$status" -eq 1 ] || { echo "claim: $m"; return 1; }
  done
}

@test "ccs_is_claim: the fix-reviews summary format is a claim only when N > 0" {
  # shellcheck source=/dev/null
  source "$HOOK"
  ccs_is_claim "Addressed 1 threads:
- Thread X: added set -euo pipefail [replied + addressed-marker]"
  ccs_is_claim "Addressed 3 findings"
  run ccs_is_claim "Addressed 0 threads:"
  [ "$status" -eq 1 ]
}

@test "ccs_decide: blocks only for an unblocked session with a claim and an empty diff" {
  # shellcheck source=/dev/null
  source "$HOOK"
  [ "$(ccs_decide false false true empty)" = "block" ]
  [ "$(ccs_decide true false true empty)" = "allow" ]
  [ "$(ccs_decide false true true empty)" = "allow" ]
  [ "$(ccs_decide false false false empty)" = "allow" ]
  [ "$(ccs_decide false false true changed)" = "allow" ]
  [ "$(ccs_decide false false true unknown)" = "allow" ]
}

@test "ccs_cited_files: lists the files the message names, once each, existing or not" {
  # shellcheck source=/dev/null
  source "$HOOK"
  run ccs_cited_files "Fixed scripts/run.sh (and \`scripts/run.sh:2\`), README.md and missing/nope.sh" "$REPO_DIR"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "scripts/run.sh" ]
  [ "${lines[1]}" = "README.md" ]
  [ "${lines[2]}" = "missing/nope.sh" ]
  [ "${#lines[@]}" -eq 3 ]
}

# ── AC5: shipped only in the canary hooks file, only for fix-reviews ───────────

@test "ccs_cited_files: a version string is not a cited file" {
  # shellcheck source=/dev/null
  source "$HOOK"
  run ccs_cited_files "Fixed in v1.2.3 and 2.0.1 via scripts/run.sh" "$PWD"
  [ "$output" = "scripts/run.sh" ]
}

@test "hooks file: one Stop command hook with an explicit timeout, gated on the fix-reviews env" {
  [ "$(jq '[.hooks.Stop[].hooks[]] | length' "$HOOKS_FILE")" -eq 1 ]
  [ "$(jq -r '.hooks.Stop[0].hooks[0].type' "$HOOKS_FILE")" = "command" ]
  [ "$(jq -r '.hooks.Stop[0].hooks[0].timeout' "$HOOKS_FILE")" -gt 0 ]
  [[ "$(jq -r '.hooks.Stop[0].hooks[0].command' "$HOOKS_FILE")" == *CLAIM_CORRECTION_HOOK_SCRIPT* ]]
}

@test "hooks file: the command is a no-op when the fix-reviews env is unset" {
  local cmd
  cmd="$(jq -r '.hooks.Stop[0].hooks[0].command' "$HOOKS_FILE")"
  unset CLAIM_CORRECTION_HOOK_SCRIPT
  run --separate-stderr sh -c "$cmd" < <(_stop_input "$CLAIM_MSG")
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$CLAIM_CORRECTION_HEARTBEAT" ]
}

@test "hooks file: the command runs the hook when the fix-reviews env is set" {
  local cmd
  cmd="$(jq -r '.hooks.Stop[0].hooks[0].command' "$HOOKS_FILE")"
  run --separate-stderr sh -c "$cmd" < <(_stop_input "$CLAIM_MSG")
  [ "$status" -eq 0 ]
  [ "$(_decision)" = "block" ]
  [ "$(_hb_count)" -eq 1 ]
}

@test "heartbeat: a claiming continuation invocation records claim true" {
  _run_hook "$(_stop_input "$CLAIM_MSG" true)"
  [ "$status" -eq 0 ]
  [ "$(_hb_last claim)" = "true" ]
  [ "$(_hb_last decision)" = "allow" ]
}

@test "ccs_is_claim: historical references and negated forms are not claims" {
  # shellcheck source=/dev/null
  source "$HOOK"
  local m
  for m in "This was fixed in #123 upstream" "It is already fixed in main" "I haven’t applied the fix" "No fix applied"; do
    run ccs_is_claim "$m"
    [ "$status" -eq 1 ] || { echo "claim: $m"; return 1; }
  done
  ccs_is_claim "Fixed in scripts/foo.sh: added the guard"
}

@test "ccs_is_claim: a summary of only deferred or skipped entries is not a claim" {
  # shellcheck source=/dev/null
  source "$HOOK"
  run ccs_is_claim "Addressed 1 threads:
- Thread X: deferred — out of scope [replied + deferred ref=#5]"
  [ "$status" -eq 1 ]
}

# ── #2943: reviewer edge cases deferred from PR #2918 ──────────────────────────

@test "#2943 AC1: a corrupt line beside a recorded block is uncertain, and the session is not blocked again" {
  _run_hook "$(_stop_input "$CLAIM_MSG" false sess-a)"
  [ "$(_decision)" = "block" ]
  printf '{"truncated":\n' >> "$CLAIM_CORRECTION_HEARTBEAT"
  _run_hook "$(_stop_input "$CLAIM_MSG" false sess-a)"
  [ "$(_decision)" = "allow" ]
  [ "$(_hb_last decision)" = "allow" ]
}

@test "#2943 AC1: ccs_already_blocked reports true, false and uncertain" {
  # shellcheck source=/dev/null
  source "$HOOK"
  local hb="$BATS_TEST_TMPDIR/hb.jsonl"
  [ "$(ccs_already_blocked "$hb" s1)" = "false" ]
  printf '{"session_id":"s1","decision":"allow"}\n' > "$hb"
  [ "$(ccs_already_blocked "$hb" s1)" = "false" ]
  printf '{"session_id":"s1","decision":"block"}\n' >> "$hb"
  [ "$(ccs_already_blocked "$hb" s1)" = "true" ]
  [ "$(ccs_already_blocked "$hb" s2)" = "false" ]
  printf 'not json\n' >> "$hb"
  [ "$(ccs_already_blocked "$hb" s2)" = "uncertain" ]
  # A jq failure is uncertain too.
  jq() { return 5; }
  [ "$(ccs_already_blocked "$hb" s1)" = "uncertain" ]
}

@test "#2943 AC1: a corrupt heartbeat with no recorded block allows the stop" {
  printf 'garbage\n' > "$CLAIM_CORRECTION_HEARTBEAT"
  _run_hook "$(_stop_input "$CLAIM_MSG" false sess-new)"
  [ "$status" -eq 0 ]
  [ "$(_decision)" = "allow" ]
}

@test "#2943: a fix claim whose bullet merely mentions 'invalid' stays a claim" {
  # shellcheck source=/dev/null
  source "$HOOK"
  run ccs_is_claim "I have fixed the JSON validation bug.
- Fixed invalid input handling in scripts/run.sh."
  [ "$status" -eq 0 ]
}

@test "#2943: a null heartbeat record is uncertain" {
  # shellcheck source=/dev/null
  source "$HOOK"
  printf 'null\n' > "$CLAIM_CORRECTION_HEARTBEAT"
  [ "$(ccs_already_blocked "$CLAIM_CORRECTION_HEARTBEAT" s1)" = "uncertain" ]
}

@test "#2943 AC2: a phrase-matched summary whose entries are all deferred is not a claim" {
  # shellcheck source=/dev/null
  source "$HOOK"
  run ccs_is_claim "Review comments addressed:
- Thread X: deferred — out of scope [replied + deferred ref=#5]"
  [ "$status" -eq 1 ]
  run ccs_is_claim "Review comments addressed:
- Thread X: fixed in scripts/run.sh
- Thread Y: deferred"
  [ "$status" -eq 0 ]
}

@test "#2943: a hyphenated thread id before the disposition is still deferred-only" {
  # shellcheck source=/dev/null
  source "$HOOK"
  run ccs_is_claim "Addressed 1 thread
- Thread PRRT_kwDO-abc: deferred — out of scope"
  [ "$status" -eq 1 ]
  run ccs_is_claim "Addressed 1 thread
- Thread PRRT_kwDO-abc: fixed in scripts/run.sh"
  [ "$status" -eq 0 ]
}

@test "#2943: a fix bullet that mentions a disposition word in prose stays a claim" {
  # shellcheck source=/dev/null
  source "$HOOK"
  local m
  for m in "I have fixed the validation bug.
- Invalid input handling added in scripts/run.sh." "I have fixed the validation bug.
- Fixed validation for empty, invalid, and null inputs in scripts/run.sh." "I have fixed the parser bug.
- Fixed parser (invalid JSON handling) in scripts/run.sh." "I have fixed the parser bug.
- Fixed the parser — invalid JSON is now rejected"; do
    run ccs_is_claim "$m"
    [ "$status" -eq 0 ] || { echo "not a claim: $m"; return 1; }
  done
}

@test "#2943: an explicit fix claim stays a claim over deferred-only bullets" {
  # shellcheck source=/dev/null
  source "$HOOK"
  run ccs_is_claim "I have fixed the crash.
- Thread X: deferred"
  [ "$status" -eq 0 ]
}

@test "#2943: a disposition word used as prose after a label stays a fix" {
  # shellcheck source=/dev/null
  source "$HOOK"
  local m
  for m in "Review comments addressed:
- scripts/run.sh: invalid JSON is now rejected" "Review comments addressed:
- Invalid-input handling added"; do
    run ccs_is_claim "$m"
    [ "$status" -eq 0 ] || { echo "not a claim: $m"; return 1; }
  done
}

@test "#2943: deferrals in the fix-reviews summary format are deferred-only" {
  # shellcheck source=/dev/null
  source "$HOOK"
  local m
  for m in "Review comments addressed:
- Thread X (nit): deferred — out of scope" "Addressed 2 threads:
- **Thread 1:** deferred to #2950
- **Thread 2**: skipped (nit)" "Addressed 1 thread
- Thread X: **skipped** (duplicate)" "Addressed 1 thread
- Thread X: deferred by the maintainer" "Review comments addressed:
- Thread changed.sh: deferred — out of scope" "Addressed 1 finding
- Finding 2: not valid — the guard already exists"; do
    run ccs_is_claim "$m"
    [ "$status" -eq 1 ] || { echo "claim: $m"; return 1; }
  done
}

@test "#2943: any entry outside the summary format reads as a fix (fails closed)" {
  # shellcheck source=/dev/null
  source "$HOOK"
  local m
  for m in "Addressed 1 thread
- scripts/run.sh:42: deferred — out of scope" "Addressed 1 thread
- Deferred: out of scope" "Review comments addressed:
- Parser: invalid, null and empty input is now rejected" "Review comments addressed:
1. Fixed the regex in run.sh
- Thread 2: deferred to #2950" "Review comments addressed:
* Fixed the regex in run.sh
- Thread 2: deferred to #2950"; do
    run ccs_is_claim "$m"
    [ "$status" -eq 0 ] || { echo "not a claim: $m"; return 1; }
  done
}

@test "#2943: a Thread entry that opens with a disposition word as prose is a fix" {
  # shellcheck source=/dev/null
  source "$HOOK"
  local m
  for m in "Addressed 1 thread
- Thread X: invalid JSON is now rejected" "Addressed 1 thread
- Thread X: skipped tests now run" "Addressed 1 thread
- Thread X: outdated link replaced" "Addressed 1 thread
- Thread X: invalid — false positive" "Addressed 1 thread
- Thread X: invalid JSON handling fixed in scripts/run.sh"; do
    run ccs_is_claim "$m"
    [ "$status" -eq 0 ] || { echo "not a claim: $m"; return 1; }
  done
}

@test "#2943: a fix phrase or a hyphenated word on a deferred-looking line is a fix" {
  # shellcheck source=/dev/null
  source "$HOOK"
  local m
  for m in "Addressed 1 thread
- Thread X: deferred; I have fixed it in scripts/run.sh" "Addressed 1 finding:
- Finding 1: invalid-input bug fixed in scripts/parse.sh" "Addressed 1 finding:
- Finding 1: invalid.json fixture fixed in tests/fixtures/invalid.json" "Addressed 1 review thread:
- Thread 1: deferred-cleanup race is now resolved" "Addressed 1 thread
- Thread X: deferred — has been fixed in #123 upstream"; do
    run ccs_is_claim "$m"
    [ "$status" -eq 0 ] || { echo "not a claim: $m"; return 1; }
  done
  for m in "Addressed 1 thread
- Thread 1: deferred - tracked in #12" "Addressed 1 finding
- Finding 1: invalid - not reproducible" "Addressed 1 thread
- Thread 1: deferred." "Addressed 1 thread
- Thread 1: skipped, nit"; do
    run ccs_is_claim "$m"
    [ "$status" -eq 1 ] || { echo "claim: $m"; return 1; }
  done
}

@test "#2943: fix text on a summary header line is a fix" {
  # shellcheck source=/dev/null
  source "$HOOK"
  run ccs_is_claim "Review comments addressed: invalid JSON is now rejected in scripts/run.sh
- Thread X: deferred to #2820"
  [ "$status" -eq 0 ]
  run ccs_is_claim "Addressed 1 thread: invalid JSON is now rejected
- Thread X: deferred to #2820"
  [ "$status" -eq 0 ]
}

@test "#2943: unbulleted fix prose beside deferred entries is a fix" {
  # shellcheck source=/dev/null
  source "$HOOK"
  run ccs_is_claim "Addressed 1 thread
Changed run.sh to handle null
- Thread X: deferred"
  [ "$status" -eq 0 ]
  run ccs_is_claim "Addressed 1 thread:

- Thread X: deferred to #2820
pr-review fix request: none selected
Test verification: pass
Files changed: none"
  [ "$status" -eq 1 ]
}

@test "#2943 AC3: the harness invocation log in a worktree-local sidecar dir is not change evidence" {
  local sidecar="$REPO_DIR/sidecar"
  mkdir -p "$sidecar"
  export CLAIM_CORRECTION_HEARTBEAT="$sidecar/heartbeat.jsonl"
  export ENGINE_INVOCATION_LOG_FILE="$sidecar/invocations.tsv"
  printf 'gemini\tfailed\nclaude\tserved\n' > "$ENGINE_INVOCATION_LOG_FILE"
  printf '1\n' > "$ENGINE_INVOCATION_LOG_FILE.gemini-called"
  _run_hook "$(_stop_input "$CLAIM_MSG")"
  [ "$(_decision)" = "block" ]
  [ "$(_hb_last diff)" = "empty" ]
}

@test "#2943 AC3: invocations.tsv beside the heartbeat is skipped even when the log var is unset" {
  local sidecar="$REPO_DIR/sidecar"
  mkdir -p "$sidecar"
  export CLAIM_CORRECTION_HEARTBEAT="$sidecar/heartbeat.jsonl"
  unset ENGINE_INVOCATION_LOG_FILE
  printf 'gemini\tfailed\n' > "$sidecar/invocations.tsv"
  _run_hook "$(_stop_input "$CLAIM_MSG")"
  [ "$(_decision)" = "block" ]
  # Any other file there is still a change.
  printf 'echo hi\n' > "$sidecar/other.sh"
  _run_hook "$(_stop_input "$CLAIM_MSG" false sess-2)"
  [ "$(_decision)" = "allow" ]
}

@test "#2943 AC4: an untracked symlink to a whitespace-only tracked file counts as a change" {
  printf '  \n' > blank.txt
  git add blank.txt
  git commit -q -m blank
  export CLAIM_CORRECTION_BASE_SHA="$(git rev-parse HEAD)"
  ln -s blank.txt link.txt
  _run_hook "$(_stop_input "$CLAIM_MSG")"
  [ "$(_decision)" = "allow" ]
  [ "$(_hb_last diff)" = "changed" ]
}

@test "#2943 AC4: an untracked symlink to the heartbeat counts as a change" {
  local sidecar="$REPO_DIR/sidecar"
  mkdir -p "$sidecar"
  export CLAIM_CORRECTION_HEARTBEAT="$sidecar/heartbeat.jsonl"
  : > "$CLAIM_CORRECTION_HEARTBEAT"
  printf 'sidecar/\n' >> .git/info/exclude
  ln -s sidecar/heartbeat.jsonl hb-link
  _run_hook "$(_stop_input "$CLAIM_MSG")"
  [ "$(_decision)" = "allow" ]
  [ "$(_hb_last diff)" = "changed" ]
}

@test "#2943 AC5: a slash-separated path with no extension is a cited file" {
  # shellcheck source=/dev/null
  source "$HOOK"
  run ccs_cited_files "Fixed in scripts/Makefile and scripts/run.sh, then v1.2.3." "$PWD"
  [ "${lines[0]}" = "scripts/Makefile" ]
  [ "${lines[1]}" = "scripts/run.sh" ]
  [ "${#lines[@]}" -eq 2 ]
  _run_hook "$(_stop_input "Fixed in scripts/Makefile: added the target.")"
  [ "$(_decision)" = "block" ]
  [[ "$(printf '%s' "$output" | jq -r .reason)" == *"scripts/Makefile"* ]]
}

@test "#2943 AC5: the ten-file cap holds for extensionless paths" {
  # shellcheck source=/dev/null
  source "$HOOK"
  run ccs_cited_files "a/b1 a/b2 a/b3 a/b4 a/b5 a/b6 a/b7 a/b8 a/b9 a/b10 a/b11 a/b1" "$PWD"
  [ "${#lines[@]}" -eq 10 ]
}

@test "#2943 AC6: an ellipsis before a path is not part of it" {
  # shellcheck source=/dev/null
  source "$HOOK"
  run ccs_cited_files "Fixed in ...scripts/run.sh and …README.md" "$PWD"
  [ "${lines[0]}" = "scripts/run.sh" ]
  [ "${lines[1]}" = "README.md" ]
  [ "${#lines[@]}" -eq 2 ]
}
