#!/usr/bin/env bash
set -euo pipefail
# dev-lead-retry.sh — scan open PRs + issues for failure markers and re-dispatch
#
# timer_role: safety-net (docs/agentic-interaction-model.md §6.1). This is the
# 2 h cron's *backstop* — NOT the normal-path convergence clock it used to be
# (the #860 "amplifier"). Since #1407, a blocked/rate-limited dev-lead state is
# resumed EVENT-FIRST the moment a clearing event arrives (a review submitted or
# a check_run success) via scripts/dev-lead-resume.sh; this timer only catches
# the rare, genuinely un-eventable rate-limit recovery where no such event ever
# fires. Both paths dispatch through the SAME logic here (scan_pr_for_rate_limits)
# and the SAME stop-condition (pr_resume_suppressed), so the timer can never
# re-dispatch work the event path would not.
#
# Stop-condition-before-acting (§6.2.1): every scan re-checks, BEFORE any
# dispatch, that the PR is still open, is not human-gated (needs-human-review),
# has not exhausted its per-PR automation budget, and that the rate-limit reset
# window has actually elapsed with no terminal marker already posted.
#
# Called by the dev-lead-retry.yml scheduled cron workflow.
# Scans all open PRs across TARGET_ORG (plus DELEGATION_ORGS if set) for
# status=rate-limited markers on the current HEAD SHA, then re-dispatches the
# appropriate dev-lead event so the run is retried once the rate limit clears.
#
# It ALSO scans open issues labeled `dev-lead` for failed initial implementations
# (#781): an issue whose `Run issue` engine step failed carries a
# `<!-- dev-lead-issue <N> status=<failed|rate-limited> attempt=<K> ... -->`
# marker (written by dev-lead-fix-issue.sh). Those are re-dispatched as
# dev-lead-issue-retry up to MAX_ATTEMPTS, after which fix-issue.sh escalates to
# a human (dev-lead:needs-human) and the scan skips them.
#
# Every marker comment it posts carries one visible line, and each sweep minimizes
# the ones whose window has passed (#2200, lib/retry-marker-comments.sh).
#
# Env (required):
#   GH_TOKEN            — PAT with repo + contents:write scopes
#   TARGET_ORG          — GitHub org to scan (default: combsmith)
#
# Env (optional):
#   DELEGATION_ORGS     — space-separated additional orgs to scan
#   DISPATCH_DELAY_SEC  — seconds between repo dispatches (default: 30) to
#                         prevent cascading org-wide rate-limit hits
#   DRY_RUN             — if "true", log what would be dispatched but don't send
#   SWEEP_AGENT_REF     — the dev-lead channel the sweep's scripts/ run at;
#                         turns on the #2086 per-target payload-field gate
#                         (dev-lead-retry.yml passes it; unset = gate off)
#   NOW_ISO             — override current time for testing (ISO-8601 UTC)
#   STALE_DISPOSITION_MAX_PASSES — fix-reviews passes that may start after a bot
#                         comment's latest edit without writing a fresh
#                         disposition before the #2008 edit re-dispatch holds the
#                         PR with a warning (default 2, #2166)
#   BOT_COMMENT_RETRY_CLAIM_SETTLE_SEC — seconds to wait after posting a
#                         bot-comment retry marker before re-listing markers
#                         to pick the earliest (default: 5), so a concurrent
#                         scan's marker is visible to the listing
#   BOT_COMMENT_RETRY_RUN_LOOKUP_WAIT_SEC — seconds to wait before each look
#                         for the workflow run a bot-comment retry dispatch
#                         created (default: the claim settle above), so the run
#                         is visible to the Actions listing (#2262)
#   BOT_COMMENT_RETRY_RUN_LOOKUP_TRIES — how many times to look for that run
#                         before recording none (default: 3). A run is recorded
#                         only when two looks in a row show it as the single
#                         candidate, so fewer than 2 records none
#   BOT_COMMENT_RETRY_RUN_LOOKUP_DEADLINE_SEC — once this process has run this
#                         many seconds, stop looking for dispatched runs
#                         (default: 1200), so the lookup waits cannot use up
#                         the workflow's time limit on a busy scan
#   RETRY_MARKER_MINIMIZE_MAX — spent marker comments to minimize per PR per
#                         sweep (default: 20, #2200)
#   RETRY_MARKER_CLEANUP_DEADLINE_SEC — once the sweep has run this many seconds,
#                         start no more marker cleanup (default: 1500), so the
#                         cleanup cannot use up the workflow's time limit
#
# Retryable intents: fix-reviews, review-changes, rebase
#   These intents fetch all needed context (open threads, PR metadata) fresh
#   from the GitHub API at run time, so a re-dispatch has full fidelity.
#
# It ALSO re-dispatches fix-reviews for a bot comment EDITED after its dev-lead
# disposition (#2008). CodeRabbit edits one summary comment in place, for example
# to append a Security Architecture finding, and dev-lead only fires on CREATED
# comments. The caller stub's `on:` is standards-owned, so this sweep is the
# trigger. It is deduplicated on a disposition NEWER than the edit (#2166): a pass
# that ran after the edit but wrote no fresh disposition left the gate blocked, so
# it does not count as done. Passes that started after the edit are capped
# (STALE_DISPOSITION_MAX_PASSES), so it never loops (stale_disposition_needs_dispatch).
#
# NOT retried automatically: on-mention
#   on-mention requires USER_INSTRUCTION from the original triggering event,
#   which cannot be reconstructed from the PR's current state. Users are asked
#   to re-trigger manually.
#
# fix-bot-comment IS retried, by a separate scan (#2017). A registered reviewer
#   bot's issue comment still exists, so its context can be rebuilt: the retry
#   dispatch carries only the comment's node id, and dev-lead-intent.sh
#   re-fetches the comment's CURRENT body, author and lastEditedAt by that id.
#   scan_pr_for_undispositioned_bot_comments finds open dev-lead PRs where such
#   a comment has no covering disposition and no info_status_pattern match, and
#   dispatches one deduplicated fix-bot-comment pass (lib/bot-comment-retry.sh).
#   This recovers the run GitHub drops when a burst of PR events supersedes the
#   pending fix-bot-comment run in the per-PR concurrency lane (#2009).
#   The retry's own run joins that lane and can be dropped the same way (#2262).
#   So the scan records the run each dispatch created on its retry marker
#   (record_bot_comment_retry_run) and reads those runs back on later scans
#   (fetch_bot_comment_retry_run_states): a retry cancelled before it started is
#   re-dispatched without waiting out the pending window and uses up none of
#   BOT_COMMENT_RETRY_MAX_ATTEMPTS, while a retry still queued or running holds
#   the PR's other retries. A run that cannot be identified or read keeps the
#   time-based behaviour.
#
# Unreplied bot review threads are retried too (#2046). A trusted reviewer bot's
#   review thread is processed only by a fix-reviews pass. When that pass is lost,
#   the thread keeps blocking the merge with no reply.
#   scan_pr_for_unreplied_bot_threads finds unresolved, non-outdated, bot-opened
#   threads with no reply from our automation, and dispatches one deduplicated
#   fix-reviews pass per PR (lib/bot-thread-retry.sh). Threads that exhaust their
#   attempts get a single visible notice, so the stall is never silent.
#
# A lost pr-review fix request is retried by the same scan. Its comment event starts
#   a fix-reviews pass, but that run can be superseded in the per-PR lane, or skip on
#   a hold label pr-review clears just after it posts. The scan treats an unanswered
#   request at the live head as one more unreplied thread (prfr_unanswered_node), so
#   one dispatch covers both and the same caps apply. It waits
#   BOT_THREAD_RETRY_PENDING_SEC first, since that pass may still be running.
#
# Each payload is gated on the target repo's own dev-lead.yml pin (#2086). The
#   sweep runs one release of scripts/ (this repo's pinned channel), but every
#   target parses a payload with dev-lead-intent.sh at its own pin. A payload
#   carrying a client_payload field that parser does not read is held back, with
#   a ::warning:: naming the field (lib/dispatch-channel-gate.sh); payloads every
#   release reads still reach older-pinned repos.
#
# QA Lead advisories are pulled too (#2487, ADR-0016). The QA Lead posts one
#   advisory as a PR opens, and on a dev-lead PR no pass read it.
#   scan_pr_for_qa_advisories finds an advisory with items and no
#   `dev-lead:advisory-disposition` reply on an open, unheld dev-lead PR, and
#   sends the existing review-changes retry, whose pass applies or declines each
#   item. A dispositioned advisory never dispatches again (lib/qa-advisory-retry.sh).
#   On `Escalate? yes` it adds dev-lead:needs-human, then records an escalated
#   disposition, and applies nothing. dev-lead:needs-human is a dev-lead hold,
#   not a merge gate (pr-review pauses only on needs-human-review), so the
#   advisory never blocks merge either way.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Escalation gate (#946): pr_has_escalation_label / NEEDS_HUMAN_REVIEW_LABEL.
# shellcheck source=lib/pr-automation-budget.sh
source "$SCRIPT_DIR/lib/pr-automation-budget.sh"
# Stale-disposition detector (#2008): maintainer_gate_stale_dispositions. Sourced
# only if not already loaded: its marker regex is readonly, and a caller (e.g.
# review-one-pr.sh via the advisory gate) may have sourced it before this script.
if [[ -z "${_MAINTAINER_GATE_AGENT_MARKERS:-}" ]]; then
  # shellcheck source=lib/maintainer-comment-gate.sh
  source "$SCRIPT_DIR/lib/maintainer-comment-gate.sh"
fi
# Undispositioned bot-comment retry decision + comment fetch (#2017).
# shellcheck source=lib/bot-comment-retry.sh
source "$SCRIPT_DIR/lib/bot-comment-retry.sh"
# Unreplied bot review-thread retry decision + thread fetch (#2046).
# shellcheck source=lib/bot-thread-retry.sh
source "$SCRIPT_DIR/lib/bot-thread-retry.sh"
# pr-review's unanswered fix request, evaluated as one more thread.
# shellcheck source=lib/pr-review-fix-request.sh
source "$SCRIPT_DIR/lib/pr-review-fix-request.sh"
# Per-target payload-field gate (#2086): dcg_init / dcg_payload_allowed / dcg_target_reads.
# shellcheck source=lib/dispatch-channel-gate.sh
source "$SCRIPT_DIR/lib/dispatch-channel-gate.sh"
# Budget poller log reader (#2139): bp_download_latest_log / bp_last_ok / bp_staleness.
# shellcheck source=lib/budget-poller.sh
source "$SCRIPT_DIR/lib/budget-poller.sh"
# QA Lead advisory pull (#2487, ADR-0016): qa_advisory_decisions and its markers.
# shellcheck source=lib/qa-advisory-retry.sh
source "$SCRIPT_DIR/lib/qa-advisory-retry.sh"
# Marker comments' visible line, and which ones are spent (#2200).
# shellcheck source=lib/retry-marker-comments.sh
source "$SCRIPT_DIR/lib/retry-marker-comments.sh"
# Merge-queue ejections: mqe_read_pr / mqe_decide and the markers.
# shellcheck source=lib/merge-queue-ejection.sh
source "$SCRIPT_DIR/lib/merge-queue-ejection.sh"
# Merge-queue reads (mq_pr_is_queued): a queue-unreadable hold is re-dispatched
# only once the sweep itself reads the PR as not queued.
# shellcheck source=lib/merge-queue-state.sh
source "$SCRIPT_DIR/lib/merge-queue-state.sh"

TARGET_ORG="${TARGET_ORG:-combsmith}"
DELEGATION_ORGS="${DELEGATION_ORGS:-}"
DISPATCH_DELAY_SEC="${DISPATCH_DELAY_SEC:-30}"
DRY_RUN="${DRY_RUN:-false}"
BOT_COMMENT_RETRY_CLAIM_SETTLE_SEC="${BOT_COMMENT_RETRY_CLAIM_SETTLE_SEC:-5}"
[[ "$BOT_COMMENT_RETRY_CLAIM_SETTLE_SEC" =~ ^[0-9]+$ ]] || BOT_COMMENT_RETRY_CLAIM_SETTLE_SEC=5
# Both waits let an eventually consistent listing catch up with a write this scan
# just made, so the run lookup (#2262) defaults to the claim settle.
BOT_COMMENT_RETRY_RUN_LOOKUP_WAIT_SEC="${BOT_COMMENT_RETRY_RUN_LOOKUP_WAIT_SEC:-$BOT_COMMENT_RETRY_CLAIM_SETTLE_SEC}"
[[ "$BOT_COMMENT_RETRY_RUN_LOOKUP_WAIT_SEC" =~ ^[0-9]+$ ]] \
  || BOT_COMMENT_RETRY_RUN_LOOKUP_WAIT_SEC="$BOT_COMMENT_RETRY_CLAIM_SETTLE_SEC"
BOT_COMMENT_RETRY_RUN_LOOKUP_TRIES="${BOT_COMMENT_RETRY_RUN_LOOKUP_TRIES:-3}"
[[ "$BOT_COMMENT_RETRY_RUN_LOOKUP_TRIES" =~ ^[0-9]+$ ]] || BOT_COMMENT_RETRY_RUN_LOOKUP_TRIES=3
# Each lookup waits up to TRIES x WAIT seconds. The retry workflow has a 30-minute
# limit, so past 20 minutes a dispatch records no run instead of waiting.
BOT_COMMENT_RETRY_RUN_LOOKUP_DEADLINE_SEC="${BOT_COMMENT_RETRY_RUN_LOOKUP_DEADLINE_SEC:-1200}"
[[ "$BOT_COMMENT_RETRY_RUN_LOOKUP_DEADLINE_SEC" =~ ^[0-9]+$ ]] || BOT_COMMENT_RETRY_RUN_LOOKUP_DEADLINE_SEC=1200

# CI_MARKER_PREFIX / REVIEWS_MARKER_PREFIX / ISSUE_MARKER_PREFIX: one definition
# shared with the budget breaker's marker reader (#2221), values unchanged.
# shellcheck source=lib/rate-limit-markers.sh
source "$SCRIPT_DIR/lib/rate-limit-markers.sh"

# Dispatch deduplication guard: prevents duplicate repository_dispatch calls
# when the event-first resume path and the safety-net cron arrive concurrently
# on the same PR. A guard marker is posted BEFORE dispatch; concurrent callers
# that see a recent guard skip instead of double-dispatching.
DISPATCH_GUARD_PREFIX="<!-- dev-lead-dispatch-guard sha="
DISPATCH_GUARD_WINDOW_SEC="${DISPATCH_GUARD_WINDOW_SEC:-600}"

# Issue-retry config (#781). MAX_ATTEMPTS matches dev-lead-fix-issue.sh and the
# auto-rebase-retry.sh convention: total attempts (initial + retries) before the
# issue is escalated to a human and skipped here.
MAX_ATTEMPTS="${MAX_ATTEMPTS:-3}"
HISTORY_UNAVAILABLE_MAX_RETRIES="${HISTORY_UNAVAILABLE_MAX_RETRIES:-3}"
[[ "$HISTORY_UNAVAILABLE_MAX_RETRIES" =~ ^[0-9]+$ ]] || HISTORY_UNAVAILABLE_MAX_RETRIES=3
PARTIAL_MAX_RETRIES="${PARTIAL_MAX_RETRIES:-3}"
[[ "$PARTIAL_MAX_RETRIES" =~ ^[0-9]+$ ]] || PARTIAL_MAX_RETRIES=3
# A pass skipped because its merge-queue state was unreadable posts a
# status=queue-unreadable hold (merge-queue-state.sh). The sweep re-dispatches it
# at most this many markers per head SHA and intent, then holds.
QUEUE_UNREADABLE_MAX_RETRIES="${QUEUE_UNREADABLE_MAX_RETRIES:-3}"
[[ "$QUEUE_UNREADABLE_MAX_RETRIES" =~ ^[0-9]+$ ]] || QUEUE_UNREADABLE_MAX_RETRIES=3
DEV_LEAD_LABEL="${DEV_LEAD_LABEL:-dev-lead}"
NEEDS_HUMAN_LABEL="${NEEDS_HUMAN_LABEL:-dev-lead:needs-human}"

# Intents whose context can be fully reconstructed at retry time.
# human-pr is included as a legacy alias for review-changes so that PRs already
# marked status=rate-limited with the old intent name are retried during migration.
# Order matters: a canonical intent comes before its legacy alias (review-changes
# before human-pr), so the sweep skips the alias once the canonical one is handled.
RETRYABLE_REVIEW_INTENTS="fix-reviews review-changes human-pr rebase"

# get_now_epoch: current UTC time as unix epoch (overridable for tests)
get_now_epoch() {
  if [[ -n "${NOW_ISO:-}" ]]; then
    date -u -d "$NOW_ISO" +%s 2>/dev/null || date -u +%s
  else
    date -u +%s
  fi
}

# is_reset_in_future <reset_iso>: returns 0 if reset time is still in the future
is_reset_in_future() {
  local reset_iso="$1"
  [[ -z "$reset_iso" ]] && return 1  # unknown reset = don't skip
  local reset_epoch
  reset_epoch=$(date -u -d "$reset_iso" +%s 2>/dev/null || echo 0)
  [ "$(get_now_epoch)" -lt "$reset_epoch" ]
}

# ── Budget hold (#2139) ─────────────────────────────────────────────────────
# The dry-run budget poller (#2029) is the one workflow holding the Claude
# token; it publishes each usage read as a `budget-poller-log` artifact. This
# cron reads that artifact once per run (budget_hold_init, from main) and holds
# status=rate-limited retries while the `session` or `weekly_all` window is at or
# above 100% with a future reset, until the later such reset. The rate-limit
# text is never parsed, and weekly_scoped (per-model, handled by model fallback)
# is never read. Every failure fails open: no hold, retry exactly as before.

# budget_hold_reset_epoch <iso>: epoch for an ISO-8601 reset with a date, a time
# and an optional Z/offset, or empty. date -d alone would also accept free text.
budget_hold_reset_epoch() {
  local iso="${1:-}"
  [[ "$iso" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?(Z|[+-][0-9]{2}:?[0-9]{2})?$ ]] || return 0
  date -u -d "$iso" +%s 2>/dev/null || true
}

# budget_hold_from_record <record_json> <now_epoch>: PURE apart from date. Echo
#   `hold <session|weekly|session+weekly> <reset ISO, UTC>` — exhausted window(s)
#       with a future reset; when both, the later reset;
#   `missing <window>` — no hold, and a window's percent, or an exhausted
#       window's reset, is absent or unparseable (fail open);
#   `none` — no window is exhausted with a future reset.
budget_hold_from_record() {
  local record="$1" now="$2" fields s_pct s_reset w_pct w_reset w pct reset epoch label="" until=0 missing=""
  fields=$(jq -r '[ (.session_pct | numbers | tostring) // "", (.session_resets_at | strings) // "",
                    (.weekly_all_pct | numbers | tostring) // "", (.weekly_all_resets_at | strings) // "" ]
                  | map(gsub("[|\n]"; " ")) | join("|")' <<< "$record" 2>/dev/null || true)
  IFS='|' read -r s_pct s_reset w_pct w_reset <<< "$fields"
  for w in session weekly_all; do
    if [[ "$w" = "session" ]]; then pct="$s_pct" reset="$s_reset"; else pct="$w_pct" reset="$w_reset"; fi
    if [[ -z "$pct" ]]; then
      missing="${missing:-$w}"
      continue
    fi
    [ "$pct" -ge 100 ] 2>/dev/null || continue
    epoch=$(budget_hold_reset_epoch "$reset")
    if ! [[ "$epoch" =~ ^[0-9]+$ ]]; then
      missing="${missing:-$w}"
      continue
    fi
    [ "$epoch" -gt "$now" ] || continue
    label="${label:+${label}+}${w%_all}"
    [ "$epoch" -gt "$until" ] && until="$epoch"
  done
  if [[ -n "$label" ]]; then
    printf 'hold %s %s\n' "$label" "$(date -u -d "@$until" +%Y-%m-%dT%H:%M:%SZ)"
  elif [[ -n "$missing" ]]; then
    printf 'missing %s\n' "$missing"
  else
    printf 'none\n'
  fi
}

# budget_hold_init: once per cron run, read the poller's latest log and set
# BUDGET_HOLD_UNTIL (empty = no hold) and BUDGET_HOLD_WINDOW. Logs exactly one
# greppable `retry-cron:` line. Never fails.
budget_hold_init() {
  BUDGET_HOLD_UNTIL=""
  BUDGET_HOLD_WINDOW=""
  local log rc=0 record state now verdict age_text reason=""
  now=$(get_now_epoch)
  log=$(mktemp) || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "retry-cron: budget hold fail-open (temp file unavailable), retrying as usual"
    return 0
  fi
  bp_download_latest_log "${BUDGET_POLLER_REPO:-combsmith/.github-private}" "$log" || rc=$?
  if [ "$rc" -eq 1 ]; then
    reason="no readable ${BUDGET_POLLER_ARTIFACT} artifact"
  elif [ "$rc" -ne 0 ]; then
    reason="artifact download error"
  else
    record=$(bp_last_ok "$log")
    state=$(bp_staleness "$log" "$now")
    if [[ -z "$record" ]]; then
      reason="no poll==ok record"
    elif [[ "$state" = "never" ]]; then
      reason="unparseable record"
    else
      age_text=$(bp_age_text "${state#* }")
      if [[ "${state%% *}" = "stale" ]]; then
        reason="stale record, poll ${age_text} old > $(bp_stale_hours)h"
      fi
    fi
  fi
  rm -f "$log"
  if [[ -n "$reason" ]]; then
    echo "retry-cron: budget hold fail-open (${reason}), retrying as usual"
    return 0
  fi

  verdict=$(budget_hold_from_record "$record" "$now")
  case "$verdict" in
    hold\ session+weekly\ *)
      BUDGET_HOLD_WINDOW="session+weekly"
      BUDGET_HOLD_UNTIL="${verdict##* }"
      echo "retry-cron: session and weekly windows exhausted, holding retries until ${BUDGET_HOLD_UNTIL} (poll ${age_text} old)"
      ;;
    hold\ *)
      BUDGET_HOLD_WINDOW="${verdict#* }"
      BUDGET_HOLD_WINDOW="${BUDGET_HOLD_WINDOW%% *}"
      BUDGET_HOLD_UNTIL="${verdict##* }"
      echo "retry-cron: ${BUDGET_HOLD_WINDOW} window exhausted, holding retries until ${BUDGET_HOLD_UNTIL} (poll ${age_text} old)"
      ;;
    missing\ *)
      echo "retry-cron: budget hold fail-open (${verdict#missing } window missing or unparseable, poll ${age_text} old), retrying as usual"
      ;;
    *)
      echo "retry-cron: no Claude window exhausted with a future reset (poll ${age_text} old), retrying as usual"
      ;;
  esac
  return 0
}

