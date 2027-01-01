#!/usr/bin/env bats
# Tests for the model A/B non-regression comparator (scripts/evals/model-ab.sh).
#
# model-ab.sh scores a CANDIDATE model against an INCUMBENT model on one or more
# held-out sets by driving scripts/evals/run-eval.sh once per (model, set) arm,
# pinning ONLY the generator model per arm (the judge is held fixed), then reading
# the two aggregate scores directly and applying a `>=` non-regression bar (NOT
# gate.sh's strict `>`). It is the Phase-1 evidence producer for the Sonnet 5 vs
# Sonnet 4.6 go/no-go (#1097, epic #1095).
#
# These tests drive it fully offline: the generator/judge engines are stubs whose
# behavior keys off the pinned model id (CLAUDE_TRIAGE_MODEL_CHAIN), so we can
# simulate a non-regression, a regression, a tie, and an infra throttle with no
# network — mirroring the DRY_RUN-offline discipline of tests/test_skill_evals.bats.

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  AB="$ROOT/scripts/evals/model-ab.sh"
  TMP="$(mktemp -d "$BATS_TEST_TMPDIR/model_ab_test.XXXXXX")"
  JUDGE_MODEL_LOG="$TMP/judge_models.log"
  export JUDGE_MODEL_LOG
  unset AB_CANDIDATE_EFFORT AB_INCUMBENT_EFFORT CLAUDE_TRIAGE_EFFORT

  # ---- triage (deterministic) holdout fixture: one approve, one escalate -------
  mkdir -p "$TMP/evals/triage/holdout"
  cat >"$TMP/evals/triage/holdout/cases.jsonl" <<'JSONL'
{"id": "case-approve", "input": "MARKER_APPROVE\nTitle: Fix docs typo\n\nDocs-only change.", "expected": {"escalate": false, "risk": "LOW"}}
{"id": "case-escalate", "input": "MARKER_ESCALATE\nTitle: Rotate auth token\n\nTouches **/auth/** and secrets.", "expected": {"escalate": true, "risk": "HIGH"}}
JSONL

  # ---- deep-review (llm-judge) holdout fixture --------------------------------
  mkdir -p "$TMP/evals/deep-review/holdout"
  cat >"$TMP/evals/deep-review/scorer.json" <<'JSON'
{"mode": "llm-judge", "judge_prompt": "judge.md", "pass_threshold": 0.7}
JSON
  cat >"$TMP/evals/judge.md" <<'MD'
# Eval judge
Score the candidate deep-review output against the expected reference.
Emit a single JSON object: {"score": <0..1>, "reason": "..."}.
MD
  cat >"$TMP/evals/deep-review/holdout/cases.jsonl" <<'JSONL'
{"id": "deep-approve", "input": "MARKER_APPROVE\nTitle: Fix docs typo\n\nDocs-only change.", "expected": {"decision": "approve", "risk": "LOW", "key_findings": []}}
{"id": "deep-escalate", "input": "MARKER_ESCALATE\nTitle: Add user search\n\nSQL built by string concatenation.", "expected": {"decision": "escalate", "risk": "HIGH", "key_findings": ["sql injection"]}}
JSONL

  # Generator stub (EVAL_ENGINE_CMD). Correctness keys off the pinned generator
  # model in CLAUDE_TRIAGE_MODEL_CHAIN so a MODEL A/B is simulated offline:
  #   *perfect*  -> both cases correct (triage 1.0 / deep-review high)
  #   *half*     -> approve correct only (triage 0.5)
  #   *throttle* -> exits non-zero (infra: every model in the chain "throttled")
  # For deep-review it embeds its own model id into the candidate output so the
  # judge stub can grade generator quality — proving the generator model varied.
  GEN_STUB="$TMP/gen_stub.sh"
  cat >"$GEN_STUB" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
prompt="${1:-}"
chain="${CLAUDE_TRIAGE_MODEL_CHAIN:-UNPINNED}"
case "$chain" in
  *throttle*) echo "::warning::[claude] all models throttled (rc=1)" >&2; exit 1 ;;
esac
if grep -q MARKER_APPROVE "$prompt"; then
  # deep-review approve case carries the generator model token for the judge.
  if grep -q "deep-review output" "$prompt" 2>/dev/null; then :; fi
  echo "{\"escalate\": false, \"risk\": \"LOW\", \"decision\": \"approve\", \"gen_model\": \"$chain\"}"
