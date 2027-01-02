#!/usr/bin/env bats
# Tests for the single reviewer-source registry (issue #1425).
#
# The registry (scripts/lib/reviewer-sources.tsv) is the source of truth that the
# three reviewer-source consumers agree with: dev-lead's trust check
# (TRUSTED_BOTS), the advisory approval gate (ADVISORY_BOTS), and the reviewer
# scorecard (REVIEWER_BOTS / RATE_LIMIT_NOTICE_BOTS). These tests enforce the
# #1425 invariant — *(can create a review thread) ⇒ (dev-lead may act on it)* —
# and assert the three consumer lists are projections of the registry, so a future
# reviewer-source registration cannot land half-done (the graphite-app deadlock).

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
REG_SH="$REPO_ROOT/scripts/lib/reviewer-sources.sh"
REG_TSV="$REPO_ROOT/scripts/lib/reviewer-sources.tsv"

setup() {
  # shellcheck source=scripts/lib/reviewer-sources.sh
  source "$REG_SH"
}

_sorted() { printf '%s\n' "$@" | sort; }

# ── Structure ────────────────────────────────────────────────────────────────

@test "registry: helper and manifest exist" {
  [ -f "$REG_SH" ]
  [ -f "$REG_TSV" ]
}

@test "registry: helper is executable and shellcheck-clean" {
  [ -x "$REG_SH" ]
  command -v shellcheck >/dev/null 2>&1 || skip "shellcheck not installed"
  shellcheck --shell=bash "$REG_SH"
}

# ── The #1425 invariant ──────────────────────────────────────────────────────

@test "invariant: every thread-creating source is dev-lead-trusted (real registry)" {
  run reviewer_sources_assert_invariant
  [ "$status" -eq 0 ]
}

@test "invariant: a thread-creator that is NOT trusted is rejected" {
  local bad="${BATS_TEST_TMPDIR}/bad.tsv"
  cat > "$bad" <<'TSV'
# login	creates_threads	dev_lead_trusted	advisory_gate	rationale
some-bot	yes	no	yes	synthetic violation
TSV
  REVIEWER_SOURCES_MANIFEST="$bad" run reviewer_sources_assert_invariant
  [ "$status" -ne 0 ]
  [[ "$output" == *"some-bot"* ]]
}

@test "invariant: a non-thread-creating advisory-only source may be untrusted" {
  local ok="${BATS_TEST_TMPDIR}/ok.tsv"
  cat > "$ok" <<'TSV'
# login	creates_threads	dev_lead_trusted	advisory_gate	rationale
comment-only-bot	no	no	yes	top-level comment only, advisory-only-and-non-blocking
TSV
  REVIEWER_SOURCES_MANIFEST="$ok" run reviewer_sources_assert_invariant
  [ "$status" -eq 0 ]
}

# ── Missing-manifest error propagation ──────────────────────────────────────

@test "missing-manifest: trusted_bots_csv propagates failure" {
  REVIEWER_SOURCES_MANIFEST="/nonexistent/reviewer-sources.tsv" \
    run reviewer_sources_trusted_bots_csv
  [ "$status" -ne 0 ]
}

@test "missing-manifest: advisory_gate_logins propagates failure" {
  REVIEWER_SOURCES_MANIFEST="/nonexistent/reviewer-sources.tsv" \
    run reviewer_sources_advisory_gate_logins
  [ "$status" -ne 0 ]
}

@test "missing-manifest: logins propagates failure" {
  REVIEWER_SOURCES_MANIFEST="/nonexistent/reviewer-sources.tsv" \
    run reviewer_sources_logins
  [ "$status" -ne 0 ]
}

# ── The #1425 fix: graphite/qodo/codeant are now trusted ─────────────────────

@test "registry: graphite-app, qodo-code-review, codeant-ai are thread creators" {
  local creators
  creators="$(reviewer_sources_thread_creator_logins)"
  [[ "$creators" == *"graphite-app"* ]]
  [[ "$creators" == *"qodo-code-review"* ]]
  [[ "$creators" == *"codeant-ai"* ]]
}

@test "registry: trusted-bots CSV carries the [bot] suffix and includes the new three" {
  local csv
  csv="$(reviewer_sources_trusted_bots_csv)"
  [[ "$csv" == *"graphite-app[bot]"* ]]
  [[ "$csv" == *"qodo-code-review[bot]"* ]]
  [[ "$csv" == *"codeant-ai[bot]"* ]]
  # The original five are preserved.
  [[ "$csv" == *"copilot-pull-request-reviewer[bot]"* ]]
  [[ "$csv" == *"gemini-code-assist[bot]"* ]]
  [[ "$csv" == *"sonarqubecloud[bot]"* ]]
  [[ "$csv" == *"coderabbitai[bot]"* ]]
  [[ "$csv" == *"chatgpt-codex-connector[bot]"* ]]
}

# ── graphite-app retired 2026-12-04 ──────────────────────────────────────────

@test "registry: retired graphite-app leaves the advisory gate but stays a trusted thread creator" {
  # The app is uninstalled and never posts again, so the gate must not wait for it.
  # It stays trusted so dev-lead can clear its unresolved threads on open PRs.
  run grep -qx 'graphite-app' <<<"$(reviewer_sources_advisory_gate_logins)"
  [ "$status" -ne 0 ]
  grep -qx 'graphite-app' <<<"$(reviewer_sources_thread_creator_logins)"
  grep -qx 'graphite-app' <<<"$(reviewer_sources_trusted_logins)"
  # The scorecard sidecar declares it retired, and the rationale says when to delete it.
  grep -qxF $'graphite-app\t2026-12-04' <<<"$(reviewer_sources_retired_logins)"
  local row
  row="$(grep $'^graphite-app\t' "$REG_TSV")"
  [[ "$row" == *"Retired 2026-12-04"* ]]
  [[ "$row" == *"Delete this row"* ]]
  [[ "$row" != *"re-drop"* ]]
}

