#!/usr/bin/env bats
# Tests for the promotion step of model onboarding (#2128, epic #2113):
#   scripts/lib/model-promote.sh  the decision, the chain edit and the ring watch (pure)
#   scripts/lib/model-queue.sh    which queued record starts (pure)
#   scripts/model-promote.sh      the I/O around them, with `gh` and `curl` stubbed
#   .github/workflows/model-detection.yml  the job that runs it
#
# Run with: bats tests/test_model_promote.bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  SCRIPT="$ROOT/scripts/model-promote.sh"
  T="$BATS_TEST_TMPDIR"; export T
  # Frozen: a promotion changes the real file, and must not break this suite.
  export AI_ENGINES_CONFIG="$ROOT/tests/dev-lead/fixtures/ai-engines.json"
  # shellcheck source=scripts/lib/model-promote.sh
  source "$ROOT/scripts/lib/model-promote.sh"
  # shellcheck source=scripts/lib/model-queue.sh
  source "$ROOT/scripts/lib/model-queue.sh"
  yq -o=json . "$ROOT/config/model-rollout-policy.yml" > "$T/policy.json" 2>/dev/null \
    || yq . "$ROOT/config/model-rollout-policy.yml" > "$T/policy.json"
}

# ── The decision (AC 1) ──────────────────────────────────────────────────────

# _decide <jq edit> — [decision, trigger] for five passing stages, edited.
_decide() {
  jq -n '["pricing", "preflight", "quality", "shadow", "cost"] as $r
    | {required: $r, stages: [$r[] | {stage: ., status: "pass", reason: "ok", trigger: null}]}
    | def set($s; $st; $t): (.stages[] | select(.stage == $s)) |= (.status = $st | .trigger = $t | .reason = "why");
      '"$1" | mo_decide | jq -c '[.decision, .trigger]'
}

@test "decide: every required stage passed is PROMOTE" {
  [ "$(_decide .)" = '["PROMOTE",null]' ]
}

