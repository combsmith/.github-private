#!/usr/bin/env bash
# dev-lead PR-body builders (issue #1805).
#
# dev-lead used to open every PR with a body of just "Closes #N". pr-review's
# triage (sc_description_missing in scripts/lib/safety-checks.sh) requires five
# description sections — problem, risk, test-plan, rollback, monitoring — and
# escalates a PR when 3+ are missing. So every dev-lead PR was escalated by
# construction, cycled through fix-requested/no-changes, and hit a human.
#
# This lib produces a structured PR body carrying all five sections as headings
# plus `Closes #N`, and an idempotent, marker-keyed backfill for existing PRs
# whose body is still missing 3+ sections. It does NOT weaken the triage gate —
# dev-lead meets it.
#
# The section *content* is derived deterministically from what the run actually
# knows (issue title/body + the set of changed files), so it stays truthful:
# it never claims tests that were not run. The orchestration wrapper
# (dlpb_backfill_pr_body) is the only function here that touches `gh`; every
# builder below is pure and unit-testable (mirrors scripts/lib/safety-checks.sh).

# Source the authoritative missing-section counter so the backfill trigger and
# the "0|" guarantee stay aligned with the gate they satisfy, rather than
# re-implementing the regex here and drifting from it.
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/safety-checks.sh"
# redact_secrets (#2965): the PR body quotes the issue title and body and
# dev-lead's own notes (the Refs reason), and the repository is public.
# shellcheck source=redact.sh
source "$(dirname "${BASH_SOURCE[0]}")/redact.sh"

# Marker keying the backfilled block so a re-run does not churn the PR body.
DLPB_BACKFILL_MARKER="<!-- dev-lead-pr-body-backfill -->"

# _dlpb_has_pat <files-newline> <extended-regex> — 0 if any changed path matches.
_dlpb_has_pat() {
  local files="$1" pat="$2"
  printf '%s\n' "$files" | grep -qE "$pat"
}

# _dlpb_test_files <files-newline> — the changed paths under tests/ (or *.bats).
_dlpb_test_files() {
  printf '%s\n' "${1:-}" | grep -E '(^|/)tests/|\.bats$' || true
}

# dlpb_risk_line <files-newline> — a category plus a one-line rationale derived
# from the areas touched. Highest-risk area present wins.
dlpb_risk_line() {
  local files="${1:-}"
  if [[ -z "$(printf '%s' "$files" | tr -d '[:space:]')" ]]; then
    echo "Low — no changed files detected."
    return 0
  fi
  if _dlpb_has_pat "$files" '^\.github/workflows/.*\.(yml|yaml)$'; then
    echo "Medium — changes GitHub Actions workflow behavior, which is exercised only post-merge; verify via the affected workflow runs."
    return 0
  fi
  if _dlpb_has_pat "$files" '(^|/)scripts/.*\.sh$|(^|/)scripts/lib/'; then
    echo "Low — changes automation shell logic under scripts/, covered by shellcheck (--severity=warning) and the bats suite."
    return 0
  fi
  # Documentation / configuration only.
  if ! printf '%s\n' "$files" | grep -vqE '\.md$|(^|/)docs/|\.template$|template\.md$'; then
    echo "Low — documentation/configuration only; no runtime code paths change."
    return 0
  fi
  local n
  n=$(printf '%s\n' "$files" | grep -c . || true)
  echo "Low — ${n} file(s) changed; no CI- or runtime-critical paths touched."
}

# dlpb_test_plan_line <files-newline> — the tests added/updated and the checks
# the run actually performs. Truthful: dev-lead runs the repo lint (shellcheck)
# pre-commit; the bats suite runs in CI.
dlpb_test_plan_line() {
  local files="${1:-}" tests
  tests=$(_dlpb_test_files "$files")
  if [[ -n "$tests" ]]; then
    local list
    list=$(printf '%s\n' "$tests" | sed 's/^/`/; s/$/`/' | paste -sd ', ' -)
    echo "Tests added/updated: ${list}. Verification: \`bash scripts/dev-lead-lint.sh\` (shellcheck --severity=warning) ran pre-commit; the bats suite runs in CI."
    return 0
  fi
  echo "No test files were added or updated. Verification: \`bash scripts/dev-lead-lint.sh\` (shellcheck --severity=warning) ran pre-commit; the existing CI (bats + lint) guards the change."
}