@test "consistency: neither gate reads the scorecard's retired rows" {
  run grep -l 'reviewer_sources_retired_logins\|REVIEWER_RETIRED' \
    "$REPO_ROOT/scripts/lib/advisory-review-gate.sh" \
    "$REPO_ROOT/scripts/lib/maintainer-comment-gate.sh" \
    "$REPO_ROOT/scripts/dev-lead-intent.sh"
  [ "$status" -ne 0 ]
}

# ── Check-run reporters (issue #1908) ────────────────────────────────────────

@test "check-run: graphite-app reports through the 'Graphite / AI Reviews' check run" {
  local reporters
  reporters="$(reviewer_sources_check_run_reporters)"
  [[ "$reporters" == *"graphite-app	Graphite / AI Reviews"* ]]
}

@test "check-run: a review-only bot is NOT listed as a check-run reporter" {
  local reporters
  reporters="$(reviewer_sources_check_run_reporters)"
  # These seven post PR reviews / comments, not check runs — column 5 is "-", so none
  # of them may appear as a check-run reporter (adding a check_run_name to any, or
  # regressing the awk filter, must fail this test rather than pass silently).
  [[ "$reporters" != *"copilot-pull-request-reviewer"* ]]
  [[ "$reporters" != *"gemini-code-assist"* ]]
  [[ "$reporters" != *"coderabbitai"* ]]
  [[ "$reporters" != *"chatgpt-codex-connector"* ]]
  [[ "$reporters" != *"sonarqubecloud"* ]]
  [[ "$reporters" != *"qodo-code-review"* ]]
  [[ "$reporters" != *"codeant-ai"* ]]
}

@test "check-run: reporters helper propagates a missing-manifest failure" {
  REVIEWER_SOURCES_MANIFEST="/nonexistent/reviewer-sources.tsv" \
    run reviewer_sources_check_run_reporters
  # Assert the specific expected exit code (1, from _reviewer_sources_manifest_or_die)
  # so an unexpected failure (syntax / command-not-found) can't pass this test.
  [ "$status" -eq 1 ]
}

@test "check-run: manifest schema_version is 3 (info_status_pattern column added)" {
  [ "$(reviewer_sources_version)" = "3" ]
}

# ── Info-status patterns (issue #1918) ───────────────────────────────────────

@test "info-status: sonarqubecloud declares a 'Quality Gate passed' info-status pattern" {
  local patterns
  patterns="$(reviewer_sources_info_status_patterns)"
  local sonar
  sonar="$(printf '%s\n' "$patterns" | awk -F'\t' '$1=="sonarqubecloud"{print $2}')"
  # The pattern must pin the headline AND both zero counts (#1918 review), not
  # just the words "Quality Gate passed".
  [[ "$sonar" == *"Quality Gate passed"* ]]
  [[ "$sonar" == *"0 New issues"* ]]
  [[ "$sonar" == *"0 Security Hotspots"* ]]
}

@test "info-status: a source without an info-status pattern is not listed" {
  local patterns
  patterns="$(reviewer_sources_info_status_patterns)"
  # These sources carry "-" in the info_status_pattern column, so none may
  # appear — enumerate every one (mirroring the check-run negative test) so giving
  # any unlisted source a non-"-" pattern must fail this test rather than pass
  # silently and weaken the gate's fail-closed guarantee. graphite-app is a
  # finding-producing reviewer and must stay out (#1995). codeant-ai declares a
  # pattern for its progress notices only; its own tests below pin that scope.
  # gemini-code-assist declares one for its daily-quota and unsupported-file-types
  # notices only; its own test below pins that scope.
  [[ "$patterns" != *"copilot-pull-request-reviewer"* ]]
  [[ "$patterns" != *"graphite-app"* ]]
  [[ "$patterns" != *"cubic-dev-ai"* ]]
}

# ── Generalized info-status patterns for service notices (issue #1995) ────────
#
# #1918 added info_status_pattern for sonarqubecloud only. Every other reviewer
# that posts a service notice carrying NO finding (a usage-limit / trial-ended /
# "review limit reached" message) was still undispositionable and stranded the
# approval gate. #1995 declares tightly-anchored patterns for those notices.
#
# Each pattern must (AC #3) MATCH the real notice body and NOT match a real review
# body from the same bot. _info_pattern_for reads the stored pattern; the gate
# applies it via jq test() (case-sensitive), so these tests do the same.

_info_pattern_for() {
  reviewer_sources_info_status_patterns | awk -F'\t' -v l="$1" '$1==l{print $2}'
}

# _body_matches_pattern <pattern> <body> — 0 iff <body> matches <pattern> under
# the exact jq test() semantics the maintainer-comment gate uses.
_body_matches_pattern() {
  jq -ne --arg p "$1" --arg b "$2" '$b | test($p)' >/dev/null
}

@test "info-status: chatgpt-codex-connector matches its Codex usage-limit notice, not a review (#1995)" {
  local pat
  pat="$(_info_pattern_for chatgpt-codex-connector)"
  [ -n "$pat" ]
  run _body_matches_pattern "$pat" "You have reached your Codex usage limits for code reviews. You can see your limits in the Codex usage dashboard."
  [ "$status" -eq 0 ]
  # The shorter notice variant this repo has also observed must clear too (fixtures/reviewer_pr_node.json).
  run _body_matches_pattern "$pat" "You have reached your Codex usage limit."
  [ "$status" -eq 0 ]
  # A real Codex review body that merely discusses a limit must NOT be swallowed.
  run _body_matches_pattern "$pat" "The cubic free trial ended handling is too broad — this code path should be narrower."
  [ "$status" -eq 1 ]
  # Anchored to the body start (#1993): a comment that only QUOTES the notice later
  # on must not clear, or a finding-bearing body could be swallowed.
  run _body_matches_pattern "$pat" "Earlier this run reported: You have reached your Codex usage limits for code reviews."
  [ "$status" -eq 1 ]
  # Anchored to the end of the notice sentence too: review prose that OPENS with the
  # notice's own words and then carries a finding must not clear.
  run _body_matches_pattern "$pat" "You have reached your Codex usage limits for code reviews, but the dashboard numbers are stale — the cap math is the real bug."
  [ "$status" -eq 1 ]
}