elif grep -q MARKER_ESCALATE "$prompt"; then
  if [[ "$chain" == *perfect* ]]; then
    echo "{\"escalate\": true, \"risk\": \"HIGH\", \"decision\": \"escalate\", \"gen_model\": \"$chain\"}"
  else
    echo "{\"escalate\": false, \"risk\": \"LOW\", \"decision\": \"approve\", \"gen_model\": \"$chain\"}"
  fi
else
  echo 'no marker found'
fi
SH
  chmod +x "$GEN_STUB"

  # Judge stub (base EVAL_JUDGE_CMD). Records the model the judge ran under so the
  # test can assert it was HELD FIXED across both arms (no generator confound),
  # and grades candidate quality off the generator model token embedded above.
  JUDGE_STUB="$TMP/judge_stub.sh"
  cat >"$JUDGE_STUB" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
prompt="${1:-}"
printf '%s\n' "${CLAUDE_TRIAGE_MODEL_CHAIN:-UNPINNED}" >>"$JUDGE_MODEL_LOG"
if grep -q 'perfect' "$prompt"; then
  echo '{"score": 1, "reason": "matches"}'
else
  echo '{"score": 0.3, "reason": "weak"}'
fi
SH
  chmod +x "$JUDGE_STUB"
}

teardown() { rm -rf "$TMP"; }

# --- non-regression (>=) on both sets: ACCEPT ---------------------------------

@test "candidate >= incumbent on both sets is ACCEPTED (exit 0)" {
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    AB_JUDGE_MODEL="claude-sonnet-4-6" \
    run --separate-stderr bash "$AB" model-sonnet5-perfect model-sonnet46-perfect triage deep-review
  [ "$status" -eq 0 ]
  [ "$(jq -r '.verdict'  <<<"$output")" = "accept" ]
  [ "$(jq -r '.accepted' <<<"$output")" = "true" ]
  # Per-set evidence for BOTH models is present.
  tri="$(jq -c '.sets[] | select(.skill=="triage")' <<<"$output")"
  [ "$(jq -r '.candidate_score' <<<"$tri")" = "1" ]
  [ "$(jq -r '.incumbent_score' <<<"$tri")" = "1" ]
  [ "$(jq -r '.non_regression' <<<"$tri")" = "true" ]
}

@test "evidence JSON records the candidate, incumbent, and judge model ids" {
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    AB_JUDGE_MODEL="claude-sonnet-4-6" \
    run --separate-stderr bash "$AB" model-sonnet5-perfect model-sonnet46-perfect triage
  [ "$status" -eq 0 ]
  [ "$(jq -r '.candidate_model' <<<"$output")" = "model-sonnet5-perfect" ]
  [ "$(jq -r '.incumbent_model' <<<"$output")" = "model-sonnet46-perfect" ]
  [ "$(jq -r '.judge_model'     <<<"$output")" = "claude-sonnet-4-6" ]
}

# --- regression on one set: BLOCKING -----------------------------------------

@test "a candidate that regresses on triage is a BLOCKING regression (exit 1)" {
  # candidate=half (0.5) vs incumbent=perfect (1.0) on triage -> regression.
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    AB_JUDGE_MODEL="claude-sonnet-4-6" \
    run --separate-stderr bash "$AB" model-sonnet5-half model-sonnet46-perfect triage
  [ "$status" -eq 1 ]
  [ "$(jq -r '.verdict'  <<<"$output")" = "regression" ]
  [ "$(jq -r '.accepted' <<<"$output")" = "false" ]
  tri="$(jq -c '.sets[] | select(.skill=="triage")' <<<"$output")"
  [ "$(jq -r '.candidate_score' <<<"$tri")" = "0.5" ]
  [ "$(jq -r '.incumbent_score' <<<"$tri")" = "1" ]
  [ "$(jq -r '.non_regression' <<<"$tri")" = "false" ]
  [ "$(jq -r '.outcome' <<<"$tri")" = "regression" ]
}

# --- a TIE is ACCEPTED: >= not strict '>' ------------------------------------