# budget_hold_active: 0 while the hold budget_hold_init found has not reset.
# No hold (or none read) is "not active", as an unknown reset is in
# is_reset_in_future.
budget_hold_active() {
  is_reset_in_future "${BUDGET_HOLD_UNTIL:-}"
}

# has_dispatch_guard <comments_json> <sha>
# Returns 0 when a dispatch guard for this SHA was posted within
# DISPATCH_GUARD_WINDOW_SEC seconds, indicating a concurrent caller already
# claimed dispatch for this PR and the current caller should skip.
has_dispatch_guard() {
  local comments_json="$1" sha="$2" now_epoch window
  now_epoch=$(get_now_epoch)
  window="${DISPATCH_GUARD_WINDOW_SEC:-600}"
  [[ "$window" =~ ^[0-9]+$ ]] || window=600
  # ANY matching guard counts (not just the first), and only one dated inside
  # [now - window, now]: a far-future `at=` must never hold retries off (#2046).
  echo "$comments_json" | jq -e \
    --arg pat "${DISPATCH_GUARD_PREFIX}${sha}" --argjson now "$now_epoch" --argjson win "$window" '
    [ .[] | strings | select(test($pat))
      | (capture("at=(?<t>[0-9T:Z-]+)")? | .t | try fromdateiso8601 catch null)
      | select(. != null) | ($now - .) | select(. >= 0 and . < $win) ]
    | length > 0' >/dev/null 2>&1
}

# post_dispatch_guard <repo> <pr_number> <sha>
# Posts a deduplication guard comment before dispatching. Skipped in DRY_RUN
# so tests stay clean; best-effort (failure is non-fatal).
post_dispatch_guard() {
  local repo="$1" pr_number="$2" sha="$3" now_iso
  [[ "${DRY_RUN:-false}" = "true" ]] && return 0
  now_iso="${NOW_ISO:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
  local body
  body=$(retry_marker_comment_body "${DISPATCH_GUARD_PREFIX}${sha} at=${now_iso} -->" \
    "starting an automatic retry at \`${sha:0:8}\`; other automatic retries wait for it.")
  gh api --method POST "repos/${repo}/issues/${pr_number}/comments" \
    -f body="$body" >/dev/null 2>&1 || true
}