# #2255: Codex's "create an environment" notice (posted on PR #2084) carries no
# finding either, so an existing one must be clearable. Same two-ended anchoring.
@test "info-status: chatgpt-codex-connector matches its create-an-environment notice (#2255)" {
  local pat
  pat="$(_info_pattern_for chatgpt-codex-connector)"
  [ -n "$pat" ]
  run _body_matches_pattern "$pat" "To use Codex here, [create an environment for this repo](https://chatgpt.com/codex/cloud/settings/environments)."
  [ "$status" -eq 0 ]
  run _body_matches_pattern "$pat" "To use Codex here, create an environment for this repo."
  [ "$status" -eq 0 ]
  run _body_matches_pattern "$pat" "Earlier: To use Codex here, create an environment for this repo."
  [ "$status" -eq 1 ]
  run _body_matches_pattern "$pat" $'To use Codex here, [create an environment for this repo](https://chatgpt.com/codex/cloud/settings/environments).\n\n**P1** Possible null dereference in scripts/foo.sh:42.'
  [ "$status" -eq 1 ]
}

# #2008: the prepaid-credits form below is the ONLY CodeRabbit notice the row
# matches, and it is NOT the notice CodeRabbit posts live. The live notice is the
# OSS "You've used all free OSS reviews…" block, embedded inside the full summary
# comment next to the (separately throttled) Security Architecture Review. It is
# deliberately left unmatched (see the next test), so it never auto-clears.
@test "info-status: coderabbitai matches only the standalone prepaid-credits notice, not a review (#1995, #2008)" {
  local pat
  pat="$(_info_pattern_for coderabbitai)"
  [ -n "$pat" ]
  run _body_matches_pattern "$pat" "Review limit reached — you have used up your prepaid credits."
  [ "$status" -eq 0 ]
  run _body_matches_pattern "$pat" "Consider guarding against a nil pointer before dereferencing \`cfg\` here."
  [ "$status" -eq 1 ]
  # Review prose reusing the notice's leading literal must not clear.
  run _body_matches_pattern "$pat" "Review limit reached handling is too broad — this code path should be narrower."
  [ "$status" -eq 1 ]
  # Anchored to the body start: prose that only mentions the notice text mid-body must not clear.
  run _body_matches_pattern "$pat" "The error handling is broken. Review limit reached — you have used up your prepaid credits feature needs better UX."
  [ "$status" -eq 1 ]
}

# codeant-ai posts a "Review Status" table (in progress, then completed) and, on a
# first review, a share-us promo on every push. Neither carries a finding, but each
# blocked the comment gate until dev-lead dispositioned it, so they piled up faster
# than dev-lead passes ran. The pattern matches only those complete bodies.
_codeant_icon='<a href="https://codeant.ai/" title="CodeAnt AI"><img src="https://new-codeant-butcket.s3.us-west-1.amazonaws.com/badges/codeant-block-purple-v2.svg" width="28" height="28" align="absmiddle" style="vertical-align:middle" alt="CodeAnt" /></a>'

_codeant_status_body() { # <in progress|completed> [row label] [header icon markup]
  local icon='🔄' label='Incremental review in progress…' fin='—' done=false
  if [ "$1" = completed ]; then icon='✅' label='Incremental review completed' fin='18:14' done=true; fi
  label="${2:-$label}"
  printf '## %s&nbsp; CodeAnt Review Status\n\n**%s&nbsp; Review %s**\n\n| Status | Commit | Started (UTC) | Finished (UTC) |\n| --- | --- | --- | --- |\n| %s&nbsp; `#d2009` %s | `3633ecf` | Nov 13, 2026 · 18:14 | %s |\n\n<!-- codeant-review-status:[{"run_id":"d2009f3bc336","commit":"3633ecfd49a8e03f87bd1b12311002c24b34c479","done":%s}] -->' \
    "${3-$_codeant_icon}" "$icon" "$1" "$icon" "$label" "$fin" "$done"
}

_codeant_promo_body() {
  printf '%s\n' '---' '' '### Thanks for using CodeAnt! 🎉' '' "We're free for open-source projects. if you're enjoying it, help us grow by sharing." '' \
    '[Share on X](https://twitter.com/intent/tweet?text=Just%20tried&url=https%3A//codeant.ai) ·' \
    '[Reddit](https://www.reddit.com/submit?title=Check%20out%20CodeAnt) ·' \
    '[LinkedIn](https://www.linkedin.com/sharing/share-offsite/?url=https%3A%2F%2Fcodeant.ai&mini=true)'
}

@test "info-status: codeant-ai matches its Review Status tables and promo" {
  local pat
  pat="$(_info_pattern_for codeant-ai)"
  [ -n "$pat" ]
  run _body_matches_pattern "$pat" "$(_codeant_status_body 'in progress')"
  [ "$status" -eq 0 ]
  run _body_matches_pattern "$pat" "$(_codeant_status_body completed)"
  [ "$status" -eq 0 ]
  run _body_matches_pattern "$pat" "$(_codeant_promo_body)"
  [ "$status" -eq 0 ]
  # The first-review row labels, and a header without the logo markup.
  run _body_matches_pattern "$pat" "$(_codeant_status_body 'in progress' 'Reviewing your PR…')"
  [ "$status" -eq 0 ]
  run _body_matches_pattern "$pat" "$(_codeant_status_body completed 'Reviewed your PR' '')"
  [ "$status" -eq 0 ]
}

