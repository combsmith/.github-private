#!/usr/bin/env bats
# Unit tests for scripts/lib/dev-lead-pr-body.sh (issue #1805).
#
# dev-lead PRs previously carried only "Closes #N", so pr-review's triage
# (sc_description_missing) counted 3+ of 5 required sections missing and
# escalated every dev-lead PR by construction. These tests pin the pure body
# builders + the idempotent, marker-keyed backfill so the generated body passes
# sc_description_missing with "0|" and a second backfill pass is a no-op.
#
# Everything here is deterministic and side-effect-free — no `gh`, no network.
#
# Run with: bats tests/test_dev_lead_pr_body.bats

setup() {
  source "$(dirname "$BATS_TEST_FILENAME")/../scripts/lib/dev-lead-pr-body.sh"
  source "$(dirname "$BATS_TEST_FILENAME")/../scripts/lib/safety-checks.sh"
}

# _missing <body> — run sc_description_missing over a body, echo "count|csv".
_missing() {
  local body="$1" meta
  meta=$(jq -n --arg b "$body" '{body:$b}')
  sc_description_missing "$meta"
}

# ---------------------------------------------------------------------------
# Full body builder
# ---------------------------------------------------------------------------

@test "build_body: generated body passes sc_description_missing with 0|" {
  local files='scripts/lib/dev-lead-pr-body.sh
tests/test_dev_lead_pr_body.bats'
  local body
  body=$(dlpb_build_body "1805" "Structured PR bodies" "The problem body." "$files")
  run _missing "$body"
  [ "$status" -eq 0 ]
  [ "$output" = "0|" ]
}

@test "build_body: includes all five headings and Closes #N" {
  local body
  body=$(dlpb_build_body "42" "Some title" "Some body" "scripts/foo.sh")
  echo "$body" | grep -q '## Problem'
  echo "$body" | grep -q '## Risk'
  echo "$body" | grep -q '## Test plan'
  echo "$body" | grep -q '## Rollback'
  echo "$body" | grep -q '## Monitoring'
  echo "$body" | grep -q 'Closes #42'
}

@test "build_body: problem section reflects the issue title" {
  local body
  body=$(dlpb_build_body "7" "Fix the widget frobnicator" "Details about frobnication." "docs/readme.md")
  echo "$body" | grep -q 'Fix the widget frobnicator'
}

@test "problem_line: skips leading markdown headings and uses the prose paragraph" {
  local body out
  body=$(printf '## Summary\n\nThe real problem prose.\n\n## Evidence\n\nmore')
  out=$(dlpb_problem_line "T" "$body")
  echo "$out" | grep -q 'The real problem prose.'
  ! echo "$out" | grep -q '## Summary'
}

@test "build_body: no section heading is left empty" {
  local body
  body=$(dlpb_build_body "9" "T" "B" "scripts/x.sh")
  # Every heading must be followed by non-blank content before the next heading.
  # Assert each of the five sections has a non-empty first content line.
  for h in Problem Risk "Test plan" Rollback Monitoring; do
    run bash -c "printf '%s\n' \"\$1\" | awk -v h=\"## \$2\" 'index(\$0,h){f=1;next} f&&/^## /{exit} f&&NF{print;exit}'" _ "$body" "$h"
    [ -n "$output" ]
  done
}

# ---------------------------------------------------------------------------
# Section derivation — truthful, path-driven
# ---------------------------------------------------------------------------

@test "risk_line: docs-only change is Low with a docs rationale" {
  run dlpb_risk_line 'docs/foo.md
README.md'
  [ "$status" -eq 0 ]
  echo "$output" | grep -qi 'low'
  echo "$output" | grep -qi 'doc'
}

@test "risk_line: workflow change flags CI/workflow risk" {
  run dlpb_risk_line '.github/workflows/lint.yml'
  [ "$status" -eq 0 ]
  echo "$output" | grep -qiE 'workflow|ci'
}

@test "test_plan_line: lists changed test files when present" {
  run dlpb_test_plan_line 'scripts/lib/dev-lead-pr-body.sh
tests/test_dev_lead_pr_body.bats'
  [ "$status" -eq 0 ]
  echo "$output" | grep -q 'tests/test_dev_lead_pr_body.bats'
  # references shellcheck/lint as the verification actually run pre-commit
  echo "$output" | grep -qiE 'shellcheck|lint'
}