# lookup_check_run_details <repo> <head_sha> <check_name>
# Returns JSON {id, details_url} for the most recent failed check matching
# check_name on head_sha, so the retry dispatch has full failure context.
# Without one it prints {"id":"","details_url":""} and a ::warning:: on stderr
# naming the repo and check: a retry without them cannot fetch the run's logs.
lookup_check_run_details() {
  local repo="$1" head_sha="$2" check_name="$3" raw out safe_name
  # `gh api --jq` takes no `--arg`, so filter the raw pages with jq, which also
  # keeps the check name out of the filter text. A commit can carry more than
  # 100 check runs, so every page is read. On an API error gh prints the error
  # body to stdout, so a `|| echo` fallback would be appended to it; replace the
  # output instead (an error body has no .check_runs, so jq fails).
  if ! raw=$(gh api --paginate "repos/${repo}/commits/${head_sha}/check-runs?per_page=100" 2>/dev/null) \
     || ! out=$(jq -sc --arg name "$check_name" \
       '[.[].check_runs[]]
        | map(select(.name == $name and .conclusion == "failure"))
        | sort_by(.completed_at)
        | last
        | {id: (.id // ""), details_url: (.details_url // "")}' \
       <<< "$raw" 2>/dev/null); then
    out='{"id":"","details_url":""}'
  fi
  if [[ "$out" == '{"id":"","details_url":""}' ]]; then
    # One line, bounded: the name lands inside a workflow command.
    safe_name=$(printf '%s' "$check_name" | tr -c '[:alnum:] ._()/-' ' ' | cut -c1-120)
    echo "::warning::dev-lead-retry: no failed check run '${safe_name}' found on ${repo}@${head_sha:0:8} (or check runs unreadable); the CI retry is sent without its id and details_url" >&2
  fi
  printf '%s\n' "$out"
}

# gh_api_list <repo> <path> <jq_filter>
# GETs a paginated list endpoint (repos/<repo>/<path>) and prints ONE JSON array:
# the pages, each mapped through <jq_filter> (which must yield an array), joined.
# On a failed call gh prints the API's error body to stdout (e.g. a GHSA
# temporary private fork answers 404 on /issues), so neither
# `|| echo "[]"` nor `jq -s add` is safe on the raw output. A failed call or a
# non-array page instead prints `[]`, emits a ::warning:: naming the repo, the
# endpoint and the API's error message (when the body has one), and returns 1,
# so one bad repo is visible but never aborts the sweep. Callers that may treat
# an unreadable list as empty append `|| true`.
gh_api_list() {
  local repo="$1" path="$2" filter="$3" raw out msg
  if raw=$(gh api --paginate "repos/${repo}/${path}" --jq "$filter" 2>/dev/null) \
     && out=$(jq -sc 'if all(type == "array") then add // [] else error("non-array page") end' \
          <<< "$raw" 2>/dev/null); then
    printf '%s\n' "$out"
    return 0
  fi
  # One line, bounded: the message lands inside a workflow command.
  msg=$(jq -rs '[.[] | objects | .message | strings] | last // empty' <<< "$raw" 2>/dev/null || true)
  msg=$(printf '%s' "$msg" | tr -c '[:alnum:] ._-' ' ' | cut -c1-120)
  echo "::warning::dev-lead-retry: GET repos/${repo}/${path%%\?*} failed or did not return a list${msg:+ (${msg})}; treating it as empty" >&2
  echo "[]"
  return 1
}

# dispatch_ci_retry <repo> <pr_number> <head_sha> <check_name> [comment_bodies_json]
# comment_bodies_json: our automation's comment bodies (scan_pr_for_rate_limits'
# comments_json). When one is dev-lead's action=fix-ci merge-queue ejection
# marker at this head, the retry re-sends the failed merge group's checks.
# All logging goes to stderr so the function's stdout (empty) stays clean
# when called from within a command substitution.
dispatch_ci_retry() {
  local repo="$1" pr_number="$2" head_sha="$3" check_name="${4:-CI failure}"
  echo "  -> dispatch ci-retry: repo=${repo} pr=${pr_number} sha=${head_sha:0:8} check=${check_name}" >&2
  if [[ "$DRY_RUN" = "true" ]]; then
    echo "  [dry-run] would dispatch dev-lead-ci-failure for PR ${pr_number} in ${repo}" >&2
    return 0
  fi

  # A fix-ci that dev-lead dispatched for a failed merge group: re-send the
  # group's failed checks. The PR head is usually green, so the lookup below
  # would find nothing, or a same-named failure from another run.
  local group_checks="" grc=1 group_path=0
  if _mqe_fixci_marker_at_head "${5:-[]}" "$head_sha"; then
    grc=0 group_path=1
    group_checks=$(_mqe_ci_retry_checks "$repo" "$pr_number" "$head_sha") || grc=$?
  fi
  if [[ "$grc" -eq 0 ]]; then
    dispatch_ci_checks_retry "$repo" "$pr_number" "$head_sha" "$group_checks"
    return
  elif [[ "$grc" -eq 2 ]]; then
    return 1
  elif [[ "$group_path" -eq 1 ]]; then
    # The marker sent this retry to the group, but that removal is no longer
    # the PR's latest queue event (re-added, or removed again since). A lookup
    # on the head would send a different, likely green, set of checks: stop.
    echo "  [skip] fix-ci retry: PR ${pr_number} in ${repo} — the failed-group removal dev-lead sent to fix-ci is no longer the latest queue event; not dispatching" >&2
    return 1
  fi

  # Look up the current check run to provide full failure context (details_url,
  # check run id) so fix-ci.sh can fetch logs and annotations for the retry.
  local run_details check_run_id details_url
  run_details=$(lookup_check_run_details "$repo" "$head_sha" "$check_name")
  check_run_id=$(echo "$run_details" | jq -r '.id // ""')
  details_url=$(echo "$run_details"  | jq -r '.details_url // ""')

  local payload
  payload=$(jq -n \
    --argjson pr_number "$pr_number" \
    --arg head_sha "$head_sha" \
    --arg repo "$repo" \
    --arg name "$check_name" \
    --arg details_url "$details_url" \
    --argjson check_run_id "$([[ -n "$check_run_id" ]] && echo "$check_run_id" || echo 'null')" \
    '{
      event_type: "dev-lead-ci-failure",
      client_payload: {
        pr_number: $pr_number,
        head_sha: $head_sha,
        repo: $repo,
        checks: [{name: $name, conclusion: "failure", details_url: $details_url,
                  app_slug: "github-actions", id: $check_run_id}]
      }
    }')
  # The target's pinned parser must read every field sent (#2086).
  dcg_payload_allowed "$repo" "$payload" || return 1
  if ! echo "$payload" | gh api --method POST "repos/${repo}/dispatches" --input - >/dev/null 2>&1; then
    echo "  [warn] dispatch failed for PR ${pr_number} in ${repo}" >&2
    return 1
  fi
}

# dispatch_reviews_retry <repo> <pr_number> <head_sha> <intent_type>
# All logging goes to stderr (same reason as dispatch_ci_retry above).
dispatch_reviews_retry() {
  local repo="$1" pr_number="$2" head_sha="$3" intent_type="$4"
  echo "  -> dispatch reviews-retry: repo=${repo} pr=${pr_number} sha=${head_sha:0:8} intent=${intent_type}" >&2
  if [[ "$DRY_RUN" = "true" ]]; then
    echo "  [dry-run] would dispatch dev-lead-reviews-retry for PR ${pr_number} in ${repo} intent=${intent_type}" >&2
    return 0
  fi
  local payload
  payload=$(jq -n \
    --argjson pr_number "$pr_number" \
    --arg head_sha "$head_sha" \
    --arg repo "$repo" \
    --arg intent_type "$intent_type" \
    '{
      event_type: "dev-lead-reviews-retry",
      client_payload: {
        pr_number: $pr_number,
        head_sha: $head_sha,
        repo: $repo,
        intent_type: $intent_type
      }
    }')
  # The target's pinned parser must read every field sent (#2086).
  dcg_payload_allowed "$repo" "$payload" || return 1
  if ! echo "$payload" | gh api --method POST "repos/${repo}/dispatches" --input - >/dev/null 2>&1; then
    echo "  [warn] dispatch failed for PR ${pr_number} in ${repo}" >&2
    return 1
  fi
}

# dispatch_issue_retry <repo> <issue_number> <attempt>
# Re-dispatches a failed initial issue implementation (#781). The reusable
# workflow's intent classifier (dev-lead-intent.sh) recognises the
# dev-lead-issue-retry type and routes it back to the `issue` intent.
# All logging goes to stderr (same reason as dispatch_ci_retry above).
dispatch_issue_retry() {
  local repo="$1" issue_number="$2" attempt="$3"
  echo "  -> dispatch issue-retry: repo=${repo} issue=${issue_number} attempt=${attempt}" >&2
  if [[ "$DRY_RUN" = "true" ]]; then
    echo "  [dry-run] would dispatch dev-lead-issue-retry for issue ${issue_number} in ${repo} attempt=${attempt}" >&2
    return 0
  fi
  local payload
  payload=$(jq -n \
    --argjson issue_number "$issue_number" \
    --arg repo "$repo" \
    --argjson attempt "$attempt" \
    '{
      event_type: "dev-lead-issue-retry",
      client_payload: {
        issue_number: $issue_number,
        repo: $repo,
        attempt: $attempt
      }
    }')
  # The target's pinned parser must read every field sent (#2086).
  dcg_payload_allowed "$repo" "$payload" || return 1
  if ! echo "$payload" | gh api --method POST "repos/${repo}/dispatches" --input - >/dev/null 2>&1; then
    echo "  [warn] dispatch failed for issue ${issue_number} in ${repo}" >&2
  fi
}

# fetch_pr_comment_nodes <repo> <pr_number>
#   Echo a JSON array of the PR's issue-comment nodes with the fields the #2008
#   stale-disposition check needs, including lastEditedAt, which the REST comments
#   API does not expose. Paginated GraphQL. Echoes nothing on any API failure, so
#   the caller never dispatches on a guess.
fetch_pr_comment_nodes() {
  local repo="$1" pr_number="$2" page nodes all="[]" has_next="true" cursor="" pages=0
  local -a cursor_args=()
  # shellcheck disable=SC2016  # GraphQL variables, not shell
  local q='query($owner:String!,$repo:String!,$pr:Int!,$cursor:String){repository(owner:$owner,name:$repo){pullRequest(number:$pr){comments(first:100,after:$cursor){pageInfo{hasNextPage endCursor} nodes{id author{login __typename} authorAssociation body createdAt isMinimized minimizedReason lastEditedAt}}}}}'
  while [[ "$has_next" = "true" ]]; do
    pages=$((pages + 1))
    [ "$pages" -le 50 ] || return 0
    page=$(gh api graphql -f query="$q" -F owner="${repo%%/*}" -F repo="${repo##*/}" \
      -F pr="$pr_number" "${cursor_args[@]}" 2>/dev/null) || return 0
    nodes=$(jq -c '.data.repository.pullRequest.comments.nodes // empty' <<< "$page" 2>/dev/null) || return 0
    [[ -n "$nodes" ]] || return 0
    all=$(jq -cn --argjson a "$all" --argjson b "$nodes" '$a + $b' 2>/dev/null) || return 0
    has_next=$(jq -r '.data.repository.pullRequest.comments.pageInfo.hasNextPage // false' <<< "$page" 2>/dev/null || echo false)
    cursor=$(jq -r '.data.repository.pullRequest.comments.pageInfo.endCursor // ""' <<< "$page" 2>/dev/null || echo "")
    [[ -n "$cursor" ]] || has_next="false"
    cursor_args=(-f "cursor=${cursor}")
  done
  # #3100: record whether a Codex summary's findings are all resolved.
  maintainer_gate_mark_codex_threads "$repo" "$pr_number" "$all"
}

# stale_disposition_needs_dispatch <comment_nodes_json> <pr_number>
#   0 when a fix-reviews pass should be dispatched for the #2008 edit re-open:
#   some bot comment was edited strictly after its latest dev-lead disposition
#   (maintainer_gate_stale_dispositions). The dedup is a disposition NEWER than
#   the edit (#2166), which drops the comment from that list. A fix-reviews run
#   marker after the edit is not proof the edit was handled: on
#   empower-personal-dashboard#65/#66/#67 passes ran after the edit, wrote no
#   fresh disposition, and that marker stopped every later dispatch.
#   Run markers only BOUND the retry. A fix-reviews pass for THIS PR
#   (`<!-- dev-lead-fix-reviews pr=<N> … intent=fix-reviews
#   status=<any>`) that started at/after the latest such edit counts
#   as one attempt. After STALE_DISPOSITION_MAX_PASSES (default 2) it returns 3:
#   hold for a human rather than spend a model run on every sweep. A new edit
#   starts a new count. A pass counts from when it STARTED (the marker's
#   read_at=, a lower bound on when it read the comments), not when its marker
#   was posted: a pass that began before the edit never saw the edited body. A
#   legacy marker without read_at= falls back to its createdAt. A pass's start
#   marker (`<!-- dev-lead-fix-reviews-start pr=<N> … intent=fix-reviews`, posted
#   before the model runs, #2247) counts too, so a pass that dies before its
#   terminal marker still uses up an attempt. Markers are counted by distinct
#   read_at, so a pass that posts both a start and a terminal marker counts once.
#   Only a marker from a trusted author (OWNER/MEMBER/COLLABORATOR, as dev-lead's
#   own markers are) counts, so an outside commenter cannot exhaust the cap.
#   A Codex summary whose review is still running is left out until it was last
#   edited CODEX_RUNNING_MAX_SEC (default 1800) ago (#3100): Codex edits it again
#   when the review ends, so a pass now would only write another stale disposition.
#   1 otherwise, including unreadable input (never dispatch on a guess). Pure
#   apart from reading the reviewer registry.
stale_disposition_needs_dispatch() {
  local nodes="$1" pr_number="$2" stale latest_edit later_runs running
  local running_max="${CODEX_RUNNING_MAX_SEC:-1800}"
  [[ "$running_max" =~ ^[0-9]+$ ]] || running_max=1800
  local max_passes="${STALE_DISPOSITION_MAX_PASSES:-2}"
  [[ "$max_passes" =~ ^[0-9]+$ ]] || max_passes=2
  [[ "$pr_number" =~ ^[0-9]+$ ]] || return 1
  stale=$(maintainer_gate_stale_dispositions "$nodes" "${BOT_USER:-donpetry-bot}") || return 1
  # An unreadable clock or state skips nothing.
  running=$(maintainer_gate_codex_running_ids "$nodes" "$(get_now_epoch || true)" "$running_max") || running='[]'
  latest_edit=$(jq -r --argjson running "$running" \
    'map(select(.id as $id | $running | index($id) | not) | .lastEditedAt) | max // ""' <<< "$stale" 2>/dev/null) || return 1
  [[ -n "$latest_edit" ]] || return 1
  later_runs=$(jq -r --arg e "$latest_edit" \
    --arg re "<!-- dev-lead-fix-reviews pr=${pr_number} [^>]*intent=fix-reviews status=" \
    --arg start "<!-- dev-lead-fix-reviews-start pr=${pr_number} [^>]*intent=fix-reviews[ >]" '
      [ .[] | objects
        | select((.authorAssociation // "") as $a | ["OWNER","MEMBER","COLLABORATOR"] | index($a) != null)
        | select((.body // "") | test($re) or test($start))
        | (.createdAt // "") as $posted
        | ([(.body // "") | capture("read_at=(?<r>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]+)?Z)") | .r] | first // $posted) as $seen
        | select(def n: sub("Z$"; "") | split(".") as $p | $p[0] + "." + (($p[1] // "") + "000000000")[0:9]; ($seen | n) >= ($e | n)) | $seen ] | unique | length' <<< "$nodes" 2>/dev/null) || return 1
  [[ "$later_runs" =~ ^[0-9]+$ ]] || return 1
  [ "$later_runs" -lt "$max_passes" ] || return 3
  return 0
}

# scan_pr_for_rate_limits <repo> <pr_number>
# Checks the PR's comments for rate-limited markers and dispatches retries.
# Prints only a single integer (retries dispatched) to stdout; all other
# output goes to stderr so callers can safely capture the count.
scan_pr_for_rate_limits() {
  local repo="$1" pr_number="$2"

  # Fetch the PR object once — we need both its HEAD SHA and its labels.
  local pr_obj
  pr_obj=$(gh api "repos/${repo}/pulls/${pr_number}" 2>/dev/null || echo '{}')

  local head_sha
  head_sha=$(jq -r '.head?.sha // empty' <<< "$pr_obj" 2>/dev/null || true)
  if [[ -z "$head_sha" ]]; then
    echo "  [warn] could not resolve HEAD SHA for PR ${pr_number} in ${repo} — skipping" >&2
    echo "0"
    return 0
  fi

  # Guard against dispatching on closed or merged PRs. A review or check event
  # can race with a PR close/merge, leaving a historical rate-limited marker
  # still eligible — we must not re-dispatch work for a non-open PR.
  local pr_state
  pr_state=$(jq -r '.state // empty' <<< "$pr_obj" 2>/dev/null || true)
  if [[ "$pr_state" != "open" ]]; then
    echo "  [skip] PR ${pr_number} in ${repo} is ${pr_state:-unknown} — not re-dispatching closed/merged PR" >&2
    echo "0"
    return 0
  fi

  # Stop-condition-before-acting (§6.2.1 timer contract). This safety-net cron and
  # the event-first resume bridge (scripts/dev-lead-resume.sh) share ONE gate,
  # pr_resume_suppressed, so the timer can never re-dispatch work the event path
  # would not (#1407 AC #3). It suppresses a PR that is human-gated
  # (needs-human-review, #946) OR that has exhausted its per-PR automation budget
  # (#926) — re-dispatching either would re-ignite the #860 "amplifier". We reuse
  # the already-fetched labels to avoid a redundant PR fetch.
  local labels_json
  labels_json=$(jq -c '[.labels[]?.name]' <<< "$pr_obj" 2>/dev/null || echo 'null')
  if pr_resume_suppressed "$pr_number" "$repo" "$labels_json"; then
    echo "0"
    return 0
  fi

  # Fetch our automation's comment bodies, paginating to ensure we don't miss
  # markers on busy PRs. Unreadable comments could hide a dispatch guard or an
  # unexpired rate-limit marker, so fail closed.
  local comments_json
  if ! comments_json=$(gh_api_list "$repo" "issues/${pr_number}/comments?per_page=100" \
    "$(retry_marker_bodies_jq)"); then
    echo "  [warn] could not read PR ${pr_number} comments in ${repo} — skipping (fail closed)" >&2
    echo "0"
    return 0
  fi

  # Deduplication guard: if a concurrent resume path already claimed dispatch
  # for this SHA, skip to prevent duplicate repository_dispatch calls (#1407).
  if has_dispatch_guard "$comments_json" "$head_sha"; then
    echo "  [skip] PR ${pr_number} SHA ${head_sha:0:8} has a recent dispatch guard — skipping to avoid duplicate" >&2
    echo "0"
    return 0
  fi
  local guard_posted=0

  local dispatched=0
  # Set when a rate-limit hold has not reset yet. A pass dispatched now would hit
  # the same limit, so the #2008 edit re-dispatch below waits for the reset too.
  local held=0

  # ── Check for fix-ci rate-limited marker on current HEAD SHA ──────────────
  local ci_pattern="${CI_MARKER_PREFIX}${head_sha} status=rate-limited"
  if echo "$comments_json" | jq -e --arg pat "$ci_pattern" '[.[] | select(. | test($pat))] | length > 0' >/dev/null 2>&1; then
    # Extract reset time from the marker (format: reset=<ISO>)
    local reset_time
    reset_time=$(echo "$comments_json" | jq -r \
      --arg pat "$ci_pattern" \
      '[.[] | select(. | test($pat))] | .[0] | capture("reset=(?<r>[0-9T:Z-]+)") | .r // ""' \
      2>/dev/null || true)

    if is_reset_in_future "$reset_time"; then
      echo "  [skip] fix-ci rate-limit for PR ${pr_number} not yet cleared (resets ${reset_time})" >&2
      held=1
    elif budget_hold_active; then
      echo "  [skip] fix-ci rate-limit for PR ${pr_number} held by the budget poller until ${BUDGET_HOLD_UNTIL}" >&2
      held=1
    else
      # Skip if a terminal marker was already posted for this SHA (prior retry succeeded)
      local terminal_pattern="${CI_MARKER_PREFIX}${head_sha} status=(applied|failed|no-changes)"
      if echo "$comments_json" | jq -e --arg pat "$terminal_pattern" '[.[] | select(. | test($pat))] | length > 0' >/dev/null 2>&1; then
        echo "  [skip] fix-ci already has terminal result for PR ${pr_number} SHA ${head_sha:0:8}" >&2
      else
        local check_name="CI failure"
        check_name=$(echo "$comments_json" | jq -r \
          --arg pat "$ci_pattern" \
          '[.[] | select(. | test($pat))] | .[0] | capture("check=(?<c>[^\\s\"<>]+)") | .c // "CI failure"' \
          2>/dev/null || echo "CI failure")
        # A retry the ejection marker sends to the merge group: settle whether
        # it can go before posting the guard. A removal that is no longer the
        # latest queue event, or that cannot be read, dispatches nothing, and a
        # guard posted for it would hold off the ejection step's own dispatch
        # (_mqe_has_guard) on every sweep.
        if _mqe_fixci_marker_at_head "$comments_json" "$head_sha" \
           && ! _mqe_ci_retry_checks "$repo" "$pr_number" "$head_sha" >/dev/null; then
          echo "  [skip] fix-ci retry for PR ${pr_number}: its failed-group removal is not current or cannot be read — no dispatch, no guard" >&2
        else
          if [ "$guard_posted" -eq 0 ]; then
            post_dispatch_guard "$repo" "$pr_number" "$head_sha"
            guard_posted=1
          fi
          # Count only a dispatch that was accepted: the caller gives a PR with no
          # dispatch this scan to the bot-comment retry (#2017), so a failed call must
          # not read as "this PR's one dispatch is used".
          if dispatch_ci_retry "$repo" "$pr_number" "$head_sha" "$check_name" "$comments_json"; then
            dispatched=$(( dispatched + 1 ))
          fi
        fi
      fi
    fi
  fi

  # ── Check for retryable fix-reviews hold markers on HEAD SHA ───────────────
  # Only intents that can reconstruct their full context from the PR at retry
  # time. on-mention is excluded: its USER_INSTRUCTION cannot be recovered from
  # the PR's current state. fix-bot-comment is retried per comment (by node id)
  # by scan_pr_for_undispositioned_bot_comments instead (#2017).
  # Both hold tokens are retryable (#1568): status=rate-limited (genuine quota) and
  # status=blocked (non-quota PR blockers). Matching both keeps re-dispatch behaviour
  # unchanged and leaves pre-#1568 status=rate-limited blocked markers parseable.
  # Canonical intents already handled this tick. A legacy alias (human-pr) that
  # normalizes to one of them is skipped: the canonical pass already applied its
  # backoff, queue read and retry limits, and dispatching it again would bypass them.
  local handled_intents=" "
  for intent_type in $RETRYABLE_REVIEW_INTENTS; do
    local reviews_pattern="${REVIEWS_MARKER_PREFIX}${pr_number} sha=${head_sha} intent=${intent_type} status=(rate-limited|blocked|history-unavailable|queue-unreadable|partial)"
    if echo "$comments_json" | jq -e --arg pat "$reviews_pattern" '[.[] | select(. | test($pat))] | length > 0' >/dev/null 2>&1; then
      local canonical_intent="${intent_type}"
      [[ "$canonical_intent" = "human-pr" ]] && canonical_intent="review-changes"
      if [[ "$canonical_intent" != "$intent_type" ]] && [[ "$handled_intents" == *" ${canonical_intent} "* ]]; then
        echo "  [skip] ${intent_type} hold on PR ${pr_number}: handled as ${canonical_intent} this tick" >&2
        continue
      fi
      handled_intents+="${canonical_intent} "
      local reset_time
      reset_time=$(echo "$comments_json" | jq -r \
        --arg pat "$reviews_pattern" \
        '[.[] | select(. | test($pat))] | last | capture("reset=(?<r>[0-9T:Z-]+)") | .r // ""' \
        2>/dev/null || true)

      if is_reset_in_future "$reset_time"; then
        echo "  [skip] ${intent_type} rate-limit for PR ${pr_number} not yet cleared (resets ${reset_time})" >&2
        held=1
        continue
      fi

      # Budget hold (#2139): only when the newest hold marker is a quota one.
      local hold_status
      hold_status=$(jq -r --arg pat "$reviews_pattern" \
        '[.[] | select(test($pat))] | last | capture("status=(?<s>[a-z-]+)") | .s // ""' \
        <<< "$comments_json" 2>/dev/null || true)
      if [[ "$hold_status" = "rate-limited" ]] && budget_hold_active; then
        echo "  [skip] ${intent_type} rate-limit for PR ${pr_number} held by the budget poller until ${BUDGET_HOLD_UNTIL}" >&2
        held=1
        continue
      fi

      # Bound infrastructure-failure retries: a remote that cannot be deepened
      # posts a history-unavailable marker per run, with no reset time. After
      # HISTORY_UNAVAILABLE_MAX_RETRIES markers on this SHA, hold instead of
      # dispatching again. These runs are separate from rebase-conflict
      # exhaustion; a new head SHA starts a fresh count.
      local history_count
      history_count=$(echo "$comments_json" | jq -r --arg hpat "${REVIEWS_MARKER_PREFIX}${pr_number} sha=${head_sha} intent=${intent_type} status=history-unavailable" \
        '[.[] | select(test($hpat))] | length' 2>/dev/null || echo 0)
      if [[ "$history_count" =~ ^[0-9]+$ ]] && [ "$history_count" -ge "$HISTORY_UNAVAILABLE_MAX_RETRIES" ]; then
        echo "  [skip] ${intent_type} history-unavailable ${history_count}x for PR ${pr_number} SHA ${head_sha:0:8} — holding (infrastructure failure, retry limit ${HISTORY_UNAVAILABLE_MAX_RETRIES})" >&2
        continue
      fi

      # Normalize legacy intent aliases to their canonical names before checking
      # terminal markers and dispatching. "human-pr" was renamed to "review-changes";
      # dev-lead-intent.sh rewrites human-pr → review-changes, so the retried run
      # posts terminal markers as intent=review-changes, not intent=human-pr.
      # Without normalization here the terminal check never matches and the same
      # SHA is re-dispatched on every cron cycle indefinitely.
      local dispatch_intent="${intent_type}"
      [[ "$dispatch_intent" = "human-pr" ]] && dispatch_intent="review-changes"

      # Skip if a terminal marker was already posted (prior retry ran to completion)
      # Check this BEFORE the partial count so a newer terminal marker prevents
      # hold/escalation, even if there are partial markers after an older terminal.
      local reviews_terminal="${REVIEWS_MARKER_PREFIX}${pr_number} sha=${head_sha} intent=${dispatch_intent} status=(applied|no-changes|failed|unrelated-histories)"
      # A terminal marker older than a later status=history-unavailable,
      # status=queue-unreadable or status=partial marker is stale (the pass
      # failed, was skipped, or could not re-open a comment, after it), so it
      # must not mask the retry. Comments are
      # chronological; compare positions.
      local history_pattern="${REVIEWS_MARKER_PREFIX}${pr_number} sha=${head_sha} intent=${dispatch_intent} status=history-unavailable"
      local partial_pattern="${REVIEWS_MARKER_PREFIX}${pr_number} sha=${head_sha} intent=${dispatch_intent} status=partial"
      local queue_pattern="${REVIEWS_MARKER_PREFIX}${pr_number} sha=${head_sha} intent=${dispatch_intent} status=queue-unreadable"
      if echo "$comments_json" | jq -e --arg pat "$reviews_terminal" --arg hpat "$history_pattern" --arg ppat "$partial_pattern" --arg qpat "$queue_pattern" '
          to_entries as $e
          | ([$e[] | select(.value | test($pat)) | .key] | max) as $t
          | ([$e[] | select(.value | test($hpat)) | .key] | max) as $h
          | ([$e[] | select(.value | test($ppat)) | .key] | max) as $p
          | ([$e[] | select(.value | test($qpat)) | .key] | max) as $q
          | $t != null and ($h == null or $h < $t) and ($p == null or $p < $t) and ($q == null or $q < $t)' >/dev/null 2>&1; then
        echo "  [skip] ${intent_type} already has terminal result for PR ${pr_number} SHA ${head_sha:0:8}" >&2
        continue
      fi

      # Bound persistent partial results (a comment that cannot be re-opened posts
      # a partial marker every pass): hold after PARTIAL_MAX_RETRIES on this SHA
      # instead of re-running the engine. A new head SHA starts a fresh count.
      local done_pattern="${REVIEWS_MARKER_PREFIX}${pr_number} sha=${head_sha} intent=${dispatch_intent} status=(applied|no-changes)"
      local partial_count
      # Only count partial markers positioned after the latest completed marker,
      # so a completed pass (e.g. human-triggered) resets the retry budget.
      partial_count=$(echo "$comments_json" | jq -r \
        --arg ppat "$partial_pattern" --arg tpat "$done_pattern" \
        'to_entries as $e
         | ([$e[] | select(.value | test($tpat)) | .key] | max // -1) as $t
         | [$e[] | select(.key > $t and (.value | test($ppat)))] | length' 2>/dev/null || echo 0)
      if [[ "$partial_count" =~ ^[0-9]+$ ]] && [ "$partial_count" -ge "$PARTIAL_MAX_RETRIES" ]; then
        echo "::warning::${intent_type} partial ${partial_count}x for PR ${pr_number} SHA ${head_sha:0:8} — holding for a human (persistent failure, retry limit ${PARTIAL_MAX_RETRIES})" >&2
        # Hold the PR for the rest of the scan so the #2008 stale-disposition
        # dispatch below cannot re-run the engine, and escalate to a human.
        held=1
        pr_automation_escalate "$pr_number" "$repo" >&2 || true
        continue
      fi

      # A pass skipped because its merge-queue state was unreadable (MQ2f ruling):
      # bounded per head and intent, and re-dispatched only when the sweep itself
      # reads the PR as not queued. Queued means handled; unreadable means wait
      # for the next tick, with no new marker.
      if [[ "$hold_status" = "queue-unreadable" ]]; then
        local qu_count qu_rc=0
        qu_count=$(echo "$comments_json" | jq -r --arg qpat "${REVIEWS_MARKER_PREFIX}${pr_number} sha=${head_sha} intent=${dispatch_intent} status=queue-unreadable" \
          '[.[] | select(test($qpat))] | length' 2>/dev/null || echo 0)
        if [[ "$qu_count" =~ ^[0-9]+$ ]] && [ "$qu_count" -ge "$QUEUE_UNREADABLE_MAX_RETRIES" ]; then
          echo "::warning::${intent_type} queue-unreadable ${qu_count}x for PR ${pr_number} SHA ${head_sha:0:8} — holding (merge-queue state unreadable, retry limit ${QUEUE_UNREADABLE_MAX_RETRIES}); a new commit or a re-dispatch runs it again" >&2
          held=1
          continue
        fi
        mq_pr_is_queued "$repo" "$pr_number" || qu_rc=$?
        if [[ "$qu_rc" -eq 0 ]]; then
          echo "  [skip] ${intent_type} queue-unreadable hold on PR ${pr_number}: the PR is in the merge queue now — handled, not re-dispatching" >&2
          held=1
          continue
        elif [[ "$qu_rc" -ne 1 ]]; then
          echo "  [skip] ${intent_type} queue-unreadable hold on PR ${pr_number}: could not read its merge-queue state either — next tick" >&2
          held=1
          continue
        fi
      fi

      if [ "$guard_posted" -eq 0 ]; then
        post_dispatch_guard "$repo" "$pr_number" "$head_sha"
        guard_posted=1
      fi
      if dispatch_reviews_retry "$repo" "$pr_number" "$head_sha" "$dispatch_intent"; then
        dispatched=$(( dispatched + 1 ))
      fi
    fi
  done

  # ── #2008: a bot comment edited after its dev-lead disposition ─────────────
  # dev-lead never sees comment edits, so re-dispatch a fix-reviews pass to
  # re-disposition the current body. This runs only when nothing else was
  # dispatched (that pass would see the edit too) and no rate-limit hold is still
  # active, and is deduplicated against fix-reviews runs that already ran after
  # the edit.
  if [ "$dispatched" -eq 0 ] && [ "$held" -eq 0 ]; then
    local comment_nodes
    comment_nodes=$(fetch_pr_comment_nodes "$repo" "$pr_number")
    local stale_rc=1
    if [[ -n "$comment_nodes" ]]; then
      if stale_disposition_needs_dispatch "$comment_nodes" "$pr_number"; then
        stale_rc=0
      else
        stale_rc=$?
      fi
    fi
    if [ "$stale_rc" -eq 0 ]; then
      echo "  [stale-disposition] PR ${pr_number}: a bot comment was edited after its dev-lead disposition — re-dispatching fix-reviews (#2008)" >&2
      if [ "$guard_posted" -eq 0 ]; then
        post_dispatch_guard "$repo" "$pr_number" "$head_sha"
        guard_posted=1
      fi
      if dispatch_reviews_retry "$repo" "$pr_number" "$head_sha" "fix-reviews"; then
        dispatched=$(( dispatched + 1 ))
      fi
    elif [ "$stale_rc" -eq 3 ]; then
      echo "::warning::PR ${pr_number} in ${repo}: a bot comment edited after its dev-lead disposition still has no fresh disposition after ${STALE_DISPOSITION_MAX_PASSES:-2} fix-reviews pass(es) since the edit — not re-dispatching; needs a human (#2166)" >&2
      local max_passes="${STALE_DISPOSITION_MAX_PASSES:-2}"
      local hold_marker="<!-- dev-lead-stale-disposition-hold pr=${pr_number} sha=${head_sha} max_passes=${max_passes} -->"
      if ! echo "$comments_json" | jq -e --arg pat "dev-lead-stale-disposition-hold pr=${pr_number}" '.[] | select(test($pat))' >/dev/null 2>&1; then
        if [[ "$DRY_RUN" != "true" ]]; then
          gh api --method POST "repos/${repo}/issues/${pr_number}/comments" \
            -f body="**dev-lead: stale bot comment disposition needs human action**

A bot comment on this PR was edited after dev-lead dispositioned it, and ${max_passes} fix-reviews pass(es) since the edit wrote no fresh disposition. Automatic retries have stopped.

This blocks pr-review's approval (its comment gate reports \`undispositioned-pr-comment\`). It is not a branch-protection block.

A maintainer can:
- re-dispatch dev-lead for that comment: \`repository_dispatch\` \`dev-lead-reviews-retry\` with \`intent_type=fix-bot-comment\`, \`pr_number\`, \`head_sha\` and the comment's \`comment_node_id\`; or
- review the PR and merge it by hand.

An \`@dev-lead\` mention from the owner account does not start a pass (#2027).

$hold_marker" >/dev/null 2>&1 || true
        fi
      fi
    fi
  fi

  echo "$dispatched"
}

# withdraw_bot_comment_retry_marker <repo> <marker_id>
# Deletes a retry marker this scan posted but did not dispatch over. Best effort:
# a marker left behind reads as a pending retry and holds the comment for the
# BOT_COMMENT_RETRY_PENDING_SEC window, so a failed delete surfaces as a warning.
withdraw_bot_comment_retry_marker() {
  local repo="$1" marker_id="$2"
  [[ -n "$marker_id" ]] || return 0
  if ! gh api -X DELETE "repos/${repo}/issues/comments/${marker_id}" >/dev/null 2>&1; then
    echo "  ::warning::bot-comment retry: could not withdraw retry marker ${marker_id} in ${repo} — it holds the comment as retry-pending until BOT_COMMENT_RETRY_PENDING_SEC passes" >&2
  fi
}

# The client_payload keys dispatch_bot_comment_retry sends, so the scan can check
# the target reads them (#2086) BEFORE it posts a retry marker. Keep in step with
# the payload below (tests/dev-lead/unit/test_dispatch_channel_gate.bats checks).
BOT_COMMENT_RETRY_FIELDS=(pr_number head_sha repo intent_type comment_node_id)

# dispatch_bot_comment_retry <repo> <pr_number> <head_sha> <comment_node_id>
# Re-dispatches a fix-bot-comment pass for ONE bot comment (#2017). Reuses the
# dev-lead-reviews-retry type every caller stub already subscribes to, so no stub
# change is needed. The payload carries only the comment's node id — never its
# body — so the pass re-reads the comment's current body by id.
# All logging goes to stderr (same reason as dispatch_ci_retry above).
dispatch_bot_comment_retry() {
  local repo="$1" pr_number="$2" head_sha="$3" comment_node_id="$4"
  echo "  -> dispatch bot-comment-retry: repo=${repo} pr=${pr_number} comment=${comment_node_id}" >&2
  if [[ "$DRY_RUN" = "true" ]]; then
    echo "  [dry-run] would dispatch dev-lead-reviews-retry for PR ${pr_number} in ${repo} intent=fix-bot-comment comment=${comment_node_id}" >&2
    return 0
  fi
  local payload
  payload=$(jq -n \
    --argjson pr_number "$pr_number" \
    --arg head_sha "$head_sha" \
    --arg repo "$repo" \
    --arg comment_node_id "$comment_node_id" \
    '{
      event_type: "dev-lead-reviews-retry",
      client_payload: {
        pr_number: $pr_number,
        head_sha: $head_sha,
        repo: $repo,
        intent_type: "fix-bot-comment",
        comment_node_id: $comment_node_id
      }
    }')
  # The target's pinned parser must read every field sent (#2086).
  dcg_payload_allowed "$repo" "$payload" || return 1
  if ! echo "$payload" | gh api --method POST "repos/${repo}/dispatches" --input - >/dev/null 2>&1; then
    echo "  [warn] dispatch failed for PR ${pr_number} in ${repo}" >&2
    return 1
  fi
}

# bot_comment_retry_body <comment_id> <version> <attempt> <now_iso> [run_id]
# The bot-comment retry marker with its visible line (#2200). Posting it and
# recording the run id on it (an edit of the whole body) both use this.
bot_comment_retry_body() {
  retry_marker_comment_body "$(bcr_retry_marker "$@")" \
    "automatic retry for an unanswered bot comment (attempt ${3})."
}

# record_bot_comment_retry_run <repo> <pr_number> <marker_id> <comment_id> <version> <attempt> <marker_at_iso> <since_iso>
# Finds the workflow run the dispatch just created and records it on the retry
# marker as `run=<id>` (#2262), so a later scan can tell a retry that was
# cancelled before it started from one that is queued or running.
# repository_dispatch returns no run id, and a run that has not started exposes
# no payload, so the run is paired by what the API does expose: the dev-lead
# caller stub's repository_dispatch runs, titled with the retry's event type,
# created at/after <since_iso> (bcr_pick_dispatched_run). It is recorded ONLY when
# two looks in a row show the same single such run: another PR's retry can be
# listed before this dispatch's own run is, and one look would record that run.
# None after the tries, a candidate seen only on the last look, more than one
# (another retry reached this repo in the same seconds) or any API failure
# records nothing, and the marker keeps the time-based behaviour. The second
# look narrows that race, it does not close it: a run of ours that is listed
# later than both looks, or never, still leaves the other run as the only one.
# Past BOT_COMMENT_RETRY_RUN_LOOKUP_DEADLINE_SEC it does not look at all.
# The marker is EDITED, never re-posted: the caller stub subscribes to
# issue_comment `created` only, so an edit starts no run in the PR's lane. A new
# comment would, and that run would cancel the retry just dispatched.
# Best effort: it never fails the scan. All logging goes to stderr.
record_bot_comment_retry_run() {
  local repo="$1" pr_number="$2" marker_id="$3" cid="$4" version="$5" attempt="$6"
  local marker_at="$7" since="$8"
  local try listing pick count run_id="" candidate="" seen=""
  [[ "$marker_id" =~ ^[0-9]+$ ]] || return 0
  if [ "$SECONDS" -ge "$BOT_COMMENT_RETRY_RUN_LOOKUP_DEADLINE_SEC" ]; then
    echo "  [warn] bot-comment retry: this scan has run ${SECONDS}s, past the ${BOT_COMMENT_RETRY_RUN_LOOKUP_DEADLINE_SEC}s limit for run lookups — not waiting for PR ${pr_number}'s retry run in ${repo}, so the retry marker records none" >&2
    return 0
  fi
  for (( try = 1; try <= BOT_COMMENT_RETRY_RUN_LOOKUP_TRIES; try++ )); do
    if [ "$BOT_COMMENT_RETRY_RUN_LOOKUP_WAIT_SEC" -gt 0 ]; then
      sleep "$BOT_COMMENT_RETRY_RUN_LOOKUP_WAIT_SEC"
    fi
    # An unreadable listing is not "no run": stop, and say which read failed.
    if ! listing=$(gh api --method GET "repos/${repo}/actions/runs" \
           -f event=repository_dispatch -f "created=>=${since}" -f per_page=100 2>/dev/null) \
       || ! pick=$(bcr_pick_dispatched_run "$listing" "$since") \
       || ! count=$(jq -er '.count | numbers' <<< "$pick" 2>/dev/null); then
      echo "  ::warning::bot-comment retry: could not read the Actions runs of ${repo} to find the run dispatched for PR ${pr_number} — the retry marker records no run and keeps the time-based pending window" >&2
      return 0
    fi
    if [ "$count" -gt 1 ]; then
      echo "  [warn] bot-comment retry: ${count} ${BCR_RETRY_EVENT_TYPE} runs started in ${repo} since ${since} — cannot tell which is PR ${pr_number}'s, so the retry marker records none" >&2
      return 0
    fi
    candidate=""
    if [ "$count" -eq 1 ]; then
      candidate=$(jq -r '.id // empty' <<< "$pick" 2>/dev/null || true)
    fi
    # The same single candidate on two looks in a row is the run to record.
    if [[ -n "$candidate" ]] && [[ "$candidate" = "$seen" ]]; then
      run_id="$candidate"
      break
    fi
    seen="$candidate"
  done
  if [[ ! "$run_id" =~ ^[0-9]+$ ]] && [[ -n "$seen" ]]; then
    echo "  [warn] bot-comment retry: ${BCR_RETRY_EVENT_TYPE} run ${seen} in ${repo} was the only candidate for PR ${pr_number} on the last of ${BOT_COMMENT_RETRY_RUN_LOOKUP_TRIES} look(s) and could not be confirmed by a second — the retry marker records none" >&2
    return 0
  fi
  if [[ ! "$run_id" =~ ^[0-9]+$ ]]; then
    echo "  [warn] bot-comment retry: no ${BCR_RETRY_EVENT_TYPE} run appeared in ${repo} for PR ${pr_number} after ${BOT_COMMENT_RETRY_RUN_LOOKUP_TRIES} look(s) — the retry marker records no run" >&2
    return 0
  fi
  if ! gh api --method PATCH "repos/${repo}/issues/comments/${marker_id}" \
       -f body="$(bot_comment_retry_body "$cid" "$version" "$attempt" "$marker_at" "$run_id")" >/dev/null 2>&1; then
    echo "  ::warning::bot-comment retry: could not record Actions run ${run_id} on retry marker ${marker_id} in ${repo} — the marker keeps the time-based pending window" >&2
    return 0
  fi
  echo "  [run] bot-comment ${cid} on PR ${pr_number}: retry attempt ${attempt} is Actions run ${run_id}" >&2
}

# fetch_bot_comment_retry_run_states <repo> <run_ids_json>
# Reads from the Actions API the state of each run a retry marker recorded, and
# echoes the {"<run id>": {status, conclusion, started}} map bcr_retry_decisions
# takes (#2262). A cancelled run's jobs are read too: only a run in which no job
# ran a step counts as lost. A run that cannot be read is LEFT OUT of the map and
# named in a ::warning::, so its retry keeps the time-based pending window and
# its attempt — an API error is never read as "cancelled".
# Always returns 0 and echoes a JSON object. All logging goes to stderr.
fetch_bot_comment_retry_run_states() {
  local repo="$1" ids_json="$2" out='{}' id run jobs state next
  while IFS= read -r id; do
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    if ! run=$(gh api "repos/${repo}/actions/runs/${id}" 2>/dev/null </dev/null); then
      echo "  ::warning::bot-comment retry: could not read Actions run ${id} in ${repo} — its retry keeps the time-based pending window (an unreadable run is never treated as cancelled)" >&2
      continue
    fi
    jobs=""
    if jq -e '.status == "completed" and .conclusion == "cancelled"' <<< "$run" >/dev/null 2>&1; then
      if ! jobs=$(gh api "repos/${repo}/actions/runs/${id}/jobs?per_page=100" 2>/dev/null </dev/null); then
        echo "  ::warning::bot-comment retry: could not read the jobs of cancelled Actions run ${id} in ${repo} — its retry keeps the time-based pending window (whether it started is unknown)" >&2
        jobs=""
      fi
    fi
    if ! state=$(bcr_run_state "$id" "$run" "$jobs"); then
      echo "  ::warning::bot-comment retry: Actions run ${id} in ${repo} did not read back as a repository_dispatch run — its retry keeps the time-based pending window" >&2
      continue
    fi
    if jq -e '.status == "completed" and .conclusion == "cancelled" and .started == false' \
         <<< "$state" >/dev/null 2>&1; then
      echo "  [lost] bot-comment retry: Actions run ${id} in ${repo} was cancelled before it started" >&2
    fi
    if next=$(jq -ce --arg id "$id" --argjson s "$state" '. + {($id): $s}' <<< "$out" 2>/dev/null); then
      out="$next"
    fi
  done < <(jq -r '.[]? | strings' <<< "$ids_json" 2>/dev/null || true)
  printf '%s\n' "$out"
}

# dev_lead_identity: dev-lead's acting login, from its persona manifest — NOT
# BOT_USER, which is pr-review's identity when pr-review calls this scan (#2017).
# DEV_LEAD_USER overrides; don-petry is the same fail-safe default the dev-lead
# workflow uses.
dev_lead_identity() {
  if [[ -z "${DEV_LEAD_USER:-}" ]]; then
    DEV_LEAD_USER=$(bash "$SCRIPT_DIR/lib/resolve-persona-identity.sh" dev-lead \
      "$SCRIPT_DIR/../personas" account 2>/dev/null || true)
    DEV_LEAD_USER="${DEV_LEAD_USER:-don-petry}"
  fi
  printf '%s' "$DEV_LEAD_USER"
}

# pr_review_identity: pr-review's acting login (it posts this scan's retry markers
# when its gate verdict runs the scan, #2017). PR_REVIEW_USER overrides;
# donpetry-bot is the pr-review workflow's own fallback.
pr_review_identity() {
  if [[ -z "${PR_REVIEW_USER:-}" ]]; then
    PR_REVIEW_USER=$(bash "$SCRIPT_DIR/lib/resolve-persona-identity.sh" pr-review \
      "$SCRIPT_DIR/../personas" account 2>/dev/null || true)
    PR_REVIEW_USER="${PR_REVIEW_USER:-donpetry-bot}"
  fi
  printf '%s' "$PR_REVIEW_USER"
}

# bcr_automation_logins: the comma-separated logins whose markers the bot-comment
# retry trusts — only our own automation. Each must be a plain GitHub login
# (it is also spliced into a --jq filter); anything else is dropped.
bcr_automation_logins() {
  local l out=""
  for l in "$(dev_lead_identity)" "$(pr_review_identity)"; do
    [[ "$l" =~ ^[A-Za-z0-9][A-Za-z0-9-]*(\[bot\])?$ ]] || continue
    out="${out:+${out},}${l}"
  done
  printf '%s' "$out"
}

# retry_marker_bodies_jq: the --jq filter for the bodies of comments our own
# automation wrote. A retry marker is an instruction to re-run a pass, so a marker
# in anyone else's comment is ignored, as are their dispatch guards and results.
retry_marker_bodies_jq() {
  printf '[.[] | select(("%s" | split(",")) as $a | .user.login as $l | $a | index($l)) | .body]' \
    "$(bcr_automation_logins)"
}

# scan_pr_for_undispositioned_bot_comments <repo> <pr_number>
# Finds registered reviewer-bot issue comments on an open dev-lead PR that have
# no covering disposition and are not cleared by info_status_pattern, and
# dispatches a fix-bot-comment retry for the OLDEST one (#2017). At most one
# dispatch per PR per scan: every retry lands in the same per-PR concurrency lane,
# where a second dispatch would supersede the first while it is still pending —
# the exact loss this scan exists to recover. Remaining comments are picked up on
# later scans. Dedup (pending / completed / edited / attempt cap) lives in the
# pure bcr_retry_decisions, which is also told what the Actions API says about
# the runs earlier retries recorded on their markers (#2262): a run cancelled
# before it started is not a pending retry, and a run still queued or running
# holds every comment on the PR. Prints only the number of dispatches to stdout; all
# other output goes to stderr. Fails closed (0 dispatches) on any read failure.
# It never minimizes anything: the pass posts a disposition, which the harness
# verifies as usual.
scan_pr_for_undispositioned_bot_comments() {
  local repo="$1" pr_number="$2"

  local pr_obj
  pr_obj=$(gh api "repos/${repo}/pulls/${pr_number}" 2>/dev/null || echo '{}')
  local pr_state head_sha head_repo pr_author
  pr_state=$(jq -r '.state // empty' <<< "$pr_obj" 2>/dev/null || true)
  head_sha=$(jq -r '.head?.sha // empty' <<< "$pr_obj" 2>/dev/null || true)
  head_repo=$(jq -r '.head?.repo?.full_name // empty' <<< "$pr_obj" 2>/dev/null || true)
  pr_author=$(jq -r '.user?.login // empty' <<< "$pr_obj" 2>/dev/null || true)
  if [[ "$pr_state" != "open" ]]; then
    echo "  [skip] bot-comment retry: PR ${pr_number} in ${repo} is ${pr_state:-unknown}" >&2
    echo "0"; return 0
  fi
  # Authorship gate (#1311), mirrored from dev-lead-intent.sh (which re-checks it
  # on the retried event): fix-bot-comment only acts on PRs dev-lead authored.
  # Ownership is the PR's AUTHOR plus a same-repository head — never the branch
  # name, which any contributor can choose (a fork's `dev-lead/issue-*` branch
  # must not buy write-capable automation).
  if [[ -z "$pr_author" ]] || [[ "$pr_author" != "$(dev_lead_identity)" ]] \
     || [[ "$head_repo" != "$repo" ]]; then
    echo "0"; return 0
  fi
  local labels_json
  labels_json=$(jq -c '[.labels[]?.name]' <<< "$pr_obj" 2>/dev/null || echo 'null')
  if pr_resume_suppressed "$pr_number" "$repo" "$labels_json"; then
    echo "0"; return 0
  fi

  local comments
  if ! comments=$(bcr_fetch_pr_comments "$repo" "$pr_number"); then
    echo "  [warn] bot-comment retry: could not read PR ${pr_number} comments in ${repo} — skipping (fail closed)" >&2
    echo "0"; return 0
  fi
  # A run another path queued moments ago for this head (dev-lead-resume.sh or the
  # rate-limit sweep posts the guard first) is still pending in the per-PR lane; a
  # second dispatch now would supersede it (#2046). Defer to it.
  # Only a guard our own automation posted counts, so a PR commenter cannot pause it.
  if has_dispatch_guard "$(jq -c --arg a "$(bcr_automation_logins)" '
        ($a | split(",") | map(sub("\\[bot\\]$"; ""))) as $L
        | [ .[] | objects | select(((.author.login // "") | sub("\\[bot\\]$"; "")) as $l | $L | index($l) != null)
            | .body // empty ]' <<< "$comments" 2>/dev/null || echo '[]')" "$head_sha"; then
    echo "  [skip] bot-comment retry: PR ${pr_number} SHA ${head_sha:0:8} has a recent dispatch guard — not superseding it" >&2
    echo "0"; return 0
  fi

  local trusted="${TRUSTED_BOTS:-}"
  if [[ -z "$trusted" ]]; then
    trusted=$( (
      # shellcheck source=lib/reviewer-sources.sh
      source "$SCRIPT_DIR/lib/reviewer-sources.sh" && reviewer_sources_trusted_bots_csv
    ) 2>/dev/null || true)
  fi
  if [[ -z "$trusted" ]]; then
    echo "  [warn] bot-comment retry: no trusted reviewer bots resolved — skipping" >&2
    echo "0"; return 0
  fi

  local automation
  automation=$(bcr_automation_logins)
  local info_patterns now_epoch
  info_patterns=$(_maintainer_gate_info_patterns_json) || true
  now_epoch=$(get_now_epoch) || true
  # #3100: a Codex summary whose review is still running is left out, as the
  # stale-disposition scan does, until it was last edited CODEX_RUNNING_MAX_SEC
  # ago: Codex edits it again when the review ends. Other comments still run.
  # An unreadable clock or state leaves every comment in.
  local running_max="${CODEX_RUNNING_MAX_SEC:-1800}" running_ids filtered
  [[ "$running_max" =~ ^[0-9]+$ ]] || running_max=1800
  if running_ids=$(maintainer_gate_codex_running_ids "$comments" "$now_epoch" "$running_max" 2>/dev/null) \
     && jq -e 'length > 0' <<< "$running_ids" >/dev/null 2>&1 \
     && filtered=$(jq -c --argjson r "$running_ids" \
          'map(select((type != "object") or ((.id // "") as $id | $r | index($id) | not)))' <<< "$comments" 2>/dev/null); then
    echo "  [skip] bot-comment retry: Codex review still running on PR ${pr_number} — leaving its summary out" >&2
    comments="$filtered"
  fi
  # #2262: an earlier retry's run can be cancelled in the PR's lane before it
  # starts. Read the runs recorded on the retry markers whose state could change
  # a decision. Every unreadable step leaves the map without that run, which is
  # the time-based behaviour.
  local run_ids run_states='{}'
  if run_ids=$(bcr_retry_run_ids "$comments" "$trusted" "$info_patterns" "$now_epoch" "$automation") \
     && jq -e 'length > 0' <<< "$run_ids" >/dev/null 2>&1; then
    run_states=$(fetch_bot_comment_retry_run_states "$repo" "$run_ids") || run_states='{}'
  fi
  local decisions
  if ! decisions=$(bcr_retry_decisions "$comments" "$trusted" \
       "$info_patterns" "$now_epoch" "$automation" "$run_states"); then
    echo "  [warn] bot-comment retry: could not evaluate PR ${pr_number} comments — skipping (fail closed)" >&2
    echo "0"; return 0
  fi

  if ! jq -r --arg pr "$pr_number" '.[] | select(.decision == "skip")
         | "  [skip] bot-comment \(.id) (\(.login)) on PR \($pr): \(.reason)"' \
       <<< "$decisions" >&2; then
    echo "  [warn] bot-comment retry: could not render skip decisions for PR ${pr_number}" >&2
  fi

  local pick cid version attempt now_iso
  pick=$(jq -c 'first(.[] | select(.decision == "dispatch")) // empty' <<< "$decisions")
  if [[ -z "$pick" ]]; then
    echo "0"; return 0
  fi
  cid=$(jq -r '.id' <<< "$pick")
  version=$(jq -r '.version' <<< "$pick")
  attempt=$(jq -r '.attempt' <<< "$pick")
  # These are spliced into the marker body and the claim's --jq filter below.
  if [[ ! "$cid" =~ ^[-A-Za-z0-9_+/=]+$ ]] || [[ ! "$attempt" =~ ^[0-9]+$ ]] \
     || [[ ! "$version" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z$ ]]; then
    echo "  [warn] bot-comment retry: unexpected comment id/version/attempt on PR ${pr_number} — not dispatching" >&2
    echo "0"; return 0
  fi
  now_iso="${NOW_ISO:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
  echo "  [retry] bot-comment ${cid} ($(jq -r '.login' <<< "$pick")) on PR ${pr_number}: undispositioned → fix-bot-comment attempt ${attempt}" >&2

  # A target pinned to a parser that drops comment_node_id would fail the run
  # (#2050); hold before the marker, which would block the comment for the whole
  # pending window (#2086).
  if ! dcg_target_reads "$repo" "${BOT_COMMENT_RETRY_FIELDS[@]}"; then
    echo "0"; return 0
  fi

  # Record the attempt BEFORE dispatching so a concurrent caller (the cron and
  # pr-review's gate verdict) sees it as pending and does not duplicate it.
  local marker_id=""
  if [[ "$DRY_RUN" != "true" ]]; then
    if ! marker_id=$(gh api --method POST "repos/${repo}/issues/${pr_number}/comments" \
         -f body="$(bot_comment_retry_body "$cid" "$version" "$attempt" "$now_iso")" \
         --jq '.id // empty' 2>/dev/null); then
      echo "  [warn] bot-comment retry: could not record the retry marker on PR ${pr_number} — not dispatching (dedup unavailable)" >&2
      echo "0"; return 0
    fi
    if [[ ! "$marker_id" =~ ^[0-9]+$ ]]; then
      # Posted, but its id is unreadable: it can be neither verified nor withdrawn.
      echo "  [warn] bot-comment retry: the retry marker's id on PR ${pr_number} is unreadable — not dispatching (fail closed)" >&2
      echo "0"; return 0
    fi
    # Two concurrent scans can both have seen no marker. Keep only the earliest
    # marker for this comment version AND attempt; the loser withdraws and does
    # not dispatch. Scoped to the attempt so a lost run's expired attempt-N marker
    # never wins against the attempt-N+1 retry that replaces it, and to markers
    # our own automation posted with a trusted association — exactly the markers
    # bcr_retry_decisions counts — so a commenter pasting matching text cannot
    # make every scan back off.
    #
    # This is a best-effort claim, not a lock: the listing is eventually
    # consistent, so the re-list waits BOT_COMMENT_RETRY_CLAIM_SETTLE_SEC for a
    # concurrent scan's marker to become visible. If two scans still each see only
    # their own marker, both dispatch. The residual cost is bounded: the per-PR
    # lane does not cancel in progress, the second pass re-checks the comment's
    # disposition at run time, and both markers count toward the attempt limits.
    local marker_ids first_marker logins_jq
    # Compared without a `[bot]` suffix, as bcr_retry_decisions does (REST keeps
    # the suffix on an App login; GraphQL omits it).
    logins_jq=$(jq -cn --arg a "$automation" '$a | split(",") | map(sub("\\[bot\\]$"; ""))')
    if [ "$BOT_COMMENT_RETRY_CLAIM_SETTLE_SEC" -gt 0 ]; then
      sleep "$BOT_COMMENT_RETRY_CLAIM_SETTLE_SEC"
    fi
    if ! marker_ids=$(gh api --paginate "repos/${repo}/issues/${pr_number}/comments?per_page=100" \
      --jq '.[] | select((.user.login // "" | sub("\\[bot\\]$"; "")) as $l | '"${logins_jq}"' | index($l) != null)
            | select((.author_association // "") as $a | ["OWNER","MEMBER","COLLABORATOR"] | index($a) != null)
            | select((.body // "") | contains("dev-lead-bot-comment-retry id='"${cid}"' version='"${version}"' attempt='"${attempt}"' ")) | .id' \
      2>/dev/null); then
      echo "  [warn] bot-comment retry: could not re-read retry markers on PR ${pr_number} — withdrawing and not dispatching (fail closed)" >&2
      withdraw_bot_comment_retry_marker "$repo" "$marker_id"
      echo "0"; return 0
    fi
    first_marker=$(printf '%s\n' "$marker_ids" | grep -E '^[0-9]+$' | sort -n | head -n1 || true)
    if [[ -z "$first_marker" ]]; then
      # Our own marker is not among the trusted ones: this scan posts under an
      # identity (or association) bcr_retry_decisions does not count, so its
      # markers could never hold a retry pending or count an attempt — every scan
      # would dispatch again. Fail closed rather than dispatch without dedup.
      echo "  ::warning::bot-comment retry: the retry marker on PR ${pr_number} was posted by an identity the retry dedup does not trust (expected one of: ${automation}) — withdrawing and not dispatching" >&2
      withdraw_bot_comment_retry_marker "$repo" "$marker_id"
      echo "0"; return 0
    fi
    # A thread-retry marker posted concurrently shares the per-PR lane: the
    # earliest in-window one wins, so both kinds cannot each dispatch.
    local sib_pending sib_first sib_raw
    sib_pending="${BOT_THREAD_RETRY_PENDING_SEC:-9000}"
    [[ "$sib_pending" =~ ^[0-9]+$ ]] || sib_pending=9000
    if ! sib_raw=$(gh api --paginate "repos/${repo}/issues/${pr_number}/comments?per_page=100" \
      --jq '.[] | select((.user.login // "" | sub("\\[bot\\]$"; "")) as $l | '"${logins_jq}"' | index($l) != null)
            | select((.author_association // "") as $a | ["OWNER","MEMBER","COLLABORATOR"] | index($a) != null)
            | select((.body // "") | contains("<!-- dev-lead-bot-thread-retry threads="))
            | {id, created_at}' 2>/dev/null) \
      || ! sib_first=$(printf '%s\n' "$sib_raw" | jq -rs --argjson now "$(get_now_epoch)" --argjson pending "$sib_pending" '
        [ .[] | objects | select((.id | type) == "number")
          | select($now - ((.created_at // "") | (try fromdateiso8601 catch 0)) < $pending) | .id ]
        | min // empty' 2>/dev/null); then
      echo "  [warn] bot-comment retry: could not re-read thread retry markers on PR ${pr_number} — withdrawing and not dispatching (fail closed)" >&2
      withdraw_bot_comment_retry_marker "$repo" "$marker_id"
      echo "0"; return 0
    fi
    if [[ "$sib_first" =~ ^[0-9]+$ ]] && [ "$sib_first" -lt "$marker_id" ]; then
      echo "  [skip] bot-comment ${cid} on PR ${pr_number}: a concurrent thread retry already recorded a retry" >&2
      withdraw_bot_comment_retry_marker "$repo" "$marker_id"
      echo "0"; return 0
    fi
    if [[ "$first_marker" != "$marker_id" ]]; then
      echo "  [skip] bot-comment ${cid} on PR ${pr_number}: a concurrent scan already recorded a retry" >&2
      withdraw_bot_comment_retry_marker "$repo" "$marker_id"
      echo "0"; return 0
    fi
  fi
  # The run this dispatch creates cannot predate it. Two seconds of allowance
  # cover a runner clock slightly ahead of GitHub's (run times have 1 s
  # resolution); a wider window would only add other PRs' runs as candidates.
  local dispatch_since=""
  dispatch_since=$(date -u -d "@$(( $(get_now_epoch) - 2 ))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || dispatch_since=""
  if ! dispatch_bot_comment_retry "$repo" "$pr_number" "$head_sha" "$cid"; then
    # Nothing was dispatched, so withdraw the marker — left in place it would read
    # as a pending retry and block the next attempt for the whole pending window.
    withdraw_bot_comment_retry_marker "$repo" "$marker_id"
    echo "0"; return 0
  fi
  if [[ "$DRY_RUN" != "true" ]]; then
    if [[ -n "$dispatch_since" ]]; then
      record_bot_comment_retry_run "$repo" "$pr_number" "$marker_id" "$cid" "$version" \
        "$attempt" "$now_iso" "$dispatch_since" || true
    else
      echo "  ::warning::bot-comment retry: could not compute the dispatch time for PR ${pr_number} in ${repo} — the retry marker records no run and keeps the time-based pending window" >&2
    fi
  fi
  echo "1"
}

# post_bot_thread_exhausted_notice <repo> <pr_number> <decisions_json>
# Surfaces threads whose retries ran out (#2046). Without the notice the stall
# would be silent: the thread keeps blocking the merge and the sweep stops
# retrying it. Posts ONE comment naming every newly exhausted thread. Its hidden
# marker lists their ids, so a later scan never repeats the notice for them.
# Best effort.
post_bot_thread_exhausted_notice() {
  local repo="$1" pr_number="$2" decisions="$3" ids list body
  ids=$(jq -r '.exhausted_unnoticed | join(",")' <<< "$decisions" 2>/dev/null || true)
  [[ -n "$ids" ]] || return 0
  if [[ ! "$ids" =~ ^[-A-Za-z0-9_+/=,]+$ ]]; then
    echo "  [warn] bot-thread retry: unexpected thread ids on PR ${pr_number} — not posting the exhaustion notice" >&2
    return 0
  fi
  echo "  [exhausted] bot-thread retry on PR ${pr_number}: retries exhausted for ${ids} — posting notice" >&2
  [[ "$DRY_RUN" = "true" ]] && return 0
  list=$(jq -r '.exhausted_unnoticed as $n | .threads[] | select(.id as $i | $n | index($i) != null)
      | "- `\(.path // "?"):\(.line // "?")` (\(.login))"' <<< "$decisions" 2>/dev/null || true)
  local has_threads
  has_threads=$(jq -r '.exhausted_unnoticed as $n | any(.threads[] | select(.id as $i | $n | index($i) != null); .path != "pr-review fix request")' <<< "$decisions" 2>/dev/null || false)
  if [[ "$has_threads" == "true" ]]; then
    body="**dev-lead: bot review threads still unprocessed after automatic retries**

dev-lead retried the fix-reviews pass for these trusted-bot review threads (or pr-review fix requests), but none of them received a dev-lead reply. An unresolved thread blocks the merge (\`required_review_thread_resolution\`), so a maintainer needs to address or resolve it. A fix request is not a thread and cannot be resolved: make the change it asks for. Or @mention dev-lead to try again:

${list}

$(btr_exhausted_marker "$ids")"
  else
    body="**dev-lead: pr-review fix requests still unprocessed after automatic retries**

dev-lead retried the fix-reviews pass for these pr-review fix requests, but none of them received a dev-lead reply. These are not review threads and do not block the merge. Make the changes they ask for, or @mention dev-lead to try again:

${list}

$(btr_exhausted_marker "$ids")"
  fi
  if ! gh api --method POST "repos/${repo}/issues/${pr_number}/comments" -f body="$body" >/dev/null 2>&1; then
    echo "  ::warning::bot-thread retry: could not post the exhaustion notice on PR ${pr_number} in ${repo}" >&2
  fi
}

# scan_pr_for_unreplied_bot_threads <repo> <pr_number>
# Finds unresolved, non-outdated review threads on an open dev-lead PR that a
# trusted reviewer bot opened and our automation never replied to. If any is past
# the grace period, it dispatches ONE fix-reviews retry for the PR (#2046). The
# pass enumerates every unresolved thread (open-review-threads.sh), so one
# dispatch covers them all. A second would supersede the first in the per-PR
# lane. Dedup (pending, rate limit, attempt caps) lives in the pure
# btr_retry_decisions. The claim marker is posted before the dispatch, so this
# cron and pr-review's gate hook never both dispatch. Threads that run out of
# attempts get one visible notice. Prints only the number of dispatches to
# stdout; all other output goes to stderr. Fails closed (0 dispatches) on any
# read failure. It never replies to or resolves a thread.
scan_pr_for_unreplied_bot_threads() {
  local repo="$1" pr_number="$2"

  local pr_obj
  pr_obj=$(gh api "repos/${repo}/pulls/${pr_number}" 2>/dev/null || echo '{}')
  local pr_state head_sha head_repo pr_author
  pr_state=$(jq -r '.state // empty' <<< "$pr_obj" 2>/dev/null || true)
  head_sha=$(jq -r '.head?.sha // empty' <<< "$pr_obj" 2>/dev/null || true)
  head_repo=$(jq -r '.head?.repo?.full_name // empty' <<< "$pr_obj" 2>/dev/null || true)
  pr_author=$(jq -r '.user?.login // empty' <<< "$pr_obj" 2>/dev/null || true)
  if [[ "$pr_state" != "open" ]]; then
    echo "  [skip] bot-thread retry: PR ${pr_number} in ${repo} is ${pr_state:-unknown}" >&2
    echo "0"; return 0
  fi
  if [[ -z "$head_sha" ]]; then
    echo "  [warn] bot-thread retry: could not resolve HEAD SHA for PR ${pr_number} in ${repo} — skipping" >&2
    echo "0"; return 0
  fi
  # Authorship gate (#1311), as in the bot-comment retry: fix-reviews only pushes
  # to PRs dev-lead authored, with a same-repository head.
  if [[ -z "$pr_author" ]] || [[ "$pr_author" != "$(dev_lead_identity)" ]] \
     || [[ "$head_repo" != "$repo" ]]; then
    echo "0"; return 0
  fi
  local labels_json
  labels_json=$(jq -c '[.labels[]?.name]' <<< "$pr_obj" 2>/dev/null || echo 'null')
  if pr_resume_suppressed "$pr_number" "$repo" "$labels_json"; then
    echo "0"; return 0
  fi

  local threads comments
  if ! threads=$(btr_fetch_pr_threads "$repo" "$pr_number"); then
    echo "  [warn] bot-thread retry: could not read PR ${pr_number} review threads in ${repo} — skipping (fail closed)" >&2
    echo "0"; return 0
  fi
  if ! comments=$(bcr_fetch_pr_comments "$repo" "$pr_number"); then
    echo "  [warn] bot-thread retry: could not read PR ${pr_number} comments in ${repo} — skipping (fail closed)" >&2
    echo "0"; return 0
  fi
  # A run another path queued moments ago for this head (dev-lead-resume.sh or the
  # rate-limit sweep posts the guard first) is still pending in the per-PR lane; a
  # second dispatch now would supersede it (#2046). Defer to it.
  # Only a guard our own automation posted counts, so a PR commenter cannot pause it.
  if has_dispatch_guard "$(jq -c --arg a "$(bcr_automation_logins)" '
        ($a | split(",") | map(sub("\\[bot\\]$"; ""))) as $L
        | [ .[] | objects | select(((.author.login // "") | sub("\\[bot\\]$"; "")) as $l | $L | index($l) != null)
            | .body // empty ]' <<< "$comments" 2>/dev/null || echo '[]')" "$head_sha"; then
    echo "  [skip] bot-thread retry: PR ${pr_number} SHA ${head_sha:0:8} has a recent dispatch guard — not superseding it" >&2
    echo "0"; return 0
  fi

  local trusted="${TRUSTED_BOTS:-}"
  if [[ -z "$trusted" ]]; then
    trusted=$( (
      # shellcheck source=lib/reviewer-sources.sh
      source "$SCRIPT_DIR/lib/reviewer-sources.sh" && reviewer_sources_trusted_bots_csv
    ) 2>/dev/null || true)
  fi
  if [[ -z "$trusted" ]]; then
    echo "  [warn] bot-thread retry: no trusted reviewer bots resolved — skipping" >&2
    echo "0"; return 0
  fi

  # An unanswered pr-review fix request joins the threads: the same pass handles it.
  # Its login is trusted for this node only; pr-review's own review threads are
  # opened by a User account, which btr_retry_decisions never makes a candidate.
  # Unreadable input adds nothing and the threads are still scanned.
  local fix_request="" pr_review_login
  pr_review_login=$(pr_review_identity)
  if ! fix_request=$(prfr_unanswered_node "$comments" "$pr_review_login" "$head_sha" "$pr_number" "$pr_author"); then
    echo "  [warn] bot-thread retry: could not check PR ${pr_number} for an unanswered pr-review fix request" >&2
    fix_request=""
  fi
  # The request's own comment event starts a pass, which can outlast the threads'
  # short grace and leaves no marker until it ends. So the request gets the same
  # window as a dispatched retry before its pass counts as lost.
  local event_window="${BOT_THREAD_RETRY_PENDING_SEC:-9000}"
  [[ "$event_window" =~ ^[0-9]+$ ]] || event_window=9000
  if [[ -n "$fix_request" ]] && jq -e --argjson now "$(get_now_epoch)" --argjson w "$event_window" '
       $now - (.comments.nodes[0].createdAt | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) < $w' \
       <<< "$fix_request" >/dev/null 2>&1; then
    echo "  [skip] bot-thread retry: the pr-review fix request on PR ${pr_number} may still have its pass running" >&2
    echo "0"; return 0
  fi
  if [[ -n "$fix_request" ]]; then
    threads=$(printf '%s\n%s\n' "$threads" "$fix_request" | jq -sc '.[0] + [.[1]]')
    trusted="${trusted},${pr_review_login}"
  fi

  local automation decisions now_epoch
  automation=$(bcr_automation_logins)
  now_epoch=$(get_now_epoch)
  if ! decisions=$(btr_retry_decisions "$threads" "$comments" "$trusted" "$now_epoch" "$automation"); then
    echo "  [warn] bot-thread retry: could not evaluate PR ${pr_number} review threads — skipping (fail closed)" >&2
    echo "0"; return 0
  fi

  if ! jq -r --arg pr "$pr_number" '.threads[] | select(.decision == "skip")
         | "  [skip] bot-thread \(.id) (\(.login)) on PR \($pr): \(.reason)"' \
       <<< "$decisions" >&2; then
    echo "  [warn] bot-thread retry: could not render skip decisions for PR ${pr_number}" >&2
  fi

  local ids attempt now_iso
  ids=$(jq -r '.dispatch | join(",")' <<< "$decisions")
  if [[ -z "$ids" ]]; then
    # Only when nothing is dispatched: a fix-reviews pass covers EVERY unresolved
    # thread, the exhausted ones included, so a notice posted alongside a dispatch
    # could go stale while its marker blocks a corrected one.
    post_bot_thread_exhausted_notice "$repo" "$pr_number" "$decisions"
    echo "0"; return 0
  fi
  attempt=$(jq -r '.attempt' <<< "$decisions")
  # Spliced into the marker body below.
  if [[ ! "$ids" =~ ^[-A-Za-z0-9_+/=,]+$ ]] || [[ ! "$attempt" =~ ^[0-9]+$ ]]; then
    echo "  [warn] bot-thread retry: unexpected thread ids/attempt on PR ${pr_number} — not dispatching" >&2
    post_bot_thread_exhausted_notice "$repo" "$pr_number" "$decisions"  # nothing was dispatched
    echo "0"; return 0
  fi
  now_iso="${NOW_ISO:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
  echo "  [retry] bot-thread(s) ${ids} on PR ${pr_number}: unreplied → fix-reviews attempt ${attempt}" >&2

  # Record the attempt BEFORE dispatching, so a concurrent caller (this cron or
  # pr-review's gate hook) sees it as pending and does not dispatch again.
  local marker_id="" marker_body
  marker_body=$(retry_marker_comment_body "$(btr_retry_marker "$ids" "$attempt" "$now_iso")" \
    "automatic retry for unanswered review feedback (attempt ${attempt}).")
  if [[ "$DRY_RUN" != "true" ]]; then
    if ! marker_id=$(gh api --method POST "repos/${repo}/issues/${pr_number}/comments" \
         -f body="$marker_body" \
         --jq '.id // empty' 2>/dev/null); then
      echo "  [warn] bot-thread retry: could not record the retry marker on PR ${pr_number} — not dispatching (dedup unavailable)" >&2
      post_bot_thread_exhausted_notice "$repo" "$pr_number" "$decisions"  # nothing was dispatched
      echo "0"; return 0
    fi
    if [[ ! "$marker_id" =~ ^[0-9]+$ ]]; then
      echo "  [warn] bot-thread retry: the retry marker's id on PR ${pr_number} is unreadable — not dispatching (fail closed)" >&2
      post_bot_thread_exhausted_notice "$repo" "$pr_number" "$decisions"  # nothing was dispatched
      echo "0"; return 0
    fi
    # Two concurrent scans can both have seen no pending marker. The earliest
    # trusted retry marker (thread or bot-comment: they share one per-PR lane,
    # and scan_pr_for_undispositioned_bot_comments arbitrates against this kind
    # too) inside the pending window wins. The decision
    # above found none pending, so any other in-window marker was posted
    # concurrently. An expired marker from a lost run is outside the window and
    # never beats this claim. As with the bot-comment retry this is a best-effort
    # claim, not a lock (the listing is eventually consistent).
    local listing first_marker logins_jq pending
    pending="${BOT_THREAD_RETRY_PENDING_SEC:-9000}"
    [[ "$pending" =~ ^[0-9]+$ ]] || pending=9000
    logins_jq=$(jq -cn --arg a "$automation" '$a | split(",") | map(sub("\\[bot\\]$"; ""))')
    if [ "$BOT_COMMENT_RETRY_CLAIM_SETTLE_SEC" -gt 0 ]; then
      sleep "$BOT_COMMENT_RETRY_CLAIM_SETTLE_SEC"
    fi
    if ! listing=$(gh api --paginate "repos/${repo}/issues/${pr_number}/comments?per_page=100" \
      --jq '.[] | select((.user.login // "" | sub("\\[bot\\]$"; "")) as $l | '"${logins_jq}"' | index($l) != null)
            | select((.author_association // "") as $a | ["OWNER","MEMBER","COLLABORATOR"] | index($a) != null)
            | select((.body // "") | (contains("<!-- dev-lead-bot-thread-retry threads=") or contains("<!-- dev-lead-bot-comment-retry id=")))
            | {id, created_at}' \
      2>/dev/null); then
      echo "  [warn] bot-thread retry: could not re-read retry markers on PR ${pr_number} — withdrawing and not dispatching (fail closed)" >&2
      withdraw_bot_comment_retry_marker "$repo" "$marker_id"
      post_bot_thread_exhausted_notice "$repo" "$pr_number" "$decisions"  # nothing was dispatched
      echo "0"; return 0
    fi
    first_marker=$(printf '%s\n' "$listing" | jq -rs --argjson now "$now_epoch" --argjson pending "$pending" '
        [ .[] | objects | select((.id | type) == "number")
          | select($now - ((.created_at // "") | (try fromdateiso8601 catch 0)) < $pending) | .id ]
        | min // empty' 2>/dev/null || true)
    if [[ -z "$first_marker" ]]; then
      echo "  ::warning::bot-thread retry: the retry marker on PR ${pr_number} was posted by an identity the retry dedup does not trust (expected one of: ${automation}) — withdrawing and not dispatching" >&2
      withdraw_bot_comment_retry_marker "$repo" "$marker_id"
      post_bot_thread_exhausted_notice "$repo" "$pr_number" "$decisions"  # nothing was dispatched
      echo "0"; return 0
    fi
    if [[ "$first_marker" != "$marker_id" ]]; then
      echo "  [skip] bot-thread retry on PR ${pr_number}: a concurrent scan already recorded a retry" >&2
      withdraw_bot_comment_retry_marker "$repo" "$marker_id"
      echo "0"; return 0
    fi
  fi
  if ! dispatch_reviews_retry "$repo" "$pr_number" "$head_sha" "fix-reviews"; then
    withdraw_bot_comment_retry_marker "$repo" "$marker_id"
    post_bot_thread_exhausted_notice "$repo" "$pr_number" "$decisions"  # nothing was dispatched
    echo "0"; return 0
  fi
  echo "1"
}

# qa_comment_trusted <automation_csv> <login> <association> — succeeds when a
# comment this scan posted came back under one of our automation logins with a
# trusted association, the test the next scan applies (qa_ours) before it counts
# a marker or disposition.
qa_comment_trusted() {
  jq -e -n --arg a "$1" --arg l "$2" --arg assoc "$3" \
    '(($a | split(",") | map(sub("\\[bot\\]$"; ""))) | index($l | sub("\\[bot\\]$"; "")) != null)
     and (["OWNER","MEMBER","COLLABORATOR"] | index($assoc) != null)' >/dev/null 2>&1
}

# qa_hold_pr <repo> <pr_number> — add $NEEDS_HUMAN_LABEL, the dev-lead hold that
# makes later scans skip the PR (pr_resume_suppressed). Returns 1 with a
# ::warning:: when the label cannot be added.
qa_hold_pr() {
  local repo="$1" pr_number="$2"
  if gh api -X POST "repos/${repo}/issues/${pr_number}/labels" -f "labels[]=${NEEDS_HUMAN_LABEL}" >/dev/null 2>&1; then
    return 0
  fi
  echo "  ::warning::qa-advisory retry: could not add ${NEEDS_HUMAN_LABEL} to PR ${pr_number} in ${repo}" >&2
  return 1
}

# qa_withdraw_comment <repo> <pr_number> <comment_id> — withdraw a comment this
# scan posted (a retry marker or an escalated disposition). If the delete fails,
# the comment stays and a later scan could post another beside it, so the PR is
# held with $NEEDS_HUMAN_LABEL and later scans skip it: comments cannot pile up
# (cubic PRRT_kwDOR9SdIs624XGB, L27 Q3). Returns 1 when the delete failed.
qa_withdraw_comment() {
  local repo="$1" pr_number="$2" comment_id="$3"
  [[ -n "$comment_id" ]] || return 0
  if gh api -X DELETE "repos/${repo}/issues/comments/${comment_id}" >/dev/null 2>&1; then
    return 0
  fi
  echo "  ::warning::qa-advisory retry: could not withdraw comment ${comment_id} on PR ${pr_number} in ${repo} — adding ${NEEDS_HUMAN_LABEL} so later scans stop on this PR" >&2
  qa_hold_pr "$repo" "$pr_number" || true
  return 1
}

# scan_pr_for_qa_advisories <repo> <pr_number>
# Pulls QA Lead advisories into dev-lead's pass (#2487, ADR-0016). On an open
# PR dev-lead authored (author plus same-repository head, as the bot-comment
# scan checks) that no hold suppresses, the pure qa_advisory_decisions picks
# the OLDEST advisory to act on:
#   dispatch — post a `dev-lead-qa-advisory-retry` marker, then send the existing
#              dev-lead-reviews-retry with intent_type review-changes. If the
#              dispatch fails, withdraw the marker.
#   escalate — `Escalate? yes`: add dev-lead:needs-human first, then post an
#              `outcome=escalated` disposition, read back and checked like a
#              retry marker. Nothing is applied. A held PR is skipped by later
#              scans; pr-review is unaffected, so merge is not gated (#2487
#              Maintainer decision, L27 Q3).
# At most one action per PR per scan (one per-PR lane). Prints only the number of
# dispatches to stdout. Everything else goes to stderr. Fails closed: 0 dispatches
# on any read failure. The advisory is never a merge gate, so a skipped or
# exhausted advisory holds nothing.
scan_pr_for_qa_advisories() {
  local repo="$1" pr_number="$2"

  local pr_obj
  pr_obj=$(gh api "repos/${repo}/pulls/${pr_number}" 2>/dev/null || echo '{}')
  local pr_state head_sha head_repo pr_author
  pr_state=$(jq -r '.state // empty' <<< "$pr_obj" 2>/dev/null || true)
  head_sha=$(jq -r '.head?.sha // empty' <<< "$pr_obj" 2>/dev/null || true)
  head_repo=$(jq -r '.head?.repo?.full_name // empty' <<< "$pr_obj" 2>/dev/null || true)
  pr_author=$(jq -r '.user?.login // empty' <<< "$pr_obj" 2>/dev/null || true)
  if [[ "$pr_state" != "open" ]]; then
    echo "0"; return 0
  fi
  # Authorship gate (#1311): only a PR dev-lead authored, from this repository.
  # Never the branch name, which any contributor can choose. Also require a valid HEAD SHA.
  if [[ -z "$pr_author" || "$pr_author" != "$(dev_lead_identity)" ]] \
     || [[ "$head_repo" != "$repo" ]] || [[ -z "$head_sha" ]]; then
    echo "0"; return 0
  fi
  local labels_json
  labels_json=$(jq -c '[.labels[]?.name]' <<< "$pr_obj" 2>/dev/null || echo 'null')
  if pr_resume_suppressed "$pr_number" "$repo" "$labels_json"; then
    echo "0"; return 0
  fi

  local comments
  if ! comments=$(bcr_fetch_pr_comments "$repo" "$pr_number"); then
    echo "  [warn] qa-advisory retry: could not read PR ${pr_number} comments in ${repo} — skipping (fail closed)" >&2
    echo "0"; return 0
  fi
  # Cheap pre-filter: most PRs carry no QA Lead advisory at all.
  if ! jq -e --arg m "$QA_ADVISORY_PERSONA_MARKER" \
       'any(.[]? | objects; (.body // "") | contains($m))' <<< "$comments" >/dev/null 2>&1; then
    echo "0"; return 0
  fi

  local automation
  automation=$(bcr_automation_logins)
  # A run another path queued moments ago for this head is still pending in the
  # per-PR lane. Defer to it. Only our own automation's guard counts.
  if has_dispatch_guard "$(jq -c --arg a "$automation" '
        ($a | split(",") | map(sub("\\[bot\\]$"; ""))) as $L
        | [ .[] | objects | select(((.author.login // "") | sub("\\[bot\\]$"; "")) as $l | $L | index($l) != null)
            | .body // empty ]' <<< "$comments" 2>/dev/null || echo '[]')" "$head_sha"; then
    echo "  [skip] qa-advisory retry: PR ${pr_number} SHA ${head_sha:0:8} has a recent dispatch guard — not superseding it" >&2
    echo "0"; return 0
  fi

  local decisions
  if ! decisions=$(qa_advisory_decisions "$comments" "$(get_now_epoch)" "$automation"); then
    echo "  [warn] qa-advisory retry: could not evaluate PR ${pr_number} comments — skipping (fail closed)" >&2
    echo "0"; return 0
  fi
  jq -r --arg pr "$pr_number" '.[] | select(.decision == "skip")
      | "  [skip] qa-advisory \(.id) on PR \($pr): \(.reason)"' <<< "$decisions" >&2 || true
  if jq -e 'any(.[]; .reason == "retry-attempts-exhausted")' <<< "$decisions" >/dev/null 2>&1; then
    echo "  ::warning::qa-advisory retry: PR ${pr_number} in ${repo} has a QA Lead advisory that ${QA_ADVISORY_RETRY_MAX_ATTEMPTS:-2} review-changes passes left without a disposition — not retrying it again. It never blocks merge; a human may apply it." >&2
  fi

  local pick cid decision attempt now_iso
  pick=$(jq -c 'first(.[] | select(.decision == "dispatch" or .decision == "escalate")) // empty' <<< "$decisions")
  if [[ -z "$pick" ]]; then
    echo "0"; return 0
  fi
  cid=$(jq -r '.id' <<< "$pick")
  decision=$(jq -r '.decision' <<< "$pick")
  attempt=$(jq -r '.attempt' <<< "$pick")
  # Spliced into marker bodies below.
  if [[ ! "$cid" =~ ^[-A-Za-z0-9_+/=]+$ ]] || [[ ! "$attempt" =~ ^[0-9]+$ ]]; then
    echo "  [warn] qa-advisory retry: unexpected advisory id/attempt on PR ${pr_number} — not acting" >&2
    echo "0"; return 0
  fi

  if [[ "$decision" = "escalate" ]]; then
    echo "  [escalate] qa-advisory ${cid} on PR ${pr_number}: Escalate? yes → ${NEEDS_HUMAN_LABEL}, then record the disposition; nothing applied" >&2
    if [[ "$DRY_RUN" = "true" ]]; then
      echo "  [dry-run] would add ${NEEDS_HUMAN_LABEL} to PR ${pr_number} in ${repo} and record an escalated disposition" >&2
      echo "0"; return 0
    fi
    # Label first: a disposition without the hold would end the advisory with no
    # human asked. A failed label posts nothing; the next scan tries again.
    if ! qa_hold_pr "$repo" "$pr_number"; then
      echo "0"; return 0
    fi
    # Retry the post on failure: a lost disposition would leave the advisory open
    # (the PR is held, so later scans skip it anyway).
    local esc_resp="" esc_id="" esc_rest="" esc_login="" esc_assoc="" posted=false try
    for try in 1 2 3; do
      if esc_resp=$(gh api --method POST "repos/${repo}/issues/${pr_number}/comments" \
           -f body="$(qa_advisory_escalation_body "$cid")" \
           --jq '"\(.id // "") \(.user.login // "-") \(.author_association // "-")"' 2>/dev/null); then
        posted=true
        break
      fi
      [[ "$try" -lt 3 ]] && sleep "${QA_ADVISORY_POST_RETRY_SLEEP:-2}"
    done
    if [[ "$posted" != true ]]; then
      echo "  ::warning::qa-advisory retry: PR ${pr_number} in ${repo} is held for the escalated QA Lead advisory, but its disposition could not be posted" >&2
      echo "0"; return 0
    fi
    esc_id="${esc_resp%% *}"
    esc_rest="${esc_resp#* }"
    esc_login="${esc_rest%% *}"
    esc_assoc="${esc_rest#* }"
    # The next scan counts a disposition only under our automation logins with a
    # trusted association (qa_ours). One that fails the test would not end the
    # advisory: withdraw it (graphite PRRT_kwDOR9SdIs63hLSB).
    if [[ ! "$esc_id" =~ ^[0-9]+$ ]] || ! qa_comment_trusted "$automation" "$esc_login" "$esc_assoc"; then
      echo "  ::warning::qa-advisory retry: escalated disposition on PR ${pr_number} was posted as '${esc_login}' (association '${esc_assoc}'), not a recognised trusted automation login — withdrawing it; the PR stays held" >&2
      if [[ "$esc_id" =~ ^[0-9]+$ ]]; then
        qa_withdraw_comment "$repo" "$pr_number" "$esc_id" || true
      fi
    fi
    echo "0"; return 0
  fi

  echo "  [retry] qa-advisory ${cid} on PR ${pr_number}: undispositioned → review-changes attempt ${attempt}" >&2
  # A target pinned to a parser that drops a payload field would fail the run
  # (#2086); hold before the marker, which would read as a pending retry.
  if ! dcg_target_reads "$repo" pr_number head_sha repo intent_type; then
    echo "0"; return 0
  fi
  now_iso="${NOW_ISO:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
  # Record the attempt BEFORE dispatching, so the next scan sees it as pending.
  local marker_id="" marker_resp="" marker_login="" marker_assoc="" marker_rest="" marker_body
  marker_body=$(retry_marker_comment_body "$(qa_advisory_retry_marker "$cid" "$attempt" "$now_iso")" \
    "automatic retry for an unanswered QA Lead advisory (attempt ${attempt}).")
  if [[ "$DRY_RUN" != "true" ]]; then
    if ! marker_resp=$(gh api --method POST "repos/${repo}/issues/${pr_number}/comments" \
         -f body="$marker_body" \
         --jq '"\(.id // "") \(.user.login // "-") \(.author_association // "-")"' 2>/dev/null); then
      marker_resp=""
    fi
    marker_id="${marker_resp%% *}"
    marker_rest="${marker_resp#* }"
    marker_login="${marker_rest%% *}"
    marker_assoc="${marker_rest#* }"
    if [[ ! "$marker_id" =~ ^[0-9]+$ ]]; then
      echo "  [warn] qa-advisory retry: could not record the retry marker on PR ${pr_number} — not dispatching (dedup unavailable)" >&2
      echo "0"; return 0
    fi
    # The next scan counts only markers from our automation logins with a
    # trusted association (qa_ours). A marker failing either test would never be
    # counted, so the attempt bound would not hold: withdraw it, do not dispatch.
    if ! qa_comment_trusted "$automation" "$marker_login" "$marker_assoc"; then
      echo "  [warn] qa-advisory retry: retry marker on PR ${pr_number} was posted as '${marker_login}' (association '${marker_assoc}'), not a recognised trusted automation login — withdrawing, not dispatching (attempt would be uncountable)" >&2
      qa_withdraw_comment "$repo" "$pr_number" "$marker_id" || true
      echo "0"; return 0
    fi
  fi
  if ! dispatch_reviews_retry "$repo" "$pr_number" "$head_sha" "review-changes"; then
    qa_withdraw_comment "$repo" "$pr_number" "$marker_id" || true
    echo "0"; return 0
  fi
  echo "1"
}

# ── merge-queue ejections (merge-queue-ejection.sh) ──────────────────────────

# _mqe_removal_before <pr_json> <removal_at> — the removal's beforeCommit (the
# merge-group commit), empty when it names none.
_mqe_removal_before() {
  jq -r --arg at "$2" '[.events[] | select(.type == "removed" and .at == $at) | .before // ""] | last // ""' <<<"$1" 2>/dev/null || true
}

# _mqe_group_failed_checks <repo> <pr> <pr_json> <removal_at> — the failed
# check runs of the merge group the removal ended (those that completed by the
# removal: mqe_merge_group_checks), as fix-ci's checks array.
# Non-zero when the group cannot be read; prints [] when none failed.
_mqe_group_failed_checks() {
  local repo="$1" pr="$2" pr_json="$3" at="$4" mg
  mg=$(mqe_merge_group_checks "$repo" "$pr" "$(jq -r '.base' <<<"$pr_json")" "$at" \
       "$(mqe_added_before "$pr_json" "$at")" "$(_mqe_removal_before "$pr_json" "$at")") || return 1
  jq -c '[.runs[] | select(.conclusion | IN("failure", "timed_out", "startup_failure"))
          | {name, conclusion: "failure", details_url,
             app_slug: (if .app_slug == "" then "github-actions" else .app_slug end), id}]' <<<"$mg" 2>/dev/null
}

# _mqe_fixci_marker_at_head <comment_bodies_json> <head> — 0 when one of the
# bodies is dev-lead's action=fix-ci ejection marker at <head>: a rate-limited
# fix-ci retry then goes to the merge group (_mqe_ci_retry_checks), never to a
# lookup on the head.
_mqe_fixci_marker_at_head() {
  jq -e --arg p "${MQE_MARKER_PREFIX}removal=" --arg s " sha=${2} class=failed action=fix-ci -->" \
    'any(.[]?; type == "string" and startswith($p) and contains($s))' <<<"${1:-[]}" >/dev/null 2>&1
}

# _mqe_ci_retry_checks <repo> <pr> <head> — for dispatch_ci_retry. 0 and the
# group's failed checks when the head's latest queue removal is a failed group
# dev-lead sent to fix-ci (mqe_fixci_removal); 1 when it is not (the caller
# looks the check up on the head as before); 2 when it cannot tell, or the
# group's failed checks cannot be read (fail closed: no blind dispatch).
_mqe_ci_retry_checks() {
  local repo="$1" pr="$2" head="$3" pr_json at checks
  if ! pr_json=$(mqe_read_pr "$repo" "$pr"); then
    echo "  [warn] fix-ci retry: could not read PR ${pr}'s merge-queue timeline in ${repo} — not dispatching (fail closed)" >&2
    return 2
  fi
  at=$(mqe_fixci_removal "$pr_json" "$(dev_lead_identity)" "$head")
  [[ -n "$at" ]] || return 1
  if [[ "$at" = "?" ]]; then
    echo "  [warn] fix-ci retry: PR ${pr} in ${repo} was ejected by a failed merge group, and dev-lead cannot tell whether it acted on that removal at this head (more comments than it reads, or the branch's activity log is unreadable or does not cover it) — not dispatching (fail closed)" >&2
    return 2
  fi
  if ! checks=$(_mqe_group_failed_checks "$repo" "$pr" "$pr_json" "$at") || [[ "$checks" = "[]" || -z "$checks" ]]; then
    echo "  [warn] fix-ci retry: PR ${pr} in ${repo} was ejected by a failed merge group, whose failed checks cannot be read now — not dispatching (the next sweep tries again)" >&2
    return 2
  fi
  printf '%s' "$checks"
}

# _mqe_has_guard <pr_json> <head> — a recent dispatch guard by our automation on
# <head> (has_dispatch_guard): another path queued a run in the per-PR lane.
_mqe_has_guard() {
  has_dispatch_guard "$(jq -c --arg a "$(bcr_automation_logins)" '
      ($a | split(",") | map(sub("\\[bot\\]$"; ""))) as $L
      | [.comments[] | select((.login | sub("\\[bot\\]$"; "")) as $l | $L | index($l) != null) | .body]' \
      <<<"$1" 2>/dev/null || echo '[]')" "$2"
}

# _mqe_withdraw <repo> <pr> <comment_id> — withdraw a marker this step posted.
# If the delete fails the marker stays and would read as "acted on", so the PR
# is held with $NEEDS_HUMAN_LABEL instead (later scans skip it).
_mqe_withdraw() {
  local repo="$1" pr="$2" id="$3"
  [[ -n "$id" ]] || return 0
  gh api -X DELETE "repos/${repo}/issues/comments/${id}" >/dev/null 2>&1 && return 0
  echo "  ::warning::queue-ejection: could not withdraw marker comment ${id} on PR ${pr} in ${repo} — adding ${NEEDS_HUMAN_LABEL} so later scans stop on this PR" >&2
  gh api -X POST "repos/${repo}/issues/${pr}/labels" -f "labels[]=${NEEDS_HUMAN_LABEL}" >/dev/null 2>&1 \
    || echo "  ::warning::queue-ejection: could not add ${NEEDS_HUMAN_LABEL} to PR ${pr} in ${repo}" >&2
  return 1
}

# _mqe_post_marker <repo> <pr> <body> — post a marker comment as dev-lead and
# print its id. Non-zero (nothing to act on) when the post fails, or when it came
# back under another login (withdrawn: the next scan would not trust it, so the
# removal would be acted on again).
_mqe_post_marker() {
  local repo="$1" pr="$2" body="$3" resp id login
  resp=$(gh api --method POST "repos/${repo}/issues/${pr}/comments" -f body="$body" \
    --jq '"\(.id // "") \(.user.login // "-")"' 2>/dev/null) || return 1
  id="${resp%% *}"
  login="${resp#* }"
  [[ "$id" =~ ^[0-9]+$ ]] || return 1
  if [[ "$login" != "$(dev_lead_identity)" ]]; then
    echo "  ::warning::queue-ejection: the marker on PR ${pr} was posted as '${login}', not dev-lead's login — withdrawing it, acting on nothing" >&2
    _mqe_withdraw "$repo" "$pr" "$id" || true
    return 1
  fi
  printf '%s' "$id"
}

# dispatch_ci_checks_retry <repo> <pr_number> <head_sha> <checks_json>
# A fix-ci dispatch (dev-lead-ci-failure) naming the given check runs, e.g. a
# failed merge group's (merge-queue-ejection.sh). One fixed field set (#2081).
# All logging goes to stderr.
dispatch_ci_checks_retry() {
  local repo="$1" pr_number="$2" head_sha="$3" checks="$4" payload
  echo "  -> dispatch ci-retry (checks): repo=${repo} pr=${pr_number} sha=${head_sha:0:8}" >&2
  if [[ "$DRY_RUN" = "true" ]]; then
    echo "  [dry-run] would dispatch dev-lead-ci-failure for PR ${pr_number} in ${repo}" >&2
    return 0
  fi
  payload=$(jq -nc --argjson pr_number "$pr_number" --arg head_sha "$head_sha" --arg repo "$repo" --argjson checks "$checks" \
    '{event_type: "dev-lead-ci-failure",
      client_payload: {pr_number: $pr_number, head_sha: $head_sha, repo: $repo, checks: $checks}}') || return 1
  # The target's pinned parser must read every field sent (#2086).
  dcg_payload_allowed "$repo" "$payload" || return 1
  if ! echo "$payload" | gh api --method POST "repos/${repo}/dispatches" --input - >/dev/null 2>&1; then
    echo "  [warn] dispatch failed for PR ${pr_number} in ${repo}" >&2
    return 1
  fi
}

# _mqe_act <repo> <pr> <marker> <fix-ci|rebase> <head> [checks_json] — the
# target's parser must read every field (#2086), checked before the marker,
# which would read as "acted on"; then the marker; then the dispatch,
# withdrawing the marker if it fails. Prints the dispatch count (0|1).
_mqe_act() {
  local repo="$1" pr="$2" marker="$3" kind="$4" head="$5" checks="${6:-[]}" id="" ok=0
  local -a fields=(pr_number head_sha repo intent_type)
  [[ "$kind" = "fix-ci" ]] && fields=(pr_number head_sha repo checks)
  if ! dcg_target_reads "$repo" "${fields[@]}"; then
    echo "0"; return 0
  fi
  if [[ "$DRY_RUN" = "true" ]]; then
    echo "  [dry-run] would post ${marker} and dispatch ${kind} on PR ${pr} in ${repo}" >&2
    echo "0"; return 0
  fi
  if ! id=$(_mqe_post_marker "$repo" "$pr" "$(retry_marker_comment_body "$marker" \
       "the merge queue removed this PR; starting an automatic ${kind} pass.")"); then
    echo "  [warn] queue-ejection: could not record the marker on PR ${pr} in ${repo} — not dispatching (dedup unavailable)" >&2
    echo "0"; return 0
  fi
  # Sibling retry paths defer to this dispatch (#1407).
  post_dispatch_guard "$repo" "$pr" "$head"
  if [[ "$kind" = "fix-ci" ]]; then
    if ! dispatch_ci_checks_retry "$repo" "$pr" "$head" "$checks"; then ok=1; fi
  elif ! dispatch_reviews_retry "$repo" "$pr" "$head" rebase; then
    ok=1
  fi
  if [[ "$ok" -ne 0 ]]; then
    echo "  [warn] queue-ejection: dispatch failed for PR ${pr} in ${repo} — withdrawing the marker" >&2
    _mqe_withdraw "$repo" "$pr" "$id" || true
    echo "0"; return 0
  fi
  echo "1"
}

# _mqe_list_defect_issues <repo> — dev-lead's issues in <repo>, open and
# closed (a defect a maintainer closed, fixed or won't fix, is not filed again).
# Non-zero when they cannot be listed.
_mqe_list_defect_issues() {
  local out
  out=$(gh api --paginate "repos/${1}/issues?state=all&creator=$(dev_lead_identity)&per_page=100" 2>/dev/null) || return 1
  jq -se 'all(type == "array")' <<<"$out" >/dev/null 2>&1 || return 1
  printf '%s' "$out"
}

# _mqe_file_config_defect <repo> <context> <issues_json> — one issue per
# required context that never reported on a merge group, deduplicated by a
# marker keyed to the context's full name (a sha256 prefix; the readable part
# is sanitised and cut, so two names can share it), authored by dev-lead, open
# or closed. No dev-lead label: no agent works on it.
#   0 filed, 3 already reported, 1 not filed (no issue list, or the POST failed).
_mqe_file_config_defect() {
  local repo="$1" ctx="$2" issues="$3" safe key marker n
  safe=$(printf '%s' "$ctx" | tr -c 'A-Za-z0-9 ._/()-' '?' | cut -c1-100)
  key=$(printf '%s' "$ctx" | sha256sum | cut -c1-16)
  [[ "$key" =~ ^[0-9a-f]{16}$ ]] || return 1
  marker="${MQE_DEFECT_MARKER_PREFIX}${safe} key=${key} -->"
  if [[ "$DRY_RUN" = "true" ]]; then
    echo "  [dry-run] would file the config-defect issue for '${safe}' in ${repo}" >&2
    return 0
  fi
  [[ -n "$issues" ]] || return 1
  n=$(jq -s --arg m "$marker" --arg l "$(dev_lead_identity)" \
        '[.[][]? | select(.pull_request == null and (.user.login // "") == $l and ((.body // "") | startswith($m)))] | length' \
        <<<"$issues" 2>/dev/null) || n=""
  [[ "$n" =~ ^[0-9]+$ ]] || return 1
  [[ "$n" -eq 0 ]] || return 3
  if ! gh api -X POST "repos/${repo}/issues" -f title="Merge queue: required check '${safe}' does not report on merge groups" \
    -f body="${marker}
The required status check \`${safe}\` had no check run or status on a merge-group commit before the merge queue timed the group out, so every pull request in the queue waits for the full timeout and is then removed.

The workflow that produces \`${safe}\` needs a top-level \`merge_group:\` trigger (and no concurrency group that cancels merge-group runs), or the check should not be required. See ci-standards \"Required-check stubs must support merge_group\".

Filed by dev-lead's merge-queue ejection handling (scripts/lib/merge-queue-ejection.sh). Pull requests that hit this are held with needs-human-review." \
    >/dev/null 2>&1; then
    echo "  ::warning::queue-ejection: could not file the config-defect issue for '${safe}' in ${repo}" >&2
    return 1
  fi
  return 0
}

# _mqe_timeout_defects <repo> <pr> <pr_json> <base> <removal_at> — for a
# timed-out group: a required context with no check run or status on it is a
# config defect, filed as one issue per context (_mqe_file_config_defect).
# Prints the notice sentence(s). 0 defects found (and filed, or the sentence
# says why not); 1 none found; 2 the group's checks or the branch's required
# checks could not be read (not proven either way).
_mqe_timeout_defects() {
  local repo="$1" pr="$2" pr_json="$3" base="$4" at="$5" mg required missing=""
  if ! mg=$(mqe_merge_group_checks "$repo" "$pr" "$base" "$at" "$(mqe_added_before "$pr_json" "$at")" \
              "$(_mqe_removal_before "$pr_json" "$at")") \
     || ! required=$(mqe_required_contexts "$repo" "$base") \
     || [[ "$(jq -r 'type' <<<"$required" 2>/dev/null)" != "array" ]]; then
    return 2
  fi
  missing=$(jq -r --argjson have "$(jq -c '.contexts' <<<"$mg")" '.[] | select(. as $c | $have | index($c) | not)' <<<"$required" 2>/dev/null) || return 2
  [[ -n "$missing" ]] || return 1
  local ctx name list="" issues="" frc filed="" known="" failed_list="" detail
  issues=$(_mqe_list_defect_issues "$repo") || issues=""
  [[ -n "$issues" || "$DRY_RUN" = "true" ]] \
    || echo "  ::warning::queue-ejection: could not list dev-lead's issues in ${repo} — config-defect issues not filed" >&2
  while IFS= read -r ctx; do
    [[ -n "$ctx" ]] || continue
    name="\`$(printf '%s' "$ctx" | tr -c 'A-Za-z0-9 ._/()-' '?' | cut -c1-100)\`"
    list="${list:+${list}, }${name}"
    frc=0
    _mqe_file_config_defect "$repo" "$ctx" "$issues" || frc=$?
    case "$frc" in
      0) filed="${filed:+${filed}, }${name}" ;;
      3) known="${known:+${known}, }${name}" ;;
      *) failed_list="${failed_list:+${failed_list}, }${name}" ;;
    esac
  done <<<"$missing"
  detail="The merge group timed out, and required check(s) ${list} never reported on it: a configuration defect."
  [[ -z "$filed" ]] || detail="${detail} Filed as an issue in this repository: ${filed}."
  [[ -z "$known" ]] || detail="${detail} Already reported in an issue: ${known}."
  [[ -z "$failed_list" ]] || detail="${detail} The issue could not be filed for ${failed_list}: a maintainer should file it."
  printf '%s' "$detail"
  return 0
}

# _mqe_escalate <repo> <pr> <head> <removal_at> <class> <why> <detail> — hold the
# PR for a human. In this order, so that each failure is retried:
#   1. one notice carrying the removal's escalate marker. Not posted: nothing is
#      held and the removal stays unmarked, so the next sweep tries it all again
#      (a label applied first is taken back off, and auto-merge goes off).
#   2. needs-human-review. Not applied: the notice is withdrawn (the removal is
#      unmarked again, and the next sweep retries), and the not-held note is
#      posted once (post_hold_failure_note). Once that note is up, later
#      retries try the label first and post the notice only after it lands.
#   3. auto-merge off. Not done while the PR is held: a later sweep tries again
#      (_mqe_reconcile_held), and the run fails (hold_label_exit_guard).
_mqe_escalate() {
  local repo="$1" pr="$2" head="$3" at="$4" class="$5" why="$6" detail="$7" pr_json="${8:-}" marker body id
  local label_first=0
  marker=$(mqe_marker "$at" "$head" "$class" escalate)
  echo "  [escalate] queue-ejection: PR ${pr} in ${repo} (${class}, ${why}) → ${NEEDS_HUMAN_REVIEW_LABEL}" >&2
  if [[ "$DRY_RUN" = "true" ]]; then
    echo "  [dry-run] would add ${NEEDS_HUMAN_REVIEW_LABEL} to PR ${pr} and post ${marker}" >&2
    return 0
  fi
  body="${marker}
## Dev-Lead — merge queue: needs a human

The merge queue removed this PR at \`${head:0:12}\` (${class}). ${detail}

dev-lead has stopped acting on this PR's ejections. Ejection ${MQE_MAX_EJECTIONS} since the last comment or review by a maintainer or collaborator comes to a human, and so do a reason dev-lead does not recognise, a timeout, and a merge group whose failed checks it cannot find. A comment or review by a maintainer or collaborator resets the count. Remove \`${NEEDS_HUMAN_REVIEW_LABEL}\` once the cause is dealt with; a maintainer can also re-add the PR to the queue by hand."
  # A label that failed before (dev-lead's hold-failed note is up) is tried
  # first, so a label that keeps failing does not post and withdraw the notice
  # on every sweep.
  if [[ -n "$pr_json" ]] && jq -e --arg l "$(dev_lead_identity)" \
       'any(.comments[]?; .login == $l and (.body | startswith("<!-- dev-lead:hold-failed -->")))' \
       <<<"$pr_json" >/dev/null 2>&1; then
    label_first=1
    if ! apply_hold_label "$repo" "$pr" "$NEEDS_HUMAN_REVIEW_LABEL" >&2; then
      disable_auto_merge_for_hold "$repo" "$pr" >&2 || true
      return 0
    fi
  fi
  if ! id=$(_mqe_post_marker "$repo" "$pr" "$body"); then
    echo "  ::warning::queue-ejection: could not post the escalation notice on PR ${pr} in ${repo} — not holding it yet; the next sweep tries again" >&2
    if [[ "$label_first" -eq 1 ]]; then
      # The label landed first. Auto-merge goes off anyway (the PR comes to a
      # human), and the label comes back off: with no notice nothing is held, and
      # a label left on would stop every later sweep (pr_resume_suppressed) with
      # no escalate marker for _mqe_reconcile_held to act on.
      disable_auto_merge_for_hold "$repo" "$pr" >&2 || true
      # (A maintainer who added the label in the seconds since this sweep read
      # the PR loses it here; the window is one sweep step.)
      gh api -X DELETE "repos/${repo}/issues/${pr}/labels/$(jq -rn --arg l "$NEEDS_HUMAN_REVIEW_LABEL" '$l|@uri')" >/dev/null 2>&1 \
        || echo "  ::warning::queue-ejection: could not remove ${NEEDS_HUMAN_REVIEW_LABEL} from PR ${pr} in ${repo} after the notice failed — a maintainer removes it, or the PR stays held with no notice" >&2
    fi
    return 0
  fi
  if [[ "$label_first" -eq 0 ]] && ! apply_hold_label "$repo" "$pr" "$NEEDS_HUMAN_REVIEW_LABEL" >&2; then
    _mqe_withdraw "$repo" "$pr" "$id" || true
    post_hold_failure_note "$repo" "$pr" >&2 || true
    disable_auto_merge_for_hold "$repo" "$pr" >&2 || true
    return 0
  fi
  disable_auto_merge_for_hold "$repo" "$pr" >&2 || true
  return 0
}

# _mqe_reconcile_held <repo> <pr> <pr_obj> — a PR this step escalated is held
# (needs-human-review), so pr_resume_suppressed stops every later scan. If
# turning auto-merge off failed then, try again: only while auto-merge is on
# (the REST object says so, no extra read otherwise), the latest queue event is
# still the removal at the head, and dev-lead's escalate marker for it stands
# (no one has re-added the PR since). Best effort; always returns 0.
_mqe_reconcile_held() {
  local repo="$1" pr="$2" pr_obj="$3" head pr_json
  jq -e --arg l "$NEEDS_HUMAN_REVIEW_LABEL" '(.auto_merge != null) and ([.labels[]?.name] | index($l) != null)' \
    <<<"$pr_obj" >/dev/null 2>&1 || return 0
  head=$(jq -r '.head?.sha // empty' <<<"$pr_obj" 2>/dev/null || true)
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || return 0
  pr_json=$(mqe_read_pr "$repo" "$pr") || return 0
  jq -e --arg login "$(dev_lead_identity)" --arg head "$head" "$(_mqe_jq_defs)"'
    . as $pr | ($pr.events | last) as $ev
    | $ev != null and $ev.type == "removed" and $pr.head == $head and $pr.queued != true
      and ([$pr | trusted_markers($login)[]
            | select(.removal == $ev.at and .sha == $head and .action == "escalate")] | length) > 0' \
    <<<"$pr_json" >/dev/null 2>&1 || return 0
  echo "  [reconcile] queue-ejection: PR ${pr} in ${repo} is held for its ejection but auto-merge is still on — turning it off" >&2
  if [[ "$DRY_RUN" = "true" ]]; then
    echo "  [dry-run] would disable auto-merge on PR ${pr} in ${repo}" >&2
    return 0
  fi
  disable_auto_merge_for_hold "$repo" "$pr" >&2 || true
  return 0
}

# scan_pr_for_queue_ejections <repo> <pr_number>
# A dev-lead PR the merge queue removed: act once per removal on the latest one
# at the current head (merge-queue-ejection.sh's mqe_decide). failed group →
# fix-ci with the group's failed check runs; conflict → rebase; timeout → a
# required context with no run on the group is a config defect (issue filed),
# and either way, until the re-enqueue dispatcher ships (it needs a new payload
# field that every channel's parser must read first, #2050), the PR is held for
# a human; unknown reason or the bound reached → held for a human. Prints the
# dispatch count (0|1); fails closed.
scan_pr_for_queue_ejections() {
  local repo="$1" pr_number="$2"
  local pr_obj pr_state head_sha head_repo pr_author
  pr_obj=$(gh api "repos/${repo}/pulls/${pr_number}" 2>/dev/null || echo '{}')
  pr_state=$(jq -r '.state // empty' <<< "$pr_obj" 2>/dev/null || true)
  head_sha=$(jq -r '.head?.sha // empty' <<< "$pr_obj" 2>/dev/null || true)
  head_repo=$(jq -r '.head?.repo?.full_name // empty' <<< "$pr_obj" 2>/dev/null || true)
  pr_author=$(jq -r '.user?.login // empty' <<< "$pr_obj" 2>/dev/null || true)
  if [[ "$pr_state" != "open" ]] || [[ -z "$pr_author" || "$pr_author" != "$(dev_lead_identity)" ]] \
     || [[ "$head_repo" != "$repo" ]] || [[ ! "$head_sha" =~ ^[0-9a-f]{40}$ ]]; then
    echo "0"; return 0
  fi
  local labels_json
  labels_json=$(jq -c '[.labels[]?.name]' <<< "$pr_obj" 2>/dev/null || echo 'null')
  if pr_resume_suppressed "$pr_number" "$repo" "$labels_json"; then
    _mqe_reconcile_held "$repo" "$pr_number" "$pr_obj"
    echo "0"; return 0
  fi

  local pr_json decision
  if ! pr_json=$(mqe_read_pr "$repo" "$pr_number"); then
    echo "  [warn] queue-ejection: could not read PR ${pr_number}'s merge-queue timeline in ${repo} — skipping (fail closed)" >&2
    echo "0"; return 0
  fi
  if ! decision=$(mqe_decide "$pr_json" "$(dev_lead_identity)"); then
    echo "  [warn] queue-ejection: could not classify PR ${pr_number}'s merge-queue removal in ${repo} — skipping (fail closed)" >&2
    echo "0"; return 0
  fi
  local action class at why reason count head base
  action=$(jq -r '.action' <<<"$decision")
  if [[ "$action" = "none" && "$(jq -r '.why' <<<"$decision")" = "log-unreadable" ]]; then
    echo "  [warn] queue-ejection: could not read the activity log of PR ${pr_number}'s branch in ${repo}, so which head the queue removed it at is unknown — skipping (the next sweep tries again)" >&2
    echo "0"; return 0
  fi
  case "$action" in
    fix-ci|rebase|reenqueue|escalate) ;;
    *) echo "0"; return 0 ;;
  esac
  class=$(jq -r '.class' <<<"$decision")
  at=$(jq -r '.removal_at' <<<"$decision")
  why=$(jq -r '.why' <<<"$decision")
  reason=$(jq -r '.reason' <<<"$decision")
  count=$(jq -r '.count' <<<"$decision")
  head=$(jq -r '.head' <<<"$pr_json")
  base=$(jq -r '.base' <<<"$pr_json")
  [[ "$head" =~ ^[0-9a-f]{40}$ && "$at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z$ ]] || { echo "0"; return 0; }
  echo "  [queue-ejection] PR ${pr_number} in ${repo}: removed at ${at} (reason '${reason}', ${class}; ejection ${count} of ${MQE_MAX_EJECTIONS}) → ${action}${why:+ (${why})}" >&2

  if [[ "$action" = "fix-ci" || "$action" = "rebase" ]] && _mqe_has_guard "$pr_json" "$head"; then
    echo "  [skip] queue-ejection: PR ${pr_number} SHA ${head:0:8} has a recent dispatch guard — not superseding it" >&2
    echo "0"; return 0
  fi
  case "$action" in
    escalate)
      local detail
      case "$why" in
        exhausted)      detail="This is ejection ${count} since the last human comment or review, the bound." ;;
        unknown-reason) detail="The queue gave a removal reason dev-lead does not recognise (\`${reason}\`), so it does not guess." ;;
        head-unknown)   detail="dev-lead cannot tell which head the queue removed the PR at from the branch's activity log: it could not be read, or its entries are malformed, do not reach back to the enqueue, end in a deletion, disagree within one second, or do not show the current head pushed since. It does not guess that a new commit came since." ;;
        timeout-again)  detail="The queue timed out again at a head dev-lead already re-added once. A required check that never reports on merge groups would do this." ;;
        history-truncated) detail="This PR has more comments or merge-queue events than dev-lead reads, so its own ejection markers or earlier ejections may be out of view; it does not act blind." ;;
        fix-ci-spent)   detail="The merge group failed, but fix-ci has already finished at this head (or is exhausted on this PR), so a new fix-ci run would skip it." ;;
        *)              detail="" ;;
      esac
      # A timeout escalated for any reason still gets its config-defect check:
      # one issue per required context that never reported on the group.
      if [[ "$class" = "timeout" ]]; then
        local defects="" trc=0
        defects=$(_mqe_timeout_defects "$repo" "$pr_number" "$pr_json" "$base" "$at") || trc=$?
        if [[ "$trc" -eq 0 && -n "$defects" ]]; then
          detail="${detail:+${detail} }${defects}"
        elif [[ "$trc" -eq 2 ]]; then
          detail="${detail:+${detail} }The merge group timed out, and dev-lead could not read the group's checks or the branch's required checks, so a required check that never reports on merge groups is possible."
        fi
      fi
      _mqe_escalate "$repo" "$pr_number" "$head" "$at" "$class" "$why" "$detail" "$pr_json"
      echo "0"; return 0 ;;
    fix-ci)
      local failed
      failed=$(_mqe_group_failed_checks "$repo" "$pr_number" "$pr_json" "$at") || failed=""
      if [[ -z "$failed" || "$failed" = "[]" ]]; then
        _mqe_escalate "$repo" "$pr_number" "$head" "$at" "$class" "no-failed-check" \
          "The queue says the merge group failed, but dev-lead could not identify a failed check run on that group, so it does not guess what to fix." "$pr_json"
        echo "0"; return 0
      fi
      _mqe_act "$repo" "$pr_number" "$(mqe_marker "$at" "$head" "$class" fix-ci)" fix-ci "$head" "$failed"
      return 0 ;;
    rebase)
      _mqe_act "$repo" "$pr_number" "$(mqe_marker "$at" "$head" "$class" rebase)" rebase "$head"
      return 0 ;;
    reenqueue)
      # A required context with no check run or status on the timed-out group is
      # a config defect: file it. Unreadable → not proven; say so.
      local detail drc=0
      detail=$(_mqe_timeout_defects "$repo" "$pr_number" "$pr_json" "$base" "$at") || drc=$?
      if [[ "$drc" -eq 0 && -n "$detail" ]]; then
        _mqe_escalate "$repo" "$pr_number" "$head" "$at" "$class" "config-defect" "$detail" "$pr_json"
      else
        detail="The merge group timed out. dev-lead does not re-add a timed-out PR to the queue yet (that lands once every dev-lead channel can read the re-enqueue dispatch), so a person decides whether to re-add it."
        [[ "$drc" -ne 2 ]] || detail="${detail} dev-lead could not read the group's checks or the branch's required checks, so a required check that never reports on merge groups is possible."
        _mqe_escalate "$repo" "$pr_number" "$head" "$at" "$class" "timeout" "$detail" "$pr_json"
      fi
      echo "0"; return 0 ;;
  esac
  echo "0"
}

# minimize_spent_retry_markers <repo> <pr_number>
# Hides (minimizes OUTDATED) dev-lead's own dedup marker comments whose window has
# passed (retry_marker_spent_ids), so they do not pile up on the PR (#2200). They
# are minimized, not deleted: the attempt caps still count them. It runs on a held
# PR too, since it starts no work. At most RETRY_MARKER_MINIMIZE_MAX (default 20)
# per PR per sweep; the next sweep takes the rest. Best effort: always returns 0,
# and all output goes to stderr.
minimize_spent_retry_markers() {
  local repo="$1" pr_number="$2" comments ids id hidden=0 failed=0
  local max="${RETRY_MARKER_MINIMIZE_MAX:-20}"
  # shellcheck disable=SC2016  # $id is a GraphQL variable
  local mutation='mutation($id:ID!){minimizeComment(input:{subjectId:$id,classifier:OUTDATED}){minimizedComment{isMinimized}}}'
  [[ "$max" =~ ^[0-9]+$ ]] || max=20
  if ! comments=$(bcr_fetch_pr_comments "$repo" "$pr_number") \
     || ! ids=$(retry_marker_spent_ids "$comments" "$(get_now_epoch)" "$(bcr_automation_logins)"); then
    echo "  [warn] spent markers: could not read PR ${pr_number} comments in ${repo} — hiding none" >&2
    return 0
  fi
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    (( hidden + failed < max )) || break
    if [[ "$DRY_RUN" = "true" ]]; then
      echo "  [dry-run] would minimize spent marker comment ${id} on PR ${pr_number} in ${repo}" >&2
      hidden=$(( hidden + 1 ))
    elif gh api graphql -f query="$mutation" \
         -f id="$id" >/dev/null 2>&1 </dev/null; then
      hidden=$(( hidden + 1 ))
    else
      failed=$(( failed + 1 ))
    fi
  done <<< "$ids"
  if (( hidden > 0 )) && [[ "$DRY_RUN" != "true" ]]; then
    echo "  [cleanup] minimized ${hidden} spent marker comment(s) on PR ${pr_number} in ${repo}" >&2
  fi
  if (( failed > 0 )); then
    echo "  ::warning::spent markers: could not minimize ${failed} marker comment(s) on PR ${pr_number} in ${repo}" >&2
  fi
  return 0
}

# marker_cleanup_time_left: 1 once the sweep has run RETRY_MARKER_CLEANUP_DEADLINE_SEC.
marker_cleanup_time_left() {
  local deadline="${RETRY_MARKER_CLEANUP_DEADLINE_SEC:-1500}"
  [[ "$deadline" =~ ^[0-9]+$ ]] || deadline=1500
  (( SECONDS < deadline ))
}

# minimize_repo_spent_markers <repo>: minimize_spent_retry_markers on every open
# PR. main runs it once every repo's retries are done, so the cleanup never delays
# or decides a dispatch. It stops at the deadline; the next sweep goes on. An
# unreadable PR list is a warning and no cleanup.
minimize_repo_spent_markers() {
  local repo="$1" numbers pr_number
  marker_cleanup_time_left || return 0
  numbers=$(gh_api_list "$repo" "pulls?state=open&per_page=100" '[.[] | .number]') || true
  while IFS= read -r pr_number; do
    marker_cleanup_time_left || return 0
    minimize_spent_retry_markers "$repo" "$pr_number"
  done < <(jq -r '.[] | numbers' <<< "$numbers" 2>/dev/null || true)
}

# scan_repo <repo>: scan all open PRs in a repo for rate-limited markers
scan_repo() {
  local repo="$1"
  echo "[retry] scanning ${repo}..."

  local prs_json
  prs_json=$(gh_api_list "$repo" "pulls?state=open&per_page=100" \
    '[.[] | {number: .number, head_sha: .head.sha}]') || true

  local pr_count
  pr_count=$(jq 'length' <<< "$prs_json")
  if [ "$pr_count" -eq 0 ]; then
    echo "  no open PRs in ${repo}"
  else
    echo "  found ${pr_count} open PR(s)"
    local total_dispatched=0
    while IFS= read -r pr_entry; do
      local pr_number
      pr_number=$(echo "$pr_entry" | jq -r '.number')
      local dispatched
      dispatched=$(scan_pr_for_rate_limits "$repo" "$pr_number")
      total_dispatched=$(( total_dispatched + dispatched ))
      # One dispatch per PR per scan (#2017): a second dispatch into the same
      # per-PR lane would supersede the first while it is still pending.
      if [ "${dispatched:-0}" -eq 0 ]; then
        dispatched=$(scan_pr_for_undispositioned_bot_comments "$repo" "$pr_number")
        total_dispatched=$(( total_dispatched + dispatched ))
      fi
      # Unreplied bot review threads (#2046), under the same one-per-PR rule.
      if [ "${dispatched:-0}" -eq 0 ]; then
        dispatched=$(scan_pr_for_unreplied_bot_threads "$repo" "$pr_number")
        total_dispatched=$(( total_dispatched + dispatched ))
      fi
      # Undispositioned QA Lead advisories (#2487), under the same one-per-PR rule.
      if [[ "${dispatched:-0}" -eq 0 ]]; then
        dispatched=$(scan_pr_for_qa_advisories "$repo" "$pr_number")
        total_dispatched=$(( total_dispatched + dispatched ))
      fi
      # Merge-queue ejections (merge-queue-ejection.sh), under the same one-per-PR rule.
      if [[ "${dispatched:-0}" -eq 0 ]]; then
        dispatched=$(scan_pr_for_queue_ejections "$repo" "$pr_number")
        total_dispatched=$(( total_dispatched + dispatched ))
      fi
    done < <(jq -c '.[]' <<< "$prs_json")
    echo "  dispatched ${total_dispatched} PR retries from ${repo}"
  fi

  # Always scan open issues for failed initial implementations (#781) — even when
  # the repo has no open PRs, which is the common case for a stalled issue.
  scan_repo_issues "$repo"
}

# open_issue_pr_exists <repo> <issue_number>
# Returns 0 if an open PR for this issue already exists (branch dev-lead/issue-<N>*),
# meaning a prior attempt already produced — or is producing — a PR. In that case
# the issue must NOT be re-dispatched (the PR path takes over). Returns 1 when
# none exists, and 2 when the open PRs cannot be listed: a retry dispatched
# blind could open a duplicate PR, so the caller holds it (fail closed).
open_issue_pr_exists() {
  local repo="$1" issue_number="$2" prs
  prs=$(gh_api_list "$repo" "pulls?state=open&per_page=100" \
    "[.[] | select(.head.ref | startswith(\"dev-lead/issue-${issue_number}-\"))]") || return 2
  (( $(jq 'length' <<< "$prs") > 0 ))
}

# scan_issue_for_retry <repo> <issue_number>
# Inspects the issue's newest dev-lead-issue marker and re-dispatches a bounded
# retry when warranted. Prints only a single integer (retries dispatched) to
# stdout; all other output goes to stderr so callers can capture the count.
scan_issue_for_retry() {
  local repo="$1" issue_number="$2"

  local comments_json
  comments_json=$(gh_api_list "$repo" "issues/${issue_number}/comments?per_page=100" \
    "$(retry_marker_bodies_jq)") || true

  # Newest dev-lead-issue marker for this issue (comments are chronological, so
  # the last matching one is the most recent attempt — earlier ones superseded).
  local prefix="${ISSUE_MARKER_PREFIX}${issue_number} "
  local marker
  marker=$(echo "$comments_json" | jq -r --arg p "$prefix" \
    '[ .[] | strings | select(contains($p)) ] | last // ""' 2>/dev/null || echo "")

  if [[ -z "$marker" ]]; then
    # No failure marker → nothing failed (or it succeeded). Nothing to retry.
    echo "0"
    return 0
  fi

  local status attempt reason reset
  status=$(printf '%s' "$marker"  | grep -oE 'status=[^ ]+'  | head -1 | cut -d= -f2)
  attempt=$(printf '%s' "$marker" | grep -oE 'attempt=[0-9]+' | head -1 | cut -d= -f2)
  reason=$(printf '%s' "$marker"  | grep -oE 'reason=[^ ]+'  | head -1 | cut -d= -f2)
  reset=$(printf '%s' "$marker"   | grep -oE 'reset=[0-9TZ:-]+' | head -1 | cut -d= -f2)

  # Only failed / rate-limited markers are retryable. A status=needs-human marker
  # (or any other) is terminal — skip (such issues also carry the needs-human
  # label and are filtered before reaching here, but double-guard).
  case "$status" in
    failed|rate-limited) : ;;
    *)
      echo "  [skip] issue #${issue_number}: newest marker status=${status:-?} not retryable" >&2
      echo "0"; return 0 ;;
  esac

  # Honour the rate-limit reset window for rate-limited markers.
  if [[ "$status" = "rate-limited" ]] && is_reset_in_future "$reset"; then
    echo "  [skip] issue #${issue_number} rate-limit not yet cleared (resets ${reset})" >&2
    echo "0"; return 0
  fi
  if [[ "$status" = "rate-limited" ]] && budget_hold_active; then
    echo "  [skip] issue #${issue_number} rate-limit held by the budget poller until ${BUDGET_HOLD_UNTIL}" >&2
    echo "0"; return 0
  fi

  # Enforce the attempt ceiling. attempt>=MAX means fix-issue.sh already escalated
  # to a human on its last failure; do not re-dispatch.
  if [[ -z "$attempt" ]] || [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
    echo "  [skip] issue #${issue_number}: attempts exhausted (attempt=${attempt:-?}/${MAX_ATTEMPTS})" >&2
    echo "0"; return 0
  fi

  # Skip if a PR already exists for this issue (prior attempt succeeded, or a
  # retry run is currently producing one).
  local pr_rc=0
  open_issue_pr_exists "$repo" "$issue_number" || pr_rc=$?
  if (( pr_rc == 0 )); then
    echo "  [skip] issue #${issue_number}: an open dev-lead PR already exists" >&2
    echo "0"; return 0
  fi
  if (( pr_rc != 1 )); then
    echo "  [hold] issue #${issue_number}: the open PR list of ${repo} is unreadable — not re-dispatching (fail closed)" >&2
    echo "0"; return 0
  fi

  echo "  [retry] issue #${issue_number}: status=${status} reason=${reason:-?} attempt=${attempt} < ${MAX_ATTEMPTS} → re-dispatching" >&2
  dispatch_issue_retry "$repo" "$issue_number" "$attempt"
  echo "1"
}

# scan_repo_issues <repo>: scan open issues labeled dev-lead for failed initial
# implementations and re-dispatch bounded retries.
scan_repo_issues() {
  local repo="$1"

  # Enumerate open issues carrying the dev-lead label but NOT the needs-human
  # escalation label. The issues endpoint also returns PRs, so filter
  # .pull_request==null to keep true issues only.
  local issues_json
  issues_json=$(gh_api_list "$repo" \
    "issues?state=open&labels=${DEV_LEAD_LABEL}&per_page=100" \
    "[.[] | select(.pull_request == null)
           | select([.labels[].name] | index(\"${NEEDS_HUMAN_LABEL}\") | not)
           | {number: .number}]") || true

  local issue_count
  issue_count=$(jq 'length' <<< "$issues_json")
  if [ "${issue_count:-0}" -eq 0 ]; then
    echo "  no open dev-lead issues in ${repo}"
    return 0
  fi

  echo "  found ${issue_count} open dev-lead issue(s)"
  local total_dispatched=0
  while IFS= read -r issue_entry; do
    local issue_number dispatched
    issue_number=$(echo "$issue_entry" | jq -r '.number')
    dispatched=$(scan_issue_for_retry "$repo" "$issue_number")
    total_dispatched=$(( total_dispatched + dispatched ))
  done < <(echo "$issues_json" | jq -c '.[]')

  echo "  dispatched ${total_dispatched} issue retries from ${repo}"
}

# list_repos_for_org <org>: list all non-fork repos in the org, leaving out GHSA
# temporary private forks. GitHub creates those for security advisories without
# the fork flag or a parent; they have issues and Actions disabled, so no
# dev-lead work can live in or be dispatched to them. No single field marks
# one, so a repo is left out only when ALL of these hold: it is private, its
# issues are disabled, and its name is another repo in the listing plus
# `-ghsa-` and a GHSA id (e.g. TalkTerm-ghsa-pc5f-cw67-7cmm next to TalkTerm).
# Hard-errors (non-zero exit) when the list is empty and not in DRY_RUN, since
# an empty result most likely means a token permission issue rather than a
# legitimately empty org — silently scanning 0 repos would hide misconfig.
list_repos_for_org() {
  local org="$1"
  local result
  result=$(gh repo list "$org" --limit 1000 --json nameWithOwner,isFork,isPrivate,hasIssuesEnabled \
    --jq '"-ghsa(-[23456789cfghjmpqrvwx]{4}){3}$" as $ghsa
          | [.[].nameWithOwner] as $names
          | [ .[] | select(.isFork == false)
              | select((.isPrivate == true and .hasIssuesEnabled == false
                        and (.nameWithOwner | test($ghsa))
                        and ((.nameWithOwner | sub($ghsa; "")) as $p | any($names[]; . == $p))) | not)
              | .nameWithOwner ]' 2>/dev/null || echo "[]")
  if [[ "$result" = "[]" ]] || [[ -z "$result" ]]; then
    echo "::warning::No repos found for org '${org}' — check GH_TOKEN has repo read scope" >&2
    if [[ "${DRY_RUN:-false}" != "true" ]]; then
      echo "::error::Aborting: scanning 0 repos would silently miss all rate-limited PRs" >&2
      exit 1
    fi
  fi
  echo "$result"
}

# main: orchestrates the retry scan across all configured repos and dispatches retries.
main() {
  echo "[retry] dev-lead-retry starting at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "[retry] dry_run=${DRY_RUN} dispatch_delay=${DISPATCH_DELAY_SEC}s"

  local all_repos=()

  # Collect repos from TARGET_ORG
  while IFS= read -r repo; do
    all_repos+=("$repo")
  done < <(list_repos_for_org "$TARGET_ORG" | jq -r '.[]')

  # Collect repos from DELEGATION_ORGS
  if [[ -n "$DELEGATION_ORGS" ]]; then
    for org in $DELEGATION_ORGS; do
      while IFS= read -r repo; do
        all_repos+=("$repo")
      done < <(list_repos_for_org "$org" | jq -r '.[]')
    done
  fi

  local repo_count="${#all_repos[@]}"
  echo "[retry] scanning ${repo_count} repo(s) across org(s)"

  # Hold each retry payload back from a target whose pinned parser does not
  # read all its fields (#2086). Off unless the workflow passes SWEEP_AGENT_REF.
  dcg_init || exit 1
  if [[ -n "$DCG_SWEEP_REF" ]]; then
    echo "[retry] sweep channel: ${DCG_SWEEP_REF} (a payload goes only to repos whose pinned parser reads all its fields)"
  else
    echo "[retry] SWEEP_AGENT_REF unset: per-target payload-field gate off (#2086)"
  fi

  # Read the budget poller's published result ONCE per run, here in the parent
  # shell: every scan below runs in a $(...) subshell and inherits the hold.
  budget_hold_init

  local repo_index=0
  for repo in "${all_repos[@]}"; do
    if [ "$repo_index" -gt 0 ] && [ "$DISPATCH_DELAY_SEC" -gt 0 ]; then
      # Stagger dispatches to avoid hammering the rate-limited API simultaneously
      echo "[retry] waiting ${DISPATCH_DELAY_SEC}s before next repo (stagger)..."
      sleep "$DISPATCH_DELAY_SEC"
    fi
    scan_repo "$repo"
    repo_index=$(( repo_index + 1 ))
  done

  for repo in "${all_repos[@]}"; do
    minimize_repo_spent_markers "$repo"
  done
  marker_cleanup_time_left \
    || echo "  [cleanup] the sweep has run ${SECONDS}s — leaving any remaining marker cleanup to the next one"

  echo "[retry] done at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

# hold_label_exit_guard_then_cleanup <rc> — remove the private marker directory
# after the guard has read the marker file, then apply the guard.
hold_label_exit_guard_then_cleanup() {
  local rc="$1"
  if [[ -n "${HOLD_LABEL_FAILED_FILE:-}" ]] && [[ -e "$HOLD_LABEL_FAILED_FILE" ]]; then
    export HOLD_LABEL_FAILED=1
  fi
  [[ -z "${HOLD_LABEL_FAILED_DIR:-}" ]] || rm -rf "$HOLD_LABEL_FAILED_DIR"
  hold_label_exit_guard "$rc"
}

# Run main only when executed directly (bash dev-lead-retry.sh), not when sourced
# by unit tests that exercise individual functions (scan_issue_for_retry, etc.).
if [[ "${BASH_SOURCE[0]}" = "${0}" ]]; then
  # A failed hold (#2142) must fail the scan even though escalation is `|| true`.
  # Escalations run inside command substitutions, so a failed hold is also
  # recorded in a file that survives the subshell; the guard reads it.
  # The marker lives in a private mktemp -d directory (mode 700): `mktemp -u`
  # would only print a name that something else could claim first.
  HOLD_LABEL_FAILED_DIR=$(mktemp -d)
  HOLD_LABEL_FAILED_FILE="$HOLD_LABEL_FAILED_DIR/failed"
  export HOLD_LABEL_FAILED_FILE
  # shellcheck disable=SC2154  # rc is set by the trap string itself
  trap 'rc=$?; hold_label_exit_guard_then_cleanup "$rc"' EXIT
  main "$@"
fi
