#!/usr/bin/env bats
# Unit tests for the per-PR automated-churn circuit breaker
# (scripts/lib/pr-automation-budget.sh, issue #926).
#
# The breaker bounds TOTAL automated activity on one PR over its lifetime:
# agent-authored commits + review cycles + acks since the last *human*
# interaction. Its reset is human-gated — a machine event (bot comment, bot
# commit, machine approval) must never reset the budget; only a human action
# does. This is the guard that PR #860 lacked (378 commits / 1,582 comments
# produced entirely by agents looping, with no human in the thread).
#
# Run with: bats tests/test_pr_automation_budget.bats

bats_require_minimum_version 1.5.0   # `run !` below

setup() {
  source "$(dirname "$BATS_TEST_FILENAME")/../scripts/lib/pr-automation-budget.sh"
}

# Build a {when, login[, association, write_access]} activity event. Only an
# event whose association is OWNER, MEMBER or COLLABORATOR (#2591) and whose
# login the gather step found to have write access (#2967) can reset the count,
# so a human event given an association also carries `write_access: true`.
# evw builds one with an explicit write_access value (JSON) instead.
ev() {  # ev <when> <login> [association]
  if [ "$#" -ge 3 ]; then
    jq -n --arg when "$1" --arg login "$2" --arg a "$3" '{when: $when, login: $login, association: $a, write_access: true}'
  else
    jq -n --arg when "$1" --arg login "$2" '{when: $when, login: $login}'
  fi
}
evw() {  # evw <when> <login> <association> <write_access JSON>
  jq -n --arg when "$1" --arg login "$2" --arg a "$3" --argjson w "$4" '{when: $when, login: $login, association: $a, write_access: $w}'
}
events() {  # events <event-json>...
  printf '%s\n' "$@" | jq -s '.'
}

BOT="donpetry-bot"
APP="github-actions[bot]"
HUMAN="alice"

# ---------------------------------------------------------------------------
# compute_pr_automation_cycles: basics / defensive degradation
# ---------------------------------------------------------------------------

@test "empty array counts 0" {
  run compute_pr_automation_cycles '[]'
  [ "$output" = "0" ]
}

@test "missing argument counts 0" {
  run compute_pr_automation_cycles
  [ "$output" = "0" ]
}

@test "malformed JSON degrades to 0, not an error" {
  run compute_pr_automation_cycles 'not json'
  [ "$status" -eq 0 ]
  [ "$output" = "0" ]
}

@test "items with null/empty timestamps are ignored, not fatal" {
  local j
  j=$(events \
    "$(jq -n --arg l "$BOT" '{when:null, login:$l}')" \
    "$(ev 2026-06-24T01:00:00Z "$BOT")")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "1" ]
}

# ---------------------------------------------------------------------------
# compute_pr_automation_cycles: counting agent activity
# ---------------------------------------------------------------------------

@test "all bot events with no human interaction all count" {
  local j
  j=$(events \
    "$(ev 2026-06-24T01:00:00Z "$BOT")" \
    "$(ev 2026-06-24T01:00:09Z "$BOT")" \
    "$(ev 2026-06-24T01:00:18Z "$APP")")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "3" ]
}

@test "human events never count toward the budget" {
  local j
  j=$(events \
    "$(ev 2026-06-24T01:00:00Z "$HUMAN" MEMBER)" \
    "$(ev 2026-06-24T02:00:00Z "$HUMAN" MEMBER)")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "0" ]
}

# ---------------------------------------------------------------------------
# compute_pr_automation_cycles: human-gated reset (the core guarantee)
# ---------------------------------------------------------------------------

@test "a human interaction resets the budget: only bot events AFTER it count" {
  local j
  j=$(events \
    "$(ev 2026-06-24T01:00:00Z "$BOT")" \
    "$(ev 2026-06-24T02:00:00Z "$HUMAN" MEMBER)" \
    "$(ev 2026-06-24T03:00:00Z "$BOT")" \
    "$(ev 2026-06-24T04:00:00Z "$BOT")")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "2" ]
}

@test "a trailing human interaction zeroes the budget" {
  local j
  j=$(events \
    "$(ev 2026-06-24T01:00:00Z "$BOT")" \
    "$(ev 2026-06-24T02:00:00Z "$BOT")" \
    "$(ev 2026-06-24T03:00:00Z "$HUMAN" MEMBER)")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "0" ]
}

@test "latest human interaction wins among several" {
  local j
  j=$(events \
    "$(ev 2026-06-24T01:00:00Z "$HUMAN" MEMBER)" \
    "$(ev 2026-06-24T02:00:00Z "$BOT")" \
    "$(ev 2026-06-24T03:00:00Z "$HUMAN" MEMBER)" \
    "$(ev 2026-06-24T04:00:00Z "$BOT")")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "1" ]
}

# ---------------------------------------------------------------------------
# compute_pr_automation_cycles: bot identity detection
# ---------------------------------------------------------------------------

@test "any login ending in [bot] is treated as a bot" {
  local j
  j=$(events "$(ev 2026-06-24T01:00:00Z "dependabot[bot]")")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "1" ]
}

@test "AUTOMATION_BOT_LOGINS is honoured for non-suffixed bot accounts" {
  local j
  j=$(events \
    "$(ev 2026-06-24T01:00:00Z "repair-approvals")" \
    "$(ev 2026-06-24T02:00:00Z "$HUMAN" MEMBER)")
  AUTOMATION_BOT_LOGINS="donpetry-bot repair-approvals" run compute_pr_automation_cycles "$j"
  # repair-approvals counts as bot (before human reset) -> after human reset = 0
  [ "$output" = "0" ]
}

# ---------------------------------------------------------------------------
# pr_budget_exhausted: threshold behaviour
# ---------------------------------------------------------------------------

mk_bot_events() {  # mk_bot_events <count>
  local n="$1" i=0 out=()
  while [ "$i" -lt "$n" ]; do
    out+=("$(ev "2026-06-24T01:$(printf '%02d:%02d' $((i / 60)) $((i % 60)))Z" "$BOT")")
    i=$((i + 1))
  done
  events "${out[@]}"
}

@test "the default cap is 50 (#2224: set from measured PR peaks)" {
  [ "$MAX_PR_AUTOMATION_CYCLES" = "50" ]
}

@test "below threshold is not exhausted (exit 1)" {
  run pr_budget_exhausted "$(mk_bot_events $((MAX_PR_AUTOMATION_CYCLES - 1)))"
  [ "$status" -ne 0 ]
}

@test "reaching MAX_PR_AUTOMATION_CYCLES is exhausted (exit 0)" {
  run pr_budget_exhausted "$(mk_bot_events "$MAX_PR_AUTOMATION_CYCLES")"
  [ "$status" -eq 0 ]
}

@test "MAX_PR_AUTOMATION_CYCLES override is respected" {
  MAX_PR_AUTOMATION_CYCLES=3 run pr_budget_exhausted "$(mk_bot_events 3)"
  [ "$status" -eq 0 ]
  MAX_PR_AUTOMATION_CYCLES=3 run pr_budget_exhausted "$(mk_bot_events 2)"
  [ "$status" -ne 0 ]
}