@test "decide: each stage that failed is a PAUSE with its trigger" {
  local s
  for s in pricing preflight quality shadow cost; do
    [ "$(_decide "set(\"$s\"; \"fail\"; \"t-$s\")")" = "[\"PAUSE\",\"t-$s\"]" ]
  done
}

@test "decide: a failure wins over a stage that is missing or insufficient" {
  [ "$(_decide 'set("pricing"; "insufficient"; null) | set("cost"; "fail"; "x")')" = '["PAUSE","x"]' ]
  [ "$(_decide '.stages |= map(select(.stage != "quality")) | set("cost"; "fail"; "x")')" = '["PAUSE","x"]' ]
  # also one that was not asked for
  [ "$(_decide '.required -= ["shadow"] | set("shadow"; "fail"; "x")')" = '["PAUSE","x"]' ]
}

@test "decide: each stage that is insufficient, missing or unknown is WAIT, never PROMOTE" {
  local s
  for s in pricing preflight quality shadow cost; do
    [ "$(_decide "set(\"$s\"; \"insufficient\"; null)")" = '["WAIT",null]' ]
    [ "$(_decide ".stages |= map(select(.stage != \"$s\"))")" = '["WAIT",null]' ]
    [ "$(_decide "set(\"$s\"; \"passed\"; null)")" = '["WAIT",null]' ]
    [ "$(_decide "set(\"$s\"; null; null)")" = '["WAIT",null]' ]
  done
  [ "$(_decide '.stages = []')" = '["WAIT",null]' ]
  [ "$(_decide '.required = [] | .stages = []')" = '["WAIT",null]' ]
  # two results for one stage, only one of them a pass
  [ "$(_decide '.stages += [{stage: "cost", status: "insufficient", reason: "x", trigger: null}]')" = '["WAIT",null]' ]
}

@test "decide: a failure without a trigger is an error, not a verdict" {
  run _decide 'set("cost"; "fail"; null)'
  [[ "$output" != *PROMOTE* && "$output" != *WAIT* ]]
}

@test "decide: every trigger these functions use is one the policy lists" {
  local t
  for t in $(grep -ohE '"[a-z]+(_[a-z]+)+"\)' "$ROOT/scripts/lib/model-promote.sh" | tr -d '")') no_fallback_qualifies infra_failure_after_retries; do
    case "$t" in *_regression|*_breach|*_spike|*_tolerance|*_mismatch|*_failure|*_acceptable|no_*|infra_*)
      jq -e --arg t "$t" '.pause_triggers | index($t) != null' "$T/policy.json" ;;
    esac
  done
}

@test "required: only a routing tier needs shadow" {
  [ "$(mo_required true)" = '["pricing","preflight","quality","shadow","cost"]' ]
  [ "$(mo_required false)" = '["pricing","preflight","quality","cost"]' ]
}

# _gates <events jq> [incumbent without a shadow] — "<quality status>/<shadow status>" of those events.
_gates() {
  jq -n "$1" > "$T/ev.json"
  mo_gate_stages "$T/ev.json" '["duck"]' "${2:-}" | jq -r 'map(.status) | join("/")'
}

@test "gates: a pass needs gates-passed, and a regression is a failure" {
  [ "$(_gates '[]')" = insufficient/insufficient ]
  [ "$(_gates '[{step: "ab-result", result: "pass"}]')" = insufficient/insufficient ]
  [ "$(_gates '[{step: "ab-result", result: "pass"}, {step: "gates-passed", tasks: ["action", "duck"]}]')" = pass/insufficient ]
  [ "$(_gates '[{step: "ab-result", result: "pass"}, {step: "shadow-result", result: "pass"}, {step: "gates-passed", tasks: ["action", "duck"]}]')" = pass/pass ]
  [ "$(_gates '[{step: "ab-result", result: "regression", reason: "r"}]')" = fail/insufficient ]
  [ "$(_gates '[{step: "ab-result", result: "pass"}, {step: "shadow-result", result: "refusal", reason: "r"}]')" = insufficient/fail ]
}

@test "gates: a result from before a lifted pause does not fail the model again" {
  [ "$(_gates '[{step: "ab-result", result: "regression", reason: "r"}, {step: "pause"}]')" = insufficient/insufficient ]
  [ "$(_gates '[{step: "ab-result", result: "regression", reason: "r"}, {step: "pause"}, {step: "ab-result", result: "pass"}, {step: "gates-passed", tasks: ["action", "duck"]}]')" = pass/insufficient ]
}

@test "gates: a pass for other tasks does not count" {
  [ "$(_gates '[{step: "ab-result", result: "pass"}, {step: "gates-passed", tasks: ["action"]}]')" = insufficient/insufficient ]
}

@test "gates: a lifted shadow pause counts as the shadow stage, only without a shadow and for that incumbent (#2131)" {
  local ab='{step: "ab-result", result: "pass"}' done='{step: "gates-passed", tasks: ["duck"]}'
  local lifted='{step: "pause", about: "shadow", incumbent: "old"}'
  [ "$(_gates "[$ab, $lifted, $done]" old)" = pass/pass ]
  # a provider that has a shadow, another incumbent, another pause, gates that have not finished
  [ "$(_gates "[$ab, $lifted, $done]")" = pass/insufficient ]
  [ "$(_gates "[$ab, $lifted, $done]" new)" = pass/insufficient ]
  [ "$(_gates "[$ab, {step: \"pause\", incumbent: \"old\"}, $done]" old)" = pass/insufficient ]
  [ "$(_gates "[$ab, $lifted]" old)" = insufficient/insufficient ]
}

# _own <events jq> — the steps mo_rollout_events keeps for the rollout of `duck` against `old`.
_own() { jq -n "$1" | mo_rollout_events old '["duck"]' | jq -r 'map(.step + (if .was then ":" + .was else "" end)) | join(" ")'; }

@test "events: what another incumbent or a finished rollout left behind is not this rollout's" {
  # against another incumbent nothing counts but the pause
  [ "$(_own '[{step: "ab-result", incumbent: "x"}, {step: "promotion-pr", incumbent: "x"}, {step: "pause", incumbent: "x"}, {step: "ab-result", incumbent: "old"}]')" \
    = "earlier:ab-result earlier:promotion-pr pause ab-result" ]
  # finished for another task: the gate results still count, the old promotion does not
  [ "$(_own '[{step: "ab-result", incumbent: "old"}, {step: "promotion-merged", incumbent: "old"}, {step: "promoted", incumbent: "old", tasks: ["action"]}, {step: "gates-passed", incumbent: "old"}]')" \
    = "ab-result earlier:promotion-merged earlier:promoted gates-passed" ]
  # finished for this task: it is this rollout, and only its close is missing
  [ "$(_own '[{step: "promotion-merged", incumbent: "old"}, {step: "promoted", incumbent: "old", tasks: ["action", "duck"]}]')" = "promotion-merged promoted" ]
  # what was spent is kept
  [ "$(jq -n '[{step: "ab-result", incumbent: "x", spend_usd: 3}]' | mo_rollout_events old '["duck"]' | jq '.[0].spend_usd')" = 3 ]
}

# _pf <jq edit> — "<status> <trigger>" of a passing preflight report, edited.
_pf() {
  jq -n '{candidate: "m", overall: "pass", checks: {liveness: {status: "PASS"}, headroom: {status: "PASS"}, effort: [{status: "PASS"}],
    triage: {status: "PASS"}, compatibility: {status: "MATCH", mismatches: []}}} | '"$1" > "$T/pf.json"
  mo_preflight_stage m "$T/pf.json" | jq -r '"\(.status) \(.trigger)"'
}

@test "preflight: pass, each failure with its own trigger, and no report is insufficient" {
  [ "$(_pf .)" = "pass null" ]
  [ "$(_pf '.checks.liveness.status = "FAIL"')" = "fail liveness_or_probe_failure" ]
  [ "$(_pf '.checks.triage.status = "REFUSAL"')" = "fail liveness_or_probe_failure" ]
  [ "$(_pf '.checks.compatibility = {status: "MISMATCH", mismatches: [{name: "x", detail: "d"}]}')" = "fail compatibility_mismatch" ]
  [ "$(_pf '.checks.compatibility = {status: "MISMATCH", mismatches: [{name: "data_retention", detail: "d"}]}')" = "fail data_retention_not_acceptable" ]
  [ "$(_pf '.overall = "inconclusive"')" = "insufficient null" ]
  [ "$(_pf '.candidate = "other"')" = "insufficient null" ]
  [ "$(mo_preflight_stage m "" | jq -r .status)" = insufficient ]
  echo broken > "$T/pf.json"
  [ "$(mo_preflight_stage m "$T/pf.json" | jq -r .status)" = insufficient ]
}

# ── Cost and latency ─────────────────────────────────────────────────────────

# One call: 100k input tokens. Rates are USD per MTok: input, cache read, cache write, output.
_base() { jq -n --argjson n "${1:-100}" '{"a/t": {n: $n, tokens: {in: (100000 * $n), cr: 0, cw: 0, out: 0}, timed: $n, p50: 1000, p95: 4000, large: 0}}' > "$T/base.json"; }

@test "cost: the incumbent's calls priced under both models, at the 10% limit" {
  _base
  _cost() { mo_cost_stage "$T/policy.json" "$T/base.json" "1 1 1 1" "$1 1 1 1" "${2:-true}" | jq -r '"\(.status) \(.trigger)"'; }
  [ "$(_cost 1)" = "pass null" ]
  [ "$(_cost 1.1)" = "pass null" ]
  [ "$(_cost 1.11)" = "fail cost_beyond_tolerance" ]
  [ "$(_cost 1.3)" = "fail cost_beyond_tolerance" ]
  [ "$(_cost 0.5)" = "pass null" ]
  [ "$(_cost 1.3 false)" = "insufficient null" ]
  _base 4
  [ "$(_cost 1)" = "insufficient null" ]
}

@test "cost: a model without a price is an error" {
  _base
  run mo_cost_stage "$T/policy.json" "$T/base.json" "1 1 1 1" "" true
  [ "$status" -ne 0 ]
}

# _canary <jq edit of the candidate> [complete] — "cost/latency/spike" at equal prices.
_canary() {
  jq '.["a/t"].days = [.["a/t"] | {n, timed, tokens, p50}] | '"$1" "$T/base.json" > "$T/cand.json"
  mo_canary_stages "$T/policy.json" "$T/base.json" "$T/cand.json" "1 1 1 1" "1 1 1 1" "${2:-true}" '["a/t"]' | jq -r 'map(.status) | join("/")'
}

@test "canary: judged against the policy tolerances: cost +10%, p50 +10%, p95 +25%" {
  _base
  [ "$(_canary .)" = pass/pass/pass ]
  [ "$(_canary '.["a/t"].tokens.in *= 1.1')" = pass/pass/pass ]
  [ "$(_canary '.["a/t"].tokens.in *= 1.3')" = fail/pass/pass ]
  [ "$(_canary '.["a/t"].p50 = 1100')" = pass/pass/pass ]
  [ "$(_canary '.["a/t"].p50 = 1101')" = pass/fail/pass ]
  [ "$(_canary '.["a/t"].p95 = 5000')" = pass/pass/pass ]
  [ "$(_canary '.["a/t"].p95 = 5001')" = pass/fail/pass ]
}

@test "canary: too few calls, no calls or an incomplete read is insufficient" {
  _base
  [ "$(_canary '.["a/t"].n = 49')" = insufficient/pass/pass ]
  [ "$(_canary '.["a/t"].timed = 49')" = pass/insufficient/pass ]
  [ "$(_canary '{}')" = insufficient/insufficient/pass ]
  [ "$(_canary . false)" = insufficient/insufficient/insufficient ]
}

@test "canary: one day above three times the incumbent is a spike, before the sample is full" {
  _base
  [ "$(_canary '.["a/t"] |= (.n = 5 | .timed = 5 | .days = [{n: 5, timed: 5, p50: 1000, tokens: {in: 1600000, cr: 0, cw: 0, out: 0}}])')" = insufficient/insufficient/fail ]
  [ "$(_canary '.["a/t"] |= (.n = 5 | .timed = 5 | .days = [{n: 5, timed: 5, p50: 3001, tokens: {in: 500000, cr: 0, cw: 0, out: 0}}])')" = insufficient/insufficient/fail ]
  # four calls are too few to call it one
  [ "$(_canary '.["a/t"] |= (.n = 4 | .timed = 4 | .days = [{n: 4, timed: 4, p50: 9000, tokens: {in: 9000000, cr: 0, cw: 0, out: 0}}])')" = insufficient/insufficient/pass ]
}

@test "traffic: every task of the policy maps to its agents, and an unmapped one is refused" {
  [ "$(mo_traffic "$T/policy.json" '["action","duck"]')" = '["dev-lead/writer","pr-review/action","pr-review/duck"]' ]
  [ "$(mo_traffic "$T/policy.json" '["action","duck"]' pr-review)" = '["pr-review/action","pr-review/duck"]' ]
  [ "$(mo_agents '["dev-lead/writer","pr-review/action"]')" = '["dev-lead","pr-review"]' ]
  run mo_traffic "$T/policy.json" '["fable"]'
  [ "$status" -ne 0 ]
}

# ── The chain change (AC 2) ──────────────────────────────────────────────────

@test "chain edit: only the chains and the catalog entry change, and the result is valid" {
  local entry; entry="$(mo_catalog_entry claude sonnet-5.5-5.6 41)"
  mo_edit_config "$AI_ENGINES_CONFIG" claude-sonnet-5-6 claude "$entry" \
    '{"action":["claude-sonnet-5-6","claude-sonnet-5"],"duck":["claude-sonnet-5-6"]}' > "$T/new.json"
  python3 "$ROOT/scripts/validate-ai-engines.py" --config "$T/new.json"
  [ "$(diff "$AI_ENGINES_CONFIG" "$T/new.json" | grep -c '^<')" -eq 2 ]
  [ "$(diff "$AI_ENGINES_CONFIG" "$T/new.json" | grep -c '^>')" -eq 8 ]
  [ "$(jq -c '[.tasks.action.claude, .tasks.duck.claude, .tasks.deep.claude]' "$T/new.json")" = \
    '[["claude-sonnet-5-6","claude-sonnet-5"],["claude-sonnet-5-6"],["claude-opus-5-6","claude-opus-4-8"]]' ]
}

@test "chain edit: a file it cannot edit line by line is refused" {
  jq -c . "$AI_ENGINES_CONFIG" > "$T/min.json"
  run mo_edit_config "$T/min.json" claude-sonnet-5-6 claude "$(mo_catalog_entry claude g 41)" '{"duck":["claude-sonnet-5-6"]}'
  [ "$status" -ne 0 ]
}

@test "rate group: the row of the model, a new group, and no guess" {
  printf '    | Claude Sonnet 5.6 and Claude Sonnet 5.5 | 1 | 2 | 3 |\n    | Claude Opus 4.x<sup>2</sup> | 1 | 2 | 3 |\n    | Claude Haiku 7 | 1 | 2 | 3 |\n' > "$T/limits.md"
  [ "$(mo_rate_group "$AI_ENGINES_CONFIG" claude-sonnet-5-6 < "$T/limits.md")" = "$(jq -r '.models["claude-sonnet-5-5"].rate_limit_group' "$AI_ENGINES_CONFIG")" ]
  [ "$(mo_rate_group "$AI_ENGINES_CONFIG" claude-haiku-7 < "$T/limits.md")" = haiku-7 ]
  run mo_rate_group "$AI_ENGINES_CONFIG" claude-nova-1 < "$T/limits.md"
  [ "$status" -ne 0 ]
}

# ── The rings (AC 3) ─────────────────────────────────────────────────────────

# _watch <dev-lead channels json> <pr-review channels json> <sweeps> [events json]
_watch() {
  jq -n --argjson a "$1" --argjson b "$2" --argjson s "$3" --argjson e "${4:-[]}" '["next","ring0","ring1","stable"] as $c
    | {agents: [{agent: "dev-lead", channels: $c, confirm: ["stable"], on: $a}, {agent: "pr-review", channels: $c, confirm: [], on: $b}],
       sweeps: $s, max_sweeps: 2, events: $e}' | mo_watch
}
_passed() { jq -nc --arg a "$1" --arg b "$2" '[{step: "canary", agent: "dev-lead", channel: $a, status: "pass"}, {step: "canary", agent: "pr-review", channel: $b, status: "pass"}]'; }

@test "watch: next without the change is lost after two sweeps, not before" {
  [ "$(_watch '["next"]' '[]' 1 | jq -c .lost)" = '[]' ]
  [ "$(_watch '["next"]' '[]' 2 | jq -c .lost)" = '["pr-review"]' ]
  [ "$(_watch '["next"]' '["next"]' 9 | jq -c .lost)" = '[]' ]
}

@test "watch: sweeps count from the merge, and after a lifted pause from the resume (#3194)" {
  local old='{"step":"pause","at":"0"},{"step":"resumed","at":"1"}' m='{"step":"promotion-merged","merged_at":"2"}' p='{"step":"pause","at":"3"}' r='{"step":"resumed","at":"4"}'
  _start() { mo_sweep_start <<<"[$1]" | jq -r '"\(.from) \(.resume)"'; }
  [ "$(_start "$m")" = "2 false" ]
  # what came before the merge says nothing about it
  [ "$(_start "$old,$m")" = "2 false" ]
  [ "$(_start "$m,$p")" = "2 true" ]
  [ "$(_start "$m,$p,$r")" = "4 false" ]
  [ "$(_start "$m,$p,$r,$p")" = "4 true" ]
}

@test "watch: each move is reported once, and the furthest channel is judged until it passes" {
  [ "$(_watch '["next","ring0"]' '["next"]' 1 '[{"step":"ring","agent":"dev-lead","channel":"next"}]' | jq -c '.arrived | map([.agent, .channel])')" = '[["dev-lead","ring0"],["pr-review","next"]]' ]
  [ "$(_watch '["next","ring0"]' '["next"]' 1 | jq -c '.judge | map(.channel)')" = '["ring0","next"]' ]
  [ "$(_watch '["next","ring0"]' '["next"]' 1 "$(_passed ring0 ring0)" | jq -c '.judge | map(.agent)')" = '["pr-review"]' ]
}

@test "watch: finished only when every agent is on stable and passed there" {
  local all='["next","ring0","ring1","stable"]'
  [ "$(_watch "$all" "$all" 9 "$(_passed stable stable)" | jq .finished)" = true ]
  [ "$(_watch '["next","ring0","ring1"]' "$all" 9 "$(_passed stable stable)" | jq .finished)" = false ]
  [ "$(_watch "$all" "$all" 9 "$(_passed ring1 stable)" | jq .finished)" = false ]
}

@test "watch: dev-lead held for a maintainer's confirmation is a wait, not a failure" {
  _watch '["next","ring0","ring1"]' '["next","ring0","ring1","stable"]' 99 "$(_passed ring1 stable)" > "$T/w.json"
  jq -e '.lost == [] and .judge == [] and (.finished | not)' "$T/w.json"
  jq -r .reason "$T/w.json" | grep -q "dev-lead is on ring1, and stable needs a maintainer's confirmation"
}

@test "channel tag: the highest major of that agent and channel" {
  echo '[{"ref":"refs/tags/a/v2-next"},{"ref":"refs/tags/a/v10-next"},{"ref":"refs/tags/a/v11-ring0"},{"ref":"refs/tags/ab/v12-next"},{"ref":"refs/tags/a/v13.0.1"}]' > "$T/refs.json"
  [ "$(mo_channel_tag a next < "$T/refs.json")" = a/v10-next ]
  [ -z "$(mo_channel_tag a stable < "$T/refs.json")" ]
}

# ── The queue (AC 8, 9) ──────────────────────────────────────────────────────

# _issue <number> <model> <line> <incumbent> <tasks json> [label suffix] [state] — add a record.
_issue() {
  [ -e "$T/issues.json" ] || echo '[]' > "$T/issues.json"
  jq --argjson n "$1" --arg l "${6:-}" --arg s "${7:-open}" \
    --arg b "**Queued.** Behind another rollout."$'\n\n'"| | |"$'\n'"|---|---|"$'\n'"| Line | $3 |"$'\n'"| Target tasks | old |"$'\n'"| Incumbent | \`$4\` |"$'\n\n'"Kept text."$'\n\n'"$(md_record_marker "$(jq -nc --arg m "$2" --arg l "$3" --arg i "$4" --argjson t "$5" '{provider: "claude", model: $m, line: $l, tasks: $t, incumbent: $i}')")" \
    '. + [{number: $n, state: $s, body: $b, labels: ([{name: "model-onboarding"}] + (if $l == "" then [] else [{name: "model-onboarding:\($l)"}] end))}]' "$T/issues.json" > "$T/i"
  mv "$T/i" "$T/issues.json"
}

# _models <id line released lifecycle>... — the provider's list. The incumbents are there.
_models() {
  { echo "claude-sonnet-5-5 sonnet 100 active"; echo "claude-haiku-4-5-20251001 haiku 50 active"; echo "claude-opus-5-6 opus 150 active"
    echo "claude-opus-4-8 opus 60 active"; echo "claude-sonnet-5 sonnet 60 active"; echo "claude-fable-5-2 fable 60 active"
    [ $# -eq 0 ] || printf '%s\n' "$@"; } \
    | jq -Rn '[inputs | split(" ") | {id: .[0], line: .[1], released: (.[2] | tonumber), lifecycle: .[3]}]' > "$T/models.json"
}

# _plan [config] — "<number>:<do>" for every queued record.
_plan() {
  local r
  mqu_records < "$T/issues.json" > "$T/all.json"
  jq -c '.[] | select(.state == "open" and .queued)' "$T/all.json" | while IFS= read -r r; do
    mqu_recheck "${1:-$AI_ENGINES_CONFIG}" "$T/models.json" "$r"
  done > "$T/re.json"
  jq -n --slurpfile r "$T/all.json" --slurpfile c "$T/re.json" '{records: $r[0], rechecked: $c}' \
    | mqu_plan "$(jq .concurrency.max_rollouts_in_flight_per_family_tier "$T/policy.json")" > "$T/plan.json"
  jq -r 'map("\(.number):\(.do)") | join(" ")' "$T/plan.json"
}
S6="claude-sonnet-5-6 sonnet 200 active"
S7="claude-sonnet-5-7 sonnet 300 active"
AD='["action","duck"]'

@test "queue: a queued record starts when nothing on its tasks is in flight" {
  _models "$S6"
  _issue 41 claude-sonnet-5-6 sonnet claude-sonnet-5-5 "$AD" queued
  _issue 40 claude-opus-5-7 opus claude-opus-5-6 '["deep"]'
  _issue 39 claude-sonnet-5-5 sonnet claude-sonnet-5 "$AD" "" closed
  [ "$(_plan)" = 41:start ]
}

@test "queue: a started record on one of its tasks holds it back" {
  _models "$S7"
  _issue 40 claude-sonnet-5-6 sonnet claude-sonnet-5-5 '["duck"]'
  _issue 41 claude-sonnet-5-7 sonnet claude-sonnet-5-5 "$AD" queued
  [ "$(_plan)" = 41:stay ]
}

@test "queue: a paused record on one of its tasks blocks it, open or closed" {
  _models "$S7"
  _issue 40 claude-sonnet-5-6 sonnet claude-sonnet-5-5 "$AD" paused closed
  _issue 41 claude-sonnet-5-7 sonnet claude-sonnet-5-5 "$AD" queued
  [ "$(_plan)" = 41:stay ]
  jq -r '.[0].reason' "$T/plan.json" | grep -q '#40.*human'
}

@test "queue: of two in one line only the newest starts, the older is superseded" {
  _models "$S6" "$S7"
  _issue 41 claude-sonnet-5-6 sonnet claude-sonnet-5-5 "$AD" queued
  _issue 42 claude-sonnet-5-7 sonnet claude-sonnet-5-5 "$AD" queued
  [ "$(_plan)" = "41:supersede 42:start" ]
}

@test "queue: two on one task do not block each other, and only one starts" {
  jq '.tasks.triage.claude = ["claude-sonnet-5-5"] | .tasks.duck.claude = ["claude-haiku-4-5-20251001"] | .tasks.action.claude = ["claude-sonnet-5-5"]' "$AI_ENGINES_CONFIG" > "$T/cfg.json"
  _models "$S6" "claude-haiku-5-5 haiku 210 active"
  _issue 41 claude-sonnet-5-6 sonnet claude-sonnet-5-5 '["triage","action"]' queued
  _issue 42 claude-haiku-5-5 haiku claude-haiku-4-5-20251001 '["duck"]' queued
  [ "$(_plan "$T/cfg.json")" = "41:start 42:start" ]
  # Now a pair that shares a task: the plan is asked directly, as no config can hold it.
  jq 'map(if .number == 42 then .tasks = ["action"] else . end)' "$T/all.json" > "$T/a"
  jq 'if .number == 42 then .record.tasks = ["action"] else . end' "$T/re.json" > "$T/r"
  [ "$(jq -n --slurpfile r "$T/a" --slurpfile c "$T/r" '{records: $r[0], rechecked: $c}' | mqu_plan 1 | jq -c 'map(.do)')" = '["start","stay"]' ]
}

@test "recheck: the incumbent and the tasks come from today's config" {
  jq '.tasks.triage.claude = ["claude-sonnet-5-6"] | .tasks.action.claude = ["claude-sonnet-5-6"] | .models["claude-sonnet-5-6"] = .models["claude-sonnet-5-5"] | .tasks.duck.claude = ["claude-haiku-4-5-20251001"]' "$AI_ENGINES_CONFIG" > "$T/cfg.json"
  _models "$S6" "$S7"
  _issue 41 claude-sonnet-5-7 sonnet claude-sonnet-5-5 "$AD" queued
  [ "$(_plan "$T/cfg.json")" = 41:start ]
  [ "$(jq -c '.[0].record | [.incumbent, (.tasks | sort)]' "$T/plan.json")" = '["claude-sonnet-5-6",["action","triage"]]' ]
}

@test "recheck: no longer newer, retired or gone is superseded" {
  _issue 41 claude-sonnet-5-6 sonnet claude-sonnet-5-5 "$AD" queued
  _models "claude-sonnet-5-6 sonnet 90 active"
  [ "$(_plan)" = 41:supersede ]
  _models "claude-sonnet-5-6 sonnet 200 retired"
  [ "$(_plan)" = 41:supersede ]
  _models
  [ "$(_plan)" = 41:supersede ]
}

@test "recheck: a queued model that is itself being retired is superseded, also as the successor of another" {
  local r='{"number":41,"provider":"claude","model":"claude-sonnet-5-6","line":"sonnet","tasks":["triage"],"incumbent":"claude-haiku-4-5-20251001","retirement":{"models":["claude-haiku-4-5-20251001"],"tasks":["triage"],"deadline":"2027-03-01","pause":null}}'
  _models "$S6"
  [ "$(mqu_recheck "$AI_ENGINES_CONFIG" "$T/models.json" "$r" | jq -r .action)" = start ]
  # still "active", with a retirement date
  jq 'map(if .id == "claude-sonnet-5-6" then .retiring = true else . end)' "$T/models.json" > "$T/m" && mv "$T/m" "$T/models.json"
  [ "$(mqu_recheck "$AI_ENGINES_CONFIG" "$T/models.json" "$r" | jq -c '[.action, (.reason | contains("retiring"))]')" = '["superseded",true]' ]
}

@test "recheck: a line no task runs any more becomes a needs-task record" {
  jq '.tasks |= map_values(if .claude then .claude |= map(if startswith("claude-sonnet") then "claude-opus-4-8" else . end) else . end)' "$AI_ENGINES_CONFIG" > "$T/cfg.json"
  _models "$S6"
  _issue 41 claude-sonnet-5-6 sonnet claude-sonnet-5-5 "$AD" queued
  [ "$(_plan "$T/cfg.json")" = 41:needs-task ]
}

@test "recheck: one that cannot be completed is an error, and nothing of its line moves" {
  _models "$S6" "$S7"
  jq 'map(if .id == "claude-sonnet-5-5" then .released = null else . end)' "$T/models.json" > "$T/m" && mv "$T/m" "$T/models.json"
  _issue 41 claude-sonnet-5-6 sonnet claude-sonnet-5-5 "$AD" queued
  [ "$(_plan)" = 41:error ]
}

@test "queue body: the first line, table and marker are updated, the rest stays" {
  _issue 41 claude-sonnet-5-7 sonnet claude-sonnet-5-5 "$AD" queued
  local r='{"provider":"claude","model":"claude-sonnet-5-7","line":"sonnet","tasks":["duck"],"incumbent":"claude-sonnet-5-6"}'
  jq -r '.[0].body' "$T/issues.json" | mqu_body "$r" start > "$T/body.md"
  grep -qF '| Target tasks | `duck` |' "$T/body.md"
  grep -qF '| Incumbent | `claude-sonnet-5-6` |' "$T/body.md"
  grep -qF 'Kept text.' "$T/body.md"
  ! grep -qF 'Queued.' "$T/body.md" || false
  [ "$(jq -n --rawfile b "$T/body.md" '[{number: 1, state: "open", body: $b}]' | md_records | jq -c '.[0].tasks')" = '["duck"]' ]
  run mqu_body "$r" start <<<"no marker"
  [ "$status" -ne 0 ]
}

@test "recheck: a record that replaces a retiring model keeps the tasks that model still runs, and its retirement" {
  local r='{"number":41,"provider":"claude","model":"claude-sonnet-5-6","line":"sonnet","tasks":["triage"],"incumbent":"claude-haiku-4-5-20251001","retirement":{"models":["claude-haiku-4-5-20251001"],"tasks":["triage"],"deadline":"2027-03-01","pause":null}}' out
  # already the current model of its own line, so nothing but the retirement asks for it
  jq '.models["claude-sonnet-5-6"] = .models["claude-sonnet-5-5"] | .tasks.action.claude = ["claude-sonnet-5-6"] | .tasks.duck.claude = ["claude-sonnet-5-6"]' "$AI_ENGINES_CONFIG" > "$T/cfg.json"
  _models "claude-sonnet-5-6 sonnet 90 active"
  out="$(mqu_recheck "$T/cfg.json" "$T/models.json" "$r")"
  echo "$out"
  [ "$(jq -c '[.action, .record.tasks, .record.incumbent, .record.retirement.deadline]' <<<"$out")" = '["start",["triage"],"claude-haiku-4-5-20251001","2027-03-01"]' ]
  # the marker keeps it too
  md_record_marker "$r" | mqu_body "$(jq -c .record <<<"$out")" start | grep -qF '"deadline":"2027-03-01"'
  # the retiring model runs nothing any more: the retirement asks for nothing
  jq '.tasks.triage.claude = ["claude-sonnet-5-6"]' "$T/cfg.json" > "$T/c2.json"
  [ "$(mqu_recheck "$T/c2.json" "$T/models.json" "$r" | jq -r .action)" = superseded ]
}

# ── The script ───────────────────────────────────────────────────────────────

SHA=0123456789012345678901234567890123456789

# _run_setup — record 41 (Sonnet 5.6 over 5.5 on action and duck) with every gate passed,
# and stubs that keep the issues, comments, pull request and channels as files.
_run_setup() {
  mkdir -p "$T/bin" "$T/art/model-preflight-900" "$T/on" "$T/sent"
  export GH_LOG="$T/gh.log" SHA; : > "$GH_LOG"
  [ -e "$T/issues.json" ] || _issue 41 claude-sonnet-5-6 sonnet claude-sonnet-5-5 "$AD"
  _event 41 '{"step":"ab-result","request":"a","effort":"","sets":[],"result":"pass","reason":"ok","spend_usd":3}'
  _event 41 '{"step":"gates-passed","tasks":["action","duck"]}'
  echo '[]' > "$T/prs.json"; echo '[]' > "$T/sweeps.json"
  jq -n '{candidate: "claude-sonnet-5-6", overall: "pass", checks: {liveness: {status: "PASS"}, headroom: {status: "PASS"}, effort: [], triage: {status: "PASS"}, compatibility: {status: "MATCH", mismatches: []}}}' > "$T/art/model-preflight-900/model-preflight.json"
  jq -n '["next", "ring0", "ring1", "stable"] as $c | {agents: (["dev-lead", "pr-review"] | map({key: ., value: {host: "o/r",
    rings: [range(4) as $i | {channel: $c[$i], order: $i}], gate: {baseline_window_days: 14, transitions: {}}}}) | from_entries)}
    | .agents["dev-lead"].gate.transitions["ring1->stable"] = {require_confirmation: true}' > "$T/rings.json"
  _price 2
  printf '| Claude Sonnet 5.6 and Claude Sonnet 5.5 | 1 | 2 | 3 |\n' > "$T/limits.md"
  : > "$T/calls.jsonl"
  _calls claude-sonnet-5-5 60 2027-01-05
  cat > "$T/bin/curl" <<'SH'
#!/usr/bin/env bash
out=/dev/null
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; https://*) url="$1" ;; esac; shift; done
case "$url" in
  *rate-limits*) cp "$T/limits.md" "$out" ;;
  *pricing*)     cp "$T/page.md" "$out" ;;
  *models*)      [ -e "$T/models-page.json" ] || { printf 500; exit 0; }; cp "$T/models-page.json" "$out" ;;
  *) exit 1 ;;
