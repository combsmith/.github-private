#!/usr/bin/env bats
# Tests for the quality gate, shadow and spend steps of model onboarding (#2127, epic #2113):
#   scripts/lib/model-gates.sh  the pure functions
#   scripts/model-gates.sh      the I/O around them, with `gh` stubbed
#   .github/workflows/model-detection.yml  the job that runs it
#
# Run with: bats tests/test_model_gates.bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  SCRIPT="$ROOT/scripts/model-gates.sh"
  T="$BATS_TEST_TMPDIR"; export T
  # shellcheck source=scripts/lib/model-gates.sh
  source "$ROOT/scripts/lib/model-gates.sh"
  yq -o=json . "$ROOT/config/model-rollout-policy.yml" > "$T/policy.json" 2>/dev/null \
    || yq . "$ROOT/config/model-rollout-policy.yml" > "$T/policy.json"
}

# ── Plan and cap ─────────────────────────────────────────────────────────────

@test "plan: a sonnet rollout (action and duck) runs dev-lead and deep-review at the CLI default, under 25 USD" {
  [ "$(mg_plan "$T/policy.json" '["action","duck"]')" = '[{"effort":"","tasks":["action","duck"],"sets":["dev-lead","deep-review"]}]' ]
  [ "$(mg_cap "$T/policy.json" '["action","duck"]')" = 25 ]
}

@test "plan: an opus rollout runs the union of its sets once, at high effort" {
  [ "$(mg_plan "$T/policy.json" '["deep","audit","single"]')" = '[{"effort":"high","tasks":["deep","audit","single"],"sets":["deep-review","security-lead"]}]' ]
  [ "$(mg_cap "$T/policy.json" '["deep","audit","single"]')" = 100 ]
}

@test "plan: tasks that run at different efforts get one A/B per effort, and the smallest cap" {
  [ "$(mg_plan "$T/policy.json" '["triage","deep"]' | jq -c 'map([.effort, .sets])')" = '[["",["triage"]],["high",["deep-review"]]]' ]
  [ "$(mg_cap "$T/policy.json" '["deep","triage"]')" = 25 ]
}

@test "plan: a task the policy names no set for is refused" {
  run mg_plan "$T/policy.json" '["fable"]'
  [ "$status" -ne 0 ]
  run mg_plan "$T/policy.json" '[]'
  [ "$status" -ne 0 ]
}

@test "cap: a rollout whose tasks all lack a cap has none" {
  [ "$(mg_cap "$T/policy.json" '["duck"]')" = null ]
}

@test "effort: the tasks planned at high are the ones engine.sh pins to high" {
  grep -qF "case \"\$tier\" in deep|audit|single) _effort_args=(--effort high) ;; esac" "$ROOT/scripts/engine.sh"
}

@test "plan: every set the policy names is a real held-out set the dispatcher accepts" {
  local sets
  sets="$(jq -r '[.quality_gate.sets_by_task[][]] | unique | join(" ")' "$T/policy.json")"
  run bash "$ROOT/scripts/evals/model-ab-dispatch.sh" --validate-only --toolless-persona-sets \
    --candidate c --incumbent i --sets "$sets"
  [ "$status" -eq 0 ]
}

# ── The A/B verdict ──────────────────────────────────────────────────────────

# _ab <verdict> [jq edit] — evidence as model-ab.sh writes it, for a triage A/B.
_ab() {
  jq -n --arg v "$1" '{candidate_model: "claude-new", incumbent_model: "claude-old", candidate_effort: null, incumbent_effort: null,
    judge_model: "claude-judge", verdict: $v, accepted: ($v == "accept"),
    sets: [{skill: "triage", candidate_score: 1, incumbent_score: 1, outcome: "pass",
      candidate_confusion: {false_approves: 0, false_escalates: 0, no_decision: 0},
      incumbent_confusion: {false_approves: 1, false_escalates: 0, no_decision: 0}}]}' | jq "${2:-.}" > "$T/evidence.json"
}
_want() {
  jq -n --argjson r "${1:-true}" '{candidate: "claude-new", incumbent: "claude-old", effort: "", sets: ["triage"], routing: $r}' > "$T/want.json"
}
# _verdict [conclusion] — the result word for $T/evidence.json.
_verdict() {
  [ -e "$T/want.json" ] || _want
  mg_ab_result "${1:-success}" "$T/want.json" "$T/evidence.json" | jq -r .result
}

@test "A/B: exit 0 with no more false approves than the incumbent passes" {
  _ab accept
  [ "$(_verdict)" = pass ]
  _ab accept '.sets[0].candidate_confusion.false_approves = 1'
  [ "$(_verdict)" = pass ]
}

@test "A/B: exit 1 is a regression" {
  _ab regression
  [ "$(_verdict failure)" = regression ]
}

@test "A/B: exit 2 is infra" {
  _ab infra
  [ "$(_verdict failure)" = infra ]
}

@test "A/B: a scored set next to a throttled one is infra, and a regression there still wins" {
  _want false
  _ab infra '.sets[0] |= (.outcome = "infra" | .incumbent_scored = false | .candidate_scored = true)'
  [ "$(_verdict failure)" = infra ]
  _ab regression '.sets[0].candidate_scored = true'
  [ "$(_verdict failure)" = regression ]
}

@test "A/B: an accept with more false approves than the incumbent is a regression on a routing tier only" {
  _ab accept '.sets[0].candidate_confusion.false_approves = 2'
  [ "$(_verdict)" = regression ]
  _want false
  [ "$(_verdict)" = pass ]
}

@test "A/B: an unanswered case is infra, even with no false approves" {
  _ab accept '.sets[0].candidate_confusion.no_decision = 1'
  [ "$(_verdict)" = infra ]
  _ab accept '.sets[0].candidate_confusion.no_decision = null'
  [ "$(_verdict)" = infra ]
  _ab accept 'del(.sets[0].candidate_confusion.no_decision)'
  [ "$(_verdict)" = infra ]
}

@test "A/B: null counts on either scored triage arm are infra" {
  _ab accept '.sets[0].candidate_confusion = null'
  [ "$(_verdict)" = infra ]
  _ab accept '.sets[0].incumbent_confusion = null'
  [ "$(_verdict)" = infra ]
  # null sorts below every number in jq, so a missing count must not read as "fewer"
  _ab accept '.sets[0].candidate_confusion.false_approves = null'
  [ "$(_verdict)" = infra ]
}

@test "A/B: more false approves than an incumbent that skipped cases is not called a regression" {
  _ab accept '.sets[0].candidate_confusion.false_approves = 2 | .sets[0].incumbent_confusion.no_decision = 1'
  [ "$(_verdict)" = infra ]
}

@test "A/B: more false approves than an incumbent that decided every case is a regression, whatever else is missing (#3062)" {
  _ab accept '.sets[0] |= (.candidate_confusion = {false_approves: 3, false_escalates: 0, no_decision: 1})'
  [ "$(_verdict)" = regression ]
  # another set was not scored: running it again cannot make triage better
  _ab infra '.sets[0].candidate_confusion = {false_approves: 3, false_escalates: 0, no_decision: 1}'
  [ "$(_verdict failure)" = regression ]
}

@test "A/B: a candidate that skipped cases with no more false approves stays infra (#3062)" {
  _ab accept '.sets[0].candidate_confusion = {false_approves: 1, false_escalates: 0, no_decision: 1}'
  [ "$(_verdict)" = infra ]
  _ab accept '.sets[0] |= (.candidate_confusion = {false_approves: 3, false_escalates: 0, no_decision: 1} | .incumbent_confusion.no_decision = 1)'
  [ "$(_verdict)" = infra ]
}

@test "A/B: matching an incumbent that skipped cases is not a pass" {
  _ab accept '.sets[0].incumbent_confusion = {false_approves: 0, false_escalates: 0, no_decision: 1}'
  [ "$(_verdict)" = infra ]
}

@test "A/B: evidence for another model, effort or set list never passes" {
  local edit
  for edit in '.candidate_model = "claude-x"' '.incumbent_model = "claude-x"' '.candidate_effort = "high"' \
              '.incumbent_effort = "low"' '.sets = []' '.sets[0].skill = "deep-review"'; do
    _ab accept "$edit"
    [ "$(_verdict)" = infra ]
  done
}

@test "A/B: no evidence is infra, or not_run when the job was skipped" {
  _want
  [ "$(mg_ab_result failure "$T/want.json" | jq -r .result)" = infra ]
  [ "$(mg_ab_result cancelled "$T/want.json" | jq -r .result)" = infra ]
  [ "$(mg_ab_result success "$T/want.json" | jq -r .result)" = not_run ]
  _ab accept
  [ "$(_verdict failure)" = infra ]
  echo 'not json' > "$T/evidence.json"
  [ "$(_verdict failure)" = infra ]
}

# ── The shadow verdict ───────────────────────────────────────────────────────

# _shadow [jq edit] — a report summary that meets every bar.
_shadow() {
  jq -n '{input: {complete: true}, candidates: [{model: "claude-new", effort: null, shadow_prs: 60, compared_prs: 60, compared_runs: 80,
    escalate_agreement: {agree: 76, total: 80, rate: 0.95},
    refusals: {refused: 0, answered: 80, rate: 0},
    incumbents: [{model: "claude-old", refusals: {refused: 0, answered: 80, rate: 0, recorded: true}}],
    confusion_matrix: {candidate_approve_incumbent_escalate: 1},
    deep_agreement: {candidate_approve_deep_escalate: 0},
    disagreements: [{type: "candidate-approve", deep: {decision: "approve"}}, {type: "candidate-escalate", deep: null}]}]}' \
    | jq "${1:-.}" > "$T/shadow.json"
}
_sresult() { mg_shadow_result "$T/policy.json" "$T/shadow.json" claude-new "${1:-}" claude-old | jq -r .result; }