@test "a human interaction rescues a PR from exhaustion" {
  local many j
  many=$(mk_bot_events $((MAX_PR_AUTOMATION_CYCLES + 10)))
  # Append a trailing human event -> resets to 0 -> not exhausted.
  j=$(echo "$many" | jq --arg l "$HUMAN" '. + [{when:"2026-06-25T00:00:00Z", login:$l, association:"MEMBER", write_access:true}]')
  run pr_budget_exhausted "$j"
  [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# pr_has_escalation_label: the human-controlled re-engagement gate (#946)
#
# The retry/sweep crons skip a PR while it carries the needs-human-review label
# (added by this breaker on exhaustion). Gating on the LABEL — not the immutable
# exhaustion marker comment — is what lets a human re-engage by removing it.
# ---------------------------------------------------------------------------

@test "pr_has_escalation_label: needs-human-review present → exit 0" {
  run pr_has_escalation_label '["bug","needs-human-review","p1"]'
  [ "$status" -eq 0 ]
}

@test "pr_has_escalation_label: label absent → exit 1" {
  run pr_has_escalation_label '["bug","enhancement"]'
  [ "$status" -ne 0 ]
}

@test "pr_has_escalation_label: empty array → exit 1 (not escalated)" {
  run pr_has_escalation_label '[]'
  [ "$status" -ne 0 ]
}

@test "pr_has_escalation_label: missing argument → exit 1 (not escalated)" {
  run pr_has_escalation_label
  [ "$status" -ne 0 ]
}

@test "pr_has_escalation_label: malformed JSON degrades to not-escalated (exit 1)" {
  run pr_has_escalation_label 'not json'
  [ "$status" -ne 0 ]
}

@test "pr_has_escalation_label: NEEDS_HUMAN_REVIEW_LABEL override is honoured" {
  NEEDS_HUMAN_REVIEW_LABEL="paused" run pr_has_escalation_label '["paused"]'
  [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# pr_resume_suppressed: the single stop-condition both the event-first resume
# (scripts/dev-lead-resume.sh) and the safety-net cron (scripts/dev-lead-retry.sh)
# consult before re-dispatching a blocked/rate-limited state (#1407 AC #3). It
# must SUPPRESS (exit 0 = do not resume) when the PR is human-gated OR its
# per-PR automation budget is exhausted, so neither path can re-ignite the #860
# amplifier. labels_json + events_json are injected here to keep the unit test
# hermetic (no gh network); the callers pass what they already fetched.
# ---------------------------------------------------------------------------

@test "pr_resume_suppressed: needs-human-review label → suppress (exit 0)" {
  run pr_resume_suppressed 860 combsmith/demo '["needs-human-review"]' '[]'
  [ "$status" -eq 0 ]
}

@test "pr_resume_suppressed: exhausted budget (no label) → suppress (exit 0)" {
  run pr_resume_suppressed 860 combsmith/demo '["bug"]' "$(mk_bot_events "$MAX_PR_AUTOMATION_CYCLES")"
  [ "$status" -eq 0 ]
}

@test "pr_resume_suppressed: clean labels + budget remaining → proceed (exit 1)" {
  run pr_resume_suppressed 860 combsmith/demo '["bug"]' "$(mk_bot_events 3)"
  [ "$status" -ne 0 ]
}

@test "pr_resume_suppressed: human label wins even with budget remaining" {
  run pr_resume_suppressed 860 combsmith/demo '["needs-human-review"]' "$(mk_bot_events 1)"
  [ "$status" -eq 0 ]
}

@test "pr_resume_suppressed(#2089): dev-lead:hands-off → suppress without reading budget events" {
  # The budget gate is stubbed to "not exhausted" and the events are unreadable,
  # so only the hold itself can suppress: it must short-circuit before the budget.
  pr_budget_exhausted() { return 1; }
  gather_pr_automation_events() { echo "events read" >&2; return 1; }
  run pr_resume_suppressed 2085 combsmith/demo '["bug","dev-lead:hands-off"]'
  [ "$status" -eq 0 ]
  [[ "$output" == *"carries dev-lead:hands-off"* ]]
  [[ "$output" != *"events read"* ]]
}

@test "pr_resume_suppressed(#2089 review): an unreadable label set suppresses (fail closed)" {
  pr_budget_exhausted() { return 1; }
  local bad
  for bad in 'not json' 'null' '{"labels":[]}'; do
    run pr_resume_suppressed 2085 combsmith/demo "$bad" '[]'
    [ "$status" -eq 0 ]
    [[ "$output" == *"labels unavailable"* ]]
  done
  # A failed label fetch (labels not passed in) suppresses too — never read as `[]`.
  gh() { return 1; }
  run pr_resume_suppressed 2085 combsmith/demo '' '[]'
  [ "$status" -eq 0 ]
  [[ "$output" == *"labels unavailable"* ]]
  # …while a label set that was read and is empty still proceeds.
  run pr_resume_suppressed 2085 combsmith/demo '[]' '[]'
  [ "$status" -ne 0 ]
}

@test "pr_resume_suppressed(#2297): a quota-refused label read suppresses with the quota error line" {
  pr_budget_exhausted() { return 1; }
  gh() {
    echo '{"message":"API rate limit exceeded for user ID 12345.","status":"403"}'
    echo 'gh: API rate limit exceeded for user ID 12345. (HTTP 403)' >&2
    return 1
  }
  run pr_resume_suppressed 2085 combsmith/demo '' '[]'
  [ "$status" -eq 0 ]
  [[ "$output" == *"::error::"*"GitHub API quota exhausted"*"gh api repos/combsmith/demo/pulls/2085"* ]]
  [[ "$output" != *"labels unavailable"* ]]
}

@test "pr_resume_suppressed(#2089): dev-lead:needs-human → suppress" {
  run pr_resume_suppressed 2085 combsmith/demo '["dev-lead:needs-human"]' "$(mk_bot_events 1)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"carries dev-lead:needs-human"* ]]
}

@test "pr_resume_suppressed(#2089): needs-human-review keeps its #946 message" {
  run pr_resume_suppressed 2085 combsmith/demo '["dev-lead:hands-off","needs-human-review"]' '[]'
  [ "$status" -eq 0 ]
  [[ "$output" == *"carries needs-human-review — human-gated; not resuming (#946)"* ]]
}

@test "pr_resume_suppressed(#2089): a label merely containing a hold name does not suppress" {
  run pr_resume_suppressed 2085 combsmith/demo '["dev-lead:hands-off-later","x-dev-lead:needs-human"]' "$(mk_bot_events 1)"
  [ "$status" -ne 0 ]
}

@test "pr_hold_gate_label(#2089): prints the held label; malformed input is not held" {
  run pr_hold_gate_label '["bug","dev-lead:hands-off"]'
  [ "$status" -eq 0 ]
  [ "$output" = "dev-lead:hands-off" ]
  run pr_hold_gate_label 'not json'
  [ "$status" -ne 0 ]
  run pr_hold_gate_label '[]'
  [ "$status" -ne 0 ]
}

@test "pr_resume_suppressed: FORCE_REVIEW must not bypass the budget" {
  FORCE_REVIEW=true run pr_resume_suppressed 860 combsmith/demo '["bug"]' "$(mk_bot_events "$MAX_PR_AUTOMATION_CYCLES")"
  [ "$status" -eq 0 ]
}

@test "pr_resume_suppressed: API failure in gather_pr_automation_events → suppress (fail-closed)" {
  # When the GitHub API is unavailable, gather_pr_automation_events exits 1.
  # pr_resume_suppressed must suppress (return 0) rather than proceeding with
  # an unproven budget — prevents runaway automation during outages.
  gather_pr_automation_events() { return 1; }
  # No events_json passed so pr_resume_suppressed calls gather_pr_automation_events.
  run pr_resume_suppressed 860 combsmith/demo '[]'
  [ "$status" -eq 0 ]
}

@test "gather_pr_automation_events: any API failure propagates as exit 1" {
  # Use a PATH-based gh stub so the mock is visible inside the run subshell.
  cat > "$BATS_TEST_TMPDIR/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *commits*) exit 1 ;;
  *) printf '[]' ;;
esac
EOF
  chmod +x "$BATS_TEST_TMPDIR/gh"
  PATH="$BATS_TEST_TMPDIR:$PATH" run gather_pr_automation_events 860 combsmith/demo
  [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# pr_hold_kind — classify WHY a needs-human-review PR is held so the sweep can
# log the honored hold (#1550 AC#5) and exempt the rate-limit-only hold whose
# recovery it must not disable (#1550 AC#1/#3). Genuine escalations take
# precedence over a co-present rate-limit marker (AC#3).
# ---------------------------------------------------------------------------

# items <body>...  → JSON array of {body} objects (reviews + comments shape).
items() { printf '%s\n' "$@" | jq -R '{body: .}' | jq -s '.'; }

RL_AT() {  # RL_AT <head> → a rate-limited withhold marker body at <head>
  printf '<!-- pr-review-agent rate-limited v1 sha=%s status=rate-limited reset=2000-01-01T00:00:00Z -->' "$1"
}

@test "pr_hold_kind: budget-exhaustion marker wins" {
  local j; j=$(items "<!-- pr-automation-budget exhausted -->" "$(RL_AT deadbeef)")
  run pr_hold_kind "$j" deadbeef
  [ "$output" = "budget-exhaustion" ]
}

@test "pr_hold_kind: cycle-cap escalation marker wins" {
  local j; j=$(items "<!-- pr-review-agent escalation -->" "$(RL_AT deadbeef)")
  run pr_hold_kind "$j" deadbeef
  [ "$output" = "cycle-cap" ]
}

@test "pr_hold_kind: rate-limit marker at head + no escalation marker → rate-limit-only" {
  local j; j=$(items "$(RL_AT deadbeef)")
  run pr_hold_kind "$j" deadbeef
  [ "$output" = "rate-limit-only" ]
}

@test "pr_hold_kind: SHA-prefixed lookalike WITHOUT status=rate-limited is NOT rate-limit-only (spoof-resistant, #1553)" {
  # A body that quotes the marker opener + current head but omits the canonical
  # status=rate-limited field must fall through to manual (stay paused) — it must
  # not grant the rate-limit-only exemption to a user/unrelated-automation lookalike.
  local j; j=$(items "<!-- pr-review-agent rate-limited v1 sha=deadbeef spoofed, no status field -->")
  run pr_hold_kind "$j" deadbeef
  [ "$output" = "manual" ]
}

@test "pr_hold_kind: rate-limit marker for a DIFFERENT head is NOT rate-limit-only (manual)" {
  local j; j=$(items "$(RL_AT 0ldhead0)")
  run pr_hold_kind "$j" deadbeef
  [ "$output" = "manual" ]
}

@test "pr_hold_kind: no markers → manual" {
  local j; j=$(items "just a normal comment")
  run pr_hold_kind "$j" deadbeef
  [ "$output" = "manual" ]
}

@test "pr_hold_kind: budget marker present even without a rate-limit marker → budget-exhaustion" {
  local j; j=$(items "<!-- pr-automation-budget exhausted -->")
  run pr_hold_kind "$j" deadbeef
  [ "$output" = "budget-exhaustion" ]
}

@test "pr_hold_kind: empty/missing input degrades to manual" {
  run pr_hold_kind '[]' deadbeef
  [ "$output" = "manual" ]
  run pr_hold_kind
  [ "$output" = "manual" ]
}

# ---------------------------------------------------------------------------
# Dependabot merge pipeline (#2224): on a PR authored by dependabot[bot], the
# pipeline's own events — Dependabot's commit, and the dependabot-automerge
# App's `update-branch` merge commits and re-approvals — are caused by pushes to
# `main`, not by an agent reacting to an agent. They neither count nor reset.
# Every other bot on such a PR, and the same App on anyone else's PR, counts as
# before, so an agent loop on a Dependabot PR still trips the breaker.
# ---------------------------------------------------------------------------

DEPENDABOT="dependabot[bot]"
AUTOMRG="combsmith-dependabot-automrg[bot]"

# The ten events the counter saw on combsmith/broodminder-data#176.
bd176_events() {
  events \
    "$(ev 2026-10-08T15:33:54Z "$DEPENDABOT")" \
    "$(ev 2026-10-08T15:34:09Z "$AUTOMRG")" \
    "$(ev 2026-10-08T15:34:21Z "coderabbitai[bot]")" \
    "$(ev 2026-10-08T20:57:06Z "$AUTOMRG")" \
    "$(ev 2026-10-08T20:57:25Z "$AUTOMRG")" \
    "$(ev 2026-10-08T20:59:58Z "$AUTOMRG")" \
    "$(ev 2026-10-08T21:00:58Z "$AUTOMRG")" \
    "$(ev 2026-10-09T04:09:46Z "$AUTOMRG")" \
    "$(ev 2026-10-09T04:16:18Z "$AUTOMRG")" \
    "$(ev 2026-10-09T04:17:40Z "sonarqubecloud[bot]")"
}

@test "#2224: the #176 events on a Dependabot PR count 2, not exhausted" {
  local j; j=$(pr_budget_flag_mechanical "$(bd176_events)" "$DEPENDABOT")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "2" ]
  MAX_PR_AUTOMATION_CYCLES=10 run pr_budget_exhausted "$j"   # the cap in force that day
  [ "$status" -ne 0 ]
}

@test "#2224: the same ten events on a PR authored by anyone else count 10" {
  local j; j=$(pr_budget_flag_mechanical "$(bd176_events)" "don-petry")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "10" ]
  MAX_PR_AUTOMATION_CYCLES=10 run pr_budget_exhausted "$j"
  [ "$status" -eq 0 ]
}

@test "#2224: an agent looping on a Dependabot PR still exhausts the budget" {
  local j; j=$(pr_budget_flag_mechanical "$(mk_bot_events "$MAX_PR_AUTOMATION_CYCLES")" "$DEPENDABOT")
  run pr_budget_exhausted "$j"
  [ "$status" -eq 0 ]
}

@test "#2224: pipeline events after a human event count 0 and do not move the reset point" {
  local j
  j=$(pr_budget_flag_mechanical "$(events \
    "$(ev 2026-10-08T01:00:00Z "$BOT")" \
    "$(ev 2026-10-08T02:00:00Z "$HUMAN" MEMBER)" \
    "$(ev 2026-10-08T03:00:00Z "$AUTOMRG")" \
    "$(ev 2026-10-08T04:00:00Z "$AUTOMRG")")" "$DEPENDABOT")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "0" ]
  # The reset point is still the human event: a bot event after it counts, and
  # the bot event before it does not come back.
  j=$(jq --arg l "$BOT" '. + [{when:"2026-10-08T05:00:00Z", login:$l}]' <<<"$j")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "1" ]
}

@test "#2224: an empty or missing PR author exempts nothing (fail closed)" {
  run compute_pr_automation_cycles "$(pr_budget_flag_mechanical "$(bd176_events)" "")"
  [ "$output" = "10" ]
  run compute_pr_automation_cycles "$(pr_budget_flag_mechanical "$(bd176_events)")"
  [ "$output" = "10" ]
}

@test "#2224: PR_BUDGET_MECHANICAL_LOGINS is honoured, and empty disables the exemption" {
  local j
  j=$(PR_BUDGET_MECHANICAL_LOGINS="$DEPENDABOT" pr_budget_flag_mechanical "$(bd176_events)" "$DEPENDABOT")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "9" ]   # only Dependabot's own commit is exempt
  j=$(PR_BUDGET_MECHANICAL_LOGINS="" pr_budget_flag_mechanical "$(bd176_events)" "$DEPENDABOT")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "10" ]
}