esac
printf 200
SH
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
all="$*"; echo "${GH_TOKEN:-} $*" >> "$GH_LOG"
arg() { local k="$1"; shift; while [ $# -gt 0 ]; do [ "$1" != "$k" ] || { echo "$2"; return; }; shift; done; }
edit() { local f="$1"; shift; jq "$@" "$f" > "$f.new" && mv "$f.new" "$f"; }
case "$*" in
  *"/issues?labels="*) jq -c '[.]' "$T/issues.json" ;;
  *"/issues/"*"/comments"*) n="${all#*/issues/}"; n="${n%%/*}"; if [ -e "$T/comments-$n.json" ]; then jq -c '[.]' "$T/comments-$n.json"; else echo '[[]]'; fi ;;
  "api repos/o/r/issues/"*) jq -c --argjson n "${2##*/}" '.[] | select(.number == $n)' "$T/issues.json" ;;
  "issue comment"*)
    [ ! -e "$T/comment-fails" ] || exit 1
    f="$(arg --body-file "$@")"; [ -n "$f" ] || { f="$T/inline"; arg --body "$@" > "$f"; }
    [ -e "$T/comments-$3.json" ] || echo '[]' > "$T/comments-$3.json"
    edit "$T/comments-$3.json" --rawfile b "$f" '. + [{user: {login: "github-actions[bot]"}, body: $b}]' ;;
  "issue edit"*)
    [ ! -e "$T/edit-fails" ] || exit 1
    l="$(arg --add-label "$@")"; [ -z "$l" ] || edit "$T/issues.json" --argjson n "$3" --arg l "$l" 'map(if .number == $n then .labels += [{name: $l}] else . end)'
    l="$(arg --remove-label "$@")"; [ -z "$l" ] || edit "$T/issues.json" --argjson n "$3" --arg l "$l" 'map(if .number == $n then .labels |= map(select(.name != $l)) else . end)'
    f="$(arg --body-file "$@")"; [ -z "$f" ] || edit "$T/issues.json" --argjson n "$3" --rawfile b "$f" 'map(if .number == $n then .body = $b else . end)' ;;
  "issue close"*) edit "$T/issues.json" --argjson n "$3" --arg r "$(arg --reason "$@")" 'map(if .number == $n then .state = "closed" | .reason = $r else . end)' ;;
  "label create"*) ;;
  *"/workflows/model-ab.yml/runs"*) echo '{"workflow_runs":[{"id":900,"status":"completed","display_title":"Model A/B: claude-sonnet-5-6 vs claude-sonnet-5-5"}]}' ;;
  *"/runs/900/artifacts"*) (cd "$T/art" && ls) | jq -Rn '{artifacts: [inputs | {name: ., expired: false}]}' ;;
  "run download"*) cp "$T/art/$(arg -n "$@")"/* "$(arg -D "$@")/" ;;
  *"/canary-rings.json"*) cat "$T/rings.json" ;;
  *"/workflows/canary-rollout.yml/runs"*) jq -c '{workflow_runs: .}' "$T/sweeps.json" ;;
  "api orgs/o/repos"*) echo o/r:main ;;
  *"/actions/artifacts --paginate"*) echo '{"artifacts":[{"id":3,"name":"token-usage-5","expired":false,"created_at":"2099-01-08T00:00:00Z","workflow_run":{"id":5,"repository_id":1,"head_repository_id":1,"head_branch":"main"}}]}' ;;
  *"/actions/artifacts/"*"/zip"*)
    [ ! -e "$T/zip-fails" ] || exit 1
    python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1], "w").write(sys.argv[2], "s.jsonl")' "$T/calls.zip" "$T/calls.jsonl"; cat "$T/calls.zip" ;;
  "pr list"*"--head"*) jq -c '[.[] | {number, url, isCrossRepository}]' "$T/prs.json" ;;
  "pr list"*) jq -c '[.[] | select(.state == "open")]' "$T/prs.json" ;;
  "pr create"*)
    [ ! -e "$T/pr-fails" ] || exit 1
    cp "$(arg --body-file "$@")" "$T/sent/pr.md"
    edit "$T/prs.json" --arg h "$(arg --head "$@")" --arg b "$(arg --base "$@")" --arg s "$SHA" '. + [{number: 70, url: "https://github.com/o/r/pull/70", state: "open", headRefName: $h,
      isCrossRepository: false, isDraft: false, draft: false, autoMergeRequest: null, auto_merge: null, merged: false, merge_commit_sha: null, merged_at: null, queued: false,
      head: {sha: $s}, base: {ref: $b, repo: {default_branch: "main"}}}]'
    echo https://github.com/o/r/pull/70 ;;
  "pr merge"*"--disable-auto"*) [ ! -e "$T/hold-fails" ] || exit 1; edit "$T/prs.json" --argjson n "$3" 'map(if .number == $n then .autoMergeRequest = null | .auto_merge = null else . end)' ;;
  "pr merge"*"--auto"*) edit "$T/prs.json" --argjson n "$3" 'map(if .number == $n then .autoMergeRequest = {} | .auto_merge = {} else . end)' ;;
  "pr ready"*"--undo"*) edit "$T/prs.json" --argjson n "$3" 'map(if .number == $n then .isDraft = true | .draft = true else . end)' ;;
  "pr ready"*) edit "$T/prs.json" --argjson n "$3" 'map(if .number == $n then .isDraft = false | .draft = false else . end)' ;;
  "api repos/o/r/pulls/"*) jq -c '.[0]' "$T/prs.json" ;;
  *dequeuePullRequest*) edit "$T/prs.json" 'map(if .queued then .queued = false | .dequeued = true else . end)' ;;
  *timelineItems*) jq -c '.[0] | {data: {repository: {pullRequest: {number, state: "OPEN", headRefOid: .head.sha, baseRefName: "main",
      timelineItems: {pageInfo: {hasPreviousPage: false}, nodes: (if .dequeued then [{__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T10:00:00Z", reason: "MANUAL", beforeCommit: {oid: "9999999999999999999999999999999999999999"}, actor: {login: "someone"}}] else [] end)}, comments: {totalCount: 0, nodes: []}, reviews: {nodes: []}}}}}' "$T/prs.json" ;;
  *mergeQueueEntry*) jq -c '.[0] | {data: {repository: {pullRequest: {id: "PR_1", state: "OPEN", headRefOid: .head.sha,
      mergeQueueEntry: (if .queued then {id: "Q"} else null end), latestOpinionatedReviews: {nodes: []}}}}}' "$T/prs.json" ;;
  *git/matching-refs/tags/*) a="${all#*/tags/}"; a="${a%%/*}"; jq -nc --arg a "$a" '[["next", "ring0", "ring1", "stable"] | map({ref: "refs/tags/\($a)/v1-\(.)"})]' ;;
  *"/compare/"*) t="${all#*...}"; t="${t%%\?*}"; if [ -e "$T/on/${t//\//-}" ]; then echo ahead; else echo behind; fi ;;
  *git/trees*)   cat > "$T/sent/tree.json"; echo "$SHA" ;;
  *git/commits*) cat > "$T/sent/commit.json"; echo "$SHA" ;;
  *git/refs*) ;;
  *) echo "gh stub: unexpected call: $*" >&2; exit 1 ;;
esac
SH
  chmod +x "$T/bin/gh" "$T/bin/curl"
  export PATH="$T/bin:$PATH" GITHUB_REPOSITORY=o/r GITHUB_STEP_SUMMARY="$T/summary.md" GH_TOKEN=actions MODEL_PROMOTE_PAT=pat \
    ANTHROPIC_API_KEY=sk-test PROMOTION_SWITCH_VALUE=true KILL_SWITCH_VALUE="" FULL_RUN=true DEFAULT_BRANCH=main \
    COLLECT_RETRY_DELAY=0 MQ_READ_RETRY_DELAY_SEC=0 MODEL_GATES_NOW=2027-01-06T08:30:00Z MODEL_PRICE_TODAY=2027-01-06 PRICING_TABLE="$T/prices.tsv"
}

# _price <input rate> — the candidate's price, in the table and at its source. Sonnet 5.5 is 2.
_price() {
  grep -vE '^claude-sonnet-5-[56]' "$ROOT/scripts/lib/model-pricing.tsv" > "$T/prices.tsv"
  jq -nr --argjson p "$1" '"claude-sonnet-5-5*\t2026-01-01\t2.00\t0.20\t2.50\t10.00", "claude-sonnet-5-6*\t2026-01-01\t\($p)\t\($p / 10)\t\($p * 1.25)\t\($p * 5)"' >> "$T/prices.tsv"
  { printf '## Model pricing\n\n| Model | Base input tokens | 5m cache writes | 1h cache writes | Cache hits and refreshes | Output tokens |\n| :-- | :-- | :-- | :-- | :-- | :-- |\n'
    jq -nr --argjson p "$1" '"| Claude Sonnet 5.6 | $\($p) / MTok | $\($p * 1.25) / MTok | $\($p * 2) / MTok | $\($p / 10) / MTok | $\($p * 5) / MTok |"'; } > "$T/page.md"
}

# _calls <model> <n> <day> [input tokens] [ms] — that many real calls in every stream.
_calls() {
  jq -nc --arg m "$1" --argjson n "$2" --arg d "$3" --argjson i "${4:-10000}" --argjson ms "${5:-1000}" '
    ["dev-lead/writer", "pr-review/action", "pr-review/duck"][] | split("/") as $s | range($n)
    | {ts: "\($d)T12:00:00Z", workflow: $s[0], tier: $s[1], engine: "claude", model: $m, input_tokens: $i, cache_read_tokens: 0, cache_creation_tokens: 0,
       output_tokens: 0, duration_ms: $ms, context: "x", provenance: {trusted: true, run_id: 5}}' >> "$T/calls.jsonl"
}

# _event <issue> <json> — a step the pipeline recorded earlier, against Sonnet 5.5 unless it says otherwise.
_event() {
  [ -e "$T/comments-$1.json" ] || echo '[]' > "$T/comments-$1.json"
  jq --arg b "$(mg_event_marker "$(jq -c '{incumbent: "claude-sonnet-5-5"} + .' <<<"$2")")" '. + [{user: {login: "github-actions[bot]"}, body: $b}]' "$T/comments-$1.json" > "$T/c" && mv "$T/c" "$T/comments-$1.json"
}
_steps() { mg_events < "$T/comments-${1:-41}.json" | jq -r '[.[] | .step + (if .stage then ":" + .stage + "=" + .status elif .channel then ":" + .agent + "/" + .channel + (if .status then "=" + .status else "" end) elif .trigger then ":" + .trigger elif .decision then ":" + .decision else "" end)] | join(" ")'; }
_paused() { jq -e --argjson n "${1:-41}" '.[] | select(.number == $n) | any(.labels[]; .name == "model-onboarding:paused")' "$T/issues.json" >/dev/null; }
_state() { jq -r --argjson n "${1:-41}" '.[] | select(.number == $n) | .state + (if .reason then ":" + .reason else "" end)' "$T/issues.json"; }
_no_pr() { ! grep -qE 'pr create|git/(trees|commits|refs) ' "$GH_LOG" || false; }
# Nothing here may ever write a tag: the Release Manager moves the channels.
_no_tag_write() { ! grep -E 'refs/tags|git/tags|release|git/refs/tags' "$GH_LOG" | grep -qE -- '-X|--method|create|workflow run' || false; }

# _merged [channel...] — the promotion is merged and both agents are on those channels.
_merged() {
  jq '.tasks.action.claude = ["claude-sonnet-5-6","claude-sonnet-5"] | .tasks.duck.claude = ["claude-sonnet-5-6"] | .models["claude-sonnet-5-6"] = .models["claude-sonnet-5-5"]' \
    "$ROOT/tests/dev-lead/fixtures/ai-engines.json" > "$T/cfg.json"
  export AI_ENGINES_CONFIG="$T/cfg.json"
  local s='{"n":60,"timed":60,"p50":1000,"p95":1000,"large":0,"tokens":{"in":600000,"cr":0,"cw":0,"out":0}}' c
  _event 41 "{\"step\":\"stage\",\"stage\":\"cost\",\"status\":\"pass\",\"reason\":\"ok\",\"trigger\":null,\"baseline\":{\"dev-lead/writer\":$s,\"pr-review/action\":$s,\"pr-review/duck\":$s}}"
  _event 41 '{"step":"promotion-pr","pr":70,"url":"https://github.com/o/r/pull/70"}'
  _event 41 "{\"step\":\"promotion-merged\",\"pr\":70,\"sha\":\"$SHA\",\"merged_at\":\"2027-01-06T00:00:00Z\"}"
  for c in "$@"; do touch "$T/on/dev-lead-v1-$c" "$T/on/pr-review-v1-$c"; done
  export MODEL_GATES_NOW=2027-01-08T08:30:00Z
}

@test "script: a candidate that passed everything gets one pull request with the new chains, armed for auto-merge" {
  _run_setup
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "ab-result gates-passed stage:pricing=pass stage:preflight=pass stage:cost=pass promotion-pr" ]
  jq -r '.tree[0].content' "$T/sent/tree.json" > "$T/new.json"
  [ "$(jq -r '.tree | map(.path) | join(" ")' "$T/sent/tree.json")" = config/ai-engines.json ]
  [ "$(jq -c '[.tasks.action.claude, .tasks.duck.claude]' "$T/new.json")" = '[["claude-sonnet-5-6","claude-sonnet-5"],["claude-sonnet-5-6"]]' ]
  python3 "$ROOT/scripts/validate-ai-engines.py" --config "$T/new.json"
  grep -q '^pat pr create .*--base main' "$GH_LOG"
  grep -q "^pat pr merge 70 .*--auto --squash --match-head-commit $SHA" "$GH_LOG"
  grep -q 'Refs #41' "$T/sent/pr.md"
  ! grep -qE 'pr review|--admin|/reviews' "$GH_LOG" || false
  _no_tag_write
  # a second run opens nothing more
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'pr create' "$GH_LOG")" -eq 1 ]
}

@test "script: a Gemini routing rollout a person accepted without a shadow does not wait for one (#2131)" {
  _issue 41 gemini-9-flash flash gemini-3.8-flash '["triage"]'
  jq '.[0].body |= sub("\"provider\":\"claude\""; "\"provider\":\"gemini\"")' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  _run_setup
  rm "$T/comments-41.json"
  _event 41 '{"step":"ab-result","incumbent":"gemini-3.8-flash","request":"a","effort":"","sets":["triage"],"result":"pass","reason":"ok","spend_usd":3}'
  _event 41 '{"step":"gates-passed","incumbent":"gemini-3.8-flash","tasks":["triage"]}'
  run bash "$SCRIPT"
  echo "$output"
  mg_events < "$T/comments-41.json" | jq -r '.[-1].reason' > "$T/why"; cat "$T/why"
  grep -q 'shadow: ' "$T/why"
  rm "$T/comments-41.json"
  _event 41 '{"step":"ab-result","incumbent":"gemini-3.8-flash","request":"a","effort":"","sets":["triage"],"result":"pass","reason":"ok","spend_usd":3}'
  _event 41 '{"step":"pause","incumbent":"gemini-3.8-flash","trigger":"provider_cannot_be_evaluated","about":"shadow"}'
  _event 41 '{"step":"gates-passed","incumbent":"gemini-3.8-flash","tasks":["triage"]}'
  run bash "$SCRIPT"
  echo "$output"
  mg_events < "$T/comments-41.json" | jq -r '.[-1].reason' > "$T/why"; cat "$T/why"
  grep -q 'preflight: ' "$T/why"
  ! grep -q 'shadow: ' "$T/why" || false
}

# ── Negative control (AC 5) ──────────────────────────────────────────────────

@test "negative control: a quality gate that returned exit 1 ends in PAUSE, with no pull request and no channel moved" {
  # the verdict of model-ab.sh, read by the gate, turned into a stage, decided
  jq -n '{candidate: "bad", incumbent: "old", effort: "", sets: ["dev-lead"], routing: false}' > "$T/want.json"
  jq -n '{candidate_model: "bad", incumbent_model: "old", candidate_effort: null, incumbent_effort: null, verdict: "regression", sets: [{skill: "dev-lead"}]}' > "$T/evidence.json"
  jq -c '[{step: "ab-result"} + .]' <(mg_ab_result failure "$T/want.json" "$T/evidence.json") > "$T/ev.json"
  [ "$(jq -n --slurpfile s <(mo_gate_stages "$T/ev.json" '["action"]') '{required: ["quality"], stages: $s[0]}' | mo_decide | jq -c '[.decision, .trigger]')" = '["PAUSE","holdout_regression"]' ]

  # the same through the scripts: the gate pauses the record, and the promotion leaves it
  _run_setup
  echo '[]' > "$T/comments-41.json"
  _event 41 '{"step":"ab-dispatch","request":"onboarding-41-1","effort":"","sets":["dev-lead","deep-review"],"at":"2027-01-05T08:00:00Z"}'
  mkdir -p "$T/art/model-ab-evidence-900" "$T/art/model-ab-tokens-900"
  jq -n '{candidate_model: "claude-sonnet-5-6", incumbent_model: "claude-sonnet-5-5", candidate_effort: null, incumbent_effort: null, verdict: "regression", accepted: false,
    sets: [{skill: "dev-lead", outcome: "regression", candidate_score: 0, incumbent_score: 1, candidate_scored: true}, {skill: "deep-review", outcome: "pass", candidate_score: 1, incumbent_score: 1}]}' \
    > "$T/art/model-ab-evidence-900/model-ab-evidence.json"
  head -1 "$T/calls.jsonl" > "$T/art/model-ab-tokens-900/model-ab-tokens.jsonl"
  sed -i 's|echo .{"workflow_runs":.*|echo "{\\"workflow_runs\\":[{\\"id\\":900,\\"status\\":\\"completed\\",\\"conclusion\\":\\"failure\\",\\"html_url\\":\\"u\\",\\"display_title\\":\\"Model A/B: claude-sonnet-5-6 vs claude-sonnet-5-5 [onboarding-41-1]\\"}]}" ;;|' "$T/bin/gh"
  # the gates look for a shadow left on before anything else
  sed -i 's|^case "$\*" in$|&\n  "variable list"*) echo "[]" ;;|' "$T/bin/gh"
  MODEL_GATES_PAT=pat GATES_SWITCH_VALUE=true AGENTS_PAUSED="" SHADOW_MODEL_VALUE="" run bash "$ROOT/scripts/model-gates.sh"
  echo "$output"
  [ "$status" -eq 0 ]
  _paused
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "ab-dispatch ab-result pause:holdout_regression" ]
  _no_pr
  _no_tag_write
}

@test "negative control: a cost 30% above the incumbent ends in PAUSE, with no pull request and no channel moved" {
  _run_setup
  _price 2.6
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "ab-result gates-passed stage:pricing=pass stage:preflight=pass stage:cost=fail pause:cost_beyond_tolerance" ]
  _paused
  jq -r '.[-1].body' "$T/comments-41.json" | grep -q '30% more per call'
  _no_pr
  _no_tag_write
  # and it stays that way
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  _no_pr
}

# ── Before the pull request ──────────────────────────────────────────────────

@test "script: insufficient evidence waits, and says so once" {
  _run_setup
  rm -r "$T/art/model-preflight-900"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "ab-result gates-passed stage:pricing=pass stage:preflight=insufficient stage:cost=pass decision:WAIT" ]
  _no_pr
  run bash "$SCRIPT"
  [ "$(jq length "$T/comments-41.json")" -eq 6 ]
}

@test "script: token records that could not be read never promote" {
  _run_setup
  touch "$T/zip-fails"
  run bash "$SCRIPT"
  _no_pr
  [[ "$(_steps)" != *promotion-pr* ]]
}

@test "script: a price that changed since the evidence pauses" {
  _run_setup
  sed -i 's/| \$2 /| $3 /' "$T/page.md"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  _paused
  _no_pr
}

@test "script: no fallback that qualifies pauses for a human" {
  _run_setup
  jq '.tasks.action.claude = ["claude-sonnet-5-5"] | .tasks |= map_values(if .claude then .claude |= [.[0]] else . end) | .models |= map_values(.rate_limit_group = "sonnet-5.5-5.6")' "$AI_ENGINES_CONFIG" > "$T/cfg.json"
  AI_ENGINES_CONFIG="$T/cfg.json" run bash "$SCRIPT"
  echo "$output"
  [[ "$(_steps)" == *"pause:no_fallback_qualifies" ]]
  _no_pr
}

@test "script: a target task that runs another model by now waits" {
  _run_setup
  jq '.tasks.duck.claude = ["claude-sonnet-5"]' "$AI_ENGINES_CONFIG" > "$T/cfg.json"
  AI_ENGINES_CONFIG="$T/cfg.json" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "ab-result gates-passed decision:WAIT" ]
  _no_pr
}

@test "script: a record whose gates have not passed, a queued one and a needs-task one are left alone" {
  _run_setup
  echo '[]' > "$T/comments-41.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(jq length "$T/comments-41.json")" -eq 0 ]
  _event 41 '{"step":"gates-passed","tasks":["action","duck"]}'
  jq '.[0].labels += [{name: "model-onboarding:needs-task"}]' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  run bash "$SCRIPT"
  _no_pr
}

@test "script: between the daily runs nothing new is promoted, but an open pull request is followed" {
  _run_setup
  FULL_RUN=false run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  _no_pr
  run bash "$SCRIPT"
  jq 'map(.auto_merge = null)' "$T/prs.json" > "$T/p" && mv "$T/p" "$T/prs.json"
  FULL_RUN=false run bash "$SCRIPT"
  [ "$(grep -c 'pr merge 70 .*--auto ' "$GH_LOG")" -eq 2 ]
}

@test "script: a pull request whose comment failed is not opened twice" {
  _run_setup
  _event 41 '{"step":"stage","stage":"pricing","status":"pass","reason":"the merged price still matches its source"}'
  run bash "$SCRIPT"
  mg_events < "$T/comments-41.json" | grep -q promotion-pr
  jq 'map(select(.body | contains("promotion-pr") | not))' "$T/comments-41.json" > "$T/c" && mv "$T/c" "$T/comments-41.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'pr create' "$GH_LOG")" -eq 1 ]
  [[ "$(_steps)" == *promotion-pr ]]
}

@test "script: a baseline that is worked out again after a lifted pause goes on record" {
  _run_setup
  run bash "$SCRIPT"
  jq 'map(select(.body | contains("promotion-pr") | not))' "$T/comments-41.json" > "$T/c" && mv "$T/c" "$T/comments-41.json"
  echo '[]' > "$T/prs.json"
  _event 41 '{"step":"pause","trigger":"holdout_regression"}'
  # the same result, from other calls
  _calls claude-sonnet-5-5 40 2027-01-05
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  mg_events < "$T/comments-41.json" > "$T/ev.json"
  [ "$(jq -c '[.[] | select(.stage == "cost") | .baseline["pr-review/duck"].n]' "$T/ev.json")" = '[60,100]' ]
  [ "$(jq -r '.[-1].step' "$T/ev.json")" = promotion-pr ]
}

@test "script: a rate-limit sample among the token records does not stop a promotion" {
  _run_setup
  echo '{"kind":"rate_limit_sample","ts":"2027-01-05T12:00:00Z","engine":"claude","shape":"weekly","sample":"x","provenance":{"trusted":true,"run_id":5}}' >> "$T/calls.jsonl"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$(_steps)" == *promotion-pr ]]
}

@test "script: gates that passed for fewer tasks than the record has now are not enough" {
  _run_setup
  jq 'map(.body |= sub("\"tasks\":\\[\"action\",\"duck\"\\]"; "\"tasks\":[\"action\"]"))' "$T/comments-41.json" > "$T/c" && mv "$T/c" "$T/comments-41.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "ab-result gates-passed" ]
  _no_pr
}

# _retiring <model> — record 41 replaces that model, which retires.
_retiring() {
  jq --arg m "$1" 'map(if .number == 41 then .body |= sub("\"incumbent\":"; "\"retirement\":{\"models\":[\"\($m)\"],\"tasks\":[\"action\",\"duck\"],\"deadline\":\"2027-03-01\",\"pause\":null},\"incumbent\":") else . end)' \
    "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
}

@test "script: a record reopened for a retiring model is a new rollout with its own pull request" {
  _issue 41 claude-sonnet-5-6 sonnet claude-sonnet-5-5 "$AD"
  _retiring claude-sonnet-5-5
  # the first rollout, against an older incumbent, was finished
  _event 41 '{"incumbent":"claude-sonnet-5","step":"gates-passed","tasks":["action","duck"]}'
  _event 41 '{"incumbent":"claude-sonnet-5","step":"promotion-pr","pr":60}'
  _event 41 "{\"incumbent\":\"claude-sonnet-5\",\"step\":\"promotion-merged\",\"pr\":60,\"sha\":\"$SHA\",\"merged_at\":\"2026-12-01T00:00:00Z\"}"
  _event 41 '{"incumbent":"claude-sonnet-5","step":"promoted","tasks":["action","duck"]}'
  _run_setup
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_state)" = open ]
  [[ "$(_steps)" == *promotion-pr ]]
  grep -q 'pr create .*--head model-promotion/41-claude-sonnet-5-6-2 ' "$GH_LOG"
}

@test "script: the model that retires is not chosen as the fallback" {
  _run_setup
  # sed: the layout of the file must stay
  sed '/^    "claude-sonnet-5-5": {/,/^    }/s/"rate_limit_group": "[^"]*"/"rate_limit_group": "own"/' "$AI_ENGINES_CONFIG" > "$T/cfg.json"
  printf '| Claude Sonnet 5.6 | 1 | 2 | 3 |\n| Claude Sonnet 5.5 | 1 | 2 | 3 |\n' > "$T/limits.md"
  export AI_ENGINES_CONFIG="$T/cfg.json"
  # without a retirement the incumbent is the fallback
  run bash "$SCRIPT"
  [ "$(jq -r '.tree[0].content' "$T/sent/tree.json" | jq -c .tasks.action.claude)" = '["claude-sonnet-5-6","claude-sonnet-5-5"]' ]
  jq 'map(select(.body | contains("promotion-pr") | not))' "$T/comments-41.json" > "$T/c" && mv "$T/c" "$T/comments-41.json"
  echo '[]' > "$T/prs.json"
  _retiring claude-sonnet-5-5
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.tree[0].content' "$T/sent/tree.json" | jq -c .tasks.action.claude)" = '["claude-sonnet-5-6","claude-sonnet-5"]' ]
}

@test "script: tasks on several retiring models are promoted once a person took the pause off, each priced against its own model" {
  _run_setup
  # duck runs Sonnet 5, which retires
  export AI_ENGINES_CONFIG="$T/cfg.json"
  sed '/^    "duck": {/,/^    }/s/"claude-sonnet-5-5"/"claude-sonnet-5"/' "$ROOT/tests/dev-lead/fixtures/ai-engines.json" > "$T/cfg.json"
  _calls claude-sonnet-5 60 2027-01-05
  # without the retirement the evidence does not apply
  run bash "$SCRIPT"
  [[ "$(_steps)" == *decision:WAIT ]]
  jq 'map(if .number == 41 then .body |= sub("\"incumbent\":"; "\"retirement\":{\"models\":[\"claude-sonnet-5\"],\"tasks\":[\"duck\"],\"deadline\":null,\"pause\":\"retirement_several_incumbents\"},\"incumbent\":") else . end)' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$(_steps)" == *promotion-pr ]]
  mg_events < "$T/comments-41.json" | jq -e '[.[] | select(.stage == "cost")] | last | .baseline["pr-review/duck"] | .n == 60 and (.rates | length) > 0'
  grep -qF 'in place of `claude-sonnet-5`, `claude-sonnet-5-5`' "$T/sent/pr.md"
}

@test "script: a retiring model that is much cheaper than the new one stops the promotion" {
  _run_setup
  sed '/^    "duck": {/,/^    }/s/"claude-sonnet-5-5"/"claude-sonnet-5"/' "$ROOT/tests/dev-lead/fixtures/ai-engines.json" > "$T/cfg.json"
  export AI_ENGINES_CONFIG="$T/cfg.json"
  printf 'claude-sonnet-5\t2026-12-01\t0.50\t0.05\t0.60\t2.50\n' >> "$T/prices.tsv"
  _calls claude-sonnet-5 60 2027-01-05
  jq 'map(if .number == 41 then .body |= sub("\"incumbent\":"; "\"retirement\":{\"models\":[\"claude-sonnet-5\"],\"tasks\":[\"duck\"],\"deadline\":null,\"pause\":null},\"incumbent\":") else . end)' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  run bash "$SCRIPT"
  echo "$output"
  [[ "$(_steps)" == *"pause:cost_beyond_tolerance" ]]
  jq -r '.[-1].body' "$T/comments-41.json" | grep -q 'pr-review/duck would cost 300% more'
  _no_pr
}

@test "script: a record that is queued again holds its open pull request" {
  _run_setup
  run bash "$SCRIPT"
  _issue 40 claude-opus-5-7 opus claude-sonnet-5-5 "$AD"
  jq 'map(if .number == 41 then .labels += [{name: "model-onboarding:queued"}] else . end)' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  FULL_RUN=false run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.[0] | [.auto_merge, .draft]' "$T/prs.json")" = '[null,true]' ]
}

# ── The switches (AC 4) ──────────────────────────────────────────────────────

@test "script: off by default and under the kill switch: nothing is read as state, promoted, closed or started" {
  _run_setup
  _issue 42 claude-opus-5-7 opus claude-opus-5-6 '["deep"]' queued
  local before; before="$(cat "$T/issues.json" "$T/comments-41.json")"
  PROMOTION_SWITCH_VALUE="" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Off:"* ]]
  KILL_SWITCH_VALUE=true run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"kill switch"* ]]
  [ "$(cat "$T/issues.json" "$T/comments-41.json")" = "$before" ]
  [ "$(grep -vc 'pr list' "$GH_LOG")" -eq 0 ]
}

@test "script: the kill switch takes auto-merge off an open promotion, dequeues it and makes it a draft; lifting it undoes that" {
  _run_setup
  run bash "$SCRIPT"
  jq 'map(.queued = true)' "$T/prs.json" > "$T/p" && mv "$T/p" "$T/prs.json"
  KILL_SWITCH_VALUE=true run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.[0] | [.auto_merge, .queued, .draft]' "$T/prs.json")" = '[null,false,true]' ]
  # held already: nothing more to do
  : > "$GH_LOG"
  KILL_SWITCH_VALUE=true run bash "$SCRIPT"
  [ "$(grep -vc 'pr list' "$GH_LOG")" -eq 0 ]
  run bash "$SCRIPT"
  # Dequeued at this head: mq_auto_merge_gate keeps auto-merge off, but the draft is lifted.
  [ "$(jq -c '.[0] | [.auto_merge, .draft]' "$T/prs.json")" = '[null,false]' ]
}

@test "script: a queued pull request without auto-merge is held too" {
  _run_setup
  run bash "$SCRIPT"
  jq 'map(.queued = true | .auto_merge = null | .autoMergeRequest = null)' "$T/prs.json" > "$T/p" && mv "$T/p" "$T/prs.json"
  KILL_SWITCH_VALUE=true run bash "$SCRIPT"
  [ "$(jq -c '.[0] | [.queued, .draft]' "$T/prs.json")" = '[false,true]' ]
}

@test "script: a record paused by hand holds its open pull request; other pull requests are not touched" {
  _run_setup
  run bash "$SCRIPT"
  jq '. + [.[0] | .number = 71 | .headRefName = "model-promotion/410-x"] | . + [.[0] | .number = 72 | .headRefName = "feature"]' "$T/prs.json" > "$T/p" && mv "$T/p" "$T/prs.json"
  jq '.[0].labels += [{name: "model-onboarding:paused"}]' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  _issue 410 claude-opus-5-7 opus claude-opus-5-6 '["deep"]'
  : > "$GH_LOG"
  FULL_RUN=false run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  grep -q 'pr ready 70 .*--undo' "$GH_LOG"
  ! grep -qE 'pr (ready|merge) 7[12]' "$GH_LOG" || false
}

@test "script: a record that was closed holds its open pull request, and reopening it undoes that" {
  _run_setup
  run bash "$SCRIPT"
  [ "$(jq -c '.[0] | [.auto_merge, .draft]' "$T/prs.json")" = '[{},false]' ]
  jq 'map(if .number == 41 then .state = "closed" else . end)' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  jq 'map(.queued = true)' "$T/prs.json" > "$T/p" && mv "$T/p" "$T/prs.json"
  : > "$GH_LOG"
  FULL_RUN=false run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.[0] | [.auto_merge, .queued, .draft]' "$T/prs.json")" = '[null,false,true]' ]
  jq 'map(if .number == 41 then .state = "open" else . end)' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  FULL_RUN=false run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  # It was dequeued at this head, so the merge-queue gate does not arm it again.
  [ "$(jq -c '.[0] | [.auto_merge, .draft]' "$T/prs.json")" = '[null,false]' ]
}

@test "script: a pull request that was never queued is armed again when its record is reopened" {
  _run_setup
  run bash "$SCRIPT"
  jq 'map(if .number == 41 then .state = "closed" else . end)' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  FULL_RUN=false run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.[0] | [.auto_merge, .draft]' "$T/prs.json")" = '[null,true]' ]
  jq 'map(if .number == 41 then .state = "open" else . end)' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  FULL_RUN=false run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.[0] | [.auto_merge, .draft]' "$T/prs.json")" = '[{},false]' ]
}

# Each is a way for a pull request to have no active record. The second one, of issue 43, shows
# that they are all held, and that the active record 44 keeps its own.
@test "script: every promotion pull request without an active record is held" {
  _run_setup
  run bash "$SCRIPT"
  _issue 43 claude-opus-5-7 opus claude-opus-5-6 '["deep"]'
  _issue 44 claude-haiku-5-5 haiku claude-haiku-4-5 '["triage"]'
  jq '. + [.[0] | .number = 71 | .headRefName = "model-promotion/43-x"] + [.[0] | .number = 72 | .headRefName = "model-promotion/44-x"]' "$T/prs.json" > "$T/prs.start"
  cp "$T/issues.json" "$T/issues.start"
  local case want
  while IFS='|' read -r case want; do
    cp "$T/prs.start" "$T/prs.json"
    jq "$case" "$T/issues.start" > "$T/issues.json"
    FULL_RUN=false run bash "$SCRIPT"
    echo "$case: $output"
    [ "$status" -eq "$want" ]
    [ "$(jq -c 'map([.number, .auto_merge, .draft])' "$T/prs.json")" = '[[70,null,true],[71,null,true],[72,{},false]]' ]
  done <<'EOF'
map(if .number != 44 then .state = "closed" else . end)|0
map(if .number != 44 then .labels += [{name: "model-onboarding:needs-task"}] else . end)|0
map(select(.number == 44))|0
map(if .number != 44 then .body = "no marker" else . end)|0
map(if .number != 44 then .state = "closed" else .body = "<!-- model-onboarding-record: {broken -->" end)|1
EOF
}

@test "script: a branch that is not model-promotion/<issue>-... is not held" {
  _run_setup
  run bash "$SCRIPT"
  jq '. + [.[0] | .number = 71 | .headRefName = "model-promotion/manual-fix"] + [.[0] | .number = 72 | .headRefName = "model-promotion/41"]' "$T/prs.json" > "$T/p" && mv "$T/p" "$T/prs.json"
  : > "$GH_LOG"
  KILL_SWITCH_VALUE=true run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  FULL_RUN=false KILL_SWITCH_VALUE="" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  ! grep -qE 'pr (ready|merge) 7[12]' "$GH_LOG" || false
}

@test "script: with no record on hold, no other pull request is held" {
  _run_setup
  _issue 410 claude-opus-5-7 opus claude-opus-5-6 '["deep"]'
  run bash "$SCRIPT"
  jq '. + [.[0] | .number = 71 | .headRefName = "model-promotion/410-x"]' "$T/prs.json" > "$T/p" && mv "$T/p" "$T/prs.json"
  : > "$GH_LOG"
  FULL_RUN=false run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  ! grep -qE -- '--undo|--disable-auto' "$GH_LOG" || false
}

@test "script: a hold that failed is an error" {
  _run_setup
  run bash "$SCRIPT"
  touch "$T/hold-fails"
  KILL_SWITCH_VALUE=true run bash "$SCRIPT"
  [ "$status" -eq 1 ]
}

@test "script: a pause is recorded even when the pull requests could not be held" {
  _run_setup
  _price 2.6
  sed -i 's/^  "pr list"\*) .*/  "pr list"*) exit 1 ;;/' "$T/bin/gh"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$(_steps)" == *"pause:cost_beyond_tolerance" ]]
  _paused
}