@test "test_plan_line: says no test files changed when none present" {
  run dlpb_test_plan_line 'docs/readme.md'
  [ "$status" -eq 0 ]
  echo "$output" | grep -qi 'no test'
}

@test "monitoring_line: docs-only is explicit n/a with a reason" {
  run dlpb_monitoring_line 'docs/readme.md'
  [ "$status" -eq 0 ]
  echo "$output" | grep -qi 'n/a'
}

@test "rollback_line: is present and mentions reverting the PR" {
  run dlpb_rollback_line 'scripts/foo.sh'
  [ "$status" -eq 0 ]
  echo "$output" | grep -qi 'revert'
}

# ---------------------------------------------------------------------------
# Backfill — idempotent, marker-keyed
# ---------------------------------------------------------------------------

@test "needs_backfill: true when body has 3+ missing sections and no marker" {
  run dlpb_needs_backfill "Closes #10"
  [ "$status" -eq 0 ]
}

@test "needs_backfill: false when body already has all sections" {
  local full
  full=$(dlpb_build_body "10" "T" "B" "scripts/x.sh")
  run dlpb_needs_backfill "$full"
  [ "$status" -eq 1 ]
}

@test "backfill: appends sections so body passes sc_description_missing 0|" {
  local sections out
  sections=$(dlpb_sections "P" "R" "TP" "RB" "M")
  out=$(dlpb_backfill_body "Closes #10" "$sections")
  run _missing "$out"
  [ "$output" = "0|" ]
}

@test "backfill: is idempotent — second pass makes no edit" {
  local sections first second
  sections=$(dlpb_sections "P" "R" "TP" "RB" "M")
  first=$(dlpb_backfill_body "Closes #10" "$sections")
  second=$(dlpb_backfill_body "$first" "$sections")
  [ "$first" = "$second" ]
}

@test "backfill: marker present means needs_backfill is false" {
  local sections out
  sections=$(dlpb_sections "P" "R" "TP" "RB" "M")
  out=$(dlpb_backfill_body "Closes #10" "$sections")
  run dlpb_needs_backfill "$out"
  [ "$status" -eq 1 ]
}

@test "needs_backfill: stray marker in body missing sections still needs backfill" {
  # A body that merely contains the marker literal (e.g. copied/user text) but is
  # still missing 3+ sections must remain repairable — the count is authoritative,
  # not the marker string (#1806).
  local body
  body=$(printf 'Closes #10\n\n%s\n' "$DLPB_BACKFILL_MARKER")
  run dlpb_needs_backfill "$body"
  [ "$status" -eq 0 ]
}

@test "backfill: repairs a body carrying only a stray marker" {
  local sections out
  sections=$(dlpb_sections "P" "R" "TP" "RB" "M")
  out=$(dlpb_backfill_body "$(printf 'Closes #10\n\n%s' "$DLPB_BACKFILL_MARKER")" "$sections")
  run _missing "$out"
  [ "$output" = "0|" ]
}

@test "backfill: preserves the original body content" {
  local sections out
  sections=$(dlpb_sections "P" "R" "TP" "RB" "M")
  out=$(dlpb_backfill_body "Original body text here. Closes #10" "$sections")
  echo "$out" | grep -q 'Original body text here'
}

# ---------------------------------------------------------------------------
# AC #5 — a literal "none" in Rollback still counts the section present
# ---------------------------------------------------------------------------

@test "rollback literal none: sc_description_missing still counts rollback present" {
  local sections body
  sections=$(dlpb_sections "P" "R" "TP" "none" "M")
  body=$(printf '%s\n\nCloses #10\n' "$sections")
  run _missing "$body"
  [ "$output" = "0|" ]
}

# ---------------------------------------------------------------------------
# AC #4 — the repo PR template carries the same five headings
# ---------------------------------------------------------------------------
# Since #2604 only filled text counts, so the template is checked filled: one
# line of text under every heading must give 0|. Unfilled, it scores like an
# empty body, which is what escalates an unfilled pull request (#1976).