@test "#2224: pr_budget_flag_mechanical keeps every event (the stall scans read .when)" {
  local j; j=$(pr_budget_flag_mechanical "$(bd176_events)" "$DEPENDABOT")
  [ "$(jq 'length' <<<"$j")" = "10" ]
  [ "$(jq '[.[] | select(.mechanical == true)] | length' <<<"$j")" = "8" ]
}

@test "#2224: pr_budget_flag_mechanical returns malformed input unchanged" {
  run pr_budget_flag_mechanical "not json" "$DEPENDABOT"
  [ "$status" -eq 0 ]
  [ "$output" = "not json" ]
}

# ---------------------------------------------------------------------------
# Agent comments posted under a human login (#2224). dev-lead, the personas and
# auto-rebase post as the owner account, so login alone reads them as a human
# and each one re-armed the budget. A comment or review whose body carries one
# of our automation markers is an agent event whatever its login: it counts,
# and it never resets.
# ---------------------------------------------------------------------------

OWNER="don-petry"

# mev <when> <login> — an event the gather step marked as carrying an agent marker.
mev() { jq -n --arg when "$1" --arg login "$2" '{when: $when, login: $login, agent_marked: true}'; }

@test "#2224: a marker-carrying comment under a human login does not reset the budget" {
  # #176: ten bot events, then dev-lead's hold notice posted as the owner.
  local j; j=$(jq --argjson m "$(mev 2026-10-09T04:35:08Z "$OWNER")" '. + [$m]' <<<"$(bd176_events)")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "11" ]   # the ten before it are still counted, and so is it
}

@test "#2224: a marker-carrying comment under a human login counts" {
  local j
  j=$(events \
    "$(mev 2026-10-09T01:00:00Z "$OWNER")" \
    "$(mev 2026-10-09T02:00:00Z "$OWNER")" \
    "$(ev  2026-10-09T03:00:00Z "$BOT")")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "3" ]
}

@test "#2224: an agent looping under a human login exhausts the budget with no bot login involved" {
  local out=() i=0 n=$((MAX_PR_AUTOMATION_CYCLES))
  while [ "$i" -lt "$n" ]; do
    out+=("$(mev "2026-10-09T$(printf '%02d:%02d' $((i / 60)) $((i % 60))):00Z" "$OWNER")")
    i=$((i + 1))
  done
  run pr_budget_exhausted "$(events "${out[@]}")"
  [ "$status" -eq 0 ]
  unset 'out[0]'
  run pr_budget_exhausted "$(events "${out[@]}")"
  [ "$status" -ne 0 ]
}