# dlpb_rollback_line <files-newline> — how to undo the change. dev-lead PRs are
# revertible; there are no non-revertible side effects (no tags, migrations, or
# external state) introduced by the change itself.
dlpb_rollback_line() {
  echo "Revert this PR. No non-revertible side effects (no tags, migrations, or external state)."
}

# dlpb_monitoring_line <files-newline> — the signal that shows success/regression.
dlpb_monitoring_line() {
  local files="${1:-}"
  if [[ -z "$(printf '%s' "$files" | tr -d '[:space:]')" ]]; then
    echo "n/a — no changed files detected."
    return 0
  fi
  if _dlpb_has_pat "$files" '^\.github/workflows/.*\.(yml|yaml)$'; then
    echo "Watch the affected workflow run(s) in the Actions tab and this PR's Lint check for regressions."
    return 0
  fi
  if _dlpb_has_pat "$files" '(^|/)scripts/.*\.sh$|(^|/)scripts/lib/'; then
    echo "This PR's Lint (shellcheck) and bats checks show pass/fail; watch subsequent dev-lead / pr-review runs for behavioral regressions."
    return 0
  fi
  if ! printf '%s\n' "$files" | grep -vqE '\.md$|(^|/)docs/|\.template$|template\.md$'; then
    echo "n/a — no runtime effect; documentation/configuration only."
    return 0
  fi
  echo "This PR's CI checks (Lint + bats) are the success/regression signal."
}

# dlpb_problem_line <issue_title> <issue_body> — problem statement from the issue
# title and the first paragraph of its body (truncated). Never empty.
dlpb_problem_line() {
  local title="${1:-}" body="${2:-}" summary
  # First paragraph: content up to the first blank line, HTML comments stripped,
  # collapsed to a single line and truncated so the section stays terse.
  # Skip leading markdown headings (e.g. "## Summary") and blank lines, then
  # capture the first prose paragraph up to the next blank line.
  summary=$(printf '%s\n' "$body" \
    | sed 's/<!--[^-]*-->//g' \
    | awk '/^[[:space:]]*#/{next} NF==0{if(seen)exit; else next} {seen=1; print}' \
    | tr '\n' ' ' \
    | sed 's/  */ /g; s/^ //; s/ $//')
  [[ "${#summary}" -gt 600 ]] && summary="${summary:0:597}..."
  if [[ -n "$title" ]] && [[ -n "$summary" ]]; then
    printf '%s\n\nFrom the issue: %s' "$title" "$summary"
  elif [[ -n "$title" ]]; then
    printf '%s' "$title"
  elif [[ -n "$summary" ]]; then
    printf '%s' "$summary"
  else
    printf 'See the linked issue.'
  fi
}

# dlpb_sections <problem> <risk> <test_plan> <rollback> <monitoring>
#   Emit the five required sections as `##` headings. Every heading is followed
#   by its content, so none is ever empty (an empty heading fails AC #1).
dlpb_sections() {
  local problem="${1:-}" risk="${2:-}" test_plan="${3:-}" rollback="${4:-}" monitoring="${5:-}"
  cat <<EOF
## Problem

${problem}

## Risk

${risk}

## Test plan

${test_plan}

## Rollback

${rollback}

## Monitoring

${monitoring}
EOF
}

# ---------------------------------------------------------------------------
# Refs vs Closes (#2777)
# ---------------------------------------------------------------------------
# `Closes #N` is right only when the PR fully resolves the issue by itself. When
# the fix is partial, depends on an org or repo setting, or needs an external
# re-scan to confirm, merging would close a finding that is still open, so
# pr-review holds the PR for a body-only fix. Those PRs say `Refs #N`. Umbrella
# and summary audit issues are never closed by a PR.
#
# The signal is what dev-lead itself wrote this run (its plan and progress
# notes) plus the issue's title and labels. A false Refs only leaves an issue
# open for a human to close; a false Closes closes an open finding. So any
# matching signal picks Refs, and there is no "Closes" override.

# dlpb_is_umbrella_issue <title> <labels-newline> — exit 0 when the issue is an
# umbrella / summary issue that a single PR must never close: the compliance
# audit summary ("Org Standards Compliance Audit Summary — <date>"), the dated
# audit issue ("Compliance audit — <date>"), an audit tracking issue, or an
# issue labelled `tracking` / `umbrella`.
dlpb_is_umbrella_issue() {
  local title="${1:-}" labels="${2:-}"
  if printf '%s\n' "$title" | grep -qiE 'compliance audit summary|^[[:space:]]*compliance audit[[:space:]]+(—|–|-)|audit tracking'; then
    return 0
  fi
  printf '%s\n' "$labels" | grep -qiE '^[[:space:]]*(tracking|umbrella|tracking-issue|audit-tracking)[[:space:]]*$'
}