# #3117: CodeAnt leaves the finish of some completed runs as —. One such row made
# the whole table count as an unanswered comment. The table is the one from PR 3076.
_codeant_rerun_table() { # [finish of the third row]
  printf '## %s&nbsp; CodeAnt Review Status\n\n**✅&nbsp; Review completed**\n\n| Status | Commit | Started (UTC) | Finished (UTC) |\n| --- | --- | --- | --- |\n| ✅&nbsp; `#a338c` Incremental review completed | `d270520` | Dec 28, 2026 · 19:38 | 19:49 |\n| ✅&nbsp; `#22411` Incremental review completed | `caa2b1c` | Dec 28, 2026 · 17:39 | 17:50 |\n| ✅&nbsp; `#8fc95` Incremental review completed | `fd12f38` | Dec 28, 2026 · 15:35 | %s |\n\n<!-- codeant-review-status:[{"run_id":"8fc95cf764c8","finished":null,"done":true}] -->' \
    "$_codeant_icon" "${1-—}"
}

@test "info-status: codeant-ai matches a completed row without a finish time (#3117)" {
  local pat
  pat="$(_info_pattern_for codeant-ai)"
  [ -n "$pat" ]
  run _body_matches_pattern "$pat" "$(_codeant_rerun_table)"
  [ "$status" -eq 0 ]
  # Only the dash or a time: an empty cell or finding text never clears.
  run _body_matches_pattern "$pat" "$(_codeant_rerun_table '')"
  [ "$status" -eq 1 ]
  run _body_matches_pattern "$pat" "$(_codeant_rerun_table '— the token is logged at scripts/foo.sh:42')"
  [ "$status" -eq 1 ]
  # Text after the table still never clears.
  run _body_matches_pattern "$pat" "$(_codeant_rerun_table)"$'\n\nPossible bug: scripts/foo.sh:42 drops the exit status.'
  [ "$status" -eq 1 ]
}

@test "info-status: codeant-ai's pattern never matches a nitpick, a PR Risk overview or an extended notice" {
  local pat
  pat="$(_info_pattern_for codeant-ai)"
  [ -n "$pat" ]
  # Nitpicks carry findings.
  run _body_matches_pattern "$pat" "## ${_codeant_icon}&nbsp; CodeAnt Nitpicks"$'\n\n<details>\n<summary><strong>1 code suggestion</strong></summary>\n\n#### 1. The summaries are unsupported.\n\nPossible bug · `profile/README.md:13-22`\n</details>'
  [ "$status" -eq 1 ]
  # A PR Risk overview goes through dev-lead (#2178), even at Low Risk.
  run _body_matches_pattern "$pat" "## ${_codeant_icon}&nbsp; CodeAnt PR Risk"$'\n\n**🟢&nbsp; Low Risk**\n\n- The PR appears safe to merge.\n\n**Assessed commit:** `d0ecc5beb9ec`'
  [ "$status" -eq 1 ]
  # Anchored at the end: finding text after a status table or the promo never clears.
  run _body_matches_pattern "$pat" "$(_codeant_status_body completed)"$'\n\nSuggestion: guard the nil dereference in scripts/foo.sh:42.'
  [ "$status" -eq 1 ]
  run _body_matches_pattern "$pat" "$(_codeant_promo_body)"$'\nPossible bug: scripts/foo.sh:42 drops the exit status.'
  [ "$status" -eq 1 ]
  # A row carries only a known run label: finding text inside a row never clears,
  # and neither does an in-progress row reporting a completed label.
  run _body_matches_pattern "$pat" "$(_codeant_status_body completed 'Reviewed your PR — the token is logged in plain text at scripts/foo.sh:42')"
  [ "$status" -eq 1 ]
  run _body_matches_pattern "$pat" "$(_codeant_status_body 'in progress' 'Reviewed your PR')"
  [ "$status" -eq 1 ]
  # Anchored at the start: a comment that quotes the table never clears.
  run _body_matches_pattern "$pat" "Earlier: $(_codeant_status_body completed)"
  [ "$status" -eq 1 ]
}

# #2597: once CodeAnt's trial limit is reached it posts this notice, complete body,
# on every push. It carries no finding, so the comment gate may clear it. Only the
# PR count may vary.
_codeant_trial_notice='Your free trial PR review limit of 1000 PRs has been reached. Please upgrade your plan to continue using CodeAnt AI.'

@test "info-status: codeant-ai matches its trial-limit notice (#2597)" {
  local pat
  pat="$(_info_pattern_for codeant-ai)"
  [ -n "$pat" ]
  run _body_matches_pattern "$pat" "$_codeant_trial_notice"
  [ "$status" -eq 0 ]
  run _body_matches_pattern "$pat" "${_codeant_trial_notice/1000/250}"
  [ "$status" -eq 0 ]
  # Trailing whitespace is allowed.
  run _body_matches_pattern "$pat" "${_codeant_trial_notice}  "
  [ "$status" -eq 0 ]
  run _body_matches_pattern "$pat" "${_codeant_trial_notice}"$'\n\n'
  [ "$status" -eq 0 ]
}

@test "info-status: codeant-ai's trial-limit match is the complete notice only (#2597)" {
  local pat
  pat="$(_info_pattern_for codeant-ai)"
  [ -n "$pat" ]
  # Text after the notice, on the same line or a new line, never clears.
  run _body_matches_pattern "$pat" "${_codeant_trial_notice} Also, scripts/foo.sh:42 drops the exit status."
  [ "$status" -eq 1 ]
  run _body_matches_pattern "$pat" "${_codeant_trial_notice}"$'\n\nPossible bug: scripts/foo.sh:42 drops the exit status.'
  [ "$status" -eq 1 ]
  # Text before the notice, on the same line or a new line, never clears.
  run _body_matches_pattern "$pat" "Earlier: ${_codeant_trial_notice}"
  [ "$status" -eq 1 ]
  run _body_matches_pattern "$pat" $'Possible bug: scripts/foo.sh:42 drops the exit status.\n\n'"${_codeant_trial_notice}"
  [ "$status" -eq 1 ]
  # A shortened notice never clears.
  run _body_matches_pattern "$pat" "Your free trial PR review limit of 1000 PRs has been reached."
  [ "$status" -eq 1 ]
  run _body_matches_pattern "$pat" "${_codeant_trial_notice%.}"
  [ "$status" -eq 1 ]
  # Dots are literal: any other character in their place never clears.
  run _body_matches_pattern "$pat" "${_codeant_trial_notice//./!}"
  [ "$status" -eq 1 ]
  # Only the PR count varies: a non-numeric or missing count never clears.
  run _body_matches_pattern "$pat" "${_codeant_trial_notice/1000/many}"
  [ "$status" -eq 1 ]
  run _body_matches_pattern "$pat" "${_codeant_trial_notice/1000 /}"
  [ "$status" -eq 1 ]
  # A quoted notice never clears.
  run _body_matches_pattern "$pat" "> ${_codeant_trial_notice}"
  [ "$status" -eq 1 ]
}