@test "shadow: every bar met passes" {
  _shadow
  [ "$(_sresult)" = pass ]
  _shadow '.candidates[0] |= (.compared_prs = 50 | .shadow_prs = 50 | .escalate_agreement.rate = 0.9)'
  [ "$(_sresult)" = pass ]
}

@test "shadow: too few PRs is INSUFFICIENT, never a pass" {
  _shadow '.candidates[0].compared_prs = 49'
  [ "$(_sresult)" = insufficient ]
  _shadow '.candidates = []'
  [ "$(_sresult)" = insufficient ]
}

@test "shadow: an incomplete collection is INSUFFICIENT" {
  _shadow '.input.complete = false'
  [ "$(_sresult)" = insufficient ]
}

@test "shadow: runs whose effort was not recorded do not count" {
  _shadow '.candidates[0].effort_unknown = true'
  [ "$(_sresult)" = insufficient ]
}

@test "shadow: runs at another effort do not count" {
  _shadow
  [ "$(_sresult low)" = insufficient ]
  _shadow '.candidates[0].effort = "low"'
  [ "$(_sresult)" = insufficient ]
  [ "$(_sresult low)" = pass ]
}

@test "shadow: agreement below the bar is a regression" {
  _shadow '.candidates[0].escalate_agreement.rate = 0.899'
  [ "$(_sresult)" = regression ]
}

@test "shadow: a false approve confirmed by the deep review is a regression" {
  _shadow '.candidates[0] |= (.deep_agreement.candidate_approve_deep_escalate = 1 | .disagreements[0].deep.decision = "escalate")'
  [ "$(_sresult)" = regression ]
}

@test "shadow: a would-be false approve with no deep result is INSUFFICIENT" {
  _shadow '.candidates[0].disagreements[0].deep = null'
  [ "$(_sresult)" = insufficient ]
}

@test "shadow: the refusal trigger is 1% absolute or twice the incumbent" {
  _shadow '.candidates[0].refusals.rate = 0.011'
  [ "$(_sresult)" = refusal ]
  _shadow '.candidates[0] |= (.refusals.rate = 0.009 | .incumbents[0].refusals.rate = 0.004)'
  [ "$(_sresult)" = refusal ]
  _shadow '.candidates[0] |= (.refusals.rate = 0.009 | .incumbents[0].refusals.rate = 0.005)'
  [ "$(_sresult)" = pass ]
  # not measured: only the absolute bar applies
  _shadow '.candidates[0] |= (.refusals.rate = 0.009 | .incumbents[0].refusals.rate = null)'
  [ "$(_sresult)" = pass ]
}

@test "shadow: a candidate that refuses most PRs is a refusal, not too few PRs" {
  _shadow '.candidates[0] |= (.compared_prs = 5 | .refusals.rate = 0.9)'
  [ "$(_sresult)" = refusal ]
}

@test "shadow: one failed call does not spoil a window of min_prs pull requests (#3062)" {
  local failure
  for failure in timeout rate-limited error; do
    _shadow ".candidates[0] |= (.shadow_prs = 51 | .compared_prs = 50 | .outcomes = {ok: 50, \"$failure\": 1})"
    [ "$(_sresult)" = pass ]
  done
  # above shadow.max_failed_calls_pct
  _shadow '.candidates[0] |= (.shadow_prs = 53 | .compared_prs = 50 | .outcomes = {ok: 50, timeout: 3})'
  [ "$(_sresult)" = insufficient ]
}

@test "shadow: the limit for failed calls does not loosen the one for refusals and invalid JSON (#3062)" {
  _shadow '.candidates[0] |= (.outcomes = {ok: 50, "invalid-json": 1})'
  [ "$(_sresult)" = refusal ]
  _shadow '.candidates[0] |= (.outcomes = {ok: 50, refusal: 1} | .refusals.rate = 0.0196)'
  [ "$(_sresult)" = refusal ]
}

# ── The next step ────────────────────────────────────────────────────────────

# _next <jq edit> — the next action of a triage record with no history, edited.
_next() {
  jq -n '{paused: false, routing: true, cap: 25, max_infra_retries: 2, max_insufficient_windows: 2, live_spend_usd: 0, today: "2027-01-20", events: [],
    plan: [{effort: "", tasks: ["triage"], sets: ["triage"]}]}
    | def disp($n): {step: "ab-dispatch", request: $n, effort: "", sets: ["triage"], at: "2027-01-02T08:00:00Z"};
      def res($n; $r): {step: "ab-result", request: $n, effort: "", sets: ["triage"], result: $r, spend_usd: 1};
      def ab($n; $r): [disp($n), res($n; $r)];
      def start($end): {step: "shadow-start", effort: "", end: $end, at: "2027-01-05T08:00:00Z"};
      def sres($r): {step: "shadow-result", result: $r, spend_usd: 1};
      def pause: {step: "pause", trigger: "x"};
      '"$1" > "$T/state.json"
  mg_next < "$T/state.json" | jq -c "${2:-.action}"
}

@test "next: a new record starts its first A/B" {
  [ "$(_next . '[.action, .effort, .sets]')" = '["ab-dispatch","",["triage"]]' ]
}

@test "next: a dispatched A/B is checked, never dispatched twice" {
  [ "$(_next '.events = [disp("a")]' '[.action, .request]')" = '["ab-check","a"]' ]
}

@test "next: an infra result is run again within the limit, then pauses" {
  [ "$(_next '.events = ab("a"; "infra")')" = '"ab-dispatch"' ]
  [ "$(_next '.events = ab("a"; "infra") + ab("b"; "infra")')" = '"ab-dispatch"' ]
  [ "$(_next '.events = ab("a"; "infra") + ab("b"; "infra") + ab("c"; "infra")' '[.action, .trigger]')" = '["pause","infra_failure_after_retries"]' ]
}

@test "next: a skipped run costs no retry" {
  [ "$(_next '.events = ab("a"; "infra") + ab("b"; "infra") + ab("c"; "not_run")')" = '"ab-dispatch"' ]
}

@test "next: a regression pauses" {
  [ "$(_next '.events = ab("a"; "regression")' '[.action, .trigger]')" = '["pause","holdout_regression"]' ]
  [ "$(_next '.events = ab("a"; "pass") + [start("2027-01-10"), sres("regression")]' '[.action, .trigger]')" = '["pause","shadow_regression"]' ]
  [ "$(_next '.events = ab("a"; "pass") + [start("2027-01-10"), sres("refusal")]' '[.action, .trigger]')" = '["pause","refusal_or_error_rate_spike"]' ]
}

@test "next: a result whose spend is unknown pauses once, whatever it says" {
  [ "$(_next '.routing = false | .events = ab("a"; "pass") | .events[1].pause = "infra_failure_after_retries"' '[.action, .trigger]')" = '["pause","infra_failure_after_retries"]' ]
  [ "$(_next '.routing = false | .events = ab("a"; "pass") + [pause] | .events[1].pause = "infra_failure_after_retries"')" = '"done"' ]
  [ "$(_next '.events = ab("a"; "regression") | .events[1].pause = "infra_failure_after_retries"' .trigger)" = '"holdout_regression"' ]
}

@test "next: a paused record dispatches nothing, and an open shadow is stopped" {
  [ "$(_next '.paused = true')" = '"none"' ]
  [ "$(_next '.paused = true | .events = [disp("a")]')" = '"none"' ]
  [ "$(_next '.paused = true | .events = ab("a"; "pass") + [start("2027-01-30")]')" = '"shadow-stop"' ]
}

@test "next: after a pause is lifted the failed step runs again and earlier passes stand" {
  [ "$(_next '.events = ab("a"; "regression") + [pause]')" = '"ab-dispatch"' ]
  [ "$(_next '.events = ab("a"; "pass") + [start("2027-01-10"), sres("regression"), pause]')" = '"shadow-start"' ]
}

@test "next: a passing A/B that exhausts the cap pauses instead of finishing" {
  [ "$(_next '.routing = false | .cap = 25 | .events = ab("a"; "pass") + [{step: "ab-result", request: "x", effort: "", sets: ["a"], result: "pass", spend_usd: 30}] | .events[0].spend_usd = 30' '[.action, .trigger]')" = '["pause","budget_exhausted"]' ]
}

@test "shadow: invalid JSON answers count against the candidate, failed calls are insufficient" {
  _shadow '.candidates[0].outcomes = {ok: 50, "invalid-json": 50}'
  [ "$(_sresult)" = refusal ]
  _shadow '.candidates[0].outcomes = {ok: 50, timeout: 50}'
  [ "$(_sresult)" = insufficient ]
  _shadow '.candidates[0].outcomes = {ok: 100}'
  [ "$(_sresult)" = pass ]
}