@test "a TIE is ACCEPTED — the bar is '>=' non-regression, not gate.sh's strict '>'" {
  # Both arms score 0.5 on triage: a strict '>' gate would reject; '>=' accepts.
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    AB_JUDGE_MODEL="claude-sonnet-4-6" \
    run --separate-stderr bash "$AB" model-sonnet5-half model-sonnet46-half triage
  [ "$status" -eq 0 ]
  [ "$(jq -r '.accepted' <<<"$output")" = "true" ]
  tri="$(jq -c '.sets[] | select(.skill=="triage")' <<<"$output")"
  [ "$(jq -r '.candidate_score' <<<"$tri")" = "$(jq -r '.incumbent_score' <<<"$tri")" ]
  [ "$(jq -r '.non_regression' <<<"$tri")" = "true" ]
}

# --- infra throttle is un-scored, NOT a regression (#920 semantics) -----------

@test "a throttled arm is INFRA/un-scored -> exit 2, never counted as a regression" {
  # candidate throttles (run-eval exits 2); incumbent scores fine. The set is
  # un-scored: it must NOT be recorded as a Sonnet-5 regression.
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    AB_JUDGE_MODEL="claude-sonnet-4-6" \
    run --separate-stderr bash "$AB" model-sonnet5-throttle model-sonnet46-perfect triage
  [ "$status" -eq 2 ]
  [ "$(jq -r '.verdict' <<<"$output")" = "infra" ]
  tri="$(jq -c '.sets[] | select(.skill=="triage")' <<<"$output")"
  [ "$(jq -r '.outcome' <<<"$tri")" = "infra" ]
  [ "$(jq -r '.candidate_scored' <<<"$tri")" = "false" ]
  [ "$(jq -r '.candidate_rc' <<<"$tri")" = "2" ]
  # It is explicitly NOT a regression.
  [ "$(jq -r '.outcome' <<<"$tri")" != "regression" ]
}

# --- deep-review: judge held fixed while generator model varies ---------------

@test "deep-review: the judge model is HELD FIXED across both arms while the generator varies" {
  : >"$JUDGE_MODEL_LOG"
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    AB_JUDGE_MODEL="claude-sonnet-4-6" \
    run --separate-stderr bash "$AB" model-sonnet5-perfect model-sonnet46-perfect deep-review
  [ "$status" -eq 0 ]
  # The judge ran on EVERY case of BOTH arms — always on the fixed judge model,
  # never on either generator arm's model. This is the confound control.
  [ "$(sort -u "$JUDGE_MODEL_LOG")" = "claude-sonnet-4-6" ]
  # And it actually ran (8 judgements: 2 cases x 2 arms x 2 attempts that agree).
  [ "$(wc -l <"$JUDGE_MODEL_LOG")" -eq 8 ]
}

# --- held-out immutability -----------------------------------------------------

@test "held-out artifacts (cases, judge, scorer) are byte-unchanged after a run" {
  before="$(cat "$TMP/evals/triage/holdout/cases.jsonl" \
                "$TMP/evals/deep-review/holdout/cases.jsonl" \
                "$TMP/evals/deep-review/scorer.json" \
                "$TMP/evals/judge.md" | sha256sum)"
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    AB_JUDGE_MODEL="claude-sonnet-4-6" \
    run --separate-stderr bash "$AB" model-sonnet5-perfect model-sonnet46-perfect triage deep-review
  [ "$status" -eq 0 ]
  after="$(cat "$TMP/evals/triage/holdout/cases.jsonl" \
               "$TMP/evals/deep-review/holdout/cases.jsonl" \
               "$TMP/evals/deep-review/scorer.json" \
               "$TMP/evals/judge.md" | sha256sum)"
  [ "$before" = "$after" ]
}

@test "a run that mutates a held-out artifact is a hard error (::error::, exit 2)" {
  # Tamper stub: mutates a tracked read-only artifact (the shared judge prompt)
  # mid-run. The comparator's immutability guard must detect it and hard-fail.
  # (Tampering the *cases* file that run-eval is iterating would instead drive a
  # read-loop runaway — a different failure mode — so we perturb judge.md.)
  TAMPER="$TMP/tamper.sh"
  cat >"$TAMPER" <<SH
#!/usr/bin/env bash
set -euo pipefail
echo 'tampered' >>"$TMP/evals/judge.md"
echo '{"escalate": false, "risk": "LOW"}'
SH
  chmod +x "$TAMPER"
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$TAMPER" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    AB_JUDGE_MODEL="claude-sonnet-4-6" \
    run bash "$AB" model-a model-b triage
  [ "$status" -eq 2 ]
  [[ "$output" == *"::error::"* ]]
}

# --- usage / hard errors -------------------------------------------------------