@test "#2224: an unmarked comment under the same login still resets the budget" {
  local j
  j=$(jq --arg l "$OWNER" '. + [{when:"2026-10-09T05:00:00Z", login:$l, association:"OWNER", write_access:true}]' <<<"$(bd176_events)")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "0" ]
}

@test "#2224: the reset point is the last UNMARKED human event" {
  local j
  j=$(events \
    "$(ev  2026-10-09T01:00:00Z "$BOT")" \
    "$(ev  2026-10-09T02:00:00Z "$OWNER" OWNER)" \
    "$(ev  2026-10-09T03:00:00Z "$BOT")" \
    "$(mev 2026-10-09T04:00:00Z "$OWNER")" \
    "$(ev  2026-10-09T05:00:00Z "$BOT")")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "3" ]   # everything after the 02:00 human event, marked or bot
}

@test "#2224: every automation marker family is recognised as an agent body" {
  local body
  for body in \
    "<!-- dev-lead-hold-notice label=needs-human-review -->
**dev-lead is holding this PR**" \
    "<!-- dev-lead-fix-reviews pr=1 sha=abc status=no-changes -->" \
    "<!-- dev-lead-dispatch-guard sha=abc -->" \
    "<!-- dev-lead:comment-disposition id=1 disposition=informational -->" \
    "<!-- dev-lead rate-limit-ack -->" \
    "<!-- persona:qa-lead -->
## QA Lead" \
    "<!-- pr-review-claim sha=abc -->" \
    "<!-- dependency-advisory -->" \
    "<!-- auto-rebase-conflict:10bb907a -->" \
    "<!-- auto-rebase-stuck -->" \
    "Replying inline.

<!-- dev-lead:addressed sha=abc -->" \
    "$PR_AUTOMATION_EXHAUSTION_MARKER
## Automated activity budget exhausted" \
    "$PR_CYCLE_CAP_ESCALATION_MARKER" \
    "${PR_RATE_LIMITED_MARKER_PREFIX}abc status=rate-limited reset=2000-01-01T00:00:00Z -->"; do
    run pr_budget_body_is_agent_marked "$body"
    [ "$status" -eq 0 ] || { echo "not recognised: $body"; return 1; }
  done
}

@test "#2224: a human's own body is not an agent body" {
  local body
  for body in \
    "@dev-lead - please fix this PR" \
    "LGTM" \
    "" \
    "<!-- maintainer:not-a-finding -->" \
    "<!-- maintainer-resolve id=1 -->" \
    "the marker is written <!-- dev-lead and never closed" \
    'dev-lead posts `<!-- dev-lead-hold-notice label=needs-human-review -->` when it holds a PR' \
    "<!-- some-other-tool note -->"; do
    run pr_budget_body_is_agent_marked "$body"
    [ "$status" -ne 0 ] || { echo "wrongly recognised: $body"; return 1; }
  done
}

@test "#2224: the budget's marker set covers the comment gate's agent markers (except the maintainer's own tool)" {
  # maintainer-comment-gate.sh owns the registered list. maintainer-resolve is
  # the reply a maintainer posts through maintainer-resolve-comment.sh — a human
  # act, so it must keep resetting the budget.
  # The budget regex is intentionally more restrictive to prevent false positives
  # when humans quote marker keywords: it requires proper delimiters (space, dash,
  # or colon) after keywords without built-in delimiters. Test with valid bodies.
  local gate fam suffix
  gate=$(grep -m1 "^readonly _MAINTAINER_GATE_AGENT_MARKERS=" \
    "$(dirname "$BATS_TEST_FILENAME")/../scripts/lib/maintainer-comment-gate.sh")
  [ -n "$gate" ]
  gate=${gate#*\(}; gate=${gate%%\)*}
  while IFS= read -r fam; do
    [ -n "$fam" ] || continue
    [ "$fam" = "maintainer-resolve" ] && continue
    # Keywords with built-in delimiters can use any suffix; others need space/dash/colon
    case "$fam" in
      persona:|auto-rebase-*:*) suffix="x y=z" ;;    # Has built-in delimiter
      auto-rebase-*) suffix="x y=z" ;;               # Dash is delimiter
      *) suffix=" x y=z" ;;                          # Needs space delimiter
    esac
    run pr_budget_body_is_agent_marked "<!-- ${fam}${suffix} -->"
    [ "$status" -eq 0 ] || { echo "gate marker not covered: $fam"; return 1; }
  done < <(tr '|' '\n' <<<"$gate")
}

# gh stub for the gather tests: serves fixtures from $FIXD, and the PR lookup's
# --jq output from $FIXD/author (no such file → the PR call fails). That output
# is `<author>|<head branch in base repo: true/false>`; a bare `<author>` leaves
# the same-repo test empty, which tags no commit. The write-permission lookup
# (#2967) prints $FIXD/perm/<login> ("fail" → the call fails), or `write` when
# there is no such file; each lookup's login is appended to $FIXD/perm_calls.
budget_gh_stub() {
  FIXD="$BATS_TEST_TMPDIR/fix"; mkdir -p "$FIXD/perm"; export FIXD
  echo '[]' > "$FIXD/comments.json"; echo '[]' > "$FIXD/commits.json"; echo '[]' > "$FIXD/reviews.json"
  : > "$FIXD/perm_calls"
  cat > "$BATS_TEST_TMPDIR/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"/collaborators/"*"/permission"*)
    login="${2#*/collaborators/}"; login="${login%/permission}"
    printf '%s\n' "$login" >> "$FIXD/perm_calls"
    if [ -f "$FIXD/perm/$login" ]; then
      [ "$(cat "$FIXD/perm/$login")" = fail ] && exit 1
      cat "$FIXD/perm/$login"
    else
      printf 'write'
    fi ;;
  *"/issues/"*"/comments"*) cat "$FIXD/comments.json" ;;
  *"/pulls/"*"/commits"*)   cat "$FIXD/commits.json" ;;
  *"/pulls/"*"/reviews"*)   cat "$FIXD/reviews.json" ;;
  *"/pulls/"*)              [ -f "$FIXD/author" ] && cat "$FIXD/author" || exit 1 ;;
  *) printf '[]' ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/gh"
  PATH="$BATS_TEST_TMPDIR:$PATH"
}

# The #176 history in GitHub API shape, as it stood when pr-review escalated.
bd176_fixture() {
  cat > "$FIXD/commits.json" <<'JSON'
[{"commit":{"author":{"date":"2026-10-08T15:33:54Z","name":"dependabot[bot]"}},"author":{"login":"dependabot[bot]"}},
 {"commit":{"author":{"date":"2026-10-08T20:57:06Z"}},"author":{"login":"combsmith-dependabot-automrg[bot]"}},
 {"commit":{"author":{"date":"2026-10-08T20:59:58Z"}},"author":{"login":"combsmith-dependabot-automrg[bot]"}},
 {"commit":{"author":{"date":"2026-10-09T04:09:46Z"}},"author":{"login":"combsmith-dependabot-automrg[bot]"}}]
JSON
  cat > "$FIXD/reviews.json" <<'JSON'
[{"submitted_at":"2026-10-08T15:34:09Z","user":{"login":"combsmith-dependabot-automrg[bot]"},"author_association":"NONE","body":""},
 {"submitted_at":"2026-10-08T20:57:25Z","user":{"login":"combsmith-dependabot-automrg[bot]"},"author_association":"NONE","body":""},
 {"submitted_at":"2026-10-08T21:00:58Z","user":{"login":"combsmith-dependabot-automrg[bot]"},"author_association":"NONE","body":""},
 {"submitted_at":"2026-10-09T04:16:18Z","user":{"login":"combsmith-dependabot-automrg[bot]"},"author_association":"NONE","body":""}]
JSON
  cat > "$FIXD/comments.json" <<'JSON'
[{"created_at":"2026-10-08T15:34:21Z","user":{"login":"coderabbitai[bot]"},"author_association":"NONE","body":"<!-- This is an auto-generated comment: summarize by coderabbit.ai -->"},
 {"created_at":"2026-10-09T04:17:40Z","user":{"login":"sonarqubecloud[bot]"},"author_association":"NONE","body":"## Quality Gate Passed"}]
JSON
}