# ── After the merge (AC 3, 7) ────────────────────────────────────────────────

@test "script: the merge is recorded, and next without the change waits for the first sweep" {
  _run_setup
  run bash "$SCRIPT"
  jq 'map(.state = "closed" | .merged = true | .merge_commit_sha = .head.sha | .merged_at = "2027-01-06T09:00:00Z")' "$T/prs.json" > "$T/p" && mv "$T/p" "$T/prs.json"
  jq '.tasks.action.claude = ["claude-sonnet-5-6","claude-sonnet-5"] | .tasks.duck.claude = ["claude-sonnet-5-6"]' "$AI_ENGINES_CONFIG" > "$T/cfg.json"
  AI_ENGINES_CONFIG="$T/cfg.json" FULL_RUN=false run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$(_steps)" == *"promotion-pr promotion-merged decision:WAIT" ]]
}

@test "script: next still without the change after two sweeps pauses and hands over to the rollback" {
  _run_setup
  _merged
  # an unscheduled, a failed and an older sweep do not count: only these two do
  echo '[{"created_at":"2027-01-05T01:00:00Z","conclusion":"success"},{"created_at":"2027-01-06T04:33:00Z","conclusion":"success"},{"created_at":"2027-01-06T08:33:00Z","conclusion":"failure"}]' > "$T/sweeps.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(_steps)" == *"decision:WAIT" ]]
  jq '. + [{created_at: "2027-01-06T12:33:00Z", conclusion: "success"}]' "$T/sweeps.json" > "$T/s" && mv "$T/s" "$T/sweeps.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(_steps)" == *"pause:infra_failure_after_retries" ]]
  _paused
  jq -r '.[-1].body' "$T/comments-41.json" | grep -q 'already merged.*#2129'
  grep -q 'event=schedule' "$GH_LOG"
  _no_tag_write
}