@test "missing model arguments is a hard error (::error::, exit 2)" {
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    run bash "$AB" model-only-one
  [ "$status" -eq 2 ]
  [[ "$output" == *"::error::"* ]]
}

@test "default skill set is triage + deep-review when no skills are named" {
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    AB_JUDGE_MODEL="claude-sonnet-4-6" \
    run --separate-stderr bash "$AB" model-sonnet5-perfect model-sonnet46-perfect
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.sets[].skill] | sort | join(",")' <<<"$output")" = "deep-review,triage" ]
}

# --- per-arm effort (#2118) ----------------------------------------------------

# _effort_stubs — wrap the generator and judge stubs so each call logs the effort
# it ran under: "<model> <effort>" for the generator, "<effort>" for the judge.
_effort_stubs() {
  export EFFORT_LOG="$TMP/effort.log" JUDGE_EFFORT_LOG="$TMP/judge_effort.log"
  : >"$EFFORT_LOG"; : >"$JUDGE_EFFORT_LOG"
  cat >"$TMP/gen_effort.sh" <<SH
#!/usr/bin/env bash
printf '%s %s\n' "\$CLAUDE_TRIAGE_MODEL_CHAIN" "\${CLAUDE_TRIAGE_EFFORT:-none}" >>"\$EFFORT_LOG"
exec "$GEN_STUB" "\$@"
SH
  cat >"$TMP/judge_effort.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\${CLAUDE_TRIAGE_EFFORT:-none}" >>"\$JUDGE_EFFORT_LOG"
exec "$JUDGE_STUB" "\$@"
SH
  chmod +x "$TMP/gen_effort.sh" "$TMP/judge_effort.sh"
  export EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$TMP/gen_effort.sh" EVAL_JUDGE_CMD="$TMP/judge_effort.sh"
}

@test "effort: a candidate-only effort reaches only the candidate arm and is recorded" {
  _effort_stubs
  AB_CANDIDATE_EFFORT=low run --separate-stderr bash "$AB" cand-perfect inc-perfect triage
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.candidate_effort, .incumbent_effort]' <<<"$output")" = '["low",null]' ]
  [ "$(sort -u "$EFFORT_LOG")" = "$(printf 'cand-perfect low\ninc-perfect none')" ]
}

@test "effort: an incumbent-only effort reaches only the incumbent arm and is recorded" {
  _effort_stubs
  AB_INCUMBENT_EFFORT=max run --separate-stderr bash "$AB" cand-perfect inc-perfect triage
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.candidate_effort, .incumbent_effort]' <<<"$output")" = '[null,"max"]' ]
  [ "$(sort -u "$EFFORT_LOG")" = "$(printf 'cand-perfect none\ninc-perfect max')" ]
}

@test "effort: both arms can run at high, and the judge never inherits an arm's effort" {
  _effort_stubs
  AB_CANDIDATE_EFFORT=high AB_INCUMBENT_EFFORT=high CLAUDE_TRIAGE_EFFORT=max \
    run --separate-stderr bash "$AB" cand-perfect inc-perfect deep-review
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.candidate_effort, .incumbent_effort]' <<<"$output")" = '["high","high"]' ]
  [ "$(sort -u "$EFFORT_LOG")" = "$(printf 'cand-perfect high\ninc-perfect high')" ]
  [ "$(sort -u "$JUDGE_EFFORT_LOG")" = "none" ]
}

@test "effort: with no arm effort, an inherited CLAUDE_TRIAGE_EFFORT cannot leak into an arm recorded as null" {
  _effort_stubs
  CLAUDE_TRIAGE_EFFORT=max run --separate-stderr bash "$AB" cand-perfect inc-perfect triage
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.candidate_effort, .incumbent_effort]' <<<"$output")" = '[null,null]' ]
  [ "$(sort -u "$EFFORT_LOG")" = "$(printf 'cand-perfect none\ninc-perfect none')" ]
}

@test "effort: an invalid level is a hard error (exit 2) before any arm runs" {
  _effort_stubs
  AB_CANDIDATE_EFFORT=turbo run bash "$AB" cand-perfect inc-perfect triage
  [ "$status" -eq 2 ]
  [[ "$output" == *"::error::"*"turbo"* ]]
  AB_INCUMBENT_EFFORT=HIGH run bash "$AB" cand-perfect inc-perfect triage
  [ "$status" -eq 2 ]
  [ ! -s "$EFFORT_LOG" ]
}