# dlpb_neutralise_reason <text> — print <text> with `#<digits>`, `@` and `://`
# defused by a zero-width space, so free text copied into the PR body can neither
# close an unrelated issue on merge ("Closes #1", a closing keyword plus an issue
# URL) nor ping an account. Idempotent: an already-defused sequence no longer
# matches.
dlpb_neutralise_reason() {
  local zw=$'\u200b'
  printf '%s' "${1:-}" | sed -E "s/#([0-9])/#${zw}\1/g; s/@([^${zw}])/@${zw}\1/g; s#://([^${zw}])#://${zw}\1#g"
}

# dlpb_notes_refs_reason <notes> — when dev-lead's notes say the PR does not
# fully resolve the issue, print a one-line reason and exit 0; otherwise print
# nothing and exit 1. An explicit `Closure: Refs — <reason>` line (the form the
# fix-issue prompt asks for) wins and supplies its own reason; failing that,
# wording about a partial fix, an org/repo setting dependency, or an external
# re-scan (Scorecard, CodeQL, SonarCloud, the compliance audit) counts.
dlpb_notes_refs_reason() {
  local notes="${1:-}" line reason
  [[ -n "$(printf '%s' "$notes" | tr -d '[:space:]')" ]] || return 1

  # Last explicit marker wins (a later progress note refines the plan).
  line=$(printf '%s\n' "$notes" | grep -iE '^[[:space:]*>_`-]*closure:[[:space:]*_]*refs\b' | tail -n1 || true)
  if [[ -n "$line" ]]; then
    reason=$(printf '%s' "$line" | sed -E 's/^[^:]*:[[:space:]*_]*[Rr][Ee][Ff][Ss][[:space:]*_]*//; s/^(—|–|-|:)[[:space:]]*//; s/[[:space:]`*_]+$//')
    reason="${reason:-dev-lead marked this fix as not closing the issue}"
    printf '%s\n' "$(dlpb_neutralise_reason "$reason")"
    return 0
  fi

  local flat
  flat=$(printf '%s\n' "$notes" | tr '\n' ' ')
  if printf '%s' "$flat" | grep -qiE '\bpartial(ly)? (fix|fixes|resolution|implementation|solution)\b|\bpartially (fix|fixe[sd]|resolve[sd]?|address(es|ed)?|implement(s|ed)?)\b|\bnot fully (resolve|fix|close|address)|\b(does|will|can)n.t fully (resolve|fix|close|address)|\bonly (half|part) of\b'; then
    echo "dev-lead's notes say this is a partial fix"
    return 0
  fi
  if printf '%s' "$flat" | grep -qiE '\b(org|organi[sz]ation|repo|repository|admin)[- ](level )?settings?\b'; then
    echo "the fix depends on an org or repo setting this PR cannot change"
    return 0
  fi
  if printf '%s' "$flat" | grep -qiE '\bre-?scan|\b(fresh|next|later) (scorecard |codeql |sonar(cloud|qube)? |compliance |security )*(scan|audit|analysis)\b|\b(scorecard|codeql|sonar(cloud|qube)?|compliance audit)\b[^.]{0,60}\bre-?runs?\b|\b(until|once|after) (the )?(next )?(scorecard|codeql|sonar(cloud|qube)?|compliance audit)\b'; then
    echo "an external re-scan (Scorecard, CodeQL, SonarCloud or the compliance audit) is needed to confirm the fix"
    return 0
  fi
  return 1
}

# dlpb_refs_reason <title> <labels-newline> <notes> — print why the PR must say
# `Refs #N` and exit 0, or print nothing and exit 1 when `Closes #N` is right.
dlpb_refs_reason() {
  local title="${1:-}" labels="${2:-}" notes="${3:-}"
  if dlpb_is_umbrella_issue "$title" "$labels"; then
    echo "this is an umbrella / summary issue, which a single PR never closes"
    return 0
  fi
  dlpb_notes_refs_reason "$notes"
}