@test "next: a routing tier needs shadow, another rollout is done after its A/B" {
  [ "$(_next '.events = ab("a"; "pass")' '[.action, .effort]')" = '["shadow-start",""]' ]
  [ "$(_next '.routing = false | .events = ab("a"; "pass")')" = '"done"' ]
  [ "$(_next '.routing = false | .events = ab("a"; "pass") + [{step: "gates-passed", tasks: ["triage"]}]')" = '"none"' ]
}

@test "next: what was measured against another incumbent is no evidence, for or against" {
  [ "$(_next '.incumbent = "new" | .routing = false | .events = (ab("a"; "pass") + [{step: "gates-passed", tasks: ["triage"]}] | map(.incumbent = "old"))')" = '"ab-dispatch"' ]
  [ "$(_next '.incumbent = "old" | .routing = false | .events = (ab("a"; "pass") + [{step: "gates-passed", tasks: ["triage"]}] | map(.incumbent = "old"))')" = '"none"' ]
  [ "$(_next '.incumbent = "new" | .events = (ab("a"; "regression") | map(.incumbent = "old"))')" = '"ab-dispatch"' ]
  [ "$(_next '.incumbent = "new" | .events = (ab("a"; "pass") + [start("2027-01-10"), sres("pass")] | map(.incumbent = "old")) + (ab("b"; "pass") | map(.incumbent = "new"))')" = '"shadow-start"' ]
  # an event that names no incumbent proves nothing about this one
  [ "$(_next '.incumbent = "new" | .routing = false | .events = ab("a"; "pass")')" = '"ab-dispatch"' ]
  # what it spent still counts, and a shadow against the old incumbent ends first
  [ "$(_next '.incumbent = "new" | .cap = 1 | .events = (ab("a"; "pass") | map(.incumbent = "old"))' .trigger)" = '"budget_exhausted"' ]
  [ "$(_next '.incumbent = "new" | .events = (ab("a"; "pass") + [start("2027-01-30")] | map(.incumbent = "old"))' '[.action, .reason]')" = '["shadow-stop","the incumbent of this rollout changed"]' ]
}

@test "next: a rollout that gains a task passes its gates again" {
  [ "$(_next '.routing = false | .plan[0].tasks = ["action", "duck"] | .events = ab("a"; "pass") + [{step: "gates-passed", tasks: ["action"]}]')" = '"done"' ]
}

@test "next: shadow carries the effort the triage A/B passed at" {
  [ "$(_next '.plan[0].effort = "low" | .events = (ab("a"; "pass") | map(.effort = "low"))' '[.action, .effort]')" = '["shadow-start","low"]' ]
}

@test "next: a pass for fewer sets than the plan does not count" {
  [ "$(_next '.plan[0].sets = ["triage", "deep-review"] | .events = ab("a"; "pass")')" = '"ab-dispatch"' ]
}

@test "next: the window runs through its end date and is judged the day after" {
  [ "$(_next '.events = ab("a"; "pass") + [start("2027-01-20")]')" = '"shadow-wait"' ]
  [ "$(_next '.events = ab("a"; "pass") + [start("2027-01-19")]')" = '"shadow-evaluate"' ]
}

@test "next: INSUFFICIENT opens another window, whose evidence starts at the first" {
  [ "$(_next '.events = ab("a"; "pass") + [start("2027-01-10"), sres("insufficient")]')" = '"shadow-start"' ]
  [ "$(_next '.events = ab("a"; "pass") + [start("2027-01-10"), sres("insufficient"), (start("2027-01-19") | .at = "2027-01-11T08:00:00Z")]' .since)" = '"2027-01-05T08:00:00Z"' ]
}

@test "next: inconclusive windows have a limit, then the rollout pauses (#3062)" {
  local two='[start("2027-01-10"), sres("insufficient"), start("2027-01-19"), sres("insufficient")]'
  [ "$(_next ".events = ab(\"a\"; \"pass\") + $two" '[.action, .trigger]')" = '["pause","shadow_inconclusive_after_windows"]' ]
  # the limit does not cut off a window that is open
  [ "$(_next ".max_insufficient_windows = 1 | .events = ab(\"a\"; \"pass\") + [start(\"2027-01-10\"), sres(\"insufficient\"), start(\"2027-01-30\")]")" = '"shadow-wait"' ]
  # a window that was stopped is not an inconclusive one, and a person can allow more
  [ "$(_next '.events = ab("a"; "pass") + [start("2027-01-10"), sres("insufficient"), start("2027-01-19"), sres("stopped")]')" = '"shadow-start"' ]
  [ "$(_next ".events = ab(\"a\"; \"pass\") + $two + [pause]")" = '"shadow-start"' ]
  # windows against another incumbent say nothing about this one
  [ "$(_next ".incumbent = \"new\" | .events = ($two | map(.incumbent = \"old\")) + (ab(\"b\"; \"pass\") | map(.incumbent = \"new\"))")" = '"shadow-start"' ]
}

@test "next: reaching the cap stops further runs with budget_exhausted" {
  [ "$(_next '.cap = 1 | .events = ab("a"; "infra")' '[.action, .trigger]')" = '["pause","budget_exhausted"]' ]
  [ "$(_next '.cap = 1 | .events = ab("a"; "pass")' '[.action, .trigger]')" = '["pause","budget_exhausted"]' ]
  # a running shadow is stopped first, then the record pauses
  [ "$(_next '.live_spend_usd = 24 | .events = ab("a"; "pass") + [start("2027-01-30")]')" = '"shadow-stop"' ]
  [ "$(_next '.live_spend_usd = 23.9 | .events = ab("a"; "pass") + [start("2027-01-30")]')" = '"shadow-wait"' ]
}

@test "next: a rollout with no cap pauses with budget_exhausted before any run" {
  [ "$(_next '.cap = null' '[.action, .trigger]')" = '["pause","budget_exhausted"]' ]
}

# ── Records of the pipeline ──────────────────────────────────────────────────

_comment() { jq -n --arg l "$1" --arg b "$2" '{user: {login: $l}, body: $b}'; }

@test "events: only the pipeline's own comments count" {
  local mark
  mark="$(mg_event_marker '{"step":"pause","trigger":"x"}')"
  { _comment "github-actions[bot]" "$mark"$'\ntext'; _comment mallory "$mark"; _comment "github-actions[bot]" "quoted: $mark"; } | jq -s . > "$T/c.json"
  [ "$(mg_events < "$T/c.json")" = '[{"step":"pause","trigger":"x"}]' ]
}

@test "events: a damaged marker fails instead of being skipped" {
  _comment "github-actions[bot]" '<!-- model-onboarding-step: {"step": -->' | jq -s . > "$T/c.json"
  run mg_events < "$T/c.json"
  [ "$status" -ne 0 ]
}

# _tokens <file> <model> [input tokens] [ts] — one priced record: Haiku 5.5 input is 0.10 USD/MTok.
_tokens() {
  jq -cn --arg m "$2" --argjson i "${3:-100000}" --arg ts "${4:-2027-01-06T00:00:00Z}" \
    '{ts: $ts, workflow: "x", tier: "triage-shadow", model: $m, input_tokens: $i, output_tokens: 0, provenance: {trusted: true, run_id: 1}}' >> "$1"
}

@test "spend: sums one model's priced records, or all of them, and fails on one with no price" {
  # shellcheck source=scripts/token_report.sh
  source "$ROOT/scripts/token_report.sh"
  mkdir "$T/j"
  _tokens "$T/j/a.jsonl" claude-haiku-5-5; _tokens "$T/j/a.jsonl" claude-haiku-5-5; _tokens "$T/j/a.jsonl" claude-opus-5-5
  [ "$(mg_spend "$T/j" claude-haiku-5-5)" = 0.020000 ]
  [ "$(mg_spend "$T/j")" = 0.420000 ]
  _tokens "$T/j/a.jsonl" nobody-1
  [ "$(mg_spend "$T/j" claude-haiku-5-5)" = 0.020000 ]
  run mg_spend "$T/j"
  [ "$status" -ne 0 ]
  run mg_spend "$T/j" nobody-1
  [ "$status" -ne 0 ]
  echo '{broken' >> "$T/j/a.jsonl"
  run mg_spend "$T/j" claude-haiku-5-5
  [ "$status" -ne 0 ]
}

@test "spend: a tier filter leaves out the model's ordinary records" {
  # shellcheck source=scripts/token_report.sh
  source "$ROOT/scripts/token_report.sh"
  mkdir "$T/j"
  _tokens "$T/j/a.jsonl" claude-haiku-5-5
  jq -cn '{ts: "2027-01-06T00:00:00Z", workflow: "x", tier: "triage", model: "claude-haiku-5-5", input_tokens: 100000, output_tokens: 0, provenance: {trusted: true, run_id: 1}}' >> "$T/j/a.jsonl"
  [ "$(mg_spend "$T/j" claude-haiku-5-5)" = 0.020000 ]
  [ "$(mg_spend "$T/j" claude-haiku-5-5 triage-shadow)" = 0.010000 ]
}

# ── The script ───────────────────────────────────────────────────────────────

# _setup_run <model> <incumbent> <tasks json> — one started record, issue 41, and a gh stub
# that keeps comments, labels, variables and runs as files.
_setup_run() {
  mkdir -p "$T/bin" "$T/art" "$T/vars"
  export GH_LOG="$T/gh.log"; : > "$GH_LOG"
  echo '[]' > "$T/comments.json"; echo '[]' > "$T/runs.json"
  jq -n --arg m "$1" --arg i "$2" --argjson t "$3" '[{number: 41, state: "open", labels: [{name: "model-onboarding"}],
    body: ("<!-- model-onboarding-record: " + ({provider: "claude", model: $m, line: "x", tasks: $t, incumbent: $i} | tojson) + " -->")}]' > "$T/issues.json"
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
arg() { local k="$1"; shift; while [ $# -gt 0 ]; do [ "$1" != "$k" ] || { echo "$2"; return; }; shift; done; }
case "$*" in
  *"/issues?labels="*) jq -c '[map(select(.state == "open"))]' "$T/issues.json" ;;
  *"/issues/41/comments"*) [ ! -e "$T/read-fails" ] || exit 1; jq -c '[.]' "$T/comments.json" ;;
  *"/issues/41") [ ! -e "$T/issue-gone" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }; jq -c '.[0]' "$T/issues.json" ;;
  *"/workflows/model-ab.yml/runs"*) jq -c '{workflow_runs: .}' "$T/runs.json" ;;
  *"/runs/"*"/artifacts"*) (cd "$T/art" && ls) | jq -Rn '{artifacts: [inputs | {name: ., expired: false}]}' ;;
  "run download"*) cp "$T/art/$(arg -n "$@")"/* "$(arg -D "$@")/" ;;
  "workflow run"*)
    [ ! -e "$T/dispatch-fails" ] || exit 1
    printf '%s\n' "$@" | sed -n 's/^request_id=//p' > "$T/request"
    jq --arg r "$(cat "$T/request")" '. + [{id: 900, status: "queued", conclusion: null, html_url: "https://github.com/o/r/actions/runs/900", display_title: "Model A/B [\($r)]"}]' \
      "$T/runs.json" > "$T/r" && mv "$T/r" "$T/runs.json" ;;
  "issue comment"*)
    [ ! -e "$T/comment-fails" ] || exit 1
    # the job is killed before it can write the comment
    if [ -e "$T/killed" ]; then rm "$T/killed"; kill -9 "$PPID"; exit 1; fi
    jq --rawfile b "$(arg --body-file "$@")" '. + [{user: {login: "github-actions[bot]"}, body: $b}]' "$T/comments.json" > "$T/c" && mv "$T/c" "$T/comments.json" ;;
  "issue edit"*"--add-label"*)
    jq --arg l "$(arg --add-label "$@")" '.[0].labels += [{name: $l}]' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json" ;;
  "issue edit"*"--remove-label"*)
    jq --arg l "$(arg --remove-label "$@")" '.[0].labels |= map(select(.name != $l))' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json" ;;
  "variable list"*) for f in "$T"/vars/*; do [ ! -e "$f" ] || jq -n --arg n "${f##*/}" --rawfile v "$f" '{name: $n, value: $v}'; done | jq -s . ;;
  "variable set"*)  printf '%s' "$(arg --body "$@")" > "$T/vars/$3" ;;
  "variable delete"*) rm "$T/vars/$3" ;;
  *"/actions/artifacts --paginate"*) if [ -e "$T/art-list.json" ]; then cat "$T/art-list.json"; else echo '{"artifacts":[]}'; fi ;;
  *"/actions/artifacts/"*"/zip"*)
    # one line in zip-fails is one download that fails
    if [ -s "$T/zip-fails" ]; then tail -n +2 "$T/zip-fails" > "$T/z"; mv "$T/z" "$T/zip-fails"; exit 1; fi
    cat "$T/shadow.zip"
    # zip-next is what the download after this one gets
    if [ -e "$T/zip-next" ]; then mv "$T/zip-next" "$T/shadow.zip"; fi ;;