@test "#2224 gather: the #176 history on a Dependabot PR is not exhausted, and says why" {
  budget_gh_stub; bd176_fixture
  printf 'dependabot[bot]' > "$FIXD/author"
  local j; j=$(gather_pr_automation_events 176 combsmith/demo 2>"$BATS_TEST_TMPDIR/err")
  [ "$(jq 'length' <<<"$j")" = "10" ]
  [ "$(compute_pr_automation_cycles "$j")" = "2" ]
  grep -q "8 Dependabot-pipeline event(s)" "$BATS_TEST_TMPDIR/err"
  MAX_PR_AUTOMATION_CYCLES=10 run enforce_pr_budget 176 combsmith/demo
  [ "$status" -ne 0 ]
}

@test "#2224 gather: the same history on a PR by another author is exhausted" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry' > "$FIXD/author"
  local j; j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "10" ]
}

@test "#2224 gather: an unreadable PR author exempts nothing and is not an API failure" {
  budget_gh_stub; bd176_fixture   # no author file → the author call exits 1
  local j rc=0
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ]
  [ "$(compute_pr_automation_cycles "$j")" = "10" ]
}

@test "#2224 gather: dev-lead's hold notice and its own escalation comment do not re-arm the budget" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry' > "$FIXD/author"
  local tmp; tmp=$(mktemp)
  jq '. + [
    {created_at:"2026-10-09T04:34:02Z", user:{login:"don-petry"}, author_association:"OWNER", body:"<!-- pr-automation-budget exhausted -->\n## Automated activity budget exhausted"},
    {created_at:"2026-10-09T04:35:08Z", user:{login:"don-petry"}, author_association:"OWNER", body:"<!-- dev-lead-hold-notice label=needs-human-review -->\n\n**dev-lead is holding this PR**"}
  ]' "$FIXD/comments.json" > "$tmp" && mv "$tmp" "$FIXD/comments.json"
  local j; j=$(gather_pr_automation_events 176 combsmith/demo 2>"$BATS_TEST_TMPDIR/err")
  [ "$(compute_pr_automation_cycles "$j")" = "12" ]
  grep -q "2 marker-carrying agent event(s)" "$BATS_TEST_TMPDIR/err"
}

@test "#2224 gather: a marker-carrying review body under a human login does not reset; a plain human comment does" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry' > "$FIXD/author"
  local tmp; tmp=$(mktemp)
  jq '. + [{submitted_at:"2026-10-09T05:00:00Z", user:{login:"don-petry"}, author_association:"OWNER", body:"<!-- persona:qa-lead -->\n## QA Lead"}]' \
    "$FIXD/reviews.json" > "$tmp" && mv "$tmp" "$FIXD/reviews.json"
  local j; j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "11" ]
  jq '. + [{created_at:"2026-10-09T06:00:00Z", user:{login:"don-petry"}, author_association:"OWNER", body:"Looked at this, carry on."}]' \
    "$FIXD/comments.json" > "$tmp" && mv "$tmp" "$FIXD/comments.json"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "0" ]
}

@test "#2224 gather: KNOWN LIMIT — a review-thread reply under a human login still resets the budget" {
  # A reply in a review thread reaches /pulls/{pr}/reviews as a COMMENTED review
  # with an empty body. Its text, and any marker in it, is on /pulls/{pr}/comments,
  # which is not read. So the reply's review is collected, carries no marker, and
  # reads as a human interaction. This test pins what the docs say; it is not the
  # behaviour anyone wants.
  budget_gh_stub; bd176_fixture
  printf 'don-petry' > "$FIXD/author"
  local tmp; tmp=$(mktemp)
  jq '. + [{submitted_at:"2026-10-09T05:00:00Z", state:"COMMENTED", user:{login:"don-petry"}, author_association:"OWNER", body:""}]' \
    "$FIXD/reviews.json" > "$tmp" && mv "$tmp" "$FIXD/reviews.json"
  local j; j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(jq 'length' <<<"$j")" = "11" ]                  # the reply's review is in the list
  [ "$(compute_pr_automation_cycles "$j")" = "0" ]     # and it reset the count
}

@test "#2224 gather: event bodies are not carried in the result" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry' > "$FIXD/author"
  local j; j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(jq '[.[] | select(has("body"))] | length' <<<"$j")" = "0" ]
}

# ---------------------------------------------------------------------------
# Event association (#2785, part 1 of #2591). Each gathered event carries
# `association`: the REST author_association for comments and reviews; for a
# commit, COLLABORATOR only when the PR's head branch is in the base repository
# (a push there needs write access), and none otherwise. A commit's login comes
# from its e-mail address and proves nothing on a fork. Counting reads it from
# #2786 on (the section below).
# ---------------------------------------------------------------------------

# A human-login commit after the #176 history.
human_commit_fixture() {
  local tmp; tmp=$(mktemp)
  jq '. + [{commit:{author:{date:"2026-10-09T06:00:00Z", name:"Don"}}, author:{login:"don-petry"}}]' \
    "$FIXD/commits.json" > "$tmp" && mv "$tmp" "$FIXD/commits.json"
}

@test "#2785 gather: comment and review author_association is carried as association, per event" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry|true' > "$FIXD/author"
  local tmp; tmp=$(mktemp)
  jq '. + [{created_at:"2026-10-09T05:20:00Z", user:{login:"drive-by-user"}, author_association:"NONE", body:"when will this merge?"},
           {created_at:"2026-10-09T05:30:00Z", user:{login:"don-petry"}, author_association:"OWNER", body:"soon"}]' \
    "$FIXD/comments.json" > "$tmp" && mv "$tmp" "$FIXD/comments.json"
  jq '. + [{submitted_at:"2026-10-09T05:10:00Z", state:"APPROVED", user:{login:"drive-by-user"}, author_association:"CONTRIBUTOR", body:""},
           {submitted_at:"2026-10-09T05:40:00Z", state:"APPROVED", user:{login:"alice"}, author_association:"MEMBER", body:""}]' \
    "$FIXD/reviews.json" > "$tmp" && mv "$tmp" "$FIXD/reviews.json"
  local j; j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(jq -r '.[] | select(.when == "2026-10-09T05:20:00Z") | .association' <<<"$j")" = "NONE" ]
  [ "$(jq -r '.[] | select(.when == "2026-10-09T05:30:00Z") | .association' <<<"$j")" = "OWNER" ]
  [ "$(jq -r '.[] | select(.when == "2026-10-09T05:10:00Z") | .association' <<<"$j")" = "CONTRIBUTOR" ]
  [ "$(jq -r '.[] | select(.when == "2026-10-09T05:40:00Z") | .association' <<<"$j")" = "MEMBER" ]
  # The bot fixtures' own association is passed through too.
  [ "$(jq -r '.[] | select(.when == "2026-10-08T15:34:21Z") | .association' <<<"$j")" = "NONE" ]
}

@test "#2785 gather: a commit on a same-repo PR carries association COLLABORATOR" {
  budget_gh_stub; bd176_fixture; human_commit_fixture
  printf 'don-petry|true' > "$FIXD/author"
  local j; j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(jq -r '.[] | select(.when == "2026-10-09T06:00:00Z") | .association' <<<"$j")" = "COLLABORATOR" ]
  # Every commit, bot or not: a push to the base repository needs write access.
  [ "$(jq '[.[] | select(.when == "2026-10-08T15:33:54Z" or .when == "2026-10-09T04:09:46Z") | .association] | unique' -c <<<"$j")" = '["COLLABORATOR"]' ]
}

@test "#2785 gather: a commit on a fork PR carries no association" {
  budget_gh_stub; bd176_fixture; human_commit_fixture
  printf 'don-petry|false' > "$FIXD/author"
  local j; j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(jq '.[] | select(.when == "2026-10-09T06:00:00Z") | has("association")' <<<"$j")" = "false" ]
  [ "$(jq '[.[] | select(.when == "2026-10-08T15:33:54Z") | .association]' -c <<<"$j")" = '[null]' ]
}

@test "#2785 gather: a commit carries no association when the PR lookup fails, and that is not an error" {
  budget_gh_stub; bd176_fixture; human_commit_fixture   # no author file → the PR call exits 1
  local j rc=0
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ]
  [ "$(jq '.[] | select(.when == "2026-10-09T06:00:00Z") | has("association")' <<<"$j")" = "false" ]
  # Comments and reviews keep theirs: they come from their own calls.
  [ "$(jq -r '.[] | select(.when == "2026-10-08T15:34:21Z") | .association' <<<"$j")" = "NONE" ]
}