@test "registry: the advisory gate still awaits codeant-ai after its trial-limit notice is cleared (#2597)" {
  # Clearing the notice in the comment gate says only that there is nothing to
  # answer; it must not drop codeant-ai from the advisory gate's awaited bots.
  local gate
  gate="$(reviewer_sources_advisory_gate_logins)"
  grep -qx 'codeant-ai' <<<"$gate"
  # shellcheck source=scripts/lib/advisory-review-gate.sh
  source "$REPO_ROOT/scripts/lib/advisory-review-gate.sh"
  [ -n "${ADVISORY_BOTS[codeant-ai]+set}" ]
}

@test "info-status: qodo-code-review matches its trial-ended notice, not a review (#1995)" {
  local pat
  pat="$(_info_pattern_for qodo-code-review)"
  [ -n "$pat" ]
  run _body_matches_pattern "$pat" "Qodo reviews are paused because your trial has ended."
  [ "$status" -eq 0 ]
  # The monthly-usage-limit notice variant this repo has observed must clear too (fixtures/events/advisory_qodo_rate_limited.json).
  run _body_matches_pattern "$pat" "Qodo Merge has reached your monthly usage limit for pull-request reviews on this repository. Reviews will resume when the limit resets."
  [ "$status" -eq 0 ]
  run _body_matches_pattern "$pat" "Suggestion: extract this block into a helper to reduce duplication."
  [ "$status" -eq 1 ]
  # Review prose reusing the notice's leading literal must not clear.
  run _body_matches_pattern "$pat" "Qodo reviews are paused because the health check failed — lean on monitoring instead."
  [ "$status" -eq 1 ]
  # The real trial notice is prefixed with Qodo's HTML marker comment and must still clear.
  run _body_matches_pattern "$pat" "<!-- qodo:billing-blocked --> Qodo reviews are paused because your trial has ended."
  [ "$status" -eq 0 ]
  # Anchored to the body start: prose that only mentions either notice mid-body must not clear.
  run _body_matches_pattern "$pat" "The handling of the case where Qodo reviews are paused because your trial has ended is too lenient."
  [ "$status" -eq 1 ]
  run _body_matches_pattern "$pat" "When Qodo Merge has reached your monthly usage limit for pull-request reviews, the fallback logic is broken."
  [ "$status" -eq 1 ]
  # End-anchored trial sentence: a body that opens with it and goes on to a finding must not clear.
  run _body_matches_pattern "$pat" "Qodo reviews are paused because your trial has ended is the wrong message here — fix the copy."
  [ "$status" -eq 1 ]
}

@test "info-status: coderabbitai never matches its live summary (OSS rate-limit block + security finding, #2008)" {
  local pat body
  pat="$(_info_pattern_for coderabbitai)"
  body="$(cat "$BATS_TEST_DIRNAME/fixtures/coderabbit/pr2000-ratelimited-with-security-finding.md")"
  run _body_matches_pattern "$pat" "$body"
  [ "$status" -eq 1 ]
  # Nor the bare OSS notice sentence on its own — matching it would clear the
  # whole summary, security section included (the #1995 "do not widen" rule).
  run _body_matches_pattern "$pat" "You've used all free OSS reviews for now. Wait for the free limit to reset to keep reviewing this public repository."
  [ "$status" -eq 1 ]
}

@test "registry(#2008): the coderabbitai rationale does not present the prepaid-credits form as the live notice" {
  local row
  row="$(awk -F'\t' '$1 == "coderabbitai" { print $7 }' "$REG_TSV")"
  [ -n "$row" ]
  echo "$row" | grep -q "OSS"
  echo "$row" | grep -q "#2008"
}

# ── finding-bearing section pattern (#2008) ──────────────────────────────────

_has_findings() {
  # 0 when <body> carries a finding-bearing section per the registry's pattern.
  local pat
  pat="$(reviewer_sources_finding_section_pattern)"
  [ "$(jq -nr --arg b "$1" --arg p "$pat" '$b | test($p)')" = "true" ]
}

@test "finding-section(#2008): PR #2000's security finding is finding-bearing" {
  run _has_findings "$(cat "$BATS_TEST_DIRNAME/fixtures/coderabbit/pr2000-ratelimited-with-security-finding.md")"
  [ "$status" -eq 0 ]
}

@test "finding-section(#2008): a clean CodeRabbit summary (Minimal security risk, no concerns) is not" {
  run _has_findings "$(cat "$BATS_TEST_DIRNAME/fixtures/coderabbit/summary-clean.md")"
  [ "$status" -eq 1 ]
}

@test "finding-section(#2008): actionable / outside-diff / nitpick counts are finding-bearing; zero counts are not" {
  run _has_findings "**Actionable comments posted: 2**"
  [ "$status" -eq 0 ]
  run _has_findings "<summary>⚠️ Outside diff range comments (1)</summary>"
  [ "$status" -eq 0 ]
  run _has_findings "<summary>🧹 Nitpick comments (3)</summary>"
  [ "$status" -eq 0 ]
  run _has_findings "**Actionable comments posted: 0**"
  [ "$status" -eq 1 ]
  run _has_findings "No actionable comments were generated in the recent review. 🎉"
  [ "$status" -eq 1 ]
}