esac
SH
  chmod +x "$T/bin/gh"
  export PATH="$T/bin:$PATH" GITHUB_REPOSITORY=o/r GITHUB_STEP_SUMMARY="$T/summary.md" GH_TOKEN=x MODEL_GATES_PAT=pat \
    GATES_SWITCH_VALUE=true KILL_SWITCH_VALUE="" AGENTS_PAUSED="" COLLECT_RETRY_DELAY=0 MODEL_GATES_NOW=2027-01-06T08:30:00Z
}

# _finish <conclusion> <verdict> [jq edit] — the dispatched run ends with that evidence.
_finish() {
  jq --arg c "$1" 'map(if .status == "queued" then .status = "completed" | .conclusion = $c else . end)' "$T/runs.json" > "$T/r" && mv "$T/r" "$T/runs.json"
  mkdir -p "$T/art/model-ab-evidence-900" "$T/art/model-ab-tokens-900"
  _ab "$2" "${3:-.}"
  jq --arg m "$MODEL" --arg i "$INC" '.candidate_model = $m | .incumbent_model = $i' "$T/evidence.json" > "$T/art/model-ab-evidence-900/model-ab-evidence.json"
  : > "$T/art/model-ab-tokens-900/model-ab-tokens.jsonl"
  _tokens "$T/art/model-ab-tokens-900/model-ab-tokens.jsonl" "$MODEL"
}

_haiku() { MODEL=claude-haiku-5-5 INC=claude-haiku-4-5-20251001; _setup_run "$MODEL" "$INC" '["triage"]'; }
_sonnet() { MODEL=claude-sonnet-5-6 INC=claude-sonnet-5-5; _setup_run "$MODEL" "$INC" '["action","duck"]'; }
_dispatches() { grep -c '^workflow run' "$GH_LOG" || true; }
_steps() { jq -c '[.[].body | capture("model-onboarding-step: (?<j>\\{.*?\\}) -->").j | fromjson | .step + (if .result then ":" + .result else "" end)]' "$T/comments.json"; }

@test "script: dispatches the A/B with the record's models, sets and a request id" {
  _sonnet
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_dispatches)" -eq 1 ]
  grep '^workflow run' "$GH_LOG" | grep -q -- "model-ab.yml .*--ref main .*candidate=$MODEL .*incumbent=$INC .*sets=dev-lead deep-review .*toolless_persona_sets=true"
  [ "$(_steps)" = '["ab-dispatch"]' ]
  # nothing more happens while the run is not finished
  run bash "$SCRIPT"
  [ "$(_dispatches)" -eq 1 ]
}

# _gemini <cap> — a priced Gemini record; both models have that daily cap.
_gemini() {
  MODEL=gemini-9-flash INC=gemini-8-flash
  _setup_run "$MODEL" "$INC" '["triage"]'
  jq '.[0].body |= sub("\"provider\":\"claude\""; "\"provider\":\"gemini\"")' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  cp "$ROOT/scripts/lib/model-pricing.tsv" "$T/prices.tsv"
  printf '%s\t2026-01-01\t1\t0.1\t1\t5\n' "$MODEL" "$INC" >> "$T/prices.tsv"
  printf '1\t%s\tpaid\t%s\t%s\t%s\n' "$MODEL" "$1" "$1" "$1" "$INC" "$1" "$1" "$1" > "$T/caps.tsv"
  export PRICING_TABLE="$T/prices.tsv" GEMINI_QUOTA_CAPS="$T/caps.tsv"
}

@test "script: a Gemini record dispatches a Gemini A/B, and a Claude one names no provider (#2131)" {
  _gemini 20
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  grep '^workflow run' "$GH_LOG" | grep -q -- "candidate=$MODEL .*incumbent=$INC .*provider=gemini"
  _sonnet
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_dispatches)" -eq 1 ]
  ! grep '^workflow run' "$GH_LOG" | grep -q 'provider=' || false
}

@test "script: a Gemini record whose cap is 0 pauses without a run (#2131)" {
  _gemini 0
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_dispatches)" -eq 0 ]
  jq -e '.[0].labels | any(.name == "model-onboarding:paused")' "$T/issues.json"
  jq -r '.[-1].body' "$T/comments.json" | grep -q 'provider_cannot_be_evaluated'
  jq -r '.[-1].body' "$T/comments.json" | grep -q 'gemini-quota-caps.tsv'
}

@test "script: a pass outside a routing tier records the run, the spend and the weak set, and is done" {
  _sonnet
  run bash "$SCRIPT"
  _finish success accept '.sets = [{skill: "dev-lead", candidate_score: 1, incumbent_score: 1}, {skill: "deep-review", candidate_score: 1, incumbent_score: 1}]'
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","gates-passed"]' ]
  jq -r '.[1].body' "$T/comments.json" > "$T/result.md"
  grep -q 'actions/runs/900' "$T/result.md"
  grep -q '\$0.20 of \$25.00' "$T/result.md"
  grep -q '`dev-lead` has only 2 cases.*canary' "$T/result.md"
  ! grep -q '`deep-review` has only' "$T/result.md" || false
  # and a finished record is left alone
  run bash "$SCRIPT"
  [ "$(jq length "$T/comments.json")" -eq 3 ]
}