@test "#2785 gather: the one PR lookup still reads the author for the Dependabot exemption" {
  budget_gh_stub; bd176_fixture
  printf 'dependabot[bot]|true' > "$FIXD/author"
  local j; j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "2" ]
  [ "$(jq '[.[] | select(.mechanical == true)] | length' <<<"$j")" = "8" ]
}

@test "#2786 gather: a same-repo human commit resets; the same commit on a fork PR does not" {
  budget_gh_stub; bd176_fixture; human_commit_fixture
  local j
  printf 'don-petry|true' > "$FIXD/author"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "0" ]
  printf 'don-petry|false' > "$FIXD/author"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "10" ]
  # Nor does it when the PR lookup fails: the head branch's repository is unknown.
  rm "$FIXD/author"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "10" ]
}

# ---------------------------------------------------------------------------
# Who may reset (#2786, part 2 of #2591). On a public PR any account can comment
# or review. Only a non-bot, unmarked event whose association is OWNER, MEMBER
# or COLLABORATOR (case-insensitive, per event) resets the count. Any other
# non-bot, unmarked event neither counts nor resets. Bots and agent-marked
# events count as before, whatever their association.
# ---------------------------------------------------------------------------

OUTSIDER="drive-by-user"

@test "#2786: an outside (NONE) approval does not reset the count, and does not count" {
  local j
  j=$(events \
    "$(ev 2026-11-01T01:00:00Z "$BOT")" \
    "$(ev 2026-11-01T02:00:00Z "$BOT")" \
    "$(jq -n '{when:"2026-11-01T03:00:00Z", login:"drive-by-user", association:"NONE", state:"APPROVED"}')" \
    "$(ev 2026-11-01T04:00:00Z "$BOT")")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "3" ]
}

@test "#2786: an outside comment does not reset the count" {
  local j
  j=$(events \
    "$(ev 2026-11-01T01:00:00Z "$BOT")" \
    "$(ev 2026-11-01T02:00:00Z "$OUTSIDER" NONE)" \
    "$(ev 2026-11-01T03:00:00Z "$OUTSIDER" CONTRIBUTOR)" \
    "$(ev 2026-11-01T04:00:00Z "$OUTSIDER" FIRST_TIME_CONTRIBUTOR)")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "1" ]
}

@test "#2786: an outsider cannot keep an exhausted PR below the cap" {
  local j
  j=$(mk_bot_events "$MAX_PR_AUTOMATION_CYCLES" \
    | jq '. + [{when:"2026-06-25T00:00:00Z", login:"drive-by-user", association:"NONE"}]')
  run pr_budget_exhausted "$j"
  [ "$status" -eq 0 ]
}

@test "#2786: a missing, null or unrecognised association does not reset" {
  local a j
  for a in missing null '""' '"MANNEQUIN"' '"FIRST_TIMER"' '"owner "' '"OWNERS"' '7' '["OWNER"]' '{"x":"OWNER"}'; do
    # write_access is true on every event, so only the association can refuse the reset.
    if [ "$a" = missing ]; then
      j=$(events "$(ev 2026-11-01T01:00:00Z "$BOT")" \
        "$(jq -n '{when:"2026-11-01T02:00:00Z", login:"alice", write_access:true}')")
    else
      j=$(events "$(ev 2026-11-01T01:00:00Z "$BOT")" \
        "$(jq -n --argjson a "$a" '{when:"2026-11-01T02:00:00Z", login:"alice", association:$a, write_access:true}')")
    fi
    run compute_pr_automation_cycles "$j"
    [ "$output" = "1" ] || { echo "reset by association $a"; return 1; }
  done
  # Control: the same event with a recognised association does reset.
  j=$(events "$(ev 2026-11-01T01:00:00Z "$BOT")" \
    "$(jq -n '{when:"2026-11-01T02:00:00Z", login:"alice", association:"OWNER", write_access:true}')")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "0" ]
}

@test "#2786: OWNER, MEMBER and COLLABORATOR reset, in any letter case" {
  local a j
  for a in OWNER MEMBER COLLABORATOR owner member Collaborator; do
    j=$(events "$(ev 2026-11-01T01:00:00Z "$BOT")" "$(ev 2026-11-01T02:00:00Z "$HUMAN" "$a")")
    run compute_pr_automation_cycles "$j"
    [ "$output" = "0" ] || { echo "no reset for $a"; return 1; }
  done
}

@test "#2786: a maintainer (OWNER) comment after outside activity resets the count" {
  local j
  j=$(events \
    "$(ev 2026-11-01T01:00:00Z "$BOT")" \
    "$(ev 2026-11-01T02:00:00Z "$OUTSIDER" NONE)" \
    "$(ev 2026-11-01T03:00:00Z "$BOT")" \
    "$(ev 2026-11-01T04:00:00Z "$OWNER" OWNER)" \
    "$(ev 2026-11-01T05:00:00Z "$BOT")" \
    "$(ev 2026-11-01T06:00:00Z "$OUTSIDER" NONE)")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "1" ]   # only the 05:00 bot event; the later outsider event does not move the reset point
}

@test "#2786: a bot or agent-marked event never resets, whatever its association" {
  local j
  j=$(events \
    "$(ev 2026-11-01T01:00:00Z "$BOT")" \
    "$(ev 2026-11-01T02:00:00Z "$BOT" MEMBER)" \
    "$(ev 2026-11-01T03:00:00Z "$APP" OWNER)" \
    "$(jq -n '{when:"2026-11-01T04:00:00Z", login:"don-petry", association:"OWNER", agent_marked:true}')")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "4" ]
  # …and a bot with an outside association still counts.
  j=$(events "$(ev 2026-11-01T01:00:00Z "coderabbitai[bot]" NONE)")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "1" ]
}

# The combsmith/.github#1116 shape (#2591): an agent storm, three APPROVED
# reviews and one comment from an account with author_association NONE, then a
# maintainer's comment. Through the real gather step.
gh1116_fixture() {
  local tmp; tmp=$(mktemp)
  jq '. + [{submitted_at:"2026-10-09T05:00:00Z", state:"APPROVED", user:{login:"drive-by-user"}, author_association:"NONE", body:""},
           {submitted_at:"2026-10-09T06:00:00Z", state:"APPROVED", user:{login:"drive-by-user"}, author_association:"NONE", body:"lgtm"},
           {submitted_at:"2026-10-09T07:00:00Z", state:"APPROVED", user:{login:"drive-by-user"}, author_association:"NONE", body:""}]' \
    "$FIXD/reviews.json" > "$tmp" && mv "$tmp" "$FIXD/reviews.json"
  jq '. + [{created_at:"2026-10-09T07:00:00Z", user:{login:"drive-by-user"}, author_association:"NONE", body:"any update?"}]' \
    "$FIXD/comments.json" > "$tmp" && mv "$tmp" "$FIXD/comments.json"
}

@test "#2786 gather: the #1116 shape — outside approvals and comment do not reset, a maintainer comment does" {
  budget_gh_stub; bd176_fixture; gh1116_fixture
  printf 'don-petry|true' > "$FIXD/author"
  local j; j=$(gather_pr_automation_events 1116 combsmith/demo 2>"$BATS_TEST_TMPDIR/err")
  [ "$(compute_pr_automation_cycles "$j")" = "10" ]   # the outside events neither reset nor count
  grep -qF "PR #1116 in combsmith/demo: 4 event(s) by an account that is not an owner, member or collaborator" "$BATS_TEST_TMPDIR/err"
  MAX_PR_AUTOMATION_CYCLES=10 run enforce_pr_budget 1116 combsmith/demo
  [ "$status" -eq 0 ]   # exhausted: the outside approvals did not rescue it
  local tmp; tmp=$(mktemp)
  jq '. + [{created_at:"2026-10-09T08:00:00Z", user:{login:"don-petry"}, author_association:"MEMBER", body:"Looked at this, carry on."}]' \
    "$FIXD/comments.json" > "$tmp" && mv "$tmp" "$FIXD/comments.json"
  j=$(gather_pr_automation_events 1116 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "0" ]
}