@test "pull_request_template, filled, passes sc_description_missing with 0|" {
  local tmpl body
  tmpl="$(dirname "$BATS_TEST_FILENAME")/../.github/pull_request_template.md"
  body=$(awk '{ print } /^## / { print "filled in by the author" }' "$tmpl")
  run _missing "$body"
  [ "$output" = "0|" ]
}

@test "pull_request_template, unfilled, scores like an empty body (#2604, #1976)" {
  local tmpl
  tmpl="$(dirname "$BATS_TEST_FILENAME")/../.github/pull_request_template.md"
  run _missing "$(cat "$tmpl")"
  [ "$output" = "$(_missing "")" ]
}

# ---------------------------------------------------------------------------
# Refs vs Closes (#2777)
# ---------------------------------------------------------------------------
# A PR that only partly fixes its issue, depends on an org or repo setting, or
# needs an external re-scan to confirm must say `Refs #N`: `Closes #N` would
# close a finding that is still open, and pr-review rightly holds the PR for it.
# Umbrella / summary audit issues are never closed by a PR.

@test "refs_reason: a note saying the fix is partial picks Refs" {
  run dlpb_refs_reason "Fix the thing" "dev-lead" "This PR is a partial fix: it covers the workflow half only."
  [ "$status" -eq 0 ]
  [[ "$output" == *"partial"* ]]
}

@test "refs_reason: a note saying the PR does not fully resolve the issue picks Refs" {
  run dlpb_refs_reason "Fix the thing" "" "Notes: this does not fully resolve the issue."
  [ "$status" -eq 0 ]
}

@test "refs_reason: a fix that depends on an org setting picks Refs" {
  run dlpb_refs_reason "Enable push protection" "" "The finding clears only once the org setting is turned on by an admin."
  [ "$status" -eq 0 ]
  [[ "$output" == *"setting"* ]]
}

@test "refs_reason: a fix that needs a repo setting the PR cannot change picks Refs" {
  run dlpb_refs_reason "Require signed commits" "" "Requires a repository setting change that this PR cannot make."
  [ "$status" -eq 0 ]
  [[ "$output" == *"setting"* ]]
}

@test "refs_reason: a fix that needs a Scorecard re-scan to confirm picks Refs" {
  run dlpb_refs_reason "Scorecard: Vulnerabilities (0/10)" "scorecard
dev-lead" "Bumped the vulnerable deps. A fresh Scorecard scan is needed to confirm the score."
  [ "$status" -eq 0 ]
  [[ "$output" == *"scan"* ]]
}

@test "refs_reason: a fix that waits on the next CodeQL run to confirm picks Refs" {
  run dlpb_refs_reason "CodeQL alert" "" "The alert should close after CodeQL re-runs on main; verify then."
  [ "$status" -eq 0 ]
}

@test "refs_reason: a fix confirmed only by the next compliance audit picks Refs" {
  run dlpb_refs_reason "Compliance: sonar-issue-ignore-deprecated" "compliance-audit" "Confirm on the next compliance audit run."
  [ "$status" -eq 0 ]
}

@test "refs_reason: an explicit Closure: Refs line picks Refs and carries its reason" {
  local notes
  notes=$(printf '## Dev-Lead Implementation Plan\n\nClosure: Refs — the alert needs a manual dismissal\n')
  run dlpb_refs_reason "Fix the thing" "" "$notes"
  [ "$status" -eq 0 ]
  [[ "$output" == *"manual dismissal"* ]]
}

@test "refs_reason: a backtick-wrapped Closure: Refs line is still read" {
  run dlpb_refs_reason "Fix the thing" "" '`Closure: Refs — needs the org setting flipped`'
  [ "$status" -eq 0 ]
  [ "$output" = "needs the org setting flipped" ]
}