# _sweep <time...> — successful scheduled sweeps of the Release Manager that began then.
_sweep() {
  local t
  for t in "$@"; do
    jq --arg t "$t" '. + [{created_at: $t, conclusion: "success"}]' "$T/sweeps.json" > "$T/s" && mv "$T/s" "$T/sweeps.json"
  done
}
_lift() { jq 'map(.labels |= map(select(.name != "model-onboarding:paused")))' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"; }
_pauses() { _steps | grep -o 'pause:infra_failure_after_retries' | wc -l; }

# _lost — merged, and paused after two sweeps because no `next` holds the change.
_lost() {
  _run_setup
  _merged
  _sweep 2027-01-06T04:33:00Z 2027-01-06T08:33:00Z
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_pauses)" -eq 1 ]
  _paused
}

@test "script: after a lifted pause next gets two further sweeps, then the rollout pauses again (#3194)" {
  _lost
  _lift
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  ! _paused || false
  [[ "$(_steps)" == *"pause:infra_failure_after_retries resumed decision:WAIT" ]]
  # one more sweep is not enough, and the count does not start again at every run
  _sweep 2027-01-08T12:33:00Z
  MODEL_GATES_NOW=2027-01-08T12:40:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  ! _paused || false
  [ "$(_steps | grep -o resumed | wc -l)" -eq 1 ]
  _sweep 2027-01-08T16:33:00Z
  MODEL_GATES_NOW=2027-01-08T16:40:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_pauses)" -eq 2 ]
  _paused
  # the second lift gives the same time as the first
  _lift
  MODEL_GATES_NOW=2027-01-08T20:40:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  ! _paused || false
  [ "$(_pauses)" -eq 2 ]
}