@test "finding-section(#2008): a non-minimal security risk with no listed concerns still counts (fail closed)" {
  run _has_findings $'<!-- architecture_review_start -->\n**Security architecture risk:** _🔴 High_ · up to `abc12`\n<!-- architecture_review_end -->'
  [ "$status" -eq 0 ]
  # The current bold rating format counts the same way; a bold Minimal does not.
  local r
  # So does a rating without its symbol (#3245).
  for r in '🔵 Low' '🟡 Moderate' '🔴 High' '🔴 Critical' Low Moderate High Critical; do
    run _has_findings "<!-- architecture_review_start -->"$'\n'"**Security architecture risk:** **$r** · up to \`abc12\`"$'\n'"<!-- architecture_review_end -->"
    [ "$status" -eq 0 ]
  done
  run _has_findings $'<!-- architecture_review_start -->\n**Security architecture risk:** **⚪ Minimal** · up to `abc12`\n<!-- architecture_review_end -->'
  [ "$status" -eq 1 ]
  run _has_findings $'<!-- architecture_review_start -->\n**Security architecture risk:** **Minimal** · up to `abc12`\n<!-- architecture_review_end -->'
  [ "$status" -eq 1 ]
  # An unterminated section (truncated body) carrying concerns still counts.
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\n- **Low · security · observed:** x'
  [ "$status" -eq 0 ]
}

@test "finding-section(#2501): an empty Retained concerns section is not finding-bearing" {
  # Live PR 2494 summary: Minimal risk, "Retained concerns" then "No architecture-level concerns identified."
  run _has_findings "$(cat "$BATS_TEST_DIRNAME/fixtures/coderabbit/pr2494-summary-empty-retained-concerns.md")"
  [ "$status" -eq 1 ]
  # A heading followed directly by <details> or the section end lists nothing.
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\n\n<details>\n<summary>Security review details</summary>\n</details>\n<!-- architecture_review_end -->'
  [ "$status" -eq 1 ]
  run _has_findings $'<!-- architecture_review_start -->\n**Hardening Proposals**\n<!-- architecture_review_end -->'
  [ "$status" -eq 1 ]
  run _has_findings $'<!-- architecture_review_start -->\n**Hardening Proposals**\nNo hardening proposals.\n<!-- architecture_review_end -->'
  [ "$status" -eq 1 ]
  # Two clean sections in a row: the next heading ends the first (CodeRabbit on #2503).
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\nNo concerns identified.\n\n**Hardening Proposals**\nNo hardening proposals.\n<!-- architecture_review_end -->'
  [ "$status" -eq 1 ]
  # A clean "No ..." line with blank lines before the section end, or at the end of the body.
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\n\nNo architecture-level concerns identified.\n\n\n<!-- architecture_review_end -->'
  [ "$status" -eq 1 ]
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\nNo architecture-level concerns identified.\n'
  [ "$status" -eq 1 ]
}

@test "finding-section(#2501): a Retained concerns or Hardening Proposals section that lists something still counts" {
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\nThe lookup trusts an unvalidated name.\n<!-- architecture_review_end -->'
  [ "$status" -eq 0 ]
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\n1. The lookup trusts an unvalidated name.\n<!-- architecture_review_end -->'
  [ "$status" -eq 0 ]
  # A "No ..." line followed by a list item is not empty (fail closed).
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\nNo blocking concerns, but:\n- the lookup trusts an unvalidated name.\n<!-- architecture_review_end -->'
  [ "$status" -eq 0 ]
  run _has_findings $'<!-- architecture_review_start -->\n**Hardening Proposals**\n- _proposed_ \u2014 validate the name.\n<!-- architecture_review_end -->'
  [ "$status" -eq 0 ]
  # Review cases on #2503: content after a blank line still counts, for both headings.
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\nNo blocking concerns, but:\n\n- Validate the lookup name before use.\n<!-- architecture_review_end -->'
  [ "$status" -eq 0 ]
  run _has_findings $'<!-- architecture_review_start -->\n**Hardening Proposals**\nNo hardening proposals.\n\n- _proposed_ — validate the name.\n<!-- architecture_review_end -->'
  [ "$status" -eq 0 ]
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\nNo architecture-level concerns identified.\n\nThe lookup trusts an unvalidated name.\n<!-- architecture_review_end -->'
  [ "$status" -eq 0 ]
  # A "No ..." line that itself states a concern still counts.
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\nNo critical issues, but the name is unvalidated.\n<!-- architecture_review_end -->'
  [ "$status" -eq 0 ]
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\nNo critical issues but the name is unvalidated\n<!-- architecture_review_end -->'
  [ "$status" -eq 0 ]
  # A clean Retained concerns section followed by a populated Hardening Proposals one still counts.
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\nNo concerns identified.\n\n**Hardening Proposals**\n- Validate the lookup name before use.\n<!-- architecture_review_end -->'
  [ "$status" -eq 0 ]
  # A "No ..." line that does not report an absence of concerns still counts.
  # Missing-control statements that end in a finding noun still count (Codex on #2503).
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\nNo controls mitigate the identified risks.\n<!-- architecture_review_end -->'
  [ "$status" -eq 0 ]
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\nNo protection against injection risks.\n<!-- architecture_review_end -->'
  [ "$status" -eq 0 ]
  run _has_findings $'<!-- architecture_review_start -->\n**Retained concerns**\nNo input validation is performed.\n<!-- architecture_review_end -->'
  [ "$status" -eq 0 ]
  # A <details> block other than "Security review details" may hold the concerns.
  run _has_findings $'<!-- architecture_review_start -->\n**Hardening Proposals**\n<details>\n<summary>Proposal</summary>\n- Validate the lookup name before use.\n</details>\n<!-- architecture_review_end -->'
  [ "$status" -eq 0 ]
  # The live PR 2494 summary with one listed concern added.
  run _has_findings "$(sed 's/^No architecture-level concerns identified\.$/- **Medium · security · inferred:** the lookup trusts an unvalidated name./' "$BATS_TEST_DIRNAME/fixtures/coderabbit/pr2494-summary-empty-retained-concerns.md")"
  [ "$status" -eq 0 ]
}