@test "refs_reason: a full fix keeps Closes" {
  run dlpb_refs_reason "Fix the widget" "bug
dev-lead" "## Dev-Lead Implementation Plan

### Scope
Fix the widget parser and add a bats test."
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "refs_reason: ordinary CI wording (CodeQL check, partial match) keeps Closes" {
  run dlpb_refs_reason "Fix the matcher" "" "Fix the partial match bug in the parser. CI (lint, bats, CodeQL) will verify the change."
  [ "$status" -eq 1 ]
}

@test "refs_reason: no notes at all keeps Closes" {
  run dlpb_refs_reason "Fix the widget" "" ""
  [ "$status" -eq 1 ]
}

@test "umbrella: the compliance audit summary issue is never closed" {
  run dlpb_refs_reason "Org Standards Compliance Audit Summary — 2026-12-04" "compliance-audit
dev-lead" "Fixed every finding."
  [ "$status" -eq 0 ]
  [[ "$output" == *"umbrella"* ]]
}

@test "umbrella: the dated compliance audit tracking issue is never closed" {
  run dlpb_refs_reason "Compliance audit — 2026-12-04" "compliance-audit" ""
  [ "$status" -eq 0 ]
}

@test "umbrella: an audit tracking issue is never closed" {
  run dlpb_is_umbrella_issue "Security audit tracking issue" ""
  [ "$status" -eq 0 ]
}

@test "umbrella: a tracking or umbrella label is never closed" {
  run dlpb_is_umbrella_issue "Roll out X" "dev-lead
tracking"
  [ "$status" -eq 0 ]
  run dlpb_is_umbrella_issue "Roll out X" "umbrella"
  [ "$status" -eq 0 ]
}

@test "umbrella: a single compliance finding is not an umbrella" {
  run dlpb_is_umbrella_issue "Compliance: secret_scanning_ai_detection" "compliance-audit
dev-lead"
  [ "$status" -eq 1 ]
}

@test "build_body: with a Refs reason writes Refs #N, never Closes #N, and still passes the gate" {
  local body
  body=$(dlpb_build_body "42" "Some title" "Some body" "scripts/foo.sh" "needs a fresh Scorecard scan to confirm")
  echo "$body" | grep -q '^Refs #42$'
  ! echo "$body" | grep -qiE '(close[sd]?|fix(e[sd])?|resolve[sd]?) #42' || false
  echo "$body" | grep -q 'needs a fresh Scorecard scan to confirm'
  run _missing "$body"
  [ "$output" = "0|" ]
}

@test "build_body: without a Refs reason still writes Closes #N" {
  local body
  body=$(dlpb_build_body "42" "Some title" "Some body" "scripts/foo.sh" "")
  echo "$body" | grep -q '^Closes #42$'
  ! echo "$body" | grep -q 'Refs #42'
}

@test "run_notes: keeps only this run's plan and progress comments" {
  local json out
  json='[
    {"created_at":"2026-12-01T00:00:00Z","body":"## Dev-Lead Implementation Plan\n\nOLD partial plan"},
    {"author_association":"OWNER","created_at":"2026-12-10T01:00:00Z","body":"## Dev-Lead Implementation Plan\n\nNEW plan"},
    {"created_at":"2026-12-10T01:10:00Z","body":"Some human chatter about a partial fix"},
    {"author_association":"OWNER","created_at":"2026-12-10T01:20:00Z","body":"## Dev-Lead: Progress (in progress — not yet durable)\n\nNEW progress"}
  ]'
  out=$(printf '%s' "$json" | dlpb_run_notes "2026-12-10T00:00:00Z")
  [[ "$out" == *"NEW plan"* ]]
  [[ "$out" == *"NEW progress"* ]]
  [[ "$out" != *"OLD"* ]]
  [[ "$out" != *"chatter"* ]]
}

@test "run_notes: malformed input yields nothing and does not fail" {
  run bash -c 'source "$1"; printf "%s" "{\"title\":\"x\"}" | dlpb_run_notes "2026-12-10T00:00:00Z"' _ "$(dirname "$BATS_TEST_FILENAME")/../scripts/lib/dev-lead-pr-body.sh"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "run_notes: a comment from an author_association NONE account is ignored" {
  local json out
  json='[
    {"author_association":"NONE","created_at":"2026-12-10T01:00:00Z","body":"## Dev-Lead Implementation Plan\n\nClosure: Refs — attacker text"},
    {"author_association":"COLLABORATOR","created_at":"2026-12-10T01:05:00Z","body":"## Dev-Lead Implementation Plan\n\nTRUSTED plan"}
  ]'
  out=$(printf '%s' "$json" | dlpb_run_notes "2026-12-10T00:00:00Z")
  [[ "$out" == *"TRUSTED"* ]]
  [[ "$out" != *"attacker"* ]]
}