@test "#2786 gather: a maintainer's unmarked review resets; the same review by an outsider does not" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry|true' > "$FIXD/author"
  local tmp j; tmp=$(mktemp)
  jq '. + [{submitted_at:"2026-10-09T05:00:00Z", state:"APPROVED", user:{login:"drive-by-user"}, author_association:"NONE", body:""}]' \
    "$FIXD/reviews.json" > "$tmp" && mv "$tmp" "$FIXD/reviews.json"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "10" ]
  jq '. + [{submitted_at:"2026-10-09T06:00:00Z", state:"APPROVED", user:{login:"alice"}, author_association:"COLLABORATOR", body:""}]' \
    "$FIXD/reviews.json" > "$tmp" && mv "$tmp" "$FIXD/reviews.json"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "0" ]
}

@test "#2786 gather: the outside-activity line is silent when every human event may reset" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry|true' > "$FIXD/author"
  local tmp; tmp=$(mktemp)
  jq '. + [{created_at:"2026-10-09T05:00:00Z", user:{login:"don-petry"}, author_association:"OWNER", body:"ok"}]' \
    "$FIXD/comments.json" > "$tmp" && mv "$tmp" "$FIXD/comments.json"
  local j; j=$(gather_pr_automation_events 176 combsmith/demo 2>"$BATS_TEST_TMPDIR/err")
  [ "$(jq 'length' <<<"$j")" = "11" ]                   # the gather really ran
  [ "$(compute_pr_automation_cycles "$j")" = "0" ]      # and the OWNER comment reset
  run ! grep -q "not an owner, member or collaborator" "$BATS_TEST_TMPDIR/err"
}


# ---------------------------------------------------------------------------
# Write access, future-dated events, stamped commits, unreadable events (#2967).
# A reset needs, besides an OWNER/MEMBER/COLLABORATOR association, a login the
# gather step found to have write, maintain or admin permission on the
# repository (`write_access: true`; GitHub reports COLLABORATOR for read and
# triage collaborators and MEMBER for any org member). An event dated after the
# gather is capped at the gather's time and flagged `future_dated`: it counts
# but never resets. A commit with a Dev-Lead-Stamp trailer is dev-lead's own and
# is agent_marked. When the events cannot be read, enforce_pr_budget stops.
# ---------------------------------------------------------------------------

@test "#2967: an association without verified write access does not reset" {
  local w j
  for w in false null '"true"' 1 '{}'; do
    j=$(events "$(ev 2026-11-01T01:00:00Z "$BOT")" "$(evw 2026-11-01T02:00:00Z "$HUMAN" OWNER "$w")")
    run compute_pr_automation_cycles "$j"
    [ "$output" = "1" ] || { echo "reset with write_access $w"; return 1; }
  done
  # Absent altogether: no reset either.
  j=$(events "$(ev 2026-11-01T01:00:00Z "$BOT")" \
    "$(jq -n '{when:"2026-11-01T02:00:00Z", login:"alice", association:"MEMBER"}')")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "1" ]
}

@test "#2967: write access without a maintainer association does not reset" {
  local j
  j=$(events "$(ev 2026-11-01T01:00:00Z "$BOT")" "$(evw 2026-11-01T02:00:00Z "$HUMAN" CONTRIBUTOR true)")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "1" ]
}

@test "#2967: a future_dated event never resets, and still counts when automated" {
  local j
  j=$(events "$(ev 2026-11-01T01:00:00Z "$BOT")" \
    "$(jq -n '{when:"2026-11-01T02:00:00Z", login:"alice", association:"MEMBER", write_access:true, future_dated:true}')" \
    "$(jq -n '{when:"2026-11-01T03:00:00Z", login:"donpetry-bot", future_dated:true}')")
  run compute_pr_automation_cycles "$j"
  [ "$output" = "2" ]
}

@test "#2967 gather: a read or triage collaborator does not reset; write, maintain and admin do" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry|true' > "$FIXD/author"
  local tmp j p; tmp=$(mktemp)
  jq '. + [{created_at:"2026-10-09T05:00:00Z", user:{login:"alice"}, author_association:"COLLABORATOR", body:"looks fine"}]' \
    "$FIXD/comments.json" > "$tmp" && mv "$tmp" "$FIXD/comments.json"
  # The legacy `permission` field reads `read` for triage, `write` for maintain.
  for p in read none ''; do
    printf '%s' "$p" > "$FIXD/perm/alice"
    j=$(gather_pr_automation_events 176 combsmith/demo 2>"$BATS_TEST_TMPDIR/err")
    [ "$(compute_pr_automation_cycles "$j")" = "10" ] || { echo "reset with permission '$p'"; return 1; }
    grep -qF "alice has no write access" "$BATS_TEST_TMPDIR/err"
  done
  for p in write admin; do
    printf '%s' "$p" > "$FIXD/perm/alice"
    j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
    [ "$(compute_pr_automation_cycles "$j")" = "0" ] || { echo "no reset with permission '$p'"; return 1; }
  done
}

@test "#2967 gather: a failed permission lookup does not reset, says so, and is not an API failure" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry|true' > "$FIXD/author"
  local tmp j rc=0; tmp=$(mktemp)
  jq '. + [{created_at:"2026-10-09T05:00:00Z", user:{login:"don-petry"}, author_association:"OWNER", body:"carry on"}]' \
    "$FIXD/comments.json" > "$tmp" && mv "$tmp" "$FIXD/comments.json"
  echo fail > "$FIXD/perm/don-petry"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>"$BATS_TEST_TMPDIR/err") || rc=$?
  [ "$rc" -eq 0 ]
  [ "$(compute_pr_automation_cycles "$j")" = "10" ]
  grep -qF "write-permission lookup for don-petry failed" "$BATS_TEST_TMPDIR/err"
}

@test "#2967 gather: a same-repo commit needs its login's write access to reset" {
  budget_gh_stub; bd176_fixture; human_commit_fixture
  printf 'don-petry|true' > "$FIXD/author"
  printf 'read' > "$FIXD/perm/don-petry"
  local j; j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "10" ]
  printf 'admin' > "$FIXD/perm/don-petry"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "0" ]
}

@test "#2967 gather: lookups go latest first and stop at the first login with write access" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry|true' > "$FIXD/author"
  local tmp j; tmp=$(mktemp)
  jq '. + [{created_at:"2026-10-09T05:00:00Z", user:{login:"carol"}, author_association:"MEMBER", body:"a"},
           {created_at:"2026-10-09T06:00:00Z", user:{login:"bob"}, author_association:"MEMBER", body:"b"},
           {created_at:"2026-10-09T07:00:00Z", user:{login:"alice"}, author_association:"COLLABORATOR", body:"c"},
           {created_at:"2026-10-09T08:00:00Z", user:{login:"drive-by-user"}, author_association:"NONE", body:"d"}]' \
    "$FIXD/comments.json" > "$tmp" && mv "$tmp" "$FIXD/comments.json"
  jq '. + [{commit:{author:{date:"2026-10-09T06:30:00Z"}}, author:{login:"donpetry-bot"}}]' \
    "$FIXD/commits.json" > "$tmp" && mv "$tmp" "$FIXD/commits.json"
  printf 'read' > "$FIXD/perm/alice"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  # alice (07:00) has read only, so bob's 06:00 comment is the reset point: the
  # 06:30 bot commit counts. carol is never looked up, nor is the outsider.
  [ "$(compute_pr_automation_cycles "$j")" = "1" ]
  [ "$(paste -sd' ' "$FIXD/perm_calls")" = "alice bob" ]
}

@test "#2967 gather: at most five permission lookups per gather (fail closed beyond)" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry|true' > "$FIXD/author"
  local tmp j i; tmp=$(mktemp)
  jq '. + [{created_at:"2026-10-09T05:00:00Z", user:{login:"don-petry"}, author_association:"OWNER", body:"ok"}]' \
    "$FIXD/comments.json" > "$tmp" && mv "$tmp" "$FIXD/comments.json"
  for i in 1 2 3 4 5 6; do
    jq --arg l "reader$i" --arg w "$(printf '2026-10-09T%02d:00:00Z' $((5 + i)))" \
      '. + [{created_at:$w, user:{login:$l}, author_association:"COLLABORATOR", body:"x"}]' \
      "$FIXD/comments.json" > "$tmp" && mv "$tmp" "$FIXD/comments.json"
    printf 'read' > "$FIXD/perm/reader$i"
  done
  j=$(gather_pr_automation_events 176 combsmith/demo 2>"$BATS_TEST_TMPDIR/err")
  [ "$(wc -l < "$FIXD/perm_calls" | tr -d ' ')" = "5" ]
  run ! grep -qx "don-petry" "$FIXD/perm_calls"
  [ "$(compute_pr_automation_cycles "$j")" = "10" ]
  grep -qF "write-permission lookup limit (5) reached" "$BATS_TEST_TMPDIR/err"
}