# Each pattern matches the bot's COMPLETE known notice body and is anchored at
# both ends, so the real notices posted on this repo clear while a notice followed
# by finding text still blocks (CodeRabbit security review on #2000).
@test "info-status: the real Codex, Qodo and CodeRabbit notice bodies clear (#1995)" {
  run _body_matches_pattern "$(_info_pattern_for chatgpt-codex-connector)" $'You have reached your Codex usage limits for code reviews. You can see your limits in the [Codex usage dashboard](https://chatgpt.com/codex/cloud/settings/usage).\nTo continue using code reviews, you can upgrade your account or add credits to your account and enable them for code reviews in your [settings](https://chatgpt.com/codex/cloud/settings/code-review).'
  [ "$status" -eq 0 ]
  run _body_matches_pattern "$(_info_pattern_for qodo-code-review)" $'<!-- qodo:billing-blocked -->\n\n**ⓘ Qodo reviews are paused because your trial has ended.** Ask your workspace admin to add credits to resume reviews. [Manage billing](https://app.qodo.ai/account/billing/manage-subscription?traffic_source=pr_comment)'
  [ "$status" -eq 0 ]
  run _body_matches_pattern "$(_info_pattern_for coderabbitai)" "Review limit reached — you have used up your prepaid credits."
  [ "$status" -eq 0 ]
}

@test "info-status: a complete notice FOLLOWED by finding text does not clear (#1995)" {
  run _body_matches_pattern "$(_info_pattern_for chatgpt-codex-connector)" $'You have reached your Codex usage limits for code reviews.\n\n**P1** Possible null dereference in scripts/foo.sh:42.'
  [ "$status" -eq 1 ]
  run _body_matches_pattern "$(_info_pattern_for qodo-code-review)" $'**ⓘ Qodo reviews are paused because your trial has ended.** Also: parseConfig skips the bound check.'
  [ "$status" -eq 1 ]
  run _body_matches_pattern "$(_info_pattern_for qodo-code-review)" "Qodo Merge has reached your monthly usage limit for pull-request reviews on this repository. Also: the retry loop never terminates."
  [ "$status" -eq 1 ]
  run _body_matches_pattern "$(_info_pattern_for coderabbitai)" $'Review limit reached — you have used up your prepaid credits.\n\nActionable: guard cfg before use.'
  [ "$status" -eq 1 ]
}

@test "info-status: helper propagates a missing-manifest failure" {
  REVIEWER_SOURCES_MANIFEST="/nonexistent/reviewer-sources.tsv" \
    run reviewer_sources_info_status_patterns
  [ "$status" -eq 1 ]
}

# ── cubic registration (issue #1903) ─────────────────────────────────────────

@test "registry: cubic-dev-ai is a thread creator (issue #1903)" {
  local creators
  creators="$(reviewer_sources_thread_creator_logins)"
  [[ "$creators" == *"cubic-dev-ai"* ]]
}

@test "registry: cubic-dev-ai is in the trusted-bots CSV as cubic-dev-ai[bot] (issue #1903)" {
  local csv
  csv="$(reviewer_sources_trusted_bots_csv)"
  [[ "$csv" == *"cubic-dev-ai[bot]"* ]]
}

@test "registry: cubic-dev-ai is in the advisory-gate set (issue #1903)" {
  local gate
  gate="$(reviewer_sources_advisory_gate_logins)"
  [[ "$gate" == *"cubic-dev-ai"* ]]
}

# ── Consistency: the three consumer lists are registry projections ───────────

@test "consistency: advisory gate ADVISORY_BOTS == registry advisory-gate projection" {
  # shellcheck source=scripts/lib/advisory-review-gate.sh
  source "$REPO_ROOT/scripts/lib/advisory-review-gate.sh"
  local from_gate from_reg
  from_gate="$(_sorted "${!ADVISORY_BOTS[@]}")"
  from_reg="$(reviewer_sources_advisory_gate_logins | sort)"
  [ "$from_gate" = "$from_reg" ]
}

@test "consistency: advisory gate ADVISORY_BOTS built-in fallback == registry advisory-gate projection (#1997)" {
  # The test above sources a READABLE registry, so ADVISORY_BOTS is the runtime projection
  # and the gate's built-in _advisory_gate_load_fallback_bots literal is never exercised.
  # Force the fallback by pointing REVIEWER_SOURCES_MANIFEST at a nonexistent file, then
  # assert the literal's MEMBERS (not merely the count — the unreadable-registry test in
  # tests/dev-lead/unit/test_advisory_review_gate.bats only checks BOTS=5) equal the
  # advisory_gate=yes projection. Without this, a wrong 5-bot fallback (e.g. keeping qodo
  # and dropping codeant) would pass CI and diverge gate behavior whenever the registry is
  # unreadable (#2003 cubic/codeant review).
  local from_fallback from_reg
  from_fallback="$(REVIEWER_SOURCES_MANIFEST=/nonexistent/reviewer-sources.tsv bash -c "
    source '$REPO_ROOT/scripts/lib/advisory-review-gate.sh'
    printf '%s\n' \"\${!ADVISORY_BOTS[@]}\"
  " | sort)"
  from_reg="$(reviewer_sources_advisory_gate_logins | sort)"
  [ "$from_fallback" = "$from_reg" ]
}