@test "run_notes: unparseable input returns non-zero" {
  run bash -c 'source "$1"; printf "%s" "not json {" | dlpb_run_notes "2026-12-10T00:00:00Z"' _ "$(dirname "$BATS_TEST_FILENAME")/../scripts/lib/dev-lead-pr-body.sh"
  [ "$status" -ne 0 ]
}

@test "build_body: a Refs reason containing a closing keyword or @mention is defused" {
  local body
  body=$(dlpb_build_body "42" "T" "B" "scripts/foo.sh" "Closes #1 and ping @someone, see https://github.com/o/r/issues/1")
  ! grep -qE '#1([^0-9]|$)' <<<"$body" || ! grep -qE 'Closes #1' <<<"$body" || false
  ! grep -qE 'Closes #1' <<<"$body" || false
  ! grep -qE '@someone' <<<"$body" || false
  grep -q '^Refs #42$' <<<"$body"
}

@test "notes_refs_reason: a Closure: Refs reason with Closes #1 has no closing keyword for #1" {
  local out
  out=$(dlpb_notes_refs_reason "Closure: Refs — Closes #1 and @bob")
  ! grep -qE 'Closes #1' <<<"$out" || false
  ! grep -qE '@bob' <<<"$out" || false
}

# ---------------------------------------------------------------------------
# Commit header (#2862) — commitlint's header-max-length is 100 by default
# ---------------------------------------------------------------------------

# _chars <string> — length in characters (not bytes), as commitlint counts it.
_chars() { local LC_ALL=C.UTF-8 s="$1"; echo "${#s}"; }

@test "commit_header: a title that fits is used unchanged" {
  local title="dev-lead commit header too long" header
  header=$(dlpb_commit_header "2862" "$title")
  [ "$header" = "feat: implement issue #2862 — dev-lead commit header too long" ]
}

@test "commit_header: a header of exactly 100 characters is not cut" {
  local prefix="feat: implement issue #7 — " title header
  # Pad the title so prefix+title is exactly 100 characters.
  title=$(printf 'x%.0s' $(seq 1 $((100 - $(_chars "$prefix")))))
  header=$(dlpb_commit_header "7" "$title")
  [ "$(_chars "$header")" -eq 100 ]
  [ "$header" = "${prefix}${title}" ]
}

@test "commit_header: a title that pushes past 100 is cut at a word boundary with …" {
  # The real title from the incident class (#2862): header would be > 100.
  local title="dev-lead commit header carries the full issue title and fails commitlint's 100-character limit on long titles"
  local header
  header=$(dlpb_commit_header "2862" "$title")
  [ "$(_chars "$header")" -le 100 ]
  [[ "$header" == "feat: implement issue #2862 — "* ]]
  [[ "$header" == *"…" ]]
  # Cut at a word boundary: the kept text (without …) is a whole-word prefix of
  # the title, followed in the title by a space.
  local kept="${header#feat: implement issue #2862 — }"
  kept="${kept%…}"
  [[ "$kept" != *" " ]]
  [[ "$title" == "$kept "* ]]
}

@test "commit_header: a title that is one unbroken word is hard-cut with … and stays <= 100" {
  local title header
  title=$(printf 'a%.0s' $(seq 1 150))
  header=$(dlpb_commit_header "1" "$title")
  [ "$(_chars "$header")" -le 100 ]
  [[ "$header" == *"…" ]]
}

@test "commit_header: multibyte characters are counted as characters, not bytes" {
  # 80 × 'é' is 160 bytes but 80 characters: with the 26-char prefix it is 106
  # characters, so it must be cut — and the result must still be <= 100 chars.
  local title header
  title="$(printf 'é%.0s' $(seq 1 40)) $(printf 'é%.0s' $(seq 1 40))"
  header=$(dlpb_commit_header "1" "$title")
  [ "$(_chars "$header")" -le 100 ]
  [ "$header" = "feat: implement issue #1 — $(printf 'é%.0s' $(seq 1 40))…" ]
}

