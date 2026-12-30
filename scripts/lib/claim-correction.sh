#!/usr/bin/env bash
# claim-correction.sh — the harness side of the claim-correction Stop hook
# (#2819, scripts/hooks/sensors/claim-correction-stop.sh).
#
# dev-lead-fix-reviews.sh build_and_run uses these on the fix-reviews path only:
#   cc_hook_configured  is the hook in the hooks file this run loads?
#   cc_claude_served    did a Claude hop serve the pass? (only then can Stop fire)
#   cc_after_hop        after the hop: warn when the hook was configured and Claude
#                       served but no heartbeat arrived (`onFailure` does nothing
#                       on Stop, so this is how a broken hook shows), and set the
#                       per-run record CLAIM_CORRECTION_RECORD
#   cc_record_verdict   emit that record next to the engine gate's verdict, so the
#                       soak can compute the self-correction rate (blocked sessions
#                       whose verdict was then `applied`) and continuations per
#                       session (#2812, #2820)
#   cc_note_verdict     write the block count and the terminal status to
#                       CLAIM_CORRECTION_OUTCOME_FILE for the run outcome record
#                       (#3114, scripts/lib/dev-lead-outcome.sh)
#   cc_note_exit        the same from the EXIT trap, for a pass that ended without
#                       a terminal status
#
# Nothing here reads or changes the status=applied logic: finalize_review_application
# and review-change-evidence.sh stay the verdict. The hook is a helper.
#
# Testing: tests/dev-lead/unit/test_claim_correction_lib.bats (ADR-0004).

# The env var the hooks file's Stop command is gated on. A hooks file that does
# not mention it does not carry this hook.
CC_HOOK_GATE_VAR="CLAIM_CORRECTION_HOOK_SCRIPT"

# The hook script, in this checkout's hooks directory (in CI, .dev-lead/ at the
# channel tag, next to the hooks file that runs it).
# shellcheck disable=SC2034  # read by dev-lead-fix-reviews.sh build_and_run
CC_HOOK_SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)/hooks/sensors/claim-correction-stop.sh"

# cc_hook_configured <hooks_file> — 0 when the file has a Stop command hook gated
# on CC_HOOK_GATE_VAR.
cc_hook_configured() {
  local file="${1:-}"
  [[ -n "$file" ]] && [[ -f "$file" ]] || return 1
  jq -e --arg v "$CC_HOOK_GATE_VAR" \
    '[.hooks.Stop[]?.hooks[]? | select(.type == "command") | (.command // "") | contains($v)] | any' \
    "$file" >/dev/null 2>&1
}

# cc_claude_served <invocation_log> <lines_before> — 0 when a line after
# <lines_before> in the engine invocation log (_note_engine_invocation) records
# claude as having served.
cc_claude_served() {
  local log="${1:-}" before="${2:-0}"
  [[ -n "$log" ]] && [[ -f "$log" ]] || return 1
  tail -n +"$((before + 1))" "$log" 2>/dev/null | grep -qxF "claude	served"
}

# cc_after_hop <heartbeat_file> <claude_served true|false> — sets
# CLAIM_CORRECTION_RECORD ("hook=on claude=… heartbeat=… sessions=N blocks=N
# blocked=…") and logs it; warns when Claude served and the heartbeat is missing.
cc_after_hop() {
  local hb="${1:-}" served="${2:-false}" beat="missing" sessions=0 blocks=0 blocked="false" counts
  if [[ -n "$hb" ]] && [[ -s "$hb" ]]; then
    beat="present"
    counts="$(jq -rn '[inputs | select(type == "object")] as $r
      | "\([$r[] | select(.session_id != null and .session_id != "") | .session_id] | unique | length) \([$r[] | select(.decision == "block")] | length)"' \
      "$hb" 2>/dev/null)" || counts="0 0"
    sessions="${counts%% *}"
    blocks="${counts##* }"
    [[ "$sessions" =~ ^[0-9]+$ ]] || sessions=0
    [[ "$blocks" =~ ^[0-9]+$ ]] || blocks=0
    [[ "$blocks" -gt 0 ]] && blocked="true"
  fi
  [[ "$served" = "true" ]] || served="false"
  if [[ "$served" = "true" ]] && [[ "$beat" = "missing" ]]; then
    echo "::warning::claim-correction Stop hook was configured but wrote no heartbeat after a Claude hop served the fix-reviews pass — the hook did not run or failed (#2819). The engine gate still decides the verdict." >&2
  fi
  CLAIM_CORRECTION_RECORD="hook=on claude=${served} heartbeat=${beat} sessions=${sessions} blocks=${blocks} blocked=${blocked}"
  echo "::notice::claim-correction (#2819): ${CLAIM_CORRECTION_RECORD}"
}

# cc_note_verdict <intent> <status> — for the job-end outcome record (#3114):
# writes "cc_blocks=<n>" and "cc_verdict=<status>" to CLAIM_CORRECTION_OUTCOME_FILE
# when it is set, for fix-reviews only. The first call of a process wins, so a retry
# marker posted after `applied` does not replace it. That is kept in a variable, not
# read from the file, which the engine's own children could write. cc_blocks is
# empty unless the hook left a heartbeat: with none the count is unknown, not 0. The
# status is written with the hook off too. Export only: best-effort and silent.
cc_note_verdict() {
  local intent="${1:-}" status="${2:-}" file="${CLAIM_CORRECTION_OUTCOME_FILE:-}" blocks=""
  [[ "$intent" = "fix-reviews" ]] && [[ -n "$file" ]] && [[ -z "${_CC_NOTED:-}" ]] || return 0
  _CC_NOTED=1
  if [[ "${CLAIM_CORRECTION_RECORD:-}" =~ \ heartbeat=present\ .*\ blocks=([0-9]+)(\ |$) ]]; then
    blocks="${BASH_REMATCH[1]}"
  fi
  printf 'cc_blocks=%s\ncc_verdict=%s\n' "$blocks" "$status" 2>/dev/null > "$file" || true
  return 0
}

# cc_note_exit <intent> <rc> — from the EXIT trap: a pass that ended with no
# terminal status is `failed` when it exited non-zero. Exit 2 (every engine
# rate-limited) and exit 0 (a handoff, or a pass that posted no terminal) have no
# verdict; only the block count is kept.
cc_note_exit() {
  local status="failed"
  case "${2:-0}" in 0|2) status="" ;; esac
  cc_note_verdict "${1:-}" "$status"
}

# cc_record_verdict <intent> <status> — note the status for the outcome record
# (cc_note_verdict). Then, when this pass has a record (fix-reviews with the hook
# configured), log it with the terminal status and add it to the step summary.
# Read-only: the status is reported, never changed.
cc_record_verdict() {
  local intent="${1:-}" status="${2:-}" line
  cc_note_verdict "$intent" "$status"
  [[ "$intent" = "fix-reviews" ]] && [[ -n "${CLAIM_CORRECTION_RECORD:-}" ]] || return 0
  line="claim-correction record (#2819): pr=${PR_NUMBER:-} intent=${intent} ${CLAIM_CORRECTION_RECORD} verdict=${status}"
  echo "::notice::${line}"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '%s\n' "$line" >> "$GITHUB_STEP_SUMMARY" 2>/dev/null || true
  fi
  return 0
}