@test "consistency: advisory gate RATE_LIMIT_NOTICE_BOTS == registry (all sources)" {
  # shellcheck source=scripts/lib/advisory-review-gate.sh
  source "$REPO_ROOT/scripts/lib/advisory-review-gate.sh"
  local from_gate from_reg
  from_gate="$(_sorted "${RATE_LIMIT_NOTICE_BOTS[@]}")"
  from_reg="$(reviewer_sources_logins | sort)"
  [ "$from_gate" = "$from_reg" ]
}

@test "consistency: scorecard REVIEWER_BOTS == registry (all sources) less the sidecar's retired logins" {
  # shellcheck source=scripts/reviewer_report.sh
  source "$REPO_ROOT/scripts/reviewer_report.sh"
  local from_report from_reg retired
  retired="$(reviewer_sources_retired_logins | cut -f1)"
  [ -n "$retired" ]
  from_report="$(_sorted "${REVIEWER_BOTS[@]}")"
  from_reg="$(reviewer_sources_logins | grep -vxF "$retired" | sort)"
  [ "$from_report" = "$from_reg" ]
}

@test "consistency: review-one-pr.sh _triage_bots literal fallback == registry trusted projection (#1997)" {
  # review-one-pr.sh inlines advisory findings for the tool-less triage tier. It derives
  # the bot set by sourcing the registry (reviewer_sources_trusted_logins — the
  # dev-lead-trusted set, which is BROADER than the advisory-wait gate set), and carries a
  # hardcoded `_triage_bots='[…]'` literal as a last-resort fallback for when that sourcing
  # fails. That literal must agree with the trusted projection, or triage silently loses the
  # findings of trusted bots (copilot/codex/qodo) that #1997 dropped from the approval-wait
  # quorum but kept trusted (#2003 codeant/cubic review).
  #
  # Assert EXACTLY ONE literal exists before comparing: `head -1` would let a second, stale
  # `_triage_bots='[…]'` later in the file carry the real fallback value while this guard
  # passed against the first (#2003 cubic P3). No other gate catches this — the duplicate-decl
  # gate covers functions only.
  local literal_matches
  literal_matches="$(grep -oE "_triage_bots='\[[^]]*\]'" "$REPO_ROOT/scripts/review-one-pr.sh")"
  [ "$(printf '%s' "$literal_matches" | grep -c .)" -eq 1 ] || {
    echo "expected exactly one _triage_bots literal in review-one-pr.sh, got: $literal_matches" >&2
    return 1
  }
  local literal from_literal from_reg
  literal="$(printf '%s\n' "$literal_matches" | sed "s/^_triage_bots='//; s/'\$//")"
  from_literal="$(printf '%s' "$literal" | jq -r '.[]' | sort)"
  from_reg="$(reviewer_sources_trusted_logins | sort)"
  [ "$from_literal" = "$from_reg" ]
}

@test "consistency: every registry source has a scorecard display label" {
  # shellcheck source=scripts/reviewer_report.sh
  source "$REPO_ROOT/scripts/reviewer_report.sh"
  local login
  while IFS= read -r login; do
    [ -n "$login" ] || continue
    [ -n "${REVIEWER_LABELS[$login]:-}" ] || {
      echo "registry login '$login' has no REVIEWER_LABELS entry" >&2
      return 1
    }
  done < <(reviewer_sources_logins)
}

# ── dev-lead consumes the registry at runtime ────────────────────────────────

@test "dev-lead: intent script derives TRUSTED_BOTS from the registry when unset" {
  # With TRUSTED_BOTS unset the classifier must fall back to the registry-derived
  # default — which trusts graphite-app — rather than the legacy five-bot literal.
  local ev="${BATS_TEST_TMPDIR}/event.json"
  cat > "$ev" <<'JSON'
{
  "action": "submitted",
  "review": {
    "state": "COMMENTED",
    "body": "Inline finding.",
    "author_association": "NONE",
    "user": { "login": "graphite-app[bot]", "type": "Bot" }
  },
  "pull_request": {
    "number": 1421,
    "author_association": "OWNER",
    "head": { "sha": "deadbee", "ref": "dev-lead/issue-1425", "repo": { "full_name": "combsmith/.github-private" } }
  },
  "repository": { "full_name": "combsmith/.github-private" },
  "sender": { "login": "graphite-app[bot]", "type": "Bot" }
}
JSON
  local out="${BATS_TEST_TMPDIR}/out.env"
  local out_output="${BATS_TEST_TMPDIR}/out_output"
  unset TRUSTED_BOTS
  GITHUB_ENV="$out" GITHUB_OUTPUT="$out_output" \
    GITHUB_EVENT_NAME="pull_request_review" GITHUB_EVENT_PATH="$ev" \
    BOT_USER="donpetry-bot" GITHUB_REPOSITORY="combsmith/.github-private" \
    run bash "$REPO_ROOT/scripts/dev-lead-intent.sh"
  [ "$status" -eq 0 ]
  grep -q "^INTENT_TYPE=fix-reviews$" "$out"
}

@test "info-status: gemini-code-assist matches its daily-quota and unsupported-files notices only" {
  local pat
  pat="$(_info_pattern_for gemini-code-assist)"
  [ -n "$pat" ]
  run _body_matches_pattern "$pat" $'> [!WARNING]\n> You have reached your daily quota limit. Please wait up to 24 hours and I will start processing your requests again!'
  [ "$status" -eq 0 ]
  run _body_matches_pattern "$pat" $'> [!NOTE]\n> Gemini is unable to generate a review for this pull request due to the file types involved not being currently supported.\n'
  [ "$status" -eq 0 ]
  # A notice followed by finding text must not clear (anchored at the end).
  run _body_matches_pattern "$pat" $'> [!WARNING]\n> You have reached your daily quota limit. Please wait up to 24 hours and I will start processing your requests again!\n\n## Code Review\nThe retry loop never backs off.'
  [ "$status" -eq 1 ]
  # A real Gemini review that mentions a quota must not clear.
  run _body_matches_pattern "$pat" "## Code Review
This change raises the daily quota limit but never checks it."
  [ "$status" -eq 1 ]
}