@test "#2967 gather: a login that is not a valid GitHub login is never looked up and never resets" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry|true' > "$FIXD/author"
  local tmp j; tmp=$(mktemp)
  # A commit whose e-mail maps to no account has no login: the author's free-text
  # name is not used (540d7c2c), so it is unattributed, counts as a machine
  # event (10 + 2) and never resets or reaches the API.
  jq '. + [{commit:{author:{date:"2026-10-09T06:00:00Z", name:"../../../orgs/x"}}, author:null},
           {commit:{author:{date:"2026-10-09T06:10:00Z", name:"Don Petry"}}, author:null}]' \
    "$FIXD/commits.json" > "$tmp" && mv "$tmp" "$FIXD/commits.json"
  # Also test a comment with an invalid GitHub login format (underscores not allowed).
  # This exercises the GitHub login validation at _pr_budget_verify_write line 562.
  jq '. + [{created_at:"2026-10-09T06:15:00Z",user:{login:"invalid___login"},author_association:"OWNER",body:""}]' \
    "$FIXD/comments.json" > "$tmp" && mv "$tmp" "$FIXD/comments.json"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "12" ]
  [ ! -s "$FIXD/perm_calls" ]
}

@test "#2967 gather: an outsider-only history makes no permission lookup" {
  budget_gh_stub; bd176_fixture; gh1116_fixture
  printf 'don-petry|true' > "$FIXD/author"
  local j; j=$(gather_pr_automation_events 1116 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "10" ]
  [ ! -s "$FIXD/perm_calls" ]
}

@test "#2967 gather: a future-dated maintainer commit is capped at now and does not reset" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry|true' > "$FIXD/author"
  local tmp j before; tmp=$(mktemp)
  jq '. + [{commit:{author:{date:"2999-01-01T00:00:00Z", name:"Don"}}, author:{login:"don-petry"}}]' \
    "$FIXD/commits.json" > "$tmp" && mv "$tmp" "$FIXD/commits.json"
  before=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  j=$(gather_pr_automation_events 176 combsmith/demo 2>"$BATS_TEST_TMPDIR/err")
  [ "$(compute_pr_automation_cycles "$j")" = "10" ]
  local w; w=$(jq -r '.[] | select(.future_dated == true) | .when' <<<"$j")
  # One check per line: in an && list only the last part can fail the test.
  [ -n "$w" ]
  [[ ! "$w" < "$before" ]]
  [[ "$w" < "2999" ]]
  grep -qF "1 event(s) dated after this gather" "$BATS_TEST_TMPDIR/err"
  # The same commit dated in the past resets as before.
  jq 'map(if .commit.author.date == "2999-01-01T00:00:00Z" then .commit.author.date = "2026-10-09T06:00:00Z" else . end)' \
    "$FIXD/commits.json" > "$tmp" && mv "$tmp" "$FIXD/commits.json"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "0" ]
}

@test "#2967 gather: a future-dated bot commit still counts" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry|true' > "$FIXD/author"
  local tmp j; tmp=$(mktemp)
  jq '. + [{created_at:"2026-10-09T05:00:00Z", user:{login:"don-petry"}, author_association:"OWNER", body:"ok"}]' \
    "$FIXD/comments.json" > "$tmp" && mv "$tmp" "$FIXD/comments.json"
  jq '. + [{commit:{author:{date:"2999-01-01T00:00:00Z"}}, author:{login:"donpetry-bot"}}]' \
    "$FIXD/commits.json" > "$tmp" && mv "$tmp" "$FIXD/commits.json"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "1" ]
}

@test "#2967 gather: an unparseable commit date is treated as future-dated" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry|true' > "$FIXD/author"
  local tmp j; tmp=$(mktemp)
  jq '. + [{commit:{author:{date:"next tuesday", name:"Don"}}, author:{login:"don-petry"}}]' \
    "$FIXD/commits.json" > "$tmp" && mv "$tmp" "$FIXD/commits.json"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "10" ]
  [ "$(jq '[.[] | select(.future_dated == true)] | length' <<<"$j")" = "1" ]
}

@test "#2967 gather: a Dev-Lead-Stamp commit under the owner login counts and does not reset" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry|true' > "$FIXD/author"
  local tmp j; tmp=$(mktemp)
  jq '. + [{commit:{author:{date:"2026-10-09T06:00:00Z", name:"Don Petry"}, message:"fix: address review\n\nDev-Lead-Stamp: 0123abcd"}, author:{login:"don-petry"}}]' \
    "$FIXD/commits.json" > "$tmp" && mv "$tmp" "$FIXD/commits.json"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "11" ]
  # The trailer must start a line: a message that only mentions it is unmarked.
  jq 'map(if .commit.message then .commit.message = "docs: explain the Dev-Lead-Stamp: trailer" else . end)' \
    "$FIXD/commits.json" > "$tmp" && mv "$tmp" "$FIXD/commits.json"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(compute_pr_automation_cycles "$j")" = "0" ]
  [ "$(jq '[.[] | select(has("message"))] | length' <<<"$j")" = "0" ]
}

@test "#2967 gather: a Dev-Lead-Stamp line on a fork's commit does not charge the budget" {
  budget_gh_stub; bd176_fixture
  printf 'don-petry|false' > "$FIXD/author"
  local tmp j; tmp=$(mktemp)
  jq '. + [{commit:{author:{date:"2026-10-09T06:00:00Z", name:"x"}, message:"fix\n\nDev-Lead-Stamp: 0123abcd"}, author:{login:"outsider"}}]' \
    "$FIXD/commits.json" > "$tmp" && mv "$tmp" "$FIXD/commits.json"
  j=$(gather_pr_automation_events 176 combsmith/demo 2>/dev/null)
  [ "$(jq '[.[] | select(.agent_marked == true and .login == "outsider")] | length' <<<"$j")" = "0" ]
}

@test "#2967: enforce_pr_budget stops, without escalating, when the events cannot be read" {
  gather_pr_automation_events() { return 1; }
  pr_automation_escalate() { echo ESCALATED; }
  run enforce_pr_budget 860 combsmith/demo
  [ "$status" -eq 0 ]
  [[ "$output" != *ESCALATED* ]]
  [[ "$output" == *"budget events unavailable"* ]]
  enforce_pr_budget 860 combsmith/demo >/dev/null || true
  [ "$PR_AUTOMATION_BUDGET_UNREADABLE" = true ]
  [ "$PR_AUTOMATION_NEWLY_ESCALATED" = false ]
}

@test "#2967: enforce_pr_budget clears the unreadable flag when the events are read" {
  gather_pr_automation_events() { echo '[]'; }
  PR_AUTOMATION_BUDGET_UNREADABLE=true
  enforce_pr_budget 860 combsmith/demo || true
  [ "$PR_AUTOMATION_BUDGET_UNREADABLE" = false ]
}

@test "#2967: removing the label alone leaves an exhausted PR exhausted" {
  # Label events are not gathered: with no hold label left, the budget alone
  # still suppresses until a maintainer comments, reviews or pushes.
  local j
  j=$(mk_bot_events "$MAX_PR_AUTOMATION_CYCLES")
  run pr_resume_suppressed 860 combsmith/demo '[]' "$j"
  [ "$status" -eq 0 ]
  j=$(jq '. + [{when:"2026-06-25T00:00:00Z", login:"alice", association:"MEMBER", write_access:true}]' <<<"$j")
  run pr_resume_suppressed 860 combsmith/demo '[]' "$j"
  [ "$status" -eq 1 ]
}

@test "#2967: the escalation comment names who may reset and that the label alone does not" {
  apply_hold_label() { return 0; }
  disable_auto_merge_for_hold() { return 0; }
  pr_automation_already_escalated() { return 1; }
  gh() { printf '%s\n' "$@" > "$BATS_TEST_TMPDIR/comment"; }
  pr_automation_escalate 860 combsmith/demo
  grep -qF "write access to this repository" "$BATS_TEST_TMPDIR/comment"
  grep -qF "Removing \`needs-human-review\` alone does not reset the budget" "$BATS_TEST_TMPDIR/comment"
  grep -qF "activity from any other account does not" "$BATS_TEST_TMPDIR/comment"
}
