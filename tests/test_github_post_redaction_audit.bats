#!/usr/bin/env bats
# #2830: every script under scripts/ that posts to GitHub (`gh pr comment`,
# `gh issue comment`, `gh pr review`, `addDiscussionComment`) is classified here,
# matching the audit table on issue #2830:
#
#   REDACTS — the posted body can carry model-written text, so the script runs
#             it through redact_secrets or redact_for_markdown
#             (scripts/lib/redact.sh) before posting.
#             Each one has a bats test that shows a secret in model output is
#             redacted in the posted body.
#   EXEMPT  — the script posts only templated bot text (no model prose), or the
#             match is in a comment string and the script does not post.
#
# A new posting script fails this suite until it is added to one list. Put it
# in REDACTS, with redaction and a test, if the body can contain model text.
#
# The match runs on the whole file (grep -z), and the words of a command may be
# split by spaces, tabs, newlines or line continuations (`gh pr \` then
# `  comment ...`).
#
# Limits: it matches only those four commands, so a post through `gh api`
# (REST comments, PATCH), `gh pr create/edit` or `gh issue create` is not seen
# unless the file also uses one of the four. It classifies whole files, so a
# REDACTS file passes once it sources redact.sh and calls redact_secrets
# anywhere; a new unredacted post inside an already-listed file is not caught.
# The per-path tests named on #2830 cover the posts that exist today.
#
# OTHER_ROUTE_REDACTS (#2965) lists scripts that put model-written text on
# GitHub by a route the four commands do not cover (a PR or issue body, or
# committed file content). Each must source redact.sh and call redact_secrets,
# and each has its own bats test. The list is hand-kept: nothing here finds a
# new script of that kind.

ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"

# [[:space:]\\] between words: one or more blanks, newlines or backslashes.
POST_PATTERN='gh[[:space:]\\]+(pr|issue)[[:space:]\\]+comment|gh[[:space:]\\]+pr[[:space:]\\]+review|addDiscussionComment'

REDACTS=(
  scripts/aw-dependency-advisory.sh
  scripts/aw.sh
  scripts/decision-brief/open-pr.sh
  scripts/decision-brief/post-discussion.sh
  scripts/dev-lead-fix-issue.sh
  scripts/dev-lead-fix-reviews.sh
  scripts/initiative-planner/lib/mutations.sh
  scripts/lib/persona-runner.sh
  scripts/post-pr-review.sh
)

# #2965: model text posted outside the four commands.
#   scripts/lib/dev-lead-pr-body.sh      PR body (gh pr create), issue text and Refs reason
#   scripts/aw-readme-refresh.sh         README content committed and pushed
#   scripts/idea-triage/upsert-queue.sh  queue issue body (gh issue create/edit)
# scripts/lib/rebase-integrity-gate.sh redacts RIG_DETAIL, which
# dev-lead-fix-reviews.sh (in REDACTS) posts; its own suite covers it.
OTHER_ROUTE_REDACTS=(
  scripts/aw-readme-refresh.sh
  scripts/idea-triage/upsert-queue.sh
  scripts/lib/dev-lead-pr-body.sh
  scripts/lib/rebase-integrity-gate.sh
)

# Added from main after #2830's audit (checked 2026-12-30): templated bot text
# only. auto-merge.sh and merge-queue-state.sh post fixed dev-lead notices; the
# model-*.sh scripts call no model and post texts built from policy, scores and
# provider model lists (scripts/lib/model-*.sh).
EXEMPT=(
  scripts/dev-lead-fix-ci.sh
  scripts/dev-lead-hold-notice.sh
  scripts/evals/notify-eval-health.sh
  scripts/initiative-driver.sh
  scripts/lib/advisory-review-gate.sh
  scripts/lib/auto-merge.sh
  scripts/lib/channel-pin-guard.sh
  scripts/lib/hold-label.sh
  scripts/lib/maintainer-comment-gate.sh
  scripts/lib/merge-queue-dequeue.sh
  scripts/lib/merge-queue-state.sh
  scripts/lib/partial-evidence-marker.sh
  scripts/lib/pr-automation-budget.sh
  scripts/lib/verify-approval-review.sh
  scripts/model-detection.sh
  scripts/model-gates.sh
  scripts/model-price-pr.sh
  scripts/model-promote.sh
  scripts/model-watch.sh
  scripts/premature-closure-audit.sh
  scripts/review-batch.sh
  scripts/review-one-pr.sh
)

# posting_scripts [root] — every file under <root>/scripts (default $ROOT) whose
# text matches POST_PATTERN, as root-relative paths, sorted. Fails when the scan
# fails (grep status 2) or finds nothing: scripts/ always holds posting scripts,
# so an empty result means the scan is broken, not that nothing posts.
posting_scripts() {
  local root="${1:-$ROOT}" found rc=0
  found=$(cd "$root" && grep -rlzE "$POST_PATTERN" scripts) || rc=$?
  if (( rc > 1 )) || [[ -z "$found" ]]; then
    echo "posting_scripts: the scan of $root/scripts failed (grep status $rc) or found nothing" >&2
    return 1
  fi
  LC_ALL=C sort <<<"$found"
}