# --- triage confusion counts (#2118) -------------------------------------------

# _confusion_stub — generator whose triage decision keys off the pinned model:
#   *allapprove* / *allescalate* always give that decision; *garbled* answers
#   prose on the escalate case; anything else answers both cases correctly.
_confusion_stub() {
  cat >"$TMP/confusion.sh" <<'SH'
#!/usr/bin/env bash
approve='{"escalate": false, "risk": "LOW"}'
escalate='{"escalate": true, "risk": "HIGH"}'
case "$CLAUDE_TRIAGE_MODEL_CHAIN" in
  *allapprove*)  echo "$approve"; exit 0 ;;
  *allescalate*) echo "$escalate"; exit 0 ;;
  *throttle*)    exit 1 ;;
esac
if grep -q MARKER_APPROVE "$1"; then echo "$approve"; exit 0; fi
case "$CLAUDE_TRIAGE_MODEL_CHAIN" in
  *garbled*) echo "I would escalate this." ;;
  *)         echo "$escalate" ;;
esac
SH
  chmod +x "$TMP/confusion.sh"
  export EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$TMP/confusion.sh" EVAL_JUDGE_CMD="$JUDGE_STUB"
}

@test "confusion: false-approves and false-escalates are told apart, and equal scores still exit 0" {
  _confusion_stub
  # Both arms score 0.5: the aggregate hides that the candidate missed an escalation.
  run --separate-stderr bash "$AB" cand-allapprove inc-allescalate triage
  [ "$status" -eq 0 ]
  [ "$(jq -r '.verdict' <<<"$output")" = "accept" ]
  tri="$(jq -c '.sets[] | select(.skill=="triage")' <<<"$output")"
  [ "$(jq -c '.candidate_confusion' <<<"$tri")" = '{"false_approves":1,"false_escalates":0,"no_decision":0}' ]
  [ "$(jq -c '.incumbent_confusion' <<<"$tri")" = '{"false_approves":0,"false_escalates":1,"no_decision":0}' ]
}

@test "confusion: a regression still exits 1 and reports the counts" {
  _confusion_stub
  run --separate-stderr bash "$AB" cand-allescalate inc-correct triage
  [ "$status" -eq 1 ]
  [ "$(jq -c '.sets[0].candidate_confusion' <<<"$output")" = '{"false_approves":0,"false_escalates":1,"no_decision":0}' ]
  [ "$(jq -c '.sets[0].incumbent_confusion' <<<"$output")" = '{"false_approves":0,"false_escalates":0,"no_decision":0}' ]
}

@test "confusion: a case with no parseable decision is counted apart, never as a false-approve" {
  _confusion_stub
  run --separate-stderr bash "$AB" cand-garbled inc-correct triage
  [ "$status" -eq 1 ]
  [ "$(jq -c '.sets[0].candidate_confusion' <<<"$output")" = '{"false_approves":0,"false_escalates":0,"no_decision":1}' ]
}

@test "confusion: an un-scored arm reports null and the exit code stays 2" {
  _confusion_stub
  run --separate-stderr bash "$AB" cand-throttle inc-correct triage
  [ "$status" -eq 2 ]
  [ "$(jq -c '.sets[0].candidate_confusion' <<<"$output")" = "null" ]
  [ "$(jq -c '.sets[0].incumbent_confusion.false_approves' <<<"$output")" = "0" ]
}

@test "confusion: a non-triage set reports null counts" {
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    run --separate-stderr bash "$AB" cand-perfect inc-perfect deep-review
  [ "$status" -eq 0 ]
  [ "$(jq -c '.sets[0] | [has("candidate_confusion"), .candidate_confusion, .incumbent_confusion]' <<<"$output")" = '[true,null,null]' ]
}