@test "script: a regression names the failed cases, and counts the scored ones" {
  _sonnet
  run bash "$SCRIPT"
  _finish failure regression '.sets = [
    {skill: "dev-lead", candidate_score: 1, incumbent_score: 1, candidate_scored: true, incumbent_scored: true},
    {skill: "deep-review", candidate_score: 0.5, incumbent_score: 1, candidate_scored: true, incumbent_scored: true,
     candidate_cases: [{id: "deep-a", pass: true, score: 1}, {id: "deep-b", pass: false, score: 0.3, why: "said `approve` <!-- x --> @octocat\n| a ghp_'"$(printf 'a%.0s' {1..36})"'", answer: "{}"}],
     incumbent_cases: [{id: "deep-a", pass: true, score: 1}, {id: "deep-b", pass: true, score: 1}]}]'
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:regression","pause"]' ]
  jq -r '.[1].body' "$T/comments.json" > "$T/result.md"
  # two cases were scored; the file has more, which this A/B leaves out
  grep -qxF '| `deep-review` | 2 | 0.5 | 1 |' "$T/result.md"
  grep -qxF '| `dev-lead` | 2 | 1 | 1 |' "$T/result.md"
  grep -q '^- Candidate, `deep-b`, score 0.3: `said approve <!-- x --> @octocat | a \*\*\*REDACTED-GH-TOKEN\*\*\*`$' "$T/result.md"
  [ "$(grep -c '^- ' "$T/result.md")" -eq 1 ]
}

@test "the result text warns of a weak pass by the cases that were scored, not those in the file" {
  _ab accept '.sets = [{skill: "deep-review", candidate_score: 1, incumbent_score: 1, candidate_cases: null,
    incumbent_cases: [{id: "a", pass: true, score: 1}, {id: "b", pass: true, score: 1}]}]'
  run mg_ab_text '{"result":"pass","reason":"r","effort":"","sets":["deep-review"]}' "$T/evidence.json" '{"deep-review":13}' 5 "spend"
  [ "$status" -eq 0 ]
  [[ "$output" == *"| \`deep-review\` | 2 | 1 | 1 |"* ]] || false
  [[ "$output" == *"\`deep-review\` has only 2 cases, so this pass is weak evidence"* ]] || false
}

@test "script: the spend of an A/B counts the incumbent and the judge too" {
  _sonnet
  run bash "$SCRIPT"
  _finish failure regression
  _tokens "$T/art/model-ab-tokens-900/model-ab-tokens.jsonl" "$INC"
  _tokens "$T/art/model-ab-tokens-900/model-ab-tokens.jsonl" claude-sonnet-4-6
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  # 0.20 + 0.20 + 0.30
  jq -r '.[1].body' "$T/comments.json" | grep -q '\$0.70 of \$25.00'
}

@test "script: an A/B with a call that has no price is recorded with its spend unknown, and pauses" {
  _sonnet
  run bash "$SCRIPT"
  _finish failure infra
  _tokens "$T/art/model-ab-tokens-900/model-ab-tokens.jsonl" nobody-1
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:infra","pause"]' ]
  jq -r '.[1].body' "$T/comments.json" | grep -q 'could not be priced.*unknown and is not counted'
  jq -r '.[2].body' "$T/comments.json" | grep -q 'trigger `price_missing_from_source`'
  [ "$(_dispatches)" -eq 1 ]
}

# _lift — a person removes the pause label.
_lift() { jq '.[0].labels |= map(select(.name != "model-onboarding:paused"))' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"; }
_scored='.sets = [{skill: "dev-lead", candidate_score: 1, incumbent_score: 1, candidate_scored: true, incumbent_scored: true}, {skill: "deep-review", candidate_score: 1, incumbent_score: 1, candidate_scored: true, incumbent_scored: true}]'

@test "script: a pass that left no token log pauses, and is not paid for again when the pause is lifted" {
  _sonnet
  run bash "$SCRIPT"
  _finish success accept "$_scored"
  rm -r "$T/art/model-ab-tokens-900"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","pause"]' ]
  jq -r '.[2].body' "$T/comments.json" | grep -q 'left no token log.*unknown'
  _lift
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","pause","gates-passed"]' ]
  [ "$(_dispatches)" -eq 1 ]
}

@test "script: a regression that left no token log pauses as a regression" {
  _sonnet
  run bash "$SCRIPT"
  _finish failure regression "$_scored"
  rm -r "$T/art/model-ab-tokens-900"
  run bash "$SCRIPT"
  [ "$(_steps)" = '["ab-dispatch","ab-result:regression","pause"]' ]
  jq -r '.[2].body' "$T/comments.json" | grep -q 'trigger `holdout_regression`'
}

@test "script: an A/B that scored only some arms is dispatched again in full, within the limit" {
  _sonnet
  run bash "$SCRIPT"
  _finish failure infra "$_scored"' | .sets[0].incumbent_scored = false'
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:infra","ab-dispatch"]' ]
  jq -r '.[2].body' "$T/comments.json" | grep -q '"sets":\["dev-lead","deep-review"\]'
}

@test "script: an A/B that scored nothing and left no token log is dispatched again" {
  _sonnet
  run bash "$SCRIPT"
  _finish failure infra "$_scored"' | .sets[] |= (.candidate_scored = false | .incumbent_scored = false)'
  rm -r "$T/art/model-ab-tokens-900"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:infra","ab-dispatch"]' ]
}

@test "script: a cancelled A/B that left no evidence and no token log pauses with its spend unknown" {
  _sonnet
  run bash "$SCRIPT"
  _finish cancelled infra
  rm -r "$T/art/model-ab-tokens-900" "$T/art/model-ab-evidence-900"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:infra","pause"]' ]
  jq -r '.[2].body' "$T/comments.json" | grep -q 'trigger `infra_failure_after_retries`'
  [ "$(_dispatches)" -eq 1 ]
}

@test "script: runs that leave nothing at all are retried within the limit, then pause" {
  _haiku
  local n
  for n in 1 2 3; do
    run bash "$SCRIPT"
    jq 'map(if .status == "queued" then .status = "completed" | .conclusion = "failure" else . end)' "$T/runs.json" > "$T/r" && mv "$T/r" "$T/runs.json"
  done
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_dispatches)" -eq 3 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:infra","ab-dispatch","ab-result:infra","ab-dispatch","ab-result:infra","pause"]' ]
  jq -r '.[1].body' "$T/comments.json" | grep -q 'no token log, so its spend is not included'
  jq -r '.[6].body' "$T/comments.json" | grep -q 'trigger `infra_failure_after_retries`'
}

@test "script: a result is recorded even when a set's cases are gone by then" {
  _sonnet
  run bash "$SCRIPT"
  # as if the set was renamed after the dispatch
  jq '.[0].body |= sub("deep-review\"\\]"; "gone-set\"]")' "$T/comments.json" > "$T/c"
  grep -q 'gone-set' "$T/c"
  mv "$T/c" "$T/comments.json"
  _finish failure regression
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(_steps)" = '["ab-dispatch","ab-result:'* ]]
}

@test "script: a regression pauses the record, which then dispatches nothing" {
  _haiku
  run bash "$SCRIPT"
  _finish failure regression
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:regression","pause"]' ]
  jq -e '.[0].labels | any(.name == "model-onboarding:paused")' "$T/issues.json"
  jq -r '.[2].body' "$T/comments.json" | grep -q 'holdout_regression'
  run bash "$SCRIPT"
  [ "$(_dispatches)" -eq 1 ]
}

@test "script: infra is dispatched again" {
  _haiku
  run bash "$SCRIPT"
  _finish failure infra
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:infra","ab-dispatch"]' ]
  [ "$(cat "$T/request")" = "onboarding-41-2" ]
}

@test "script: a run that never appeared is infra after two hours, and only then" {
  _haiku
  touch "$T/dispatch-fails"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [ "$(_steps)" = '["ab-dispatch"]' ]
  rm "$T/dispatch-fails"
  run bash "$SCRIPT"
  [ "$(_steps)" = '["ab-dispatch"]' ]
  MODEL_GATES_NOW=2027-01-07T08:30:00Z run bash "$SCRIPT"
  [ "$(_steps)" = '["ab-dispatch","ab-result:infra","ab-dispatch"]' ]
}

@test "script: waits while another A/B is running" {
  _haiku
  echo '[{"id":7,"status":"in_progress","conclusion":null,"display_title":"by hand"}]' > "$T/runs.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_dispatches)" -eq 0 ]
  [ "$(_steps)" = '[]' ]
}

@test "script: a triage pass starts shadow for 14 days at the A/B effort, switching the model on last" {
  _haiku
  printf low > "$T/vars/TRIAGE_SHADOW_EFFORT"
  run bash "$SCRIPT"
  _finish success accept
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start"]' ]
  [ "$(cat "$T/vars/TRIAGE_SHADOW_MODEL")" = "$MODEL" ]
  [ "$(cat "$T/vars/TRIAGE_SHADOW_END_DATE")" = 2027-01-20 ]
  # the A/B ran at the CLI default, so a leftover effort is removed
  [ ! -e "$T/vars/TRIAGE_SHADOW_EFFORT" ]
  [ "$(grep '^variable set' "$GH_LOG" | tail -1 | cut -d' ' -f3)" = TRIAGE_SHADOW_MODEL ]
}

@test "script: does not take the shadow slot from another candidate" {
  _haiku
  run bash "$SCRIPT"
  _finish success accept
  printf claude-other > "$T/vars/TRIAGE_SHADOW_MODEL"; printf 2027-01-09 > "$T/vars/TRIAGE_SHADOW_END_DATE"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass"]' ]
  [ "$(cat "$T/vars/TRIAGE_SHADOW_MODEL")" = claude-other ]
}