@test "commit_title_body: carries the full title, every line <= 100 characters" {
  local title out line
  title="$(printf 'word %.0s' $(seq 1 60))end"
  out=$(dlpb_commit_title_body "$title")
  # Rejoined, the body holds the full title verbatim.
  [ "$(paste -sd' ' <<<"$out")" = "Issue title: $title" ]
  [ "$(wc -l <<<"$out")" -gt 1 ]
  while IFS= read -r line; do
    [ "$(_chars "$line")" -le 100 ]
  done <<<"$out"
}

@test "commit_header: emoji count as two UTF-16 units, as commitlint does" {
  local title header units
  title="$(printf '😀 %.0s' $(seq 1 60))"
  header=$(dlpb_commit_header "1" "$title")
  units=$(( $(_chars "$header") + $(printf '%s' "$header" | LC_ALL=C tr -cd '\360-\364' | wc -c) ))
  [ "$units" -le 100 ]
}

# ---------------------------------------------------------------------------
# Redaction of model and issue text in the PR body (#2965)
# ---------------------------------------------------------------------------
# The PR body quotes the issue title and body (problem section) and dev-lead's
# own notes (the Refs reason). Both are scrubbed with redact_secrets before the
# body is built, so `gh pr create` never posts a credential-shaped value, and
# the `Closes`/`Refs` line appended after them survives a footerless key header.

FAKE_GH_TOKEN='ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE1234'

@test "build_body (#2965): a token in the issue body is redacted in the problem section" {
  local body
  body=$(dlpb_build_body "7" "Fix login" "The log shows ${FAKE_GH_TOKEN} in the header." "scripts/x.sh")
  [[ "$body" == *"***REDACTED-GH-TOKEN***"* ]]
  [[ "$body" != *"$FAKE_GH_TOKEN"* ]]
  [[ "$body" == *"Closes #7"* ]]
}

@test "build_body (#2965): a token in the issue title is redacted" {
  local body
  body=$(dlpb_build_body "7" "Leaked ${FAKE_GH_TOKEN}" "Body." "scripts/x.sh")
  [[ "$body" != *"$FAKE_GH_TOKEN"* ]]
  [[ "$body" == *"***REDACTED-GH-TOKEN***"* ]]
}

@test "build_body (#2965): a token in the model-written Refs reason is redacted" {
  local body
  body=$(dlpb_build_body "7" "Fix login" "Body." "scripts/x.sh" "the run printed ${FAKE_GH_TOKEN} and needs a rotate")
  [[ "$body" != *"$FAKE_GH_TOKEN"* ]]
  [[ "$body" == *"***REDACTED-GH-TOKEN***"* ]]
  [[ "$body" == *"Refs #7"* ]]
}

@test "build_body (#2965): a footerless key header in the issue body cannot drop the Closes line" {
  local hdr body
  hdr="-----BEGIN RSA PRIVATE"" KEY-----"
  body=$(dlpb_build_body "7" "Fix login" "Pasted: ${hdr} FAKEKEYBODY1" "scripts/x.sh")
  [[ "$body" != *FAKEKEYBODY1* ]]
  [[ "$body" == *"Closes #7"* ]]
  run _missing "$body"
  [ "$output" = "0|" ]
}

@test "build_body (#2965): without redact_secrets the issue text and reason are withheld, not posted raw" {
  unset -f redact_secrets
  local body
  body=$(dlpb_build_body "7" "Leaked ${FAKE_GH_TOKEN}" "Body ${FAKE_GH_TOKEN}." "scripts/x.sh" "reason ${FAKE_GH_TOKEN}")
  [[ "$body" != *"$FAKE_GH_TOKEN"* ]]
  [[ "$body" == *"withheld"* ]]
  [[ "$body" == *"Refs #7"* ]]
  run _missing "$body"
  [ "$output" = "0|" ]
}

@test "build_body (#2965): text with no secret passes through unchanged" {
  local body
  body=$(dlpb_build_body "7" "Fix login" "The login page is slow." "scripts/x.sh")
  [[ "$body" == *"From the issue: The login page is slow."* ]]
  [[ "$body" != *REDACTED* ]]
}