# dlpb_run_notes <since-iso8601> — reads the issue comments JSON (one page array
# or `gh api --paginate` concatenated arrays) on stdin and prints the bodies of
# dev-lead's plan and progress comments created at or after <since>, i.e. the
# notes of this run. Only comments whose author_association is OWNER, MEMBER or
# COLLABORATOR count (the trust boundary of issue-comments.sh); a missing field
# is untrusted. Valid JSON of the wrong shape prints nothing and succeeds;
# unparseable input returns non-zero so the caller can tell "no notes" apart from
# "could not read the notes".
dlpb_run_notes() {
  local since="${1:-}"
  jq -s -r --arg since "$since" '
    [ .[] | if type == "array" then .[] else empty end
      | select(type == "object")
      | select((.created_at // "") >= $since)
      | select(((.author_association // "") | tostring | ascii_upcase) as $aa
               | $aa == "OWNER" or $aa == "MEMBER" or $aa == "COLLABORATOR")
      | (.body // "")
      | select(test("^## Dev-Lead( Implementation Plan|: Progress)"; "m"))
    ] | join("\n\n")' 2>/dev/null
}

# _dlpb_redact <text> — print <text> through redact_secrets (#2965). Fails
# closed: when redact_secrets is not defined it prints nothing and returns 1, so
# the caller withholds the text rather than posting it raw.
_dlpb_redact() {
  declare -F redact_secrets >/dev/null 2>&1 || return 1
  printf '%s\n' "${1:-}" | redact_secrets
}

# _dlpb_strip_comments <text> — print <text> with every HTML comment removed in
# one linear pass (from `<!--` to the first `-->` after it, dashes inside and
# across lines included), then every remaining `<!` escaped as `&lt;!` (#2965).
# Nothing in the result can open a comment, so no text the redaction sees can be
# hidden by GitHub's rendering, and no token split by a comment is joined only
# when rendered. An unterminated `<!--` stays as visible, escaped text.
_dlpb_strip_comments() {
  declare -F redact_strip_html_comments >/dev/null 2>&1 || return 1
  printf '%s\n' "${1:-}" | redact_strip_html_comments
}

# dlpb_build_body <issue_number> <issue_title> <issue_body> <files-newline> [refs_reason]
#   The full structured PR body dev-lead posts on `gh pr create`: the five
#   sections (content derived from the issue + changed files) followed by
#   `Closes #N` — or, when <refs_reason> is set (#2777), `Refs #N` and a line
#   saying why the PR does not close the issue. Passes sc_description_missing
#   with "0|".
dlpb_build_body() {
  local issue="${1:-}" title="${2:-}" body="${3:-}" files="${4:-}" refs_reason="${5:-}"
  local problem risk test_plan rollback monitoring sections
  # Redaction (#2965). The issue text is redacted before dlpb_problem_line cuts
  # the body at 600 characters (a cut token can fall below its pattern), after
  # _dlpb_strip_comments removes every HTML comment from the title and body (a
  # comment can split a token), and the assembled problem line is redacted
  # again. The Refs reason is redacted before it is defused. All of it
  # happens before the sections and the Closes/Refs line are added, so a
  # footerless key header can only drop quoted text, never the closing line. A
  # failed redaction withholds the text; a withheld reason still says Refs.
  local quotable=1
  # Order: redact, strip comments, redact (#2953). The first pass sees a key
  # header that a comment would hide; the second catches a token a comment split.
  title=$(_dlpb_redact "$title") || { title=""; quotable=0; }
  title=$(_dlpb_strip_comments "$title") || { title=""; quotable=0; }
  title=$(_dlpb_redact "$title") || { title=""; quotable=0; }
  body=$(_dlpb_redact "$body") || { body=""; quotable=0; }
  body=$(_dlpb_strip_comments "$body") || { body=""; quotable=0; }
  body=$(_dlpb_redact "$body") || { body=""; quotable=0; }
  problem=$(dlpb_problem_line "$title" "$body")
  # Second pass on the assembled line, in case dlpb_problem_line's own
  # reshaping (collapsing lines and spaces) joins anything the first pass missed.
  problem=$(_dlpb_redact "$problem") || quotable=0
  if (( ! quotable )) || [[ -z "$(printf '%s' "$problem" | tr -d '[:space:]')" ]]; then
    problem="See the linked issue. (The issue text is withheld here: it could not be quoted safely.)"
  fi
  if [[ -n "$refs_reason" ]]; then
    refs_reason=$(_dlpb_redact "$refs_reason") || refs_reason=""
    refs_reason=$(_dlpb_strip_comments "$refs_reason") || refs_reason=""
    refs_reason=$(_dlpb_redact "$refs_reason") || refs_reason=""
    [[ -n "$(printf '%s' "$refs_reason" | tr -d '[:space:]')" ]] \
      || refs_reason="the reason is withheld because it could not be quoted safely"
  fi
  risk=$(dlpb_risk_line "$files")
  test_plan=$(dlpb_test_plan_line "$files")
  rollback=$(dlpb_rollback_line "$files")
  monitoring=$(dlpb_monitoring_line "$files")
  sections=$(dlpb_sections "$problem" "$risk" "$test_plan" "$rollback" "$monitoring")
  if [[ -n "$refs_reason" ]]; then
    refs_reason=$(dlpb_neutralise_reason "$refs_reason")
    printf '%s\n\nRefs #%s\n\nThis PR does not close the issue: %s.\n' "$sections" "$issue" "${refs_reason%.}"
    return 0
  fi
  printf '%s\n\nCloses #%s\n' "$sections" "$issue"
}

# _dlpb_utf8_locale — print an installed UTF-8 locale name (empty if none), so
# ${#s} and ${s:i:n} count characters as commitlint does, not bytes. Looked up
# rather than hard-coded: assigning a missing locale makes bash warn on stderr.
_dlpb_utf8_locale() {
  locale -a 2>/dev/null | grep -m1 -iE '^(c|en_us)\.utf-?8$' || true
}

# _dlpb_len <string> — length as commitlint counts it (UTF-16 code units):
# characters, plus one more for each astral (4-byte UTF-8) character such as an emoji.
_dlpb_len() {
  local astral
  astral=$(printf '%s' "$1" | LC_ALL=C tr -cd '\360-\364' | wc -c)
  printf '%s' "$(( ${#1} + astral ))"
}

# dlpb_commit_header <issue> <title> [max=100]
#   The dev-lead commit header `feat: implement issue #N — <title>`, at most
#   <max> characters (commitlint's default header-max-length, #2862). A title
#   that does not fit is cut at a word boundary and ends with `…`; a single
#   word longer than the room left is hard-cut. A title that fits is unchanged.
dlpb_commit_header() {
  local issue="${1:-}" title="${2:-}" max="${3:-100}"
  local loc; loc=$(_dlpb_utf8_locale)
  local LC_ALL="${loc:-${LC_ALL:-}}"
  local prefix="feat: implement issue #${issue} — "
  local header="${prefix}${title}"
  if (( $(_dlpb_len "$header") <= max )); then
    printf '%s\n' "$header"
    return 0
  fi
  local room=$(( max - $(_dlpb_len "$prefix") - 1 ))   # 1 for the …
  (( room < 0 )) && room=0
  local cut="${title:0:room}"
  while (( $(_dlpb_len "$cut") > room )); do cut="${cut%?}"; done
  # Drop a partial last word unless the cut already falls on a space.
  if [[ "${title:${#cut}:1}" != " " && "$cut" == *" "* ]]; then
    cut="${cut% *}"
  fi
  cut="${cut%"${cut##*[![:space:]]}"}"
  printf '%s%s…\n' "$prefix" "$cut"
}

# dlpb_commit_title_body <title>
#   A commit-body paragraph carrying the full issue title (#2862), word-wrapped
#   so no line exceeds 100 characters (commitlint's body-max-line-length).
dlpb_commit_title_body() {
  local loc; loc=$(_dlpb_utf8_locale)
  local LC_ALL="${loc:-${LC_ALL:-}}"
  local width=100 line="" word
  local -a words
  read -r -a words <<<"Issue title: ${1:-}"
  for word in "${words[@]}"; do
    while (( ${#word} > width )); do
      [[ -n "$line" ]] && { printf '%s\n' "$line"; line=""; }
      printf '%s\n' "${word:0:width}"
      word="${word:width}"
    done
    if [[ -z "$line" ]]; then
      line="$word"
    elif (( ${#line} + 1 + ${#word} <= width )); then
      line="$line $word"
    else
      printf '%s\n' "$line"
      line="$word"
    fi
  done
  [[ -n "$line" ]] && printf '%s\n' "$line"
  return 0
}

# dlpb_missing_count <body> — number of required sections missing from <body>,
# via the authoritative sc_description_missing (source of truth for the gate).
dlpb_missing_count() {
  local body="${1:-}" meta out
  meta=$(jq -n --arg b "$body" '{body:$b}' 2>/dev/null || printf '{"body":""}')
  out=$(sc_description_missing "$meta" 2>/dev/null || echo "5|")
  printf '%s' "${out%%|*}"
}

# dlpb_needs_backfill <body> — exit 0 when <body> is missing 3+ sections. Keyed
# purely on the authoritative missing-section count (sc_description_missing), so it
# mirrors the triage escalate rule exactly. It deliberately does NOT short-circuit
# on the presence of DLPB_BACKFILL_MARKER: a body that merely contains that literal
# string (copied or user-written text) but is still missing 3+ sections must remain
# repairable, and a genuinely-backfilled body already carries all five sections, so
# the count alone yields "no backfill needed" without churn.
dlpb_needs_backfill() {
  local body="${1:-}"
  local n
  n=$(dlpb_missing_count "$body")
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  [ "$n" -ge 3 ]
}

# dlpb_backfill_body <existing_body> <sections_block>
#   Append the marker + the five sections to <existing_body>, preserving it.
#   Idempotent on the authoritative signal (the missing-section count via
#   dlpb_needs_backfill), NOT on the bare marker string: a body that already has
#   the required sections is returned unchanged so a second pass makes no edit (no
#   churn), while a body still missing 3+ sections is always repaired even if it
#   happens to contain the marker literal.
dlpb_backfill_body() {
  local existing="${1:-}" sections="${2:-}"
  if ! dlpb_needs_backfill "$existing"; then
    printf '%s' "$existing"
    return 0
  fi
  printf '%s\n\n%s\n\n%s' "$existing" "$DLPB_BACKFILL_MARKER" "$sections"
}

# dlpb_backfill_pr_body <pr_number> <repo> [files-newline]
#   Orchestration (the only gh-touching function): read the PR body, and if it
#   is missing 3+ sections and not yet backfilled, PATCH in the five sections
#   once. Best-effort — every gh failure is swallowed so a backfill hiccup never
#   turns a dev-lead pass into a hard failure. If <files-newline> is omitted it
#   is derived from the PR's changed files.
dlpb_backfill_pr_body() {
  local pr="${1:-}" repo="${2:-}" files="${3:-}"
  [[ -n "$pr" ]] && [[ -n "$repo" ]] || return 0

  local body
  body=$(gh pr view "$pr" --repo "$repo" --json body --jq '.body // ""' 2>/dev/null) || return 0
  dlpb_needs_backfill "$body" || { echo "::notice::PR #${pr} body already has the required sections (or was backfilled) — skipping backfill"; return 0; }

  if [[ -z "$files" ]]; then
    files=$(gh pr view "$pr" --repo "$repo" --json files --jq '.files[].path' 2>/dev/null || true)
  fi

  local problem risk test_plan rollback monitoring sections new_body tmp
  problem="See the linked issue."
  risk=$(dlpb_risk_line "$files")
  test_plan=$(dlpb_test_plan_line "$files")
  rollback=$(dlpb_rollback_line "$files")
  monitoring=$(dlpb_monitoring_line "$files")
  sections=$(dlpb_sections "$problem" "$risk" "$test_plan" "$rollback" "$monitoring")
  new_body=$(dlpb_backfill_body "$body" "$sections")

  tmp=$(mktemp) || return 0
  printf '%s' "$new_body" > "$tmp"

  # Guard against clobbering a concurrent update (#1806): the body we built
  # new_body from was a snapshot; re-read it immediately before writing and skip
  # the edit if it changed in the meantime, so a user/automation edit landing in
  # the read→write window is never silently overwritten. This shrinks — but by
  # gh's nature cannot fully close — the TOCTOU window; the backfill is best-effort.
  local current
  current=$(gh pr view "$pr" --repo "$repo" --json body --jq '.body // ""' 2>/dev/null) || { rm -f "$tmp"; return 0; }
  if [[ "$current" != "$body" ]]; then
    echo "::notice::PR #${pr} body changed since it was read — skipping backfill to avoid overwriting a concurrent update."
    rm -f "$tmp"
    return 0
  fi

  local edit_err
  # REST PATCH: `gh pr edit` fails under the workflow token (#2142).
  if edit_err=$(gh api -X PATCH "repos/${repo}/pulls/${pr}" -F "body=@${tmp}" 2>&1 >/dev/null); then
    echo "::notice::Backfilled required description sections into PR #${pr} body (idempotent, marker-keyed)."
  else
    # Best-effort, but never silent (#2142): log gh's message.
    echo "::warning::could not backfill the PR #${pr} body: ${edit_err//$'\n'/ }"
  fi
  rm -f "$tmp"
}