# _shadow_artifact <prs> — one artifact with that many agreeing shadow runs.
_shadow_artifact() {
  local n
  : > "$T/s.jsonl"
  for ((n = 1; n <= $1; n++)); do
    jq -cn --arg m "$MODEL" --arg i "$INC" --arg pr "https://github.com/o/r/pull/$n" '{kind: "triage_shadow", ts: "2027-01-08T00:00:00Z",
      workflow: "pr-review", tier: "triage-shadow", model: $m, effort: null, outcome: "ok", escalate: false, risk: "LOW",
      incumbent_model: $i, incumbent_escalate: false, incumbent_risk: "LOW", run_id: "5", context: $pr}' >> "$T/s.jsonl"
  done
  _tokens "$T/s.jsonl" "$MODEL" "${2:-100000}" 2027-01-08T00:00:00Z
  # before the window: never part of its evidence or its spend
  _tokens "$T/s.jsonl" "$MODEL" 90000 2027-01-01T00:00:00Z
  python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1], "w").write(sys.argv[2], "s.jsonl")' "$T/shadow.zip" "$T/s.jsonl"
  echo '{"artifacts":[{"id":3,"name":"token-usage-5","expired":false,"created_at":"2099-01-08T00:00:00Z","workflow_run":{"id":5,"repository_id":1,"head_repository_id":1,"head_branch":"main"}}]}' > "$T/art-list.json"
}
_to_shadow() { _haiku; run bash "$SCRIPT"; _finish success accept; run bash "$SCRIPT"; }

@test "script: a window that meets the bars passes, and the shadow is switched off" {
  _to_shadow
  _shadow_artifact 50
  MODEL_GATES_NOW=2027-01-21T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:pass","gates-passed"]' ]
  [ ! -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
  jq -r '.[3].body' "$T/comments.json" | grep -q '| Compared PRs | 50 | at least 50 |'
  # 0.01 for the A/B and 0.01 for the window
  jq -r '.[3].body' "$T/comments.json" | grep -q '\$0.02 of \$25.00'
}

@test "script: records that arrive between the two reads of a finished window count toward its spend" {
  _to_shadow
  _shadow_artifact 50 60000000; mv "$T/shadow.zip" "$T/zip-next"   # 30 USD, read second
  _shadow_artifact 50                                              # 0.01 USD, read first
  MODEL_GATES_NOW=2027-01-21T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/zip-next" ]
  jq -r '.[3].body' "$T/comments.json" | grep -q '\$30.01 of \$25.00'
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:pass","pause"]' ]
}

@test "script: a late record that cannot be priced ends the window and pauses" {
  _to_shadow
  # The model's price starts on the day of the evaluation: the late records are older.
  awk -F'\t' -v OFS='\t' -v m="$MODEL" 'index($1, m) == 1 { $2 = "2027-01-21" } { print }' "$ROOT/scripts/lib/model-pricing.tsv" > "$T/prices.tsv"
  _shadow_artifact 50; mv "$T/shadow.zip" "$T/zip-next"
  : > "$T/s.jsonl"
  python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1], "w").write(sys.argv[2], "s.jsonl")' "$T/shadow.zip" "$T/s.jsonl"
  PRICING_TABLE="$T/prices.tsv" MODEL_GATES_NOW=2027-01-21T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/zip-next" ]
  [ ! -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:stopped","pause"]' ]
  jq -r '.[4].body' "$T/comments.json" | grep -q 'trigger `price_missing_from_source`'
}

@test "script: too few PRs opens another window" {
  _to_shadow
  _shadow_artifact 49
  MODEL_GATES_NOW=2027-01-21T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:insufficient","shadow-start"]' ]
  [ "$(cat "$T/vars/TRIAGE_SHADOW_END_DATE")" = 2027-02-04 ]
}

@test "script: a download that fails twice is read on the third try, and the shadow runs on" {
  _to_shadow
  _shadow_artifact 3
  printf 'x\nx\n' > "$T/zip-fails"
  MODEL_GATES_NOW=2027-01-10T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$T/zip-fails" ]
  [ -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start"]' ]
  # 0.01 for the A/B and 0.01 for the shadow so far
  grep -q 'in shadow. Spent so far: \$0.02' "$T/summary.md"
}

@test "script: shadow records that cannot be read end the window and pause; lifting it starts a new one" {
  _to_shadow
  _shadow_artifact 50
  echo 'not a zip' > "$T/shadow.zip"
  MODEL_GATES_NOW=2027-01-10T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:stopped","pause"]' ]
  jq -r '.[3].body' "$T/comments.json" | grep -q 'could not be read.*is a minimum'
  jq -r '.[4].body' "$T/comments.json" | grep -q 'trigger `infra_failure_after_retries`'
  _lift
  MODEL_GATES_NOW=2027-01-11T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/vars/TRIAGE_SHADOW_MODEL")" = "$MODEL" ]
  [ "$(cat "$T/vars/TRIAGE_SHADOW_END_DATE")" = 2027-01-25 ]
}

@test "script: a finished window with an unreadable record is never judged" {
  _to_shadow
  _shadow_artifact 50
  echo 'not a zip' > "$T/shadow.zip"
  MODEL_GATES_NOW=2027-01-21T08:30:00Z run bash "$SCRIPT"
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:stopped","pause"]' ]
}

@test "script: unreadable records of a paused rollout do not pause it again once it is lifted" {
  _to_shadow
  _shadow_artifact 3
  echo 'not a zip' > "$T/shadow.zip"
  jq '.[0].labels += [{name: "model-onboarding:paused"}]' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  MODEL_GATES_NOW=2027-01-10T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
  _lift
  MODEL_GATES_NOW=2027-01-11T08:30:00Z run bash "$SCRIPT"
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:stopped","shadow-start"]' ]
}

@test "script: a model that loses its price during the window has its shadow ended and pauses" {
  _to_shadow
  _shadow_artifact 3
  grep -v "$MODEL" "$ROOT/scripts/lib/model-pricing.tsv" > "$T/prices.tsv"
  PRICING_TABLE="$T/prices.tsv" MODEL_GATES_NOW=2027-01-10T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:stopped","pause"]' ]
  jq -r '.[4].body' "$T/comments.json" | grep -q 'trigger `price_missing_from_source`'
}

@test "script: a shadow a person stopped by hand is not switched on again during its window" {
  _to_shadow
  _shadow_artifact 3
  rm "$T/vars/TRIAGE_SHADOW_MODEL"
  MODEL_GATES_NOW=2027-01-10T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start"]' ]
}

@test "collection: an explicit repository with an unsafe branch name is still listed" {
  _haiku
  # shellcheck source=scripts/token_report.sh
  source "$ROOT/scripts/token_report.sh"
  COLLECT_REPOS="o/r:release'next" COLLECT_STATS_FILE="$T/stats" run collect_org_jsonl "$T/raw"
  [ "$status" -eq 0 ]
  grep -q 'repos/o/r/actions/artifacts' "$GH_LOG"
}

@test "script: reaching the cap during the window switches the shadow off and pauses" {
  _to_shadow
  _shadow_artifact 3 60000000   # 30 USD at the over-100K rate
  MODEL_GATES_NOW=2027-01-10T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:stopped","pause"]' ]
  [ ! -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
  jq -r '.[4].body' "$T/comments.json" | grep -qi 'budget exhausted'
}

@test "script: the model's live calls outside the shadow do not count toward the cap" {
  _to_shadow
  : > "$T/live.jsonl"
  _tokens "$T/live.jsonl" "$MODEL" 60000000 2027-01-08T00:00:00Z   # 30 USD of live triage
  jq -c '.tier = "triage"' "$T/live.jsonl" > "$T/l" && mv "$T/l" "$T/live.jsonl"
  _shadow_artifact 3
  python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1], "a").write(sys.argv[2], "live.jsonl")' "$T/shadow.zip" "$T/live.jsonl"
  MODEL_GATES_NOW=2027-01-10T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
  grep -q 'in shadow. Spent so far: \$0.02' "$T/summary.md"
}

@test "script: a record paused by another stage has its shadow switched off" {
  _to_shadow
  jq '.[0].labels += [{name: "model-onboarding:paused"}]' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  MODEL_GATES_NOW=2027-01-10T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
  [ "$(_dispatches)" -eq 1 ]
}

@test "script: a record queued while its shadow runs has the shadow switched off" {
  _to_shadow
  jq '.[0].labels += [{name: "model-onboarding:queued"}]' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  MODEL_GATES_NOW=2027-01-10T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:stopped"]' ]
  [ "$(_dispatches)" -eq 1 ]
}

@test "script: a finished record reopened against another incumbent is measured again" {
  _sonnet
  run bash "$SCRIPT"
  _finish success accept '.sets = [{skill: "dev-lead"}, {skill: "deep-review"}]'
  run bash "$SCRIPT"
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","gates-passed"]' ]
  sed -i 's/claude-sonnet-5-5/claude-sonnet-5/' "$T/issues.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_dispatches)" -eq 2 ]
  grep '^workflow run' "$GH_LOG" | tail -1 | grep -q 'incumbent=claude-sonnet-5 '
}

@test "script: an A/B that ends after the incumbent changed is judged against the one it ran with" {
  _sonnet
  run bash "$SCRIPT"
  _finish success accept '.sets = [{skill: "dev-lead"}, {skill: "deep-review"}]'
  sed -i 's/claude-sonnet-5-5/claude-sonnet-5/' "$T/issues.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","ab-dispatch"]' ]
  jq -r '.[1].body' "$T/comments.json" | head -1 | grep -q '"incumbent":"claude-sonnet-5-5"'
}

