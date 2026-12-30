#!/usr/bin/env bash
# hold-label.sh — apply the human-hold label when dev-lead escalates a PR (#2142).
#
# An escalation is only a hold if the label lands: hold-gate.sh (#1595) reads the
# label, not the flag comment. Escalations used to run `gh pr edit --add-label
# needs-human-review 2>/dev/null`, which fails under the workflow token (gh pr
# edit needs scopes the token lacks), and the error was discarded. PRs were
# flagged in a comment but not held, so the next event started another pass.
#
# This library is the one path every escalation uses:
#   • the label goes through the REST endpoint
#     POST /repos/{owner}/{repo}/issues/{number}/labels;
#   • a failure logs the API's message as ::error::;
#   • a failure is loud: HOLD_LABEL_NOTE carries a "could not be held" paragraph
#     for the flag comment, and hold_label_exit_guard (on the EXIT trap) ends the
#     run as a failure.
#
# This file is meant to be SOURCED, not executed.
#
# Env:
#   NEEDS_HUMAN_REVIEW_LABEL  default hold label (needs-human-review).
#   HOLD_LABEL_APPLIED_FILE   optional path; touched when a hold label lands, so
#                             the job-end outcome record (#2709) can tell a held
#                             run from one that was not. Best-effort, never fails.
#   DEV_LEAD_DRY_RUN          callers handle dry-run; this library always writes.
#
# State (globals):
#   HOLD_LABEL_FAILED  1 once any hold in this run failed (sticky).
#   HOLD_LABEL_NOTE    the not-held paragraph for the LAST apply_hold_label call
#                      ("" when it succeeded). Starts with a blank line, so it
#                      can be appended to a comment body as is.

HOLD_LABEL_FAILED="${HOLD_LABEL_FAILED:-0}"
HOLD_LABEL_NOTE=""
ADD_LABEL_ERR=""

# _hold_label_api_message <raw gh output> — reduce gh's combined output to the
# API's message on one line: prefer gh's own `gh: … (HTTP nnn)` line, then the
# JSON body's .message, then the raw text. Backticks are dropped so the message
# can sit inside inline code in a comment.
_hold_label_api_message() {
  local raw="$1" msg
  msg=$(printf '%s\n' "$raw" | sed -n 's/^gh: //p' | head -1)
  [[ -n "$msg" ]] || msg=$(printf '%s' "$raw" | jq -r '.message // empty' 2>/dev/null | head -1)
  [[ -n "$msg" ]] || msg="$raw"
  [[ -n "$msg" ]] || msg="(no error output)"
  printf '%s' "$msg" | tr '\n`' '  ' | cut -c1-300
}

# add_label_rest <repo> <number> <label>
#   Add any label to an issue or PR through the REST issues-labels endpoint
#   (`gh issue edit` / `gh pr edit --add-label` fail under the workflow token).
#   Returns 0 when applied. Otherwise logs ::error:: with the API's message,
#   leaves it in ADD_LABEL_ERR, and returns 1. Touches no hold state.
add_label_rest() {
  local repo="$1" number="$2" label="$3" out
  ADD_LABEL_ERR=""
  if out=$(gh api -X POST "repos/${repo}/issues/${number}/labels" -f "labels[]=${label}" 2>&1); then
    return 0
  fi
  ADD_LABEL_ERR="$(_hold_label_api_message "$out")"
  echo "::error::could not add ${label} label on #${number}: ${ADD_LABEL_ERR}"
  return 1
}

# _hold_label_mark_failed — record a failed hold. Also touches
# HOLD_LABEL_FAILED_FILE when set, so a failure inside a command substitution
# (a subshell whose variables are lost) still reaches the parent's exit guard.
_hold_label_mark_failed() {
  HOLD_LABEL_FAILED=1
  [[ -z "${HOLD_LABEL_FAILED_FILE:-}" ]] || : > "$HOLD_LABEL_FAILED_FILE" 2>/dev/null || true
}

# mark_hold_applied
#   Touch HOLD_LABEL_APPLIED_FILE (when set) after a hold label landed. Shared by
#   apply_hold_label and the issue-run escalation. Best-effort, always returns 0.
mark_hold_applied() {
  [[ -z "${HOLD_LABEL_APPLIED_FILE:-}" ]] || : 2>/dev/null > "$HOLD_LABEL_APPLIED_FILE" || true
  return 0
}