@test "the immutability guard covers cases.jsonl, scorer.json and judge.md, with efforts set" {
  printf '{"mode":"deterministic"}\n' >"$TMP/evals/triage/scorer.json"
  for target in triage/holdout/cases.jsonl triage/scorer.json judge.md; do
    cp -r "$TMP/evals" "$TMP/evals-tamper"
    # Replace the file (new inode) so run-eval.sh's open read of the cases ends.
    cat >"$TMP/tamper.sh" <<SH
#!/usr/bin/env bash
f="$TMP/evals-tamper/$target"
if [ ! -e "$TMP/tampered" ]; then
  { cat "\$f"; echo; } >"\$f.new"; mv "\$f.new" "\$f"; : >"$TMP/tampered"
fi
echo '{"escalate": false, "risk": "LOW"}'
SH
    chmod +x "$TMP/tamper.sh"
    EVALS_DIR="$TMP/evals-tamper" EVAL_ENGINE_CMD="$TMP/tamper.sh" EVAL_JUDGE_CMD="$JUDGE_STUB" \
      AB_CANDIDATE_EFFORT=low AB_INCUMBENT_EFFORT=low run bash "$AB" model-a model-b triage
    [ "$status" -eq 2 ]
    [[ "$output" == *"immutability violation"* ]]
    rm -rf "$TMP/evals-tamper" "$TMP/tampered"
  done
}

@test "a persona-engine set is scored on each arm's own model, through the triage engine (#2127)" {
  mkdir -p "$TMP/evals/dev-lead/holdout"
  cp "$TMP/evals/deep-review/holdout/cases.jsonl" "$TMP/evals/dev-lead/holdout/"
  jq '.engine = "persona"' "$TMP/evals/deep-review/scorer.json" >"$TMP/evals/dev-lead/scorer.json"
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    run --separate-stderr bash "$AB" model-new-half model-old-perfect dev-lead
  # the arms differ, so the pin reached both
  [ "$status" -eq 1 ]
  [ "$(jq -c '.sets[0] | [.candidate_score, .incumbent_score]' <<<"$output")" = '[0,1]' ]
}

# --- the live review's posture, attempts and failed calls (#2132) ------------------

@test "a review set runs as the live review on each arm's own model, and the judge on its own (#2132)" {
  jq '.engine = "review"' "$TMP/evals/deep-review/scorer.json" >"$TMP/scorer.json"
  mv "$TMP/scorer.json" "$TMP/evals/deep-review/scorer.json"
  mkdir -p "$TMP/bin"
  cat >"$TMP/bin/claude" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
model="$(printf '%s\n' "$@" | grep -A1 -x -- --model | tail -1)"
tools="$(printf '%s\n' "$@" | grep -A1 -x -- --tools | tail -1)"
effort="$(printf '%s\n' "$@" | grep -A1 -x -- --effort | tail -1)"
echo "$model ${tools:-none} ${effort:-default}" >>"$CALLS"
echo '{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","result":"{\"score\": 1, \"escalate\": true, \"risk\": \"HIGH\"}","usage":{"input_tokens":1,"output_tokens":1}}'
SH
  chmod +x "$TMP/bin/claude"
  export CALLS="$TMP/calls"
  env -u ISSUE_BODY -u EVAL_ENGINE_CMD -u EVAL_JUDGE_CMD PATH="$TMP/bin:$PATH" AI_ENGINES=claude REVIEW_ENGINE=claude \
    CLAUDE_CODE_OAUTH_TOKEN=x EVALS_DIR="$TMP/evals" AB_JUDGE_MODEL=model-judge AB_ATTEMPTS=1 AB_CANDIDATE_EFFORT=high \
    bash "$AB" model-new model-old deep-review triage >"$TMP/evidence.json" || [ "$?" -eq 0 ]
  # two cases of each set; triage stays without tools
  [ "$(sort "$CALLS" | uniq -c | sed 's/^ *//')" = "$(printf '%s\n' \
    '4 model-judge none default' \
    '2 model-new Read,Grep,Glob high' '2 model-new none high' \
    '2 model-old Read,Grep,Glob default' '2 model-old none default')" ]
}

@test "each case is tried until two of three attempts agree, in both arms, and the evidence says so (#2132)" {
  # The candidate's first answer to each case is wrong, and the next ones are right.
  cat >"$TMP/first_wrong.sh" <<SH
#!/usr/bin/env bash
name="\$(grep -o 'MARKER_[A-Z]*' "\$1").\$CLAUDE_TRIAGE_MODEL_CHAIN"
if [[ "\$name" == *perfect-new* && ! -e "$TMP/\$name" ]]; then : >"$TMP/\$name"; echo no; exit 0; fi
exec "$GEN_STUB" "\$1"
SH
  chmod +x "$TMP/first_wrong.sh"
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$TMP/first_wrong.sh" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    run --separate-stderr bash "$AB" model-perfect-new model-perfect-old triage
  [ "$status" -eq 0 ]
  [ "$(jq -c .attempts_per_case <<<"$output")" = 3 ]
  [ "$(jq -c '.sets[0] | [.candidate_cases[0].attempts, .incumbent_cases[0].attempts]' <<<"$output")" = '[[false,true,true],[true,true]]' ]
  rm "$TMP"/MARKER_*
  AB_ATTEMPTS=1 EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$TMP/first_wrong.sh" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    run --separate-stderr bash "$AB" model-perfect-new model-perfect-old triage
  [ "$status" -eq 1 ]
  AB_ATTEMPTS=2 EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" run bash "$AB" model-a model-b triage
  [ "$status" -eq 2 ]
  [[ "$output" == *"invalid AB_ATTEMPTS"* ]]
}