@test "script: switching the gates off, or the kill switch, ends the shadow this pipeline started" {
  local switch
  for switch in GATES_SWITCH_VALUE=false KILL_SWITCH_VALUE=true; do
    rm -rf "$T/vars"
    _to_shadow
    [ -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
    SHADOW_MODEL_VALUE="$(cat "$T/vars/TRIAGE_SHADOW_MODEL")" MODEL_GATES_NOW=2027-01-10T08:30:00Z \
      run env "$switch" bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
    [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:stopped"]' ]
    jq -r '.[3].body' "$T/comments.json" | grep -qE 'switched off|kill switch is set'
  done
}

@test "script: a paused record's shadow is switched off even when a later step fails" {
  _to_shadow
  jq '.[0].labels += [{name: "model-onboarding:paused"}]' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  # as if the policy lost the set of this task while the window was open
  yq 'del(.quality_gate.sets_by_task.triage)' "$ROOT/config/model-rollout-policy.yml" > "$T/policy.yml"
  MODEL_ROLLOUT_POLICY="$T/policy.yml" MODEL_GATES_NOW=2027-01-10T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"names no held-out set"* ]]
  [ ! -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
  # the stop itself is recorded once the step works again
  MODEL_GATES_NOW=2027-01-10T09:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:stopped"]' ]
}

@test "script: a shadow someone set by hand survives the switches, and nothing is started" {
  _haiku
  mkdir -p "$T/vars"; echo claude-other-9 > "$T/vars/TRIAGE_SHADOW_MODEL"
  GATES_SWITCH_VALUE=false SHADOW_MODEL_VALUE=claude-other-9 run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/vars/TRIAGE_SHADOW_MODEL")" = claude-other-9 ]
  [ "$(_dispatches)" -eq 0 ]
}

@test "script: a shadow set by hand for the record's own model survives a pause and the switch" {
  _haiku
  mkdir -p "$T/vars"; echo "$MODEL" > "$T/vars/TRIAGE_SHADOW_MODEL"
  GATES_SWITCH_VALUE=false SHADOW_MODEL_VALUE="$MODEL" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/vars/TRIAGE_SHADOW_MODEL")" = "$MODEL" ]
  jq '.[0].labels += [{name: "model-onboarding:paused"}]' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  SHADOW_MODEL_VALUE="$MODEL" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$T/vars/TRIAGE_SHADOW_MODEL")" = "$MODEL" ]
  [ "$(_dispatches)" -eq 0 ]
}

@test "script: when a paused record's comments cannot be read, the error says how to stop its shadow" {
  _to_shadow
  jq '.[0].labels += [{name: "model-onboarding:paused"}]' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  touch "$T/read-fails"
  MODEL_GATES_NOW=2027-01-10T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"delete the variable TRIAGE_SHADOW_MODEL"* ]]
  [ -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
  rm "$T/read-fails"
  MODEL_GATES_NOW=2027-01-10T09:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -e "$T/vars/TRIAGE_SHADOW_MODEL" ]
}

@test "script: a pause whose comment fails keeps no label, so the reason is written next time" {
  _haiku
  run bash "$SCRIPT"
  _finish failure regression
  run bash "$SCRIPT"
  jq '.[:2]' "$T/comments.json" > "$T/c" && mv "$T/c" "$T/comments.json"
  jq '.[0].labels |= map(select(.name != "model-onboarding:paused"))' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  touch "$T/comment-fails"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  jq -e '.[0].labels | all(.name != "model-onboarding:paused")' "$T/issues.json"
  rm "$T/comment-fails"
  run bash "$SCRIPT"
  [ "$(_steps)" = '["ab-dispatch","ab-result:regression","pause"]' ]
}

@test "script: refuses to write any variable but the shadow ones" {
  _haiku
  export REPO=o/r D="$T"
  echo '[{"name":"AGENTS_PAUSED","value":"true"}]' > "$T/vars.json"
  run bash -c 'source "$1"; set_variable AGENTS_PAUSED false' _ "$SCRIPT"
  [ "$status" -eq 1 ]
  run bash -c 'source "$1"; D="$T"; delete_variable AGENTS_PAUSED' _ "$SCRIPT"
  [ "$status" -eq 1 ]
  [ ! -s "$GH_LOG" ]
}

@test "script: does nothing unless switched on, and nothing under the kill switch or a fleet pause" {
  _haiku
  GATES_SWITCH_VALUE="" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  KILL_SWITCH_VALUE=true run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  AGENTS_PAUSED=true run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "script: a model without a price row of its own waits" {
  _setup_run claude-nova-9 claude-opus-5-6 '["deep"]'
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_dispatches)" -eq 0 ]
  grep -q 'no merged price' "$T/summary.md"
}

@test "script: a queued record is left alone" {
  _haiku
  jq '.[0].labels += [{name: "model-onboarding:queued"}]' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_dispatches)" -eq 0 ]
}

# ── A shadow that no open record accounts for (#3062) ────────────────────────