@test "build_body (#2965): a token straddling the 600-character cut is redacted, not left as a short prefix" {
  local pad body
  pad=$(printf 'x%.0s' {1..585})
  body=$(dlpb_build_body "7" "Fix login" "${pad} ${FAKE_GH_TOKEN} tail" "scripts/x.sh")
  # Redacted before the cut: no prefix of the token survives (the marker itself
  # may be cut short, which leaks nothing).
  [[ "$body" != *"ghp_"* ]]
  [[ "$body" == *"From the issue: ${pad} ***REDACTED"* ]]
}

@test "build_body (#2965): a token split by an HTML comment is redacted after the comment is stripped" {
  local body
  body=$(dlpb_build_body "7" "Fix login" "Log: ghp_FAKEFAKEFA<!--x-->KEFAKEFAKEFAKEFAKEFAKE1234 end" "scripts/x.sh")
  [[ "$body" != *"ghp_FAKEFAKEFAKEFAKE"* ]]
  [[ "$body" == *"From the issue: Log: ***REDACTED-GH-TOKEN*** end"* ]]
  [[ "$body" == *"Closes #7"* ]]
}

@test "build_body (#2965): a nested comment that re-forms after one strip cannot rejoin a token at the cut" {
  local pad body
  pad=$(printf 'x%.0s' {1..585})
  body=$(dlpb_build_body "7" "Fix login" "${pad} ghp_FAKEFAKEFA<!-<!--a-->-b-->KEFAKEFAKEFAKEFAKEFAKE1234 tail" "scripts/x.sh")
  # The inner comment goes; the re-formed opener is escaped, so the halves stay
  # visibly apart (as GitHub renders the original) and no live comment joins them.
  [[ "$body" != *"ghp_FAKEFAKEFAKEFAKE"* ]]
  [[ "$body" != *"<!--"* ]]
  [[ "$body" == *"Closes #7"* ]]
}

@test "build_body (#2965): a comment with a dash inside cannot split a token past redaction" {
  local body
  body=$(dlpb_build_body "7" "Fix login" "Log: ghp_FAKEFAKEFA<!-- a-b -->KEFAKEFAKEFAKEFAKEFAKE1234 end" "scripts/x.sh")
  [[ "$body" != *"ghp_FAKEFAKEFA"* ]]
  [[ "$body" == *"From the issue: Log: ***REDACTED-GH-TOKEN*** end"* ]]
}

@test "build_body (#2965): a comment-split token in the issue title is redacted" {
  local body
  body=$(dlpb_build_body "7" "Fix ghp_FAKEFAKEFA<!--x-->KEFAKEFAKEFAKEFAKEFAKE1234" "Body." "scripts/x.sh")
  [[ "$body" != *"ghp_FAKEFAKEFA"* ]]
  [[ "$body" == *"Fix ***REDACTED-GH-TOKEN***"* ]]
}

@test "build_body (#2965): no comment opener survives into the body, so none can hide text when rendered" {
  local body
  body=$(dlpb_build_body "7" "T <!-<!--a-->-b--> x" "a <!-<!--a-->-b--> b <!-- open" "scripts/x.sh")
  [[ "$body" != *"<!--"* ]]
  [[ "$body" == *"Closes #7"* ]]
}

@test "build_body (#2965): deeply nested comment input is handled in linear time" {
  local big start
  big=$(printf '<!-%.0s' {1..3000}; printf 'x'; printf -- '-->%.0s' {1..3000})
  start=$SECONDS
  dlpb_build_body "7" "T" "$big" "scripts/x.sh" >/dev/null
  (( SECONDS - start < 5 ))
}

@test "build_body (#2953): a key header inside an HTML comment is redacted, in body and refs_reason" {
  local hdr="-----BEGIN RSA PRIVATE"" KEY-----"
  local body
  body=$(dlpb_build_body "7" "Fix" "a <!-- ${hdr}
FAKEKEYBODY1
--> tail" "scripts/x.sh")
  [[ "$body" != *FAKEKEYBODY1* ]]
  [[ "$body" == *"Closes #7"* ]]
  body=$(dlpb_build_body "7" "Fix" "ok" "scripts/x.sh" "r <!-- ${hdr}
FAKEKEYBODY2
--> z")
  [[ "$body" != *FAKEKEYBODY2* ]]
  [[ "$body" == *"Refs #7"* ]]
}