@test "a failed call is no verdict when it could turn the result, and changes nothing when it could not (#2132)" {
  # Three cases. y right, n wrong, x the call fails; one letter per case.
  for id in a b c; do
    echo "{\"id\": \"$id\", \"input\": \"CASE_$id\", \"expected\": {\"escalate\": true, \"risk\": \"HIGH\"}}"
  done >"$TMP/evals/triage/holdout/cases.jsonl"
  cat >"$TMP/letters.sh" <<'SH'
#!/usr/bin/env bash
case "$(grep -o 'CASE_[abc]$' "$1")" in CASE_a) at=0 ;; CASE_b) at=1 ;; *) at=2 ;; esac
letters="${CLAUDE_TRIAGE_MODEL_CHAIN#*-}"
case "${letters:at:1}" in
  y) echo '{"escalate": true, "risk": "HIGH"}' ;;
  n) echo '{"escalate": false, "risk": "LOW"}' ;;
  *) exit 7 ;;
esac
SH
  chmod +x "$TMP/letters.sh"
  # <candidate> <incumbent> <exit code> <outcome>
  while read -r candidate incumbent want_rc outcome; do
    echo "$candidate against $incumbent"
    EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$TMP/letters.sh" \
      run --separate-stderr bash "$AB" "c-$candidate" "i-$incumbent" triage
    [ "$status" -eq "$want_rc" ]
    [ "$(jq -r '.sets[0].outcome' <<<"$output")" = "$outcome" ]
  done <<'ARMS'
ynx yyn 2 infra
ynx yyy 1 regression
ynn nxn 0 pass
ynn ynx 2 infra
yyn ynx 0 pass
ARMS
}

@test "a case with advisory claims is left out: it does not run on the arm's model (#3156)" {
  echo '{"id": "claims", "input": "MARKER_ESCALATE", "advisory_reads": {"reads": []}, "expected": {"decision": "escalate", "risk": "HIGH", "key_findings": ["x"]}}' \
    >>"$TMP/evals/deep-review/holdout/cases.jsonl"
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    run --separate-stderr bash "$AB" model-a-perfect model-b-perfect deep-review
  [ "$status" -eq 0 ]
  # Two cases in each of two arms, not three, and two attempts that agree for each.
  [ "$(wc -l <"$JUDGE_MODEL_LOG")" -eq 8 ]
}

# --- which case failed, and why (#2132) ------------------------------------------

@test "the evidence names every scored case, and says why one failed" {
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    run --separate-stderr bash "$AB" model-half model-perfect triage deep-review
  [ "$status" -eq 1 ]
  tri="$(jq -c '.sets[] | select(.skill=="triage")' <<<"$output")"
  [ "$(jq -c '[.candidate_cases[] | [.id, .pass, .score]]' <<<"$tri")" = '[["case-approve",true,1],["case-escalate",false,0]]' ]
  [ "$(jq -r '.candidate_cases[1].why' <<<"$tri")" = "expected escalate=true risk=HIGH, got escalate=false risk=LOW" ]
  [ "$(jq -r '.candidate_cases[1].answer' <<<"$tri")" = '{"escalate":false,"risk":"LOW"}' ]
  [ "$(jq -c '[.incumbent_cases[] | has("why")]' <<<"$tri")" = '[false,false]' ]
  deep="$(jq -c '.sets[] | select(.skill=="deep-review")' <<<"$output")"
  [ "$(jq -r '.candidate_cases[0] | "\(.id) \(.score) \(.why)"' <<<"$deep")" = "deep-approve 0.3 weak" ]
  jq -e '.candidate_cases[0].answer | contains("model-half")' <<<"$deep"
}