_close() { jq '.[0].state = "closed"' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"; }
_reopen() { jq '.[0].state = "open"' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"; }
_var() { cat "$T/vars/$1" 2>/dev/null || true; }
# _daily [VAR=value ...] — a run on 10 January, with the variables the workflow would pass.
_daily() {
  SHADOW_MODEL_VALUE="$(_var TRIAGE_SHADOW_MODEL)" SHADOW_OWNER_VALUE="$(_var TRIAGE_SHADOW_OWNER)" \
    MODEL_GATES_NOW=2027-01-10T08:30:00Z run env "$@" bash "$SCRIPT"
}
# _to_killed_start — an A/B pass, and a job killed between the shadow's variables and its comment.
_to_killed_start() {
  _haiku
  run bash "$SCRIPT"
  _finish success accept
  # the result of the A/B is written by an earlier run, so the next comment is the start
  jq --argjson e "$(jq -nc --arg i "$INC" '{incumbent: $i, step: "ab-result", request: "onboarding-41-1", effort: "", sets: ["triage"], result: "pass", spend_usd: 0.01}')" \
    '. + [{user: {login: "github-actions[bot]"}, body: "<!-- model-onboarding-step: \($e | tojson) -->"}]' "$T/comments.json" > "$T/c" && mv "$T/c" "$T/comments.json"
  touch "$T/killed"
  TMPDIR="$T" run bash "$SCRIPT"
  [ "$status" -ne 0 ]
  [ ! -e "$T/killed" ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass"]' ]
  [ "$(_var TRIAGE_SHADOW_MODEL)" = "$MODEL" ]
}

@test "orphan: closing the issue ends its shadow and records the spend, in every switch position" {
  local switch
  for switch in GATES_SWITCH_VALUE=true GATES_SWITCH_VALUE=false KILL_SWITCH_VALUE=true AGENTS_PAUSED=true; do
    rm -rf "$T/vars" "$T/art"
    _to_shadow
    _shadow_artifact 3
    _close
    _daily "$switch"
    [ "$status" -eq 0 ]
    [ "$(ls "$T/vars")" = TRIAGE_SHADOW_END_DATE ]
    [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:stopped"]' ]
    # 0.01 for the A/B and 0.01 for the shadow
    jq -r '.[3].body' "$T/comments.json" | grep -q '\$0.02 of \$25.00'
    # and only once
    _daily "$switch"
    [ "$status" -eq 0 ]
    [ "$(jq length "$T/comments.json")" -eq 4 ]
  done
}

@test "orphan: a shadow whose issue is not handled any more is ended" {
  _to_shadow
  _shadow_artifact 3
  jq '.[0].labels += [{name: "model-onboarding:needs-task"}]' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  _daily
  [ "$status" -eq 0 ]
  [ -z "$(_var TRIAGE_SHADOW_MODEL)" ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:stopped"]' ]
}

@test "orphan: an unknown spend is said on the closed issue, and pauses the rollout if it is reopened" {
  _to_shadow
  _shadow_artifact 3
  echo 'not a zip' > "$T/shadow.zip"
  _close
  _daily
  [ "$status" -eq 0 ]
  [ -z "$(_var TRIAGE_SHADOW_MODEL)" ]
  jq -r '.[3].body' "$T/comments.json" | grep -q 'spend is not known'
  _reopen
  _daily
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:stopped","pause"]' ]
}

@test "orphan: a shadow older than the records that are kept has an unknown spend" {
  _to_shadow
  _shadow_artifact 3
  _close
  SHADOW_MODEL_VALUE="$MODEL" MODEL_GATES_NOW=2027-02-20T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  jq -r '.[3].body' "$T/comments.json" | grep -q 'spend is not known'
}

@test "orphan: a shadow whose start was never recorded is ended and its spend counted, before a new window" {
  _to_killed_start
  _shadow_artifact 3
  _daily
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-result:stopped","shadow-start"]' ]
  jq -r '.[2].body' "$T/comments.json" | grep -q '\$0.02 of \$25.00'
  [ "$(_var TRIAGE_SHADOW_END_DATE)" = 2027-01-24 ]
}

@test "orphan: a shadow whose start was never recorded is ended with the gates off, the kill switch set or the fleet paused" {
  local switch
  for switch in GATES_SWITCH_VALUE=false KILL_SWITCH_VALUE=true AGENTS_PAUSED=true; do
    rm -rf "$T/vars" "$T/art"
    _to_killed_start
    _shadow_artifact 3
    _daily "$switch"
    [ "$status" -eq 0 ]
    [ -z "$(_var TRIAGE_SHADOW_MODEL)" ]
    [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-result:stopped"]' ]
  done
}

@test "orphan: who started the shadow is on record before the model is switched on" {
  _to_shadow
  [ "$(grep '^variable set' "$GH_LOG" | cut -d' ' -f3 | grep -nx TRIAGE_SHADOW_OWNER | cut -d: -f1)" = 1 ]
  jq -e --arg m "$MODEL" '.issue == 41 and .model == $m and .end == "2027-01-20"' "$T/vars/TRIAGE_SHADOW_OWNER"
}

@test "orphan: when the spend cannot be written, the shadow is off and a later run writes it" {
  _to_shadow
  _shadow_artifact 3
  _close
  touch "$T/comment-fails"
  _daily GATES_SWITCH_VALUE=false
  [ "$status" -eq 1 ]
  [ -z "$(_var TRIAGE_SHADOW_MODEL)" ]
  rm "$T/comment-fails"
  _daily GATES_SWITCH_VALUE=false
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:stopped"]' ]
  [ -z "$(_var TRIAGE_SHADOW_OWNER)" ]
}

@test "orphan: a closed issue's shadow is switched off before its comments are read" {
  _to_shadow
  _shadow_artifact 3
  _close
  touch "$T/read-fails"
  _daily
  [ "$status" -eq 1 ]
  [ -z "$(_var TRIAGE_SHADOW_MODEL)" ]
  [ -n "$(_var TRIAGE_SHADOW_OWNER)" ]
  rm "$T/read-fails"
  _daily
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:stopped"]' ]
}

@test "orphan: a window whose end is recorded is not recorded twice when the job died before the clean-up" {
  local start owner
  for start in _to_shadow _to_killed_start; do
    rm -rf "$T/vars" "$T/art"
    "$start"
    _shadow_artifact 3
    owner="$(_var TRIAGE_SHADOW_OWNER)"
    _close
    _daily
    [ "$status" -eq 0 ]
    cp "$T/comments.json" "$T/before.json"
    printf %s "$owner" > "$T/vars/TRIAGE_SHADOW_OWNER"
    _daily
    [ "$status" -eq 0 ]
    cmp "$T/before.json" "$T/comments.json"
    [ -z "$(_var TRIAGE_SHADOW_OWNER)" ]
  done
}

@test "orphan: a damaged owner record fails the run, says what to do and starts no shadow" {
  _haiku
  run bash "$SCRIPT"
  _finish success accept
  printf '{"issue":' > "$T/vars/TRIAGE_SHADOW_OWNER"
  _daily
  [ "$status" -eq 1 ]
  [[ "$output" == *"TRIAGE_SHADOW_OWNER is damaged; delete it"* ]]
  [ -z "$(_var TRIAGE_SHADOW_MODEL)" ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass"]' ]
}

@test "orphan: a new shadow waits while the last one of another issue has no spend on record" {
  _haiku
  run bash "$SCRIPT"
  _finish success accept
  # #40 is open, its window is over, and nothing could write its result yet
  local owner='{"issue":40,"model":"claude-haiku-5-0","incumbent":"claude-haiku-4-5-20251001","end":"2027-01-05","at":"2026-12-22T08:30:00Z"}'
  jq '.[0] | .number = 40 | .body |= sub("claude-haiku-5-5"; "claude-haiku-5-0")' "$T/issues.json" > "$T/issue-40.json"
  jq -n '[{user: {login: "github-actions[bot]"}, body: "<!-- model-onboarding-step: {\"step\":\"shadow-start\",\"effort\":\"\",\"end\":\"2027-01-05\",\"at\":\"2026-12-22T08:30:00Z\"} -->"}]' > "$T/comments-40.json"
  sed -i 's|^case "\$\*" in$|&\n  *"/issues/40/comments"*) jq -c "[.]" "$T/comments-40.json" ;;\n  *"/issues/40") cat "$T/issue-40.json" ;;|' "$T/bin/gh"
  printf %s "$owner" > "$T/vars/TRIAGE_SHADOW_OWNER"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass"]' ]
  [ -z "$(_var TRIAGE_SHADOW_MODEL)" ]
  [ "$(_var TRIAGE_SHADOW_OWNER)" = "$owner" ]
  grep -q 'waits, the spend of the shadow of `claude-haiku-5-0` is not on #40 yet' "$T/summary.md"
  # once it is there, the new one starts
  jq '. + [{user: {login: "github-actions[bot]"}, body: "<!-- model-onboarding-step: {\"step\":\"shadow-result\",\"result\":\"stopped\"} -->"}]' "$T/comments-40.json" > "$T/c" && mv "$T/c" "$T/comments-40.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_var TRIAGE_SHADOW_MODEL)" = "$MODEL" ]
}

@test "orphan: a failed read of the issue ends nothing yet, an issue that is gone ends the shadow" {
  _to_shadow
  _close
  touch "$T/issue-gone"
  sed -i 's/HTTP 404/HTTP 502/' "$T/bin/gh"
  _daily GATES_SWITCH_VALUE=false
  [ "$status" -eq 1 ]
  [ "$(_var TRIAGE_SHADOW_MODEL)" = "$MODEL" ]
  sed -i 's/HTTP 502/HTTP 404/' "$T/bin/gh"
  _daily GATES_SWITCH_VALUE=false
  [ "$status" -eq 1 ]
  [[ "$output" == *"spend is not known"* ]]
  [ -z "$(_var TRIAGE_SHADOW_MODEL)" ]
  [ -z "$(_var TRIAGE_SHADOW_OWNER)" ]
}

@test "orphan: a shadow started by hand is never ended, also for the model of a closed issue" {
  _to_shadow
  _shadow_artifact 3
  _close
  # a person stopped the pipeline's shadow and started one, as docs/engine-configuration.md says
  printf 2027-01-22 > "$T/vars/TRIAGE_SHADOW_END_DATE"
  _daily
  [ "$status" -eq 0 ]
  [ "$(_var TRIAGE_SHADOW_MODEL)" = "$MODEL" ]
  # the spend of the pipeline's own window is still recorded
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:stopped"]' ]
  # and with no owner on record at all
  [ -z "$(_var TRIAGE_SHADOW_OWNER)" ]
  _daily
  [ "$(_var TRIAGE_SHADOW_MODEL)" = "$MODEL" ]
}

@test "orphan: a new window does not replace a shadow a person runs for the same model" {
  _haiku
  run bash "$SCRIPT"
  _finish success accept
  printf %s "$MODEL" > "$T/vars/TRIAGE_SHADOW_MODEL"; printf 2027-01-09 > "$T/vars/TRIAGE_SHADOW_END_DATE"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass"]' ]
  [ "$(_var TRIAGE_SHADOW_END_DATE)" = 2027-01-09 ]
}

@test "script: the second inconclusive window pauses the rollout with a reason (#3062)" {
  _to_shadow
  _shadow_artifact 49
  MODEL_GATES_NOW=2027-01-21T08:30:00Z run bash "$SCRIPT"
  MODEL_GATES_NOW=2027-02-05T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = '["ab-dispatch","ab-result:pass","shadow-start","shadow-result:insufficient","shadow-start","shadow-result:insufficient","pause"]' ]
  [ -z "$(_var TRIAGE_SHADOW_MODEL)" ]
  jq -r '.[6].body' "$T/comments.json" > "$T/pause.md"
  grep -q 'trigger `shadow_inconclusive_after_windows`' "$T/pause.md"
  grep -q 'only 49 shadow PRs, 50 are needed' "$T/pause.md"
}

# ── The workflows ────────────────────────────────────────────────────────────

@test "workflow: the gate job runs after price, with its switches and no model credential" {
  yq -o=json . "$ROOT/.github/workflows/model-detection.yml" > "$T/wf.json" 2>/dev/null || yq . "$ROOT/.github/workflows/model-detection.yml" > "$T/wf.json"
  jq -e '.jobs.gate | (.needs == "price") and .permissions == {contents: "read", issues: "write", actions: "write"}' "$T/wf.json"
  jq -e '.jobs.gate.steps[-1] | .run == "bash scripts/model-gates.sh"
    and (.env | has("KILL_SWITCH_VALUE") and has("GATES_SWITCH_VALUE") and has("AGENTS_PAUSED") and has("SHADOW_MODEL_VALUE") and has("SHADOW_OWNER_VALUE"))
    and (.env.GH_TOKEN == "${{ github.token }}")' "$T/wf.json"
  ! jq -c .jobs.gate "$T/wf.json" | grep -qE 'ANTHROPIC|CLAUDE_CODE' || false
}

@test "workflow: model-ab.yml carries the request id in its run title and has no judge, prompt or corpus input" {
  yq -o=json . "$ROOT/.github/workflows/model-ab.yml" > "$T/wf.json" 2>/dev/null || yq . "$ROOT/.github/workflows/model-ab.yml" > "$T/wf.json"
  jq -re '."run-name"' "$T/wf.json" | grep -qF "format(' [{0}]', inputs.request_id)"
  [ "$(jq -c '(.on // .["true"]).workflow_dispatch.inputs | keys' "$T/wf.json")" = \
    '["candidate","candidate_effort","incumbent","incumbent_effort","provider","request_id","runs","sets","toolless_persona_sets"]' ]
  grep -q 'ADR-0022' "$ROOT/.github/workflows/model-ab.yml"
}