@test "script: sweeps that ran while the rollout was paused do not count after the lift (#3194)" {
  _lost
  _sweep 2027-01-08T12:33:00Z 2027-01-08T16:33:00Z 2027-01-08T20:33:00Z
  MODEL_GATES_NOW=2027-01-08T20:40:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(_steps)" == *"pause:infra_failure_after_retries" ]]
  _lift
  MODEL_GATES_NOW=2027-01-09T00:30:00Z run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  ! _paused || false
  [ "$(_pauses)" -eq 1 ]
}

@test "script: a lifted pause goes on as usual when next holds the change by then (#3194)" {
  _lost
  touch "$T/on/dev-lead-v1-next" "$T/on/pr-review-v1-next"
  _lift
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  ! _paused || false
  [[ "$(_steps)" == *"pause:infra_failure_after_retries ring:dev-lead/next ring:pr-review/next canary:"* ]]
  [[ "$(_steps)" != *resumed* ]]
}

@test "script: a resume that could not be recorded fails the run and pauses nothing (#3194)" {
  _lost
  _lift
  touch "$T/comment-fails"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  ! _paused || false
}

@test "script: each ring move is recorded and judged; too few calls is insufficient" {
  _run_setup
  _merged next
  _calls claude-sonnet-5-6 10 2027-01-07
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$(_steps)" == *"ring:dev-lead/next ring:pr-review/next canary:dev-lead/next=insufficient canary:pr-review/next=insufficient decision:WAIT" ]]
  # the sample fills up: the same channel now passes, and the moves are not repeated
  _calls claude-sonnet-5-6 45 2027-01-07
  run bash "$SCRIPT"
  [[ "$(_steps)" == *"decision:WAIT canary:dev-lead/next=pass canary:pr-review/next=pass" ]]
  [ "$(_steps | grep -o 'ring:[^ ]*next' | wc -l)" -eq 2 ]
}

