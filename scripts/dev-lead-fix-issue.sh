#!/usr/bin/env bash
set -euo pipefail
# dev-lead-fix-issue.sh — handles the issue intent
# Optional: PROMPTS_DIR (defaults to prompts/dev-lead relative to CWD)

source "$(dirname "$0")/engine.sh"
source "$(dirname "$0")/lib/git-identity.sh"
# _push_guard_record_pushed: record what this run pushes in the cross-run ledger
# a later run's push guard reads (#2313).
source "$(dirname "$0")/lib/git-push-guard.sh"
# Pure completion-claim helpers (#1445): body_has_completion_claim /
# claim_is_retracted / supersede_claim_body + the PC_CLAIM_RETRACTED_MARKER.
source "$(dirname "$0")/lib/premature-closure-detect.sh"
# Structured PR-body builders (#1805): dlpb_build_body produces the five
# required description sections so the PR is not escalated by triage for a
# description gap.
source "$(dirname "$0")/lib/dev-lead-pr-body.sh"
source "$(dirname "$0")/lib/hold-label.sh"
# Pure comment renderer (#1566): render_issue_comments filters + size-bounds the
# issue's comments into the ISSUE_COMMENTS prompt variable.
source "$(dirname "$0")/lib/issue-comments.sh"
# fp_render / fp_cleanup (#3038): the stable half of the prompt goes to Claude as
# system prompt text, so sessions share its cache.
source "$(dirname "$0")/lib/foundation-prompt.sh"
# net_diff_is_empty / net_diff_summary (#1786): refuse to open/claim a PR whose
# three-dot net diff against base is empty.
source "$(dirname "$0")/lib/net-diff-guard.sh"
# find_checkpoint / judge_checkpoint / apply_checkpoint (#1706): resume from the
# branch a timed-out pass saved, or say why not.
source "$(dirname "$0")/lib/checkpoint-resume.sh"
# redact_secrets (#2830): the lint-failure comment quotes lint output, which can
# echo lines of model-written code onto the public issue.
source "$(dirname "$0")/lib/redact.sh"

ISSUE_NUMBER="${ISSUE_NUMBER:-}"
REPO="${REPO:-${GITHUB_REPOSITORY:-}}"
DEV_LEAD_DRY_RUN="${DEV_LEAD_DRY_RUN:-false}"
export PROMPTS_DIR="${PROMPTS_DIR:-prompts/dev-lead}"

# Machine-readable marker the retry cron (dev-lead-retry.sh) scans for to requeue
# a failed initial issue implementation. Mirrors the PR-side conventions in
# dev-lead-fix-ci.sh / dev-lead-fix-reviews.sh:
#   <!-- dev-lead-issue <N> status=<failed|rate-limited> attempt=<K> reason=<r> run=<id> [reset=ISO] -->
ISSUE_MARKER_PREFIX="<!-- dev-lead-issue "
# Total attempts (initial + retries) before escalating to a human. Matches the
# MAX_ATTEMPTS=3 convention used by auto-rebase-retry.sh.
MAX_ATTEMPTS="${MAX_ATTEMPTS:-3}"
# Label applied when an issue can no longer be auto-retried; the retry cron
# skips issues carrying it.
NEEDS_HUMAN_LABEL="${NEEDS_HUMAN_LABEL:-dev-lead:needs-human}"

# Distinct, unmistakable prefix marking a checkpoint commit as incomplete (#1660).
# A stage timeout (exit 124) commits whatever the engine produced under this
# prefix and pushes the branch, so the partial work survives the ephemeral runner.
# The prefix must never collide with the normal "feat: implement issue" message so
# a reader — and any resolution gate — can tell partial, unreviewed work apart
# from a completed pass at a glance. It is deliberately never a completion claim.
CHECKPOINT_COMMIT_PREFIX="${CHECKPOINT_COMMIT_PREFIX:-checkpoint(dev-lead): INCOMPLETE —}"

# PR-limit admission gate (epic combsmith/.github#505 Phase 3) config.
# The shared guard + limits config live in the PUBLIC standards repo so every
# automation caller enforces the same org-wide cap. PLG_STANDARDS_DIR lets tests
# and offline runs source a local checkout instead of hitting the API.
PLG_SOURCE_REPO="${PLG_SOURCE_REPO:-combsmith/.github}"
PLG_SOURCE_REF="${PLG_SOURCE_REF:-main}"
PLG_DEFER_MARKER="<!-- dev-lead-issue-deferred -->"

# check_existing_pr: 0 = an open dev-lead PR exists for this issue, 1 = none,
# 2 = the open-PR list could not be read. Fail closed (#2793): on a failed call
# gh still prints the error body on stdout, so a non-zero exit or a count that is
# not a plain integer is "unknown", never "no PR" — reading it as zero risks a
# duplicate PR.
check_existing_pr() {
  local existing rc=0
  existing=$(gh api "repos/${REPO}/pulls?state=open" \
    --jq "[.[] | select(.head.ref | startswith(\"dev-lead/issue-${ISSUE_NUMBER}-\"))] | length" 2>/dev/null) || rc=$?
  if (( rc != 0 )) || [[ ! "$existing" =~ ^[0-9]+$ ]]; then
    return 2
  fi
  (( existing > 0 )) && return 0
  return 1
}

# read_issue <dest>: fetch the issue JSON into <dest> ONCE. Returns non-zero when
# the call fails or the response is not an issue (no string .title). gh writes
# the error response body to stdout on failure, so the exit status — not the
# output — decides (#2793).
read_issue() {
  local dest="$1"
  gh api "repos/${REPO}/issues/${ISSUE_NUMBER}" > "$dest" 2>/dev/null || return 1
  jq -e '.title | type == "string"' "$dest" >/dev/null 2>&1
}

# mark_preflight_failed_discoverable <reason> <attempt>
# Record a durable signal when marker posting fails, so dev-lead-retry.sh can
# still discover the issue (#2793). Best-effort: if labeling also fails, we exit
# with a loud error but have at least tried to record recovery signals.
mark_preflight_failed_discoverable() {
  local reason="$1" attempt="$2"
  # Record a label after marker-posting failure. dev-lead-retry.sh does not read
  # this label, so the label does not schedule a retry.
  gh label create "dev-lead:preflight-failed" --repo "$REPO" \
    --color "FFA500" --description "dev-lead preflight (issue read/PR check) failed; needs retry" \
    2>/dev/null || true
  if add_label_rest "$REPO" "$ISSUE_NUMBER" "dev-lead:preflight-failed" 2>/dev/null; then
    echo "::notice::Applied dev-lead:preflight-failed label to issue #${ISSUE_NUMBER} (reason=${reason} attempt=${attempt}); dev-lead-retry.sh does not read this label, so no retry is scheduled"
  fi
}