@test "#2830: every script that posts to GitHub is classified as REDACTS or EXEMPT" {
  local f found unclassified=()
  # Not a process substitution: that would drop a failed scan's status.
  found=$(posting_scripts)
  while IFS= read -r f; do
    [[ " ${REDACTS[*]} ${EXEMPT[*]} " == *" $f "* ]] || unclassified+=("$f")
  done <<<"$found"
  if (( ${#unclassified[@]} )); then
    printf 'unclassified posting script: %s\n' "${unclassified[@]}" >&2
    echo "Add it to REDACTS (with redact_secrets and a test) or EXEMPT in $BATS_TEST_FILENAME" >&2
    return 1
  fi
}

@test "#2830: every classified script exists and still posts (no stale entries)" {
  local f stale=()
  for f in "${REDACTS[@]}" "${EXEMPT[@]}"; do
    grep -qzE "$POST_PATTERN" "$ROOT/$f" 2>/dev/null || stale+=("$f")
  done
  if (( ${#stale[@]} )); then
    printf 'stale entry (missing, or no longer posts): %s\n' "${stale[@]}" >&2
    return 1
  fi
}

@test "#2830: no script is in both lists" {
  local f
  for f in "${REDACTS[@]}"; do
    [[ " ${EXEMPT[*]} " != *" $f "* ]] || { echo "in both lists: $f" >&2; return 1; }
  done
}

@test "#2830: every REDACTS script sources lib/redact.sh and calls redact_secrets" {
  local f bad=()
  for f in "${REDACTS[@]}"; do
    # A `source` of redact.sh, and a non-comment line that calls redact_secrets.
    if ! grep -qE '^[[:space:]]*(source|\.) .*/redact\.sh"' "$ROOT/$f" \
       || ! grep -vE '^[[:space:]]*#' "$ROOT/$f" \
            | grep -qE '(\|[[:space:]]*redact_(secrets|for_markdown)\b|\$\([[:space:]]*redact_(secrets|for_markdown)\b|redact_(secrets|for_markdown)[[:space:]]*<)'; then
      bad+=("$f")
    fi
  done
  if (( ${#bad[@]} )); then
    printf 'REDACTS script does not source redact.sh or pipe through redact_secrets: %s\n' "${bad[@]}" >&2
    return 1
  fi
}

@test "#2965: every OTHER_ROUTE_REDACTS script calls redact_secrets (and sources redact.sh unless it is a lib its caller loads)" {
  local f bad=()
  for f in "${OTHER_ROUTE_REDACTS[@]}"; do
    if [[ ! -f "$ROOT/$f" ]] \
       || ! grep -vE '^[[:space:]]*#' "$ROOT/$f" \
            | grep -qE '(^|[|;&]|\$\()[[:space:]]*redact_(secrets|for_markdown)([[:space:]<|)]|$)'; then
      bad+=("$f")
    fi
  done
  # A standalone script loads the helper itself.
  for f in scripts/aw-readme-refresh.sh scripts/idea-triage/upsert-queue.sh scripts/lib/dev-lead-pr-body.sh; do
    grep -qE '^[[:space:]]*(source|\.) .*/redact\.sh"' "$ROOT/$f" || bad+=("$f (no source of redact.sh)")
  done
  if (( ${#bad[@]} )); then
    printf 'OTHER_ROUTE_REDACTS script does not redact: %s\n' "${bad[@]}" >&2
    return 1
  fi
}

# #3196: scripts whose model text GitHub renders as markdown. redact_secrets alone
# misses a token that an HTML comment splits, so each must call redact_for_markdown.
MARKDOWN_REDACTS=(
  scripts/aw-dependency-advisory.sh
  scripts/aw-readme-refresh.sh
  scripts/decision-brief/open-pr.sh
  scripts/decision-brief/post-discussion.sh
  scripts/idea-triage/upsert-queue.sh
  scripts/initiative-planner/apply-plan.sh
  scripts/initiative-planner/lib/mutations.sh
  scripts/post-pr-review.sh
)

@test "#3196: every MARKDOWN_REDACTS script calls redact_for_markdown" {
  local f bad=()
  for f in "${MARKDOWN_REDACTS[@]}"; do
    grep -vE '^[[:space:]]*#' "$ROOT/$f" | grep -E 'redact_for_markdown' >/dev/null || bad+=("$f")
  done
  if (( ${#bad[@]} )); then
    printf 'does not call redact_for_markdown: %s\n' "${bad[@]}" >&2
    return 1
  fi
}

@test "#2830: a posting command split across lines is still found" {
  local d="$BATS_TEST_TMPDIR/tree"
  mkdir -p "$d/scripts"
  printf '%s\n' '#!/usr/bin/env bash' 'gh pr \' '  comment "$PR_URL" --body "$text"' > "$d/scripts/split.sh"
  printf '%s\n' '#!/usr/bin/env bash' 'gh issue' '  comment 1 --body x' > "$d/scripts/newline.sh"
  printf '%s\n' '#!/usr/bin/env bash' 'echo "gh prcomment"' > "$d/scripts/quiet.sh"
  run posting_scripts "$d"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' scripts/newline.sh scripts/split.sh)" ]
}

@test "#2830: a scan that fails or finds nothing fails the audit" {
  run posting_scripts "$BATS_TEST_TMPDIR/no-such-root"
  [ "$status" -ne 0 ]
  local d="$BATS_TEST_TMPDIR/empty"
  mkdir -p "$d/scripts"
  printf '%s\n' '#!/usr/bin/env bash' 'echo hi' > "$d/scripts/a.sh"
  run posting_scripts "$d"
  [ "$status" -ne 0 ]
}