@test "script: a canary 30% dearer on real traffic pauses, and nothing moves a channel" {
  _run_setup
  _merged next
  _calls claude-sonnet-5-6 60 2027-01-07 13000
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(_steps)" == *"canary:dev-lead/next=fail pause:cost_beyond_tolerance" ]]
  _paused
  _no_tag_write
}

@test "script: a cost that a person accepted after the merge does not pause the canary again, a latency does" {
  _run_setup
  _merged next
  _event 41 '{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-06T12:00:00Z"}'
  _calls claude-sonnet-5-6 60 2027-01-07 13000
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$(_steps)" == *"canary:dev-lead/next=pass"* ]]
  ! _paused || false
  # what was not accepted still counts, on the next channel
  touch "$T/on/dev-lead-v1-ring0"
  _calls claude-sonnet-5-6 200 2027-01-07 13000 9000
  run bash "$SCRIPT"
  echo "$output"
  [[ "$(_steps)" == *"canary:dev-lead/ring0=fail pause:latency_beyond_tolerance" ]]
}

@test "script: a slower model pauses, and calls from before the merge do not count" {
  _run_setup
  _merged next
  _calls claude-sonnet-5-6 60 2027-01-05 10000 9000
  run bash "$SCRIPT"
  [[ "$(_steps)" != *pause* ]]
  _calls claude-sonnet-5-6 60 2027-01-07 10000 1200
  run bash "$SCRIPT"
  [[ "$(_steps)" == *"pause:latency_beyond_tolerance" ]]
}