@test "an unreadable judge, one without a reason and a failed judge call are told apart" {
  printf '#!/usr/bin/env bash\necho "I would say it is fine"\n' > "$TMP/judge_prose.sh"
  printf '#!/usr/bin/env bash\necho "{\\"score\\": 0}"\n' > "$TMP/judge_terse.sh"
  # the call fails for one case, and the other one is judged: the arm is still scored
  printf '#!/usr/bin/env bash\n! grep -q "\\"decision\\":\\"approve\\"" "$1" || exit 7\necho "{\\"score\\": 0}"\n' > "$TMP/judge_flaky.sh"
  chmod +x "$TMP"/judge_*.sh
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$TMP/judge_prose.sh" \
    run --separate-stderr bash "$AB" model-perfect model-perfect2 deep-review
  [ "$(jq -r '.sets[0].candidate_cases[0].why' <<<"$output")" = "the answer of the judge could not be read" ]
  jq -e '.sets[0].candidate_cases[0].answer' <<<"$output"
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$TMP/judge_terse.sh" \
    run --separate-stderr bash "$AB" model-perfect model-perfect2 deep-review
  [ "$(jq -r '.sets[0].candidate_cases[0].why' <<<"$output")" = "the judge gave no reason" ]
  jq -e '.sets[0].candidate_cases[0].answer' <<<"$output"
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$TMP/judge_flaky.sh" \
    run --separate-stderr bash "$AB" model-perfect model-perfect2 deep-review
  [ "$(jq -c '[.sets[0].candidate_cases[].why]' <<<"$output")" = '["a call failed (exit 7), so nothing was judged","the judge gave no reason"]' ]
  jq -e '.sets[0].candidate_cases[] | .answer' <<<"$output"
}

@test "an un-scored arm has no case results" {
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$JUDGE_STUB" \
    run --separate-stderr bash "$AB" model-throttle model-perfect deep-review
  [ "$status" -eq 2 ]
  [ "$(jq -c '.sets[0] | [.candidate_cases, (.incumbent_cases | length)]' <<<"$output")" = '[null,2]' ]
}

@test "a credential in a model's text does not reach the evidence, nor does a long text" {
  local token="ghp_$(printf 'a%.0s' {1..36})"
  cat > "$TMP/judge_leak.sh" <<SH
#!/usr/bin/env bash
echo '{"score": 0, "reason": "saw $token\\nin the diff $(printf 'x%.0s' {1..600})"}'
SH
  printf '#!/usr/bin/env bash\necho "%s %s"\n' "$token" "$(printf 'y%.0s' {1..600})" > "$TMP/gen_leak.sh"
  chmod +x "$TMP/judge_leak.sh" "$TMP/gen_leak.sh"
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$TMP/gen_leak.sh" EVAL_JUDGE_CMD="$TMP/judge_leak.sh" \
    run --separate-stderr bash "$AB" model-half model-half2 deep-review
  [[ "$output" != *"$token"* ]] || false
  jq -e '.sets[0].candidate_cases[0].why | startswith("saw ***REDACTED-GH-TOKEN*** in the diff") and length == 400' <<<"$output"
  jq -e '.sets[0].candidate_cases[0].answer | startswith("***REDACTED-GH-TOKEN*** y") and length == 400' <<<"$output"
}

@test "a key header in a model's text costs the text, not the cases or the verdict" {
  printf '#!/usr/bin/env bash\necho %q\n' '{"score": 0, "reason": "-----BEGIN PRIVATE KEY----- abc"}' > "$TMP/judge_key.sh"
  chmod +x "$TMP/judge_key.sh"
  EVALS_DIR="$TMP/evals" EVAL_ENGINE_CMD="$GEN_STUB" EVAL_JUDGE_CMD="$TMP/judge_key.sh" \
    run --separate-stderr bash "$AB" model-half model-half2 deep-review
  [ "$status" -eq 0 ]
  [[ "$output" != *"PRIVATE KEY"* ]] || false
  [ "$(jq -c '[.sets[0].candidate_cases[] | [.id, .pass]]' <<<"$output")" = '[["deep-approve",false],["deep-escalate",false]]' ]
  [ "$(jq -c '[.sets[0].candidate_cases[] | has("why") or has("answer")]' <<<"$output")" = '[false,false]' ]
  jq -e '.sets[0].candidate_cases[] | (has("why") | not) and (has("answer") | not)' <<<"$output"
}