# apply_hold_label <repo> <number> [label]
#   Add the hold label through add_label_rest. Returns 0 when the label is
#   applied. Otherwise sets HOLD_LABEL_FAILED=1 and HOLD_LABEL_NOTE, and
#   returns 1.
apply_hold_label() {
  local repo="$1" number="$2" label="${3:-${NEEDS_HUMAN_REVIEW_LABEL:-needs-human-review}}"
  local msg
  HOLD_LABEL_NOTE=""
  if add_label_rest "$repo" "$number" "$label"; then
    echo "::notice::applied ${label} to PR #${number} — dev-lead will hold it for a human"
    mark_hold_applied
    return 0
  fi
  msg="$ADD_LABEL_ERR"
  echo "::error::PR #${number} is flagged but NOT held (#2142)"
  _hold_label_mark_failed
  HOLD_LABEL_NOTE="

> [!WARNING]
> **This PR could not be held.** dev-lead could not apply the \`${label}\` label (\`${msg}\`), so the hold gate will not stop further automated passes. A human should add \`${label}\` by hand."
  return 1
}

# post_hold_failure_note <repo> <number>
#   For an escalation whose flag comment already exists (deduped): post the
#   not-held note on its own when the last apply_hold_label failed. No-op when
#   the hold succeeded. Returns non-zero if posting fails.
post_hold_failure_note() {
  local repo="$1" number="$2"
  [[ -n "$HOLD_LABEL_NOTE" ]] || return 0
  # Marker-keyed: repeated deduped escalations post the note once.
  local marker="<!-- dev-lead:hold-failed -->"
  if gh api --paginate "repos/${repo}/issues/${number}/comments?per_page=100" 2>/dev/null \
       | jq -r '.[].body // ""' 2>/dev/null | grep -qF "$marker"; then
    return 0
  fi
  if gh pr comment "$number" --repo "$repo" --body "${marker}
## Dev-Lead — hold failed${HOLD_LABEL_NOTE}"; then
    return 0
  fi
  echo "::error::could not post the not-held note on PR #${number}"
  _hold_label_mark_failed
  return 1
}

# _hold_post_queued_note <repo> <number> — say on the PR, once per head, that a
#   held PR is still in the merge queue and a maintainer must remove it. Best
#   effort: always returns 0.
_hold_post_queued_note() {
  local repo="$1" number="$2" head marker
  head=$(gh api "repos/${repo}/pulls/${number}" --jq '.head.sha' 2>/dev/null || true)
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || head="unknown"
  marker="<!-- dev-lead:queued-hold-unconfirmed sha=${head} -->"
  if gh api --paginate "repos/${repo}/issues/${number}/comments?per_page=100" 2>/dev/null \
       | jq -r '.[]?.body // ""' 2>/dev/null | grep -qF "$marker"; then
    return 0
  fi
  gh pr comment "$number" --repo "$repo" --body "${marker}
## Dev-Lead — still in the merge queue

dev-lead stopped working on this PR, but it is in the merge queue, and dev-lead does not turn auto-merge off on a queued PR. **The queue can still merge it.** If it must not merge, a maintainer removes it from the queue (the merge box, \"Remove from queue\")." >/dev/null 2>&1 \
    || echo "::warning::could not post the still-queued note on PR #${number}"
  return 0
}

# disable_auto_merge_for_hold <repo> <number>
#   Disable auto-merge on an escalated PR. gh fails both when auto-merge was not
#   on and when the call is refused, so on failure check whether auto-merge is
#   still active: if so the PR is NOT held (HOLD_LABEL_FAILED=1, returns 1);
#   if not, it was simply off. Callers treat a non-zero return as non-fatal.
disable_auto_merge_for_hold() {
  local repo="$1" number="$2" out active
  # A queued PR: --disable-auto on it is untested (merge-queue ruling,
  # 2026-12-27), so it is not run. The label holds dev-lead, but not the queue,
  # which can still merge the PR: the hold is unconfirmed, and the run says so
  # (it fails through hold_label_exit_guard). Only when the lib is loaded
  # (dev-lead's scripts load it through git-push-guard.sh).
  if declare -F mq_pr_is_queued >/dev/null 2>&1; then
    local qrc=0
    mq_pr_is_queued "$repo" "$number" || qrc=$?
    if [[ "$qrc" -eq 0 ]]; then
      echo "::error::PR #${number} is in the merge queue — dev-lead does not run --disable-auto on a queued PR, and the queue can still merge it; a maintainer must remove it from the queue if it must not merge (#2142)"
      _hold_label_mark_failed
      _hold_post_queued_note "$repo" "$number"
      return 1
    elif [[ "$qrc" -eq 2 ]]; then
      # Unreadable: the PR may be queued, so do not run the untested --disable-auto.
      echo "::error::could not read the merge-queue state of PR #${number} — not running --disable-auto on a PR that may be queued; unable to confirm hold (#2142)"
      _hold_label_mark_failed
      return 1
    fi
  fi
  if out=$(gh pr merge "$number" --repo "$repo" --disable-auto 2>&1); then
    return 0
  fi
  active=$(gh pr view "$number" --repo "$repo" --json autoMergeRequest \
    --jq '.autoMergeRequest != null' 2>/dev/null || echo unknown)
  if [[ "$active" = "true" ]]; then
    echo "::error::could not disable auto-merge on PR #${number}: $(_hold_label_api_message "$out") — it may merge despite escalation (#2142)"
    _hold_label_mark_failed
    return 1
  fi
  if [[ "$active" = "unknown" ]]; then
    echo "::error::could not verify auto-merge status on PR #${number}: $(_hold_label_api_message "$out") — unable to confirm hold (#2142)"
    _hold_label_mark_failed
    return 1
  fi
  echo "::notice::auto-merge not disabled on PR #${number} (not enabled, or refused): $(_hold_label_api_message "$out")"
  return 0
}

# hold_label_exit_guard — EXIT-trap hook. When any hold in this run failed, end
# the run as a failure: keep the exit code if it is already non-zero, otherwise
# exit 1. In a chained trap capture the status first and pass it in:
#   trap 'rc=$?; restore_auto_merge; hold_label_exit_guard "$rc"' EXIT
hold_label_exit_guard() {
  local rc=${1:-$?}
  if [[ "${HOLD_LABEL_FAILED:-0}" != "1" ]] && [[ -n "${HOLD_LABEL_FAILED_FILE:-}" ]] && [[ -e "$HOLD_LABEL_FAILED_FILE" ]]; then
    HOLD_LABEL_FAILED=1
  fi
  [[ "${HOLD_LABEL_FAILED:-0}" = "1" ]] || return 0
  echo "::error::a dev-lead escalation could not be held (the label, or auto-merge off, could not be confirmed) — failing the run (#2142)"
  [ "$rc" -ne 0 ] || rc=1
  exit "$rc"
}