# stop_preflight_retryable <reason> <what>
# A GitHub read the run depends on failed before any engine call (#2793). Stop
# here, with no engine call, and record a retryable outcome: a
# `status=failed` dev-lead-issue marker that dev-lead-retry.sh (#781) requeues.
# It is `status=failed`, not `status=rate-limited`: a GitHub API quota error is
# not an engine quota refusal, and the budget breaker counts only the latter.
# On the last attempt it escalates to a human like an engine failure. In dry-run
# it posts nothing. Never returns — exits 1.
stop_preflight_retryable() {
  local reason="$1" what="$2"
  echo "::error::Could not read ${what} for issue #${ISSUE_NUMBER} (reason=${reason}) — stopping before any engine call"
  if [[ "$DEV_LEAD_DRY_RUN" = "true" ]]; then
    echo "[dry-run] fix-issue: would record a retryable ${reason} outcome on issue #${ISSUE_NUMBER}"
    exit 1
  fi
  local attempt run_url
  attempt=$(( $(count_prior_attempts) + 1 ))
  run_url="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-$REPO}/actions/runs/${GITHUB_RUN_ID:-}"
  if [[ "$attempt" -ge "$MAX_ATTEMPTS" ]]; then
    escalate_needs_human "$reason" "$attempt" "" \
      "Could not read ${what} for issue #${ISSUE_NUMBER} (reason=${reason}); retries exhausted (attempt ${attempt}/${MAX_ATTEMPTS}) — escalating to human" \
      "dev-lead could not read ${what} from the GitHub API, and automatic retries are exhausted (**attempt ${attempt} of ${MAX_ATTEMPTS}**). No engine ran.

- **Cause:** \`${reason}\`
- **Run:** ${run_url}

Check the GitHub API quota and token for this repository. To retry, remove the \`${NEEDS_HUMAN_LABEL}\` label and re-apply the \`dev-lead\` label." 1 1
  fi
  # The marker is the only thing dev-lead-retry.sh can discover, and the write can
  # fail for the same reason as the read (exhausted quota), so retry it a bounded
  # number of times before giving up. If posting fails, record a durable label
  # signal so the retry sweep can still discover the issue (#2793).
  local marker_body post_try
  marker_body="${ISSUE_MARKER_PREFIX}${ISSUE_NUMBER} status=failed attempt=${attempt} reason=${reason} run=${GITHUB_RUN_ID:-} -->
## Dev-Lead: could not read ${what} — will retry

dev-lead could not read ${what} from the GitHub API (for example, the hourly API quota was used up), so it stopped before running any engine. This was **attempt ${attempt} of ${MAX_ATTEMPTS}**; dev-lead will retry automatically. You can also re-apply the \`dev-lead\` label to retry now.

- **Cause:** \`${reason}\`
- **Run:** ${run_url}"
  for post_try in 1 2 3; do
    if gh issue comment "$ISSUE_NUMBER" --repo "$REPO" --body "$marker_body" >/dev/null 2>&1; then
      exit 1
    fi
    [[ "$post_try" -lt 3 ]] && sleep "${PREFLIGHT_POST_RETRY_DELAY:-5}"
  done
  echo "::error::Could not post the retry marker on issue #${ISSUE_NUMBER}; recording durable signal for discovery"
  mark_preflight_failed_discoverable "$reason" "$attempt"
  exit 1
}

# count_prior_attempts: highest attempt= recorded in any prior dev-lead-issue
# marker on this issue (0 if none). The next attempt is this value + 1.
# --paginate keeps the count accurate on issues with >30 comments.
count_prior_attempts() {
  local prefix="${ISSUE_MARKER_PREFIX}${ISSUE_NUMBER} " resp rc=0 n
  # Capture the response and its status separately: a failed request must yield
  # exactly one value (0 = no known history), never two from a fallback echo.
  resp=$(gh api --paginate "repos/${REPO}/issues/${ISSUE_NUMBER}/comments?per_page=100" 2>/dev/null) || rc=$?
  if (( rc != 0 )); then
    echo 0
    return 0
  fi
  n=$(printf '%s' "$resp" | jq -s -r --arg p "$prefix" '
        [ .[] | .[]? | .body // ""
          | select(contains($p))
          | capture("attempt=(?<a>[0-9]+)").a
          | tonumber
        ] | max // 0' 2>/dev/null) || n=0
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  echo "$n"
}

# html_escape: escape &, <, > so a redacted snippet cannot break the wrapping
# <pre>/<details> block in the issue comment (mirrors engine.sh:run_writer).
html_escape() {
  sed 's|&|\&amp;|g; s|<|\&lt;|g; s|>|\&gt;|g'
}

# session_snippet: redacted ~40-line tail of the engine session output, wrapped
# in a collapsible <details> block. The source file is already secret-scrubbed
# by engine.sh:run_writer, so no further redaction is needed here.
session_snippet() {
  [[ -s "$DEV_LEAD_SIDECAR_DIR/dev-lead-session-output.txt" ]] || return 0
  printf '<details><summary>Last 40 lines of engine output (redacted)</summary>\n\n<pre>\n'
  tail -n 40 "$DEV_LEAD_SIDECAR_DIR/dev-lead-session-output.txt" | html_escape
  printf '\n</pre>\n</details>'
}

# ensure_needs_human_label: idempotently create then apply the escalation label.
# gh issue edit --add-label fails if the label does not exist, so create first.
ensure_needs_human_label() {
  gh label create "$NEEDS_HUMAN_LABEL" --repo "$REPO" \
    --color B60205 --description "dev-lead could not complete this issue; needs human attention" \
    2>/dev/null || true
  if add_label_rest "$REPO" "$ISSUE_NUMBER" "$NEEDS_HUMAN_LABEL"; then
    mark_hold_applied
  fi
}

# escalate_needs_human <reason> <attempt> <snippet> <error_line> <cause_markdown> [exit_code]
# Single source of truth for the non-retryable escalation path shared by the
# missing-binary / timeout / retries-exhausted branches. Performs the five common
# steps: emit ::error::, apply the needs-human label, post the
# `status=needs-human` marker comment (byte-identical across branches — the retry
# cron and the #1019 fleet-monitor parse it), append the run-agnostic redacted
# session snippet, then exit. Callers pass only their reason-specific cause text
# (which carries its own run link + any extra bullets/guidance). Never returns.
escalate_needs_human() {
  # Guard the required args before referencing them: under `set -u` a miscall
  # with too few args would otherwise crash with an unbound-variable error —
  # and on the escalation path a crash means the human is never notified.
  if [[ "$#" -lt 5 ]]; then
    echo "::error::escalate_needs_human requires 5 args (reason attempt snippet error_line cause_markdown); got $#" >&2
    exit 1
  fi
  local reason="$1" attempt="$2" snippet="$3" error_line="$4" cause_markdown="$5" exit_code="${6:-1}" skip_retract="${7:-}"
  echo "::error::${error_line}"
  ensure_needs_human_label
  gh issue comment "$ISSUE_NUMBER" --repo "$REPO" --body "<!-- dev-lead-issue ${ISSUE_NUMBER} status=needs-human attempt=${attempt} reason=${reason} run=${GITHUB_RUN_ID:-} -->
## Dev-Lead: cannot implement issue #${ISSUE_NUMBER} — needs human attention

${cause_markdown}

${snippet}" 2>/dev/null || true
  # Terminal failure (#1445, AC #3): any completion claim posted before the work
  # was durable is now false — supersede it in place so the issue never reads as
  # delivered while nothing landed. Runs on every needs-human branch (missing-
  # binary / timeout / retries-exhausted), never on the retryable path.
  # A preflight read failure made no changes, so it passes skip_retract=1: a valid
  # completion record (e.g. an open PR's) must stand.
  [[ -n "$skip_retract" ]] || retract_prior_completion_claims "$reason"
  exit "$exit_code"
}

# retract_prior_completion_claims <reason>
# Find any standing completion claim on this issue (the durable status=completed
# marker OR a legacy "## Completed" / "Implementation Complete" comment the engine
# posted mid-run) and supersede it IN PLACE: prepend a dated strike-through banner
# (carrying PC_CLAIM_RETRACTED_MARKER) and strike the claim's heading, reusing the
# docs/metrics-baseline.md dated-correction convention. Idempotent — a comment
# already carrying the marker is skipped. Best-effort: every gh failure is
# swallowed so retraction never turns a clean escalation into a hard error.
retract_prior_completion_claims() {
  local reason="${1:-}" today comments enc obj id body banner new_body tmp
  today=$(date -u +%Y-%m-%d)

  # List id+body for every comment, base64-encoded per row so multi-line bodies
  # survive the read loop intact. Uses jq as a pipe stage (gh's own --jq is not
  # applied by the test stubs), mirroring count_prior_attempts.
  comments=$(gh api --paginate "repos/${REPO}/issues/${ISSUE_NUMBER}/comments?per_page=100" 2>/dev/null \
    | jq -s -r '[ .[] | .[]? ] | .[] | {id: .id, body: (.body // "")} | @base64' 2>/dev/null) || return 0
  [[ -n "$comments" ]] || return 0

  while IFS= read -r enc; do
    [[ -n "$enc" ]] || continue
    obj=$(printf '%s' "$enc" | base64 -d 2>/dev/null) || continue
    id=$(printf '%s' "$obj" | jq -r '.id' 2>/dev/null) || continue
    body=$(printf '%s' "$obj" | jq -r '.body' 2>/dev/null) || continue
    [[ -n "$id" ]] && [[ "$id" != "null" ]] || continue
    body_has_completion_claim "$body" || continue
    claim_is_retracted "$body" && continue

    # If the claim references a durable merged PR (pr=NNN), the work did land —
    # retraction would incorrectly strike a genuine completion record. Skip it.
    local pr_ref
    pr_ref=$(printf '%s' "$body" | grep -oE 'pr=[0-9]+' | grep -oE '[0-9]+' | head -1 2>/dev/null || true)
    if [[ -n "$pr_ref" ]]; then
      local pr_state
      pr_state=$(gh pr view "$pr_ref" --repo "$REPO" --json state --jq '.state' 2>/dev/null || echo "")
      [[ "$pr_state" = "MERGED" ]] && continue
    fi

    banner="${PC_CLAIM_RETRACTED_MARKER}
> **[Retracted ${today} — superseded]** This completion claim was published **before the work was durable**. The run subsequently ended without landing anything on \`main\` (reason=\`${reason}\`, run=${GITHUB_RUN_ID:-}), so it produced nothing. The claim is struck in place (not deleted) per this repo's dated-correction convention; see the \`needs-human\` escalation on this issue for status."
    new_body=$(supersede_claim_body "$body" "$banner")

    tmp=$(mktemp) || continue
    printf '%s' "$new_body" > "$tmp"
    gh api -X PATCH "repos/${REPO}/issues/comments/${id}" -F "body=@${tmp}" >/dev/null 2>&1 || true
    rm -f "$tmp"
    echo "::notice::Retracted stale completion claim (comment ${id}) on issue #${ISSUE_NUMBER} — run failed (${reason}), nothing landed."
  done <<< "$comments"
}

# checkpoint_push_partial_work
# On a stage timeout (exit 124), preserve whatever the engine produced before it
# was killed instead of discarding it (#1660). Commits any uncommitted changes
# under CHECKPOINT_COMMIT_PREFIX (so the commit is unmistakably incomplete) and
# pushes the working branch. Echoes the pushed branch name on success (rc 0);
# returns non-zero if there is nothing to preserve or the push could not happen
# (the caller then falls back to the "not pushed" note).
#
# Why this runs here rather than via a trap or a fractional-budget checkpoint:
# the per-tier budget is `timeout "$ACTION_TIMEOUT_SEC" claude …` in engine.sh,
# which wraps ONLY the engine child — this orchestrating script is never itself
# under `timeout`. So exit 124 is delivered synchronously to a fully-alive shell
# and we push in ordinary control flow. A trap has no kill signal to catch here
# (the run is not under `timeout`), and a fractional (~80%) checkpoint would have
# to guess when the cap hits; exit 124 needs no guessing.
#
# It deliberately opens NO pull request and posts NO completion claim, so a
# checkpoint can never satisfy the harness-only resolution gate (#1621/#1691) —
# resolution stays gated on a complete pass.
checkpoint_push_partial_work() {
  local br="${branch:-}"
  [[ -n "$br" ]] || return 1

  # Anything to preserve? Uncommitted changes OR commits the engine made past the
  # pre-engine SHA (it may have committed via Bash before the later phase timed out).
  local has_uncommitted=false has_commits=false
  [[ -n "$(git status --porcelain 2>/dev/null)" ]] && has_uncommitted=true
  if [[ -n "${pre_engine_sha:-}" ]] && [[ "$(git rev-parse HEAD 2>/dev/null)" != "$pre_engine_sha" ]]; then
    has_commits=true
  fi
  if ! $has_uncommitted && ! $has_commits; then
    return 1
  fi

  # Commit any uncommitted work under the incomplete marker. We deliberately do
  # NOT run the lint gate here: this is partial, unreviewed work by definition, and
  # blocking the checkpoint on lint would defeat the point (preserve what exists).
  # The marker + escalation comment make the incompleteness unmistakable.
  if $has_uncommitted; then
    git add -A >/dev/null 2>&1 || return 1
    git commit -m "${CHECKPOINT_COMMIT_PREFIX} partial work for issue #${ISSUE_NUMBER} (stage timeout — unreviewed, do not merge)" \
      -m "$(dev_lead_stamp_trailer)" >/dev/null 2>&1 || return 1
  else
    # The engine committed everything itself. An empty marker commit keeps the
    # branch unmistakably incomplete, and lets a later pass find it (#1706).
    git commit --allow-empty -m "${CHECKPOINT_COMMIT_PREFIX} partial work for issue #${ISSUE_NUMBER} (stage timeout — unreviewed, do not merge)" \
      -m "$(dev_lead_stamp_trailer)" >/dev/null 2>&1 || return 1
  fi

  # Push the branch so the work lands on the remote before the run exits, and
  # record its commits as dev-lead's for later runs' push guard (#2313).
  local published
  published=$(git rev-list HEAD --not --remotes=origin 2>/dev/null || true)
  git push --set-upstream origin "$br" >/dev/null 2>&1 || return 1
  _push_guard_record_pushed "$published" origin

  printf '%s\n' "$br"
  return 0
}

# post_checkpoint_notice <heading> <text>
# Say on the issue what this pass does with the saved work (#1706). The leading
# marker keeps the notice out of later prompts (issue-comments.sh) and is not a
# `dev-lead-issue` status marker, so it never counts as an attempt.
post_checkpoint_notice() {
  local heading="$1" text="$2"
  echo "::notice::Issue #${ISSUE_NUMBER}: ${heading} — checkpoint ${CHECKPOINT_BRANCH:-unknown} ${CHECKPOINT_SHA:-}: ${CHECKPOINT_VERDICT}: ${CHECKPOINT_REASON}"
  gh issue comment "$ISSUE_NUMBER" --repo "$REPO" --body "<!-- dev-lead-checkpoint ${ISSUE_NUMBER} verdict=${CHECKPOINT_VERDICT} run=${GITHUB_RUN_ID:-} -->
## Dev-Lead: ${heading}

${text}

- **Saved branch:** \`${CHECKPOINT_BRANCH:-unknown}\`
- **Saved commit:** \`${CHECKPOINT_SHA:-unknown}\`
- **Verdict:** \`${CHECKPOINT_VERDICT} — ${CHECKPOINT_REASON}\`
- **Run:** ${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-$REPO}/actions/runs/${GITHUB_RUN_ID:-}" 2>/dev/null || true
}

# resume_from_checkpoint <prompt_file>
# Run on the fresh working branch, before the engine (#1706). When a timed-out
# pass left a checkpoint that is safe to use, put its changes in the workspace
# and add the resume instructions to the prompt (rc 0). Otherwise leave both as
# they are (rc 1), with a stated reason unless there was no checkpoint at all.
resume_from_checkpoint() {
  local prompt="$1" find_rc=0 resume_prompt="${PROMPTS_DIR}/fix-issue-resume.md" rendered=""
  CHECKPOINT_VERDICT=""
  find_checkpoint || find_rc=$?
  case "$find_rc" in
    0) judge_checkpoint ;;
    1) return 1 ;;
    *) CHECKPOINT_VERDICT="error" ;;
  esac

  if [[ "$CHECKPOINT_VERDICT" = safe ]]; then
    # Without the instructions the engine would take partial work for finished work.
    export CHECKPOINT_BRANCH CHECKPOINT_SHA
    # shellcheck disable=SC2016  # envsubst takes the names literally
    rendered=$(envsubst '${ISSUE_NUMBER} ${CHECKPOINT_BRANCH} ${CHECKPOINT_SHA}' < "$resume_prompt" 2>/dev/null) || rendered=""
    if [[ -z "$rendered" ]]; then
      CHECKPOINT_VERDICT="error" CHECKPOINT_REASON="the resume instructions could not be read"
    elif ! apply_checkpoint; then
      CHECKPOINT_VERDICT="error" CHECKPOINT_REASON="the saved changes could not be applied"
    fi
  fi

  if [[ "$CHECKPOINT_VERDICT" != safe ]]; then
    local why="An earlier pass timed out and left a saved branch, but this pass is **not** using it. The branch is left as it is."
    [[ -n "$CHECKPOINT_BRANCH" ]] || why="This pass could not check whether an earlier one left saved work, so it starts from nothing."
    post_checkpoint_notice "starting over on issue #${ISSUE_NUMBER}" "$why"
    return 1
  fi
  printf '%s\n' "$rendered" >> "$prompt"
  # The half Claude gets as its message, when the prompt was split (#3038).
  [[ ! -f "$prompt.run" ]] || printf '%s\n' "$rendered" >> "$prompt.run"
  post_checkpoint_notice "resuming issue #${ISSUE_NUMBER} from saved work" \
    "An earlier pass timed out. This pass **continues from the work it saved**, merged with the current target branch. That work is still unreviewed: every check applies to it in full."
  return 0
}

# handle_engine_failure <engine_rc>
# Replaces the previous silent `exit 1` (and unifies the rate-limit branch).
# Classifies the cause via the /tmp/dev-lead-failure-reason sidecar written by
# engine.sh, surfaces it on the issue (marker + human-readable comment + run
# link + redacted snippet), and decides retry vs. human escalation. Never
# returns — exits 2 for rate-limit, 1 otherwise (exit semantics unchanged).
handle_engine_failure() {
  local engine_rc="$1"
  rm -f "${prompt_file:-}" ${prompt_file:+"$prompt_file.system" "$prompt_file.run"}

  # Cause class from the engine layer; default to engine-error if the sidecar is
  # absent (e.g. an older engine.sh). exit 2 always means rate-limited.
  local reason="engine-error"
  if [[ -s "$DEV_LEAD_SIDECAR_DIR/dev-lead-failure-reason" ]]; then
    reason=$(tr -d '[:space:]' < "$DEV_LEAD_SIDECAR_DIR/dev-lead-failure-reason")
  fi
  [[ -n "$reason" ]] || reason="engine-error"
  [ "$engine_rc" -eq 2 ] && reason="rate-limited"

  local reset=""
  [[ -f "$DEV_LEAD_SIDECAR_DIR/dev-lead-rate-limit-reset" ]] && reset=$(cat "$DEV_LEAD_SIDECAR_DIR/dev-lead-rate-limit-reset")

  local attempt
  attempt=$(( $(count_prior_attempts) + 1 ))
  local run_url="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-$REPO}/actions/runs/${GITHUB_RUN_ID:-}"
  local snippet
  snippet=$(session_snippet)

  # Deterministic infra failure (missing engine binary): retrying cannot help —
  # escalate to a human immediately, no retry marker.
  if [[ "$reason" = "missing-binary" ]]; then
    escalate_needs_human "$reason" "$attempt" "$snippet" \
      "Engine binary missing while implementing issue #${ISSUE_NUMBER} — escalating to human" \
      "A required engine binary was missing in the runner environment while implementing this issue. This is an **infrastructure/configuration** problem, not a transient error, so automatic retry is disabled.

- **Cause:** \`${reason}\`
- **Run:** ${run_url}

Please check the runner/engine configuration, then re-apply the \`dev-lead\` label to retry."
  fi

  # Deterministic credential config-gap (#1591): an engine (e.g. Copilot) was
  # skipped because its token was missing/placeholder/unsupported and it was the
  # sole terminal cause. Like missing-binary, retrying cannot help until a human
  # sets the secret — escalate immediately with NO retry marker so the retry cron
  # does not requeue an attempt that can never succeed. This is distinct from a
  # rate limit: the condition cannot change on its own.
  if [[ "$reason" = "unconfigured" ]]; then
    escalate_needs_human "$reason" "$attempt" "$snippet" \
      "Engine credential missing/placeholder while implementing issue #${ISSUE_NUMBER} — escalating to human" \
      "A required engine credential (e.g. the Copilot token \`COPILOT_GITHUB_TOKEN\`) was **missing, a placeholder, or an unsupported type** while implementing this issue. This is a deterministic **authentication/configuration** gap, not a transient rate limit, so automatic retry is disabled — retrying cannot succeed until the secret is set.

- **Cause:** \`${reason}\`
- **Run:** ${run_url}

Set the missing engine credential (and confirm it is a supported token type), then re-apply the \`dev-lead\` label to retry."
  fi

  # Stage timeout (exit 124): a first-class, NON-retryable condition. A
  # same-budget retry would just time out again, so — like missing-binary —
  # escalate to a human on the FIRST occurrence with NO retry marker (the retry
  # cron skips dev-lead:needs-human). The comment states the tier, elapsed
  # seconds, and budget, plus split/raise guidance. This branch precedes the
  # attempt-ceiling / retry logic below on purpose. (#1018)
  if [[ "$reason" = "timeout" ]]; then
    local tier="deep/action" budget="unknown" elapsed="unknown" raise_var="DEEP_TIMEOUT_SEC"
    [[ -s "$DEV_LEAD_SIDECAR_DIR/dev-lead-timeout-tier" ]]    && tier=$(tr -d '[:space:]' < "$DEV_LEAD_SIDECAR_DIR/dev-lead-timeout-tier")
    [[ -s "$DEV_LEAD_SIDECAR_DIR/dev-lead-timeout-budget" ]]  && budget=$(tr -d '[:space:]' < "$DEV_LEAD_SIDECAR_DIR/dev-lead-timeout-budget")
    [[ -s "$DEV_LEAD_SIDECAR_DIR/dev-lead-timeout-elapsed" ]] && elapsed=$(tr -d '[:space:]' < "$DEV_LEAD_SIDECAR_DIR/dev-lead-timeout-elapsed")
    case "$tier" in
      action|writer) raise_var="ACTION_TIMEOUT_SEC" ;;
      deep)          raise_var="DEEP_TIMEOUT_SEC" ;;
    esac

    # Checkpoint-push partial work (#1660): if the engine produced commits or
    # staged/uncommitted changes before the timeout, preserve them on the remote
    # under an INCOMPLETE marker instead of discarding them. On success the
    # escalation names the pushed branch and calls the work partial/unreviewed;
    # only if the push genuinely could not happen do we fall back to the older
    # "not recoverable from this run" note (#1003).
    local work_note="" checkpoint_branch=""
    checkpoint_branch=$(checkpoint_push_partial_work) || checkpoint_branch=""
    if [[ -n "$checkpoint_branch" ]]; then
      work_note="

> **Partial work was checkpoint-pushed to \`${checkpoint_branch}\`.** The engine produced changes before the timeout; rather than lose them, they were committed with the \`${CHECKPOINT_COMMIT_PREFIX}\` marker and pushed to that branch. **This work is partial and unreviewed** — no pull request was opened and no review threads were resolved, so it must **not** be merged as-is. To continue, remove the \`${NEEDS_HUMAN_LABEL}\` label and re-apply \`dev-lead\`: the next pass picks this work up if that is still safe, and says why if it starts over. Editing the issue description makes it start over; add a comment instead."
    elif [[ -n "$(git status --porcelain 2>/dev/null)" ]] || \
       { [[ -n "${pre_engine_sha:-}" ]] && [[ "$(git rev-parse HEAD 2>/dev/null)" != "$pre_engine_sha" ]]; }; then
      work_note="

> **Note: the engine had produced changes before the timeout,** but they could not be pushed from this run, so they are **not recoverable** (the runner is ephemeral). The redacted session snippet below shows what it attempted — treat it as context, not restorable output. Re-apply \`dev-lead\` after splitting the issue or raising the budget to regenerate the work."
    fi

    escalate_needs_human "$reason" "$attempt" "$snippet" \
      "Stage timeout (exit 124) while implementing issue #${ISSUE_NUMBER} at the ${tier} tier (elapsed=${elapsed}s, budget=${budget}s) — escalating to human (no same-budget retry)" \
      "A stage **timed out** (exit 124) while implementing this issue. A timeout is treated as a first-class, **non-retryable** condition — retrying with the same budget would just time out again — so this escalates for human review on the **first** occurrence instead of wasting a same-budget retry.

- **Cause:** \`${reason}\`
- **Tier:** ${tier}
- **Elapsed:** ${elapsed}s
- **Budget:** ${budget}s
- **Run:** ${run_url}

This hit the max ${tier} budget. **Split this issue** into smaller, independently-implementable pieces, or **raise \`vars.${raise_var}\`**, then re-apply the \`dev-lead\` label.${work_note}"
  fi

  # Retries exhausted: escalate to a human, no further retry marker. Preserve the
  # exit-2-on-rate-limit contract (engine_rc==2) via the helper's exit_code arg.
  if [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
    local exhausted_exit=1
    [ "$engine_rc" -eq 2 ] && exhausted_exit=2
    escalate_needs_human "$reason" "$attempt" "$snippet" \
      "Engine failed to implement issue #${ISSUE_NUMBER} (reason=${reason}); retries exhausted (attempt ${attempt}/${MAX_ATTEMPTS}) — escalating to human" \
      "Automatic retries are exhausted (**attempt ${attempt} of ${MAX_ATTEMPTS}**). The most recent failure was \`${reason}\`.

- **Run:** ${run_url}

Please review the failures above. To retry anyway, remove the \`${NEEDS_HUMAN_LABEL}\` label and re-apply the \`dev-lead\` label." \
      "$exhausted_exit"
  fi

  # Retryable (rate-limited or engine-error, attempt < MAX): post the marker the
  # retry cron scans for, plus a human-readable comment with the cause.
  local status="failed"
  [[ "$reason" = "rate-limited" ]] && status="rate-limited"
  local reset_attr=""
  [[ -n "$reset" ]] && reset_attr=" reset=${reset}"
  local marker="${ISSUE_MARKER_PREFIX}${ISSUE_NUMBER} status=${status} attempt=${attempt} reason=${reason} run=${GITHUB_RUN_ID:-}${reset_attr} -->"

  local cause_line reset_line=""
  if [[ "$reason" = "rate-limited" ]]; then
    echo "::warning::All engines rate-limited while implementing issue #${ISSUE_NUMBER} (attempt ${attempt}/${MAX_ATTEMPTS}) — will retry automatically"
    cause_line="All engines were **rate-limited**."
    [[ -n "$reset" ]] && reset_line="
- **Limit resets:** ${reset}"
  else
    echo "::error::Engine failed to implement issue #${ISSUE_NUMBER} (reason=${reason}, attempt ${attempt}/${MAX_ATTEMPTS}) — will retry automatically"
    cause_line="The engine failed (\`${reason}\` — e.g. a timeout or transient engine error)."
  fi

  gh issue comment "$ISSUE_NUMBER" --repo "$REPO" --body "${marker}
## Dev-Lead: issue #${ISSUE_NUMBER} implementation failed — will retry

${cause_line} This was **attempt ${attempt} of ${MAX_ATTEMPTS}**; dev-lead will retry automatically. You can also re-apply the \`dev-lead\` label to retry now.

- **Cause:** \`${reason}\`
- **Run:** ${run_url}${reset_line}

${snippet}" 2>/dev/null || true

  [ "$engine_rc" -eq 2 ] && exit 2
  exit 1
}

# _plg_fetch <repo-relative-path> <dest>: populate <dest> with the file at
# <repo-relative-path>. Prefer a local checkout (PLG_STANDARDS_DIR, used by
# tests/offline runs); otherwise fetch from the PUBLIC PLG_SOURCE_REPO via the
# contents API. Returns non-zero on any failure or empty result so callers can
# fail-open.
_plg_fetch() {
  [[ "$#" -lt 2 ]] && return 1
  local path="$1" dest="$2"
  if [[ -n "${PLG_STANDARDS_DIR:-}" ]]; then
    local src="${PLG_STANDARDS_DIR}/${path}"
    [[ -f "$src" ]] || return 1
    cp "$src" "$dest" 2>/dev/null || return 1
  else
    gh api "repos/${PLG_SOURCE_REPO}/contents/${path}?ref=${PLG_SOURCE_REF}" \
      --jq '.content' 2>/dev/null | base64 -d > "$dest" 2>/dev/null || return 1
  fi
  [[ -s "$dest" ]]
}

# admission_gate_allows: returns 0 (allow) / 1 (defer). Fetches the shared guard
# + limits config from the public standards repo and asks plg_admission_gate
# whether a new "dev-lead" automation PR may be opened. FAIL-OPEN: any fetch,
# sourcing, or unexpected-rc problem allows PR creation so a guard defect never
# blocks the pipeline. rc==1 from the guard is the only real "defer".
admission_gate_allows() {
  local tmp guard config
  tmp="$(mktemp -d)" || { echo "::warning::PR-limit gate: mktemp failed — failing open (allowing PR)"; return 0; }
  guard="${tmp}/pr-limit-gate.sh"
  config="${tmp}/pr-limits.json"

  if ! _plg_fetch "scripts/lib/pr-limit-gate.sh" "$guard"; then
    echo "::warning::PR-limit gate: could not fetch guard (scripts/lib/pr-limit-gate.sh) from ${PLG_SOURCE_REPO}@${PLG_SOURCE_REF} — failing open (allowing PR)"
    rm -rf "$tmp"
    return 0
  fi
  if ! _plg_fetch "standards/pr-limits.json" "$config"; then
    echo "::warning::PR-limit gate: could not fetch config (standards/pr-limits.json) from ${PLG_SOURCE_REPO}@${PLG_SOURCE_REF} — failing open (allowing PR)"
    rm -rf "$tmp"
    return 0
  fi

  # Source the guard defensively: an `if ! source` guard keeps a non-zero return
  # from the sourced file from tripping set -e, and declare -F confirms the entry
  # point actually exists before we call it.
  # shellcheck source=/dev/null
  if ! source "$guard" || ! declare -F plg_admission_gate >/dev/null; then
    echo "::warning::PR-limit gate: guard did not source or define plg_admission_gate — failing open (allowing PR)"
    rm -rf "$tmp"
    return 0
  fi

  local rc=0
  PR_LIMITS_CONFIG="$config" plg_admission_gate "dev-lead" >/dev/null || rc=$?
  rm -rf "$tmp"

  case "$rc" in
    0) return 0 ;;  # under cap — allow PR creation
    1) return 1 ;;  # at/over cap — real defer
    *) echo "::warning::PR-limit gate: unexpected exit code ${rc} from plg_admission_gate — failing open (allowing PR)"
       return 0 ;;
  esac
}

# deferral_comment_exists: 0 when a deferral comment (body starting with
# PLG_DEFER_MARKER) already exists on the issue. Paginates so a marker on a later
# comment page is not missed (which would cause a duplicate defer comment), and
# null-safe on bodyless comments. Robust to gh failure or a non-numeric result —
# both treated as "not exists" so a transient API error never suppresses a
# needed comment. gh --paginate applies --jq per page (one number per page);
# jq -s 'add // 0' sums the per-page counts.
deferral_comment_exists() {
  local count
  count=$(gh api --paginate "repos/${REPO}/issues/${ISSUE_NUMBER}/comments" \
    --jq "[.[] | select((.body // \"\") | startswith(\"${PLG_DEFER_MARKER}\"))] | length" 2>/dev/null \
    | jq -s 'add // 0' 2>/dev/null || echo 0)
  [[ "$count" =~ ^[0-9]+$ ]] || count=0
  [ "$count" -gt 0 ]
}

# post_deferral_comment: idempotently post a single deferral comment. No-op if a
# deferral comment already exists, so repeated runs never spam the issue. The
# body starts with PLG_DEFER_MARKER on its own line. gh errors are swallowed —
# a failed comment must not turn a benign defer into a hard failure.
post_deferral_comment() {
  if deferral_comment_exists; then
    return 0
  fi
  gh issue comment "$ISSUE_NUMBER" --repo "$REPO" --body "${PLG_DEFER_MARKER}
## Dev-Lead: implementation deferred — automation PR queue is full

**No pull request was opened** for issue #${ISSUE_NUMBER}. The org-wide
open-automation-PR queue is currently at its signed-off cap (see
\`standards/pr-limits.json\` in \`${PLG_SOURCE_REPO}\`).

This issue stays labeled \`dev-lead\` and will be re-attempted automatically once
the queue drains — no action is required." 2>/dev/null || true
}

# abort_empty_net_diff <base_ref>
# The implementation pass produced NO net change against the base (the three-dot
# `origin/<base>...HEAD` diff is empty), so opening a PR now would either be empty
# or — if it carried self-cancelling commits — auto-close this issue via
# `Closes #N` while nothing is actually fixed (#1786, slice 1 of #1620). Refuse:
# push nothing, open no PR, post no completion claim; label the issue for a human
# and explain why. Never returns — exits 1.
abort_empty_net_diff() {
  local base_ref="$1"
  echo "::error::Empty net diff: issue #${ISSUE_NUMBER}'s branch has no net change against origin/${base_ref} — refusing to open an empty/self-cancelling PR (#1786)"
  ensure_needs_human_label
  local run_url="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-$REPO}/actions/runs/${GITHUB_RUN_ID:-}"
  gh issue comment "$ISSUE_NUMBER" --repo "$REPO" --body "<!-- dev-lead-issue ${ISSUE_NUMBER} status=needs-human reason=empty-net-diff run=${GITHUB_RUN_ID:-} -->
## Dev-Lead: no net change — not opening a PR for issue #${ISSUE_NUMBER}

The implementation pass produced **no net difference** against \`${base_ref}\`: the three-dot \`origin/${base_ref}...HEAD\` diff is empty (zero changed files). This happens when a change is made and then reverted in the same branch. Opening a PR now would either be empty or, if it carried self-cancelling commits, auto-close this issue via \`Closes #${ISSUE_NUMBER}\` while the work remains undone (#1786).

**No branch was pushed, no pull request was opened, and no completion claim was posted.** This issue is labeled \`${NEEDS_HUMAN_LABEL}\` for human attention.

- **Run:** ${run_url}" 2>/dev/null || true
  fp_cleanup "${prompt_file:-}"
  exit 1
}

# post_completion_claim <pr_url> <head_sha> [base_ref]
# Post the DURABLE completion record (#1445, AC #1/#2) — only ever called AFTER
# the work is durable (commits pushed + PR opened). It carries a machine-readable
# marker plus the two verifiable artifacts (PR number + head SHA) so a reader can
# confirm it in one click and the #1445 audit can check it mechanically. This is
# the ONLY completion claim the pipeline posts; the engine's own Phase-6 note is
# explicitly provisional (see prompts/dev-lead/fix-issue.md).
#
# #1786: the claim must NEVER post when the net diff against base is empty, and
# must state the net change (file count + line delta) so the record is falsifiable
# rather than an unqualified "complete".
post_completion_claim() {
  local pr_url="$1" head_sha="$2" base_ref="${3:-${BASE_REF:-main}}" pr_number run_url
  # Belt-and-suspenders (#1786): the PR-open guard already aborts on an empty net
  # diff before this is reached, but never assert completion for a net-zero PR.
  if net_diff_is_empty "$base_ref"; then
    echo "::warning::Skipping completion claim for issue #${ISSUE_NUMBER}: net diff against origin/${base_ref} is empty (#1786)"
    return 0
  fi
  pr_number=$(printf '%s' "$pr_url" | sed -nE 's#.*/pull/([0-9]+).*#\1#p')
  [[ -n "$pr_number" ]] || pr_number="unknown"
  run_url="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-$REPO}/actions/runs/${GITHUB_RUN_ID:-}"
  local net_change
  net_change=$(net_diff_summary "$base_ref")
  gh issue comment "$ISSUE_NUMBER" --repo "$REPO" --body "<!-- dev-lead-issue ${ISSUE_NUMBER} status=completed pr=${pr_number} sha=${head_sha} run=${GITHUB_RUN_ID:-} -->
## Dev-Lead: Implementation Complete — PR #${pr_number}

The implementation for issue #${ISSUE_NUMBER} is **durable**: commits are pushed and a pull request is open. This record is backed by verifiable artifacts you can confirm in one click.

- **Pull request:** ${pr_url}
- **Head commit:** \`${head_sha}\`
- **Net change against \`${base_ref}\`:** ${net_change}
- **Run:** ${run_url}

Review happens on the PR. Acceptance criteria and test results are evidenced by the PR's diff and CI checks — not asserted here. If a later stage fails, this claim is retracted in place." 2>/dev/null || true
}

# render_issue_template <template> <output>: substitute only the variables its
# <!-- VARIABLES: --> header declares.
render_issue_template() {
  local vars_spec
  vars_spec=$(grep -m1 '<!-- VARIABLES:' "$1" 2>/dev/null \
    | sed 's/<!-- VARIABLES: //; s/ -->//' \
    | tr ',' '\n' \
    | awk '{gsub(/^ +| +$/, ""); if (length) printf "${%s}", $0}' || true)
  if [[ -n "$vars_spec" ]]; then
    envsubst "$vars_spec" < "$1" > "$2"
  else
    envsubst < "$1" > "$2"
  fi
}

main() {
  if [[ -z "$ISSUE_NUMBER" ]]; then
    echo "::error::ISSUE_NUMBER is required"
    exit 1
  fi

  local pr_check_rc=0
  check_existing_pr || pr_check_rc=$?
  if (( pr_check_rc == 0 )); then
    echo "::notice::Existing open PR found for issue #${ISSUE_NUMBER} — skipping (dedup)"
    gh issue comment "$ISSUE_NUMBER" --repo "$REPO" \
      --body "<!-- dev-lead-issue-dedup -->Already working on this: an open PR exists for issue #${ISSUE_NUMBER}." 2>/dev/null || true
    exit 0
  fi
  if (( pr_check_rc != 1 )); then
    stop_preflight_retryable "pr-check-failed" "the open pull requests"
  fi

  # Gather issue context
  export ISSUE_NUMBER ISSUE_URL="https://github.com/${REPO}/issues/${ISSUE_NUMBER}"
  export REPO
  # Read the issue once and fail closed (#2793): a failed read must never put the
  # error body in the prompt, the commit message or the PR title.
  local issue_json
  issue_json=$(mktemp "${DEV_LEAD_SIDECAR_DIR:-/tmp}/dev-lead-issue-json.XXXXXX")
  if ! read_issue "$issue_json"; then
    rm -f "$issue_json"
    stop_preflight_retryable "issue-read-failed" "the issue"
  fi
  ISSUE_TITLE=$(jq -r '.title' "$issue_json")
  ISSUE_BODY=$(jq -r '.body // ""' "$issue_json")
  rm -f "$issue_json"
  # Issue comments (#1566): human clarifications/answers posted after filing must
  # reach the prompt. render_issue_comments filters bot/dev-lead noise, keeps the
  # rest chronological, and size-bounds them. `|| ISSUE_COMMENTS=""` keeps a gh or
  # jq failure from aborting under set -e/pipefail — a missing comment block just
  # degrades to the body-only prompt.
  ISSUE_COMMENTS=$(gh api --paginate "repos/${REPO}/issues/${ISSUE_NUMBER}/comments?per_page=100" 2>/dev/null | render_issue_comments) || ISSUE_COMMENTS=""
  ORG_STANDARDS_HINT="See AGENTS.md and docs/ for coding standards."
  export ISSUE_TITLE ISSUE_BODY ISSUE_COMMENTS ORG_STANDARDS_HINT
  # Export lint script path so it is substituted into the rendered prompt.
  # dirname "$0" resolves correctly in both direct (scripts/) and reusable (.dev-lead/scripts/) runs.
  export LINT_SCRIPT="${LINT_SCRIPT:-"$(dirname "$0")/dev-lead-lint.sh"}"

  local prompt_file="/tmp/dev-lead-fix-issue-prompt-$$.md"
  local template_path="${PROMPTS_DIR}/fix-issue.md"
  fp_render render_issue_template "$template_path" "$prompt_file"

  if [[ "$DEV_LEAD_DRY_RUN" = "true" ]]; then
    echo "[dry-run] fix-issue: would implement issue #${ISSUE_NUMBER} using prompt: $prompt_file"
    fp_cleanup "${prompt_file:-}"
    exit 0
  fi

  # PR-limit admission gate — epic combsmith/.github#505 Phase 3.
  # Before opening a new automation PR, defer if the org-wide open-automation-PR
  # queue is at the signed-off cap (standards/pr-limits.json in combsmith/.github).
  # Placed AFTER the dry-run early-exit so a dry-run never defers; FAIL-OPEN so a
  # guard problem never blocks PR creation.
  if ! admission_gate_allows; then
    echo "::notice::PR-limit gate: deferring issue #${ISSUE_NUMBER} — org-wide automation PR cap reached; left labeled dev-lead for retry"
    post_deferral_comment
    fp_cleanup "${prompt_file:-}"
    exit 0
  fi

  # Configure git identity so the post-engine commit does not fail.
  # BOT_USER is set as a job-level env var in dev-lead-reusable.yml.
  setup_git_identity

  # Create feature branch
  local branch
  branch="dev-lead/issue-${ISSUE_NUMBER}-$(date -u +%Y%m%d-%H%M)"
  git checkout -b "$branch"
  local pre_engine_sha
  pre_engine_sha=$(git rev-parse HEAD)
  # Continue a timed-out pass where that is safe (#1706). Its work arrives as
  # uncommitted changes, so every gate below treats it like this pass's own.
  local resumed=false resumed_tree=""
  if resume_from_checkpoint "$prompt_file"; then
    resumed=true
    resumed_tree=$(git write-tree 2>/dev/null) || resumed_tree=""
  fi
  # Run start (#2777): the plan / progress notes the engine posts on the issue
  # from here on are this run's, and decide `Refs #N` vs `Closes #N` below.
  local run_started_at
  run_started_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)

  local engine_rc=0
  run_writer_with_fallback "$prompt_file" "fix-issue" || engine_rc=$?
  if [ "$engine_rc" -ne 0 ]; then
    # Unified failure handler: classifies the cause, surfaces it on the issue
    # (marker + comment + run link + redacted snippet), and decides retry vs.
    # human escalation. Never returns — exits 2 (rate-limit) or 1 (otherwise).
    handle_engine_failure "$engine_rc"
  fi

  # git status --porcelain catches untracked files that git diff misses.
  # Compare HEAD to pre-engine SHA to detect commits the engine made via Bash.
  local has_uncommitted=false has_unpushed=false
  [[ -n "$(git status --porcelain)" ]] && has_uncommitted=true
  [[ "$(git rev-parse HEAD)" != "$pre_engine_sha" ]] && has_unpushed=true

  if ! $has_uncommitted && ! $has_unpushed; then
    echo "::notice::No changes made for issue #${ISSUE_NUMBER}"
    fp_cleanup "${prompt_file:-}"
    exit 0
  fi

  # Run lint before committing to prevent avoidable CI failures.
  # LINT_SCRIPT was exported above (resolves to the correct path in both direct and reusable runs).
  local lint_rc=0
  local lint_output=""
  if [[ -f "$LINT_SCRIPT" ]]; then
    lint_output=$(bash "$LINT_SCRIPT" 2>&1) || lint_rc=$?
  fi

  if [ "$lint_rc" -ne 0 ]; then
    echo "::error::Lint check failed — aborting commit to prevent CI failure. Re-apply the dev-lead label after fixing lint errors."
    local _lint_body _lint_quoted
    # Lint output quotes the offending lines of model-written code; scrub any
    # credential-shaped value before it reaches the public Actions log or the
    # public issue (#2830).
    _lint_quoted=$(printf '%s\n' "$lint_output" | redact_secrets)
    echo "$_lint_quoted"
    _lint_body="<!-- dev-lead-lint-failed -->
## Dev-Lead: Lint Check Failed

The implementation for issue #${ISSUE_NUMBER} contained lint errors. The commit was **aborted** to prevent a CI failure.

\`\`\`
${_lint_quoted}
\`\`\`

**To retry:** fix the lint errors locally (or re-apply the \`dev-lead\` label — the agent will try again)."
    gh issue comment "$ISSUE_NUMBER" --repo "$REPO" --body "$_lint_body" 2>/dev/null || true
    fp_cleanup "${prompt_file:-}"
    exit 1
  fi

  if $has_uncommitted; then
    git add -A
    # Dev-Lead-Stamp: lets a later run's push guard recognise this commit as
    # dev-lead's own when it reconciles the PR branch (#2313).
    # The header is capped at 100 characters (commitlint's header-max-length): a
    # long title is cut with `…` and the full title goes in the body (#2862).
    local commit_header commit_stamp
    local -a commit_args
    commit_header=$(dlpb_commit_header "$ISSUE_NUMBER" "$ISSUE_TITLE")
    commit_args=(-m "$commit_header")
    if [[ "$commit_header" != "feat: implement issue #${ISSUE_NUMBER} — ${ISSUE_TITLE}" ]]; then
      commit_args+=(-m "$(dlpb_commit_title_body "$ISSUE_TITLE")")
    fi
    # As before, a stamp that cannot be computed does not block the commit.
    commit_stamp=$(dev_lead_stamp_trailer) || commit_stamp=""
    commit_args+=(-m "$commit_stamp")
    # Any other rejection (e.g. a commit-msg hook) must fail the run loudly,
    # never silently continue to the push and PR.
    if ! git commit "${commit_args[@]}"; then
      echo "::error::git commit was rejected for issue #${ISSUE_NUMBER} (a commit hook or git error) — see the log above; no PR opened"
      gh issue comment "$ISSUE_NUMBER" --repo "$REPO" --body "## Dev-Lead: commit rejected for issue #${ISSUE_NUMBER}

The engine finished, but \`git commit\` was rejected (a commit hook such as commitlint, or a git error), so nothing was pushed and no PR was opened.

- **Run:** ${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-$REPO}/actions/runs/${GITHUB_RUN_ID:-}

Fix the cause shown in the run log, then re-apply the \`dev-lead\` label." 2>/dev/null || true
      fp_cleanup "${prompt_file:-}"
      exit 1
    fi
  fi

  # Empty net-diff guard (#1786, slice 1 of #1620): before pushing or opening a
  # PR, verify the branch introduces a real net change against base. Use the
  # three-dot compare (origin/<base>...HEAD) — NOT the file list — so a change
  # made and then reverted (net-zero) is caught. On an empty net diff, push
  # nothing, open no PR, and escalate to a human (never a self-cancelling PR).
  local base_ref="${BASE_REF:-main}"
  if net_diff_is_empty "$base_ref"; then
    abort_empty_net_diff "$base_ref"
  fi

  # Record the pushed commits (the engine's own included) as dev-lead's, so a
  # later run's push guard does not mistake them for steering (#2313).
  local published
  published=$(git rev-list HEAD --not --remotes=origin 2>/dev/null || true)
  git push --set-upstream origin "$branch"
  _push_guard_record_pushed "$published" origin

  # Head SHA of the durable, pushed work — the verifiable artifact the completion
  # claim references (#1445, AC #2).
  local head_sha
  head_sha=$(git rev-parse HEAD)

  # Structured PR body (#1805): fill all five required description sections
  # (Problem / Risk / Test plan / Rollback / Monitoring) followed by Closes #N
  # (or Refs #N, see below),
  # derived from the issue and the files this branch changed, so triage does not
  # escalate the PR for a missing description. Section content stays truthful —
  # the test plan reflects only the checks this run actually performed.
  #
  # Refs vs Closes (#2777): a PR that only partly fixes the issue, depends on an
  # org or repo setting, or needs an external re-scan to confirm says `Refs #N`,
  # and so does any PR for an umbrella / summary audit issue — otherwise merging
  # closes a finding that is still open. The decision reads this run's plan and
  # progress notes plus the issue labels; a gh failure falls back to `Closes`.
  local changed_files pr_body pr_body_file issue_labels run_notes refs_reason comments_json unread=""
  changed_files=$(git diff --name-only "$pre_engine_sha" HEAD 2>/dev/null || true)
  # A failed read is not an empty result: unknown closure metadata must never
  # become `Closes #N`, so it falls back to `Refs #N` with the reason.
  issue_labels=$(gh api "repos/${REPO}/issues/${ISSUE_NUMBER}" --jq '.labels[].name' 2>/dev/null) \
    || { issue_labels=""; unread="could not read the issue labels"; }
  comments_json=$(gh api --paginate "repos/${REPO}/issues/${ISSUE_NUMBER}/comments?per_page=100" 2>/dev/null) \
    || { comments_json=""; unread="could not read this run's notes on the issue"; }
  run_notes=""
  if [[ -z "$unread" ]]; then
    run_notes=$(printf '%s' "$comments_json" | dlpb_run_notes "$run_started_at") \
      || { run_notes=""; unread="could not parse this run's notes on the issue"; }
  fi
  refs_reason=$(dlpb_refs_reason "$ISSUE_TITLE" "$issue_labels" "$run_notes") || refs_reason=""
  if [[ -n "$unread" ]]; then
    refs_reason="${refs_reason:-$unread}"
  fi
  # A resumed pass that changed nothing and wrote nothing on the issue gives no
  # evidence that anyone checked the saved work, so its PR must not close it.
  if $resumed && [[ -z "$run_notes" ]] \
    && { [[ -z "$resumed_tree" ]] || [[ "$(git rev-parse 'HEAD^{tree}' 2>/dev/null)" = "$resumed_tree" ]]; }; then
    refs_reason="${refs_reason:-it holds only work saved by a timed-out pass, and the resumed pass did not confirm that it is complete}"
  fi
  if [[ -n "$refs_reason" ]]; then
    # The reason can quote dev-lead's own notes: redact it in the public log (#2965).
    local redacted_reason
    redacted_reason=$(printf '%s\n' "$refs_reason" | redact_secrets)
    echo "::notice::PR body will say Refs #${ISSUE_NUMBER}, not Closes: $redacted_reason"
  fi
  pr_body=$(dlpb_build_body "$ISSUE_NUMBER" "$ISSUE_TITLE" "$ISSUE_BODY" "$changed_files" "$refs_reason")
  if $resumed; then
    pr_body+=$'\n\n'"This pass resumed work that an earlier, timed-out pass saved on \`${CHECKPOINT_BRANCH}\` (commit \`${CHECKPOINT_SHA}\`)."
  fi
  pr_body_file=$(mktemp "/tmp/dev-lead-pr-body-XXXXXX.md") || { echo "Failed to create temp file" >&2; exit 1; }
  printf '%s\n' "$pr_body" > "$pr_body_file"

  local pr_url
  pr_url=$(gh pr create \
    --repo "$REPO" \
    --title "feat: implement issue #${ISSUE_NUMBER} — ${ISSUE_TITLE}" \
    --body-file "$pr_body_file" \
    --head "$branch")
  rm -f "$pr_body_file"
  echo "$pr_url"

  # Mark the PR auto-rebase-eligible from creation (combsmith/.github#711).
  # The auto-rebase 'review-ready' gate (#465) only rebases PRs that are approved
  # OR carry the ready label; without this, a dev-lead PR that falls behind before
  # it is approved is skipped, drifts into a merge conflict, and cannot be approved
  # (pr-review skips red/conflicting PRs) — a deadlock that rots the PR for weeks.
  # Ensure the label exists first (idempotent; || true absorbs the "already exists"
  # error) so a repo missing it does not break; guard everything so PR creation
  # never fails on a labeling hiccup.
  if [[ -n "$pr_url" ]]; then
    gh label create "auto-rebase:ready" --repo "$REPO" \
      --description "Opts a non-draft PR into auto-rebase without an approval (auto-rebase ready_label)" \
      --color "0e8a16" >/dev/null 2>&1 || true
    # REST endpoint: `gh pr edit --add-label` fails under the workflow token (#2142).
    # Best-effort; add_label_rest logs the API's message on failure.
    add_label_rest "$REPO" "${pr_url##*/}" "auto-rebase:ready" || true
  fi

  # Durable completion claim (#1445): posted ONLY here — after commits are pushed
  # and the PR is open — and referencing the PR number + head SHA. Ordering this
  # after the push/PR is the fix for the #1407 defect where a detailed "Completed"
  # claim was published before the work was durable and then lost to a timeout.
  post_completion_claim "$pr_url" "$head_sha" "$base_ref"

  fp_cleanup "${prompt_file:-}"
}

main "$@"