@test "script: stable for only one agent stays open; stable for all, judged there, is closed as completed" {
  _run_setup
  _merged next ring0 ring1
  touch "$T/on/pr-review-v1-stable"
  _calls claude-sonnet-5-6 60 2027-01-07
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_state)" = open ]
  jq -r '.[-1].body' "$T/comments-41.json" | grep -q "stable needs a maintainer's confirmation"
  touch "$T/on/dev-lead-v1-stable"
  FULL_RUN=false run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_state)" = closed:completed ]
  [[ "$(_steps)" == *promoted ]]
  jq -r '.[-1].body' "$T/comments-41.json" > "$T/end.md"
  grep -qF '**Finished.** `claude-sonnet-5-6` is the current model' "$T/end.md"
  grep -q '\$3.00' "$T/end.md"
  _no_tag_write
}

@test "script: a paused record on stable everywhere is not closed" {
  _run_setup
  _merged next ring0 ring1 stable
  _calls claude-sonnet-5-6 60 2027-01-07
  jq '.[0].labels += [{name: "model-onboarding:paused"}]' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_state)" = open ]
}

@test "script: a merged change that was reverted waits, and is not closed" {
  _run_setup
  _merged next ring0 ring1 stable
  AI_ENGINES_CONFIG="$ROOT/tests/dev-lead/fixtures/ai-engines.json" run bash "$SCRIPT"
  [ "$(_state)" = open ]
  [[ "$(_steps)" == *decision:WAIT ]]
}

# ── The queue, through the script (AC 8, 9) ──────────────────────────────────

# _queue_setup — 41 is finished and closes; 42 is queued behind it.
_queue_setup() {
  _issue 41 claude-sonnet-5-6 sonnet claude-sonnet-5-5 "$AD"
  _issue 42 claude-sonnet-5-7 sonnet claude-sonnet-5-5 "$AD" queued
  _run_setup
  _merged next ring0 ring1 stable
  _calls claude-sonnet-5-6 60 2027-01-07
  jq -n '{data: [{id: "claude-sonnet-5-6", line: "sonnet", created_at: "2026-12-01T00:00:00Z"}, {id: "claude-sonnet-5-7", line: "sonnet", created_at: "2026-12-20T00:00:00Z"},
    {id: "claude-haiku-4-5-20251001", line: "haiku", created_at: "2025-10-01T00:00:00Z"}, {id: "claude-opus-5-6", line: "opus", created_at: "2026-12-10T00:00:00Z"},
    {id: "claude-fable-5-2", line: "fable", created_at: "2026-10-01T00:00:00Z"}], has_more: false, last_id: "claude-fable-5-2"}' > "$T/models-page.json"
}

@test "script: right after a close, also between the daily runs, the queued model starts with today's facts" {
  _queue_setup
  FULL_RUN=false run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_state 41)" = closed:completed ]
  jq -r '.[1].body' "$T/issues.json" | grep -qF '| Incumbent | `claude-sonnet-5-6` |'
  [ "$(md_records < "$T/issues.json" | jq -r '.[1].incumbent')" = claude-sonnet-5-6 ]
  [ "$(jq -c '.[1].labels | map(.name)' "$T/issues.json")" = '["model-onboarding"]' ]
  jq -r '.[-1].body' "$T/comments-42.json" | grep -q 'Rechecked.*claude-sonnet-5-6'
}

@test "script: a model list that cannot be read leaves the record queued and fails with a clear error" {
  _queue_setup
  rm "$T/models-page.json"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"stays queued"* ]]
  jq -e '.[1].labels | any(.name == "model-onboarding:queued")' "$T/issues.json"
  [ ! -e "$T/comments-42.json" ]
}

@test "script: one provider's list that cannot be read does not hold up the other's queue (#2131)" {
  _queue_setup
  _issue 43 gemini-9-flash flash gemini-3.8-flash '["triage"]' queued
  jq '.[-1].body |= sub("\"provider\":\"claude\""; "\"provider\":\"gemini\"")' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  # no GOOGLE_API_KEY, so the Gemini list cannot be read
  GOOGLE_API_KEY="" run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 1 ]
  [ "$(jq -c '.[1].labels | map(.name)' "$T/issues.json")" = '["model-onboarding"]' ]
  jq -e '.[2].labels | any(.name == "model-onboarding:queued")' "$T/issues.json"
}

@test "script: a superseded queued record is closed as not planned" {
  _queue_setup
  jq '.data |= map(select(.id != "claude-sonnet-5-7"))' "$T/models-page.json" > "$T/m" && mv "$T/m" "$T/models-page.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_state 42)" = "closed:not planned" ]
}

@test "script: a rolled-back record that keeps its label blocks the queue, though it is closed" {
  _queue_setup
  jq '.[0] |= (.state = "closed" | .labels += [{name: "model-onboarding:paused"}])' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  jq -e '.[1].labels | any(.name == "model-onboarding:queued")' "$T/issues.json"
}

@test "script: the kill switch stops the close and the start as well" {
  _queue_setup
  local before; before="$(cat "$T/issues.json")"
  KILL_SWITCH_VALUE=true run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/issues.json")" = "$before" ]
}

# ── The workflow ─────────────────────────────────────────────────────────────

@test "workflow: the promote job runs last, alone on the 4-hourly schedule, with its switches and only the permissions it needs" {
  yq -o=json . "$ROOT/.github/workflows/model-detection.yml" > "$T/wf.json" 2>/dev/null || yq . "$ROOT/.github/workflows/model-detection.yml" > "$T/wf.json"
  local cron='51 */4 * * *'
  jq -e --arg c "$cron" '(.on // .["true"]).schedule | map(.cron) | index($c) != null' "$T/wf.json"
  jq -e --arg c "github.event.schedule != '$cron'" '[.jobs.detect, .jobs.price, .jobs.fallback, .jobs.gate] | all(.if | contains($c))' "$T/wf.json"
  jq -e '.jobs.promote | .needs == "gate" and .if == "${{ !cancelled() }}" and .permissions == {contents: "read", issues: "write", actions: "read"}' "$T/wf.json"
  jq -e --arg c "\${{ github.event.schedule != '$cron' }}" '.jobs.promote.steps[-1] | .run == "bash scripts/model-promote.sh"
    and .env.GH_TOKEN == "${{ github.token }}" and .env.FULL_RUN == $c
    and .env.PROMOTION_SWITCH_VALUE == "${{ vars.MODEL_ONBOARDING_PROMOTION }}"
    and .env.KILL_SWITCH_VALUE == "${{ vars[steps.policy.outputs.kill_switch] }}"' "$T/wf.json"
  [ "$(bash "$SCRIPT" policy)" = "kill_switch=$(jq -r .kill_switch.repository_variable "$T/policy.json")" ]
}
