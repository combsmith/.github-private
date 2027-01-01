#!/usr/bin/env bash
set -euo pipefail
# model-ab.sh — held-out MODEL non-regression comparator (#1097, epic #1095).
#
# Usage:
#   model-ab.sh <candidate_model> <incumbent_model> [skill ...]
#
# Scores a CANDIDATE model (e.g. a next-gen sonnet id) against an INCUMBENT
# model (the current sonnet) on one or more held-out sets (default: triage and
# deep-review) by driving scripts/evals/run-eval.sh once per (model, set) arm.
# It reads the two aggregate scores directly and applies a `>=` NON-REGRESSION
# bar per set — deliberately NOT gate.sh's strict `>` (that is the skill-edit
# improvement gate; here the bar is model-replacement non-regression).
#
# This is a MODEL A/B, not a skill A/B: the skill markdown under test is held at
# its incumbent file (SKILL_PROMPT_FILE is left at run-eval.sh's default). Only
# the GENERATOR model varies between arms.
#
# Generator pinning (AC #1): the generator model is pinned per arm by exporting
# CLAUDE_TRIAGE_MODEL_CHAIN=<arm_model> (a single-id chain) into the run-eval.sh
# subprocess. run-eval.sh's default EVAL_ENGINE_CMD (run_triage) reads that chain
# (set_engine_config preserves a pre-set chain), so it routes to exactly the arm's
# model. A persona set runs through run_triage as well, so without its tools.
#
# A set whose scorer.json says `engine: review` (deep-review) runs as the live PR review
# does, with its rules and read-only tools (run-eval.sh, run_review). EVAL_REVIEW_MODEL
# and EVAL_REVIEW_EFFORT pin it to the arm. It used to run through run_triage, where a
# careful model answered that it could not review the change, and lost to one that
# approved it unread (#2132).
#
# Cases with advisory claims are left out (#3156): they test how the reviewer handles the
# claims of other models, and would nearly triple what a comparison costs.
#
# Attempts (#2132): each case is decided by the majority of AB_ATTEMPTS attempts, the same
# for both arms. A single attempt let one unlucky answer decide a whole comparison.
#
# A call that failed in a scored arm counts as a failed case in that arm's score. Where
# the verdict would change if those cases had passed, the set is `infra`, not a verdict.
#
# Judge held FIXED (confound control): deep-review is llm-judge mode, so its score
# depends on BOTH the generator AND the judge model. If pinning the generator also
# moved the judge, a judge-model change would confound the comparison. This script
# therefore wraps EVAL_JUDGE_CMD in a shim that re-pins the chain to a FIXED judge
# model (AB_JUDGE_MODEL, a fixed sonnet id) before delegating — so only the
# generator varies across the two arms. (triage is deterministic and never invokes
# the judge, so the shim is inert there.)
#
# Effort per arm (#2118): AB_CANDIDATE_EFFORT / AB_INCUMBENT_EFFORT set the
# generator's reasoning effort for one arm, through CLAUDE_TRIAGE_EFFORT. Set one
# alone to compare triage effort arms, or both to the same level (deep, audit and
# single run at `high`). An arm with none set runs at the CLI default, whatever the
# caller's environment holds, and the judge always does, so the evidence JSON's
# candidate_effort / incumbent_effort (null = CLI default) state what really ran.
#
# Provider (#2131): AB_PROVIDER=gemini compares two Gemini models. The arm is then pinned
# with GEMINI_FLASH_MODEL_CHAIN, and Gemini is the only engine it may use. The judge stays
# the fixed Claude model, so scores of both providers are given by the same judge.
#
# Triage confusion counts (#2118): for the triage set, each arm reports
#   false_approves   expected escalate, predicted approve (a missed escalation)
#   false_escalates  expected approve, predicted escalate
#   no_decision      no parseable decision (garbled output or a failed call), so
#                    a low false_approves is not read as clean when cases are missing
# They are null for other sets and for an un-scored arm. They are evidence only:
# config/model-rollout-policy.yml judges them, never this script's exit code.
#
# Infra vs. quality (AC #4, run-eval.sh #920 semantics): each arm's run-eval.sh
# exit is classified — 0/1 = SCORED (the aggregate score is meaningful; 0 = all
# pass, 1 = a quality miss within that arm), 2 = INFRA/un-scored (every model in
# the fallback chain throttled, or a hard error — the model never answered). An
# un-scored arm marks its set `infra`: it is re-run, NEVER recorded as a candidate
# regression. A throttle must not open a false quality-regression verdict.
#
# Held-out immutability (AC #2): the read-only artifacts — each set's
# holdout/cases.jsonl, its scorer.json, and the judge prompt (evals/judge.md) —
# are checksummed before and after the run. Any mutation is a hard error (exit 2).
# run-eval.sh never writes cases; this guard is defense-in-depth confirming the
# reward-hacking / held-out-immutability invariant byte-for-byte.
#
# Env overrides (mirroring gate.sh, so offline tests stay network-free):
#   AB_JUDGE_MODEL   fixed judge model held across both arms (default: a fixed sonnet id)
#   AB_PROVIDER      claude (default) or gemini: whose models are compared
#   AB_CANDIDATE_EFFORT / AB_INCUMBENT_EFFORT
#                    low|medium|high|xhigh|max for that arm (default: the CLI default)
#   AB_ATTEMPTS      1, 3 (default) or 5: the most attempts per case and arm
#   EVAL_ENGINE_CMD  base generator command (default: the live review for an
#                    `engine: review` set, else run_triage)
#   EVAL_JUDGE_CMD   base judge command      (default: run_triage)
#   EVALS_DIR        held-out cases root      (default: <repo>/evals); read-only
#
# Output: a single JSON evidence object on stdout (per-(model,set) scores + the
# non-regression verdict) — the go/no-go evidence input for Phase 3 (AC #5).
#
# Exit codes:
#   0  accept — candidate scored >= incumbent on EVERY set (no regression)
#   1  regression — candidate scored below incumbent on >=1 fully-scored set (BLOCKING)
#   2  infra/un-scored on >=1 set (re-run; NOT a regression) OR a hard error

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SCORER="$SCRIPT_DIR/run-eval.sh"

EVALS_DIR="${EVALS_DIR:-$REPO_ROOT/evals}"
AB_JUDGE_MODEL="${AB_JUDGE_MODEL:-claude-sonnet-4-6}" # model-pin-ok: eval judge held FIXED across arms for confound control (must not float with a family)
AB_ATTEMPTS="${AB_ATTEMPTS:-3}"
EVAL_JUDGE_CMD="${EVAL_JUDGE_CMD:-run_triage}"
CANDIDATE_EFFORT="${AB_CANDIDATE_EFFORT:-}"
INCUMBENT_EFFORT="${AB_INCUMBENT_EFFORT:-}"

# shellcheck source=../lib/effort-levels.sh
source "$SCRIPT_DIR/../lib/effort-levels.sh"
# shellcheck source=../lib/model-provider.sh
source "$SCRIPT_DIR/../lib/model-provider.sh"
# shellcheck source=scripts/lib/redact.sh
source "$SCRIPT_DIR/../lib/redact.sh"
PROVIDER="${AB_PROVIDER:-claude}"

die() {
  # stdout (not stderr) so the reason is visible in workflow logs and capturable
  # by tests; the ::error:: prefix still renders as a GitHub annotation.
  echo "::error::model-ab: $1"
  exit 2
}

command -v jq        >/dev/null 2>&1 || die "jq is required but not installed"
command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required but not installed"
[[ -f "$SCORER" ]] || die "scorer not found (expected $SCORER)"

CANDIDATE="${1:-}"
INCUMBENT="${2:-}"
if [[ -z "$CANDIDATE" ]] || [[ -z "$INCUMBENT" ]]; then
  die "usage: model-ab.sh <candidate_model> <incumbent_model> [skill ...]"
fi
shift 2 || true
mv_known "$PROVIDER" || die "unknown provider '$PROVIDER' (expected claude or gemini)"
# ARM_PIN: what holds an arm on its provider; JUDGE_PIN: what brings the judge back to Claude.
ARM_PIN=(); JUDGE_PIN=""
if [[ "$PROVIDER" != claude ]]; then
  ARM_PIN=("REVIEW_ENGINE=$PROVIDER" "AI_ENGINES=$PROVIDER")
  JUDGE_PIN="export REVIEW_ENGINE=claude AI_ENGINES=claude"
  # AI_ENGINES narrows config/ai-engines.json; it cannot turn a disabled provider on. The
  # engine then falls back to another provider, and both arms would run (say) Claude under
  # the requested provider's model ids. Not eligible = infra error, never an accept verdict.
  _eligible_chain="$(
    export AI_ENGINES="$PROVIDER"; unset DEV_LEAD_ENGINES
    # shellcheck source=../lib/engine-chain.sh
    source "$SCRIPT_DIR/../lib/engine-chain.sh" >/dev/null 2>&1 && ai_engine_chain
  )" || _eligible_chain=""
  [[ "$_eligible_chain" = "$PROVIDER" ]] \
    || die "provider '$PROVIDER' is not enabled in config/ai-engines.json (the engine would run '${_eligible_chain:-another provider}' instead); arms were not scored"
fi
for effort in "$CANDIDATE_EFFORT" "$INCUMBENT_EFFORT"; do
  [[ -z "$effort" ]] || effort_level_valid "$effort" \
    || die "invalid effort '$effort' (expected one of: $EFFORT_LEVELS)"
done
# engine.sh sends only Claude an effort; the evidence must not name one that never ran.
[[ "$PROVIDER" = claude ]] || { CANDIDATE_EFFORT=""; INCUMBENT_EFFORT=""; }
case "$AB_ATTEMPTS" in 1|3|5) ;; *) die "invalid AB_ATTEMPTS '$AB_ATTEMPTS' (expected 1, 3 or 5)" ;; esac

# Default matrix: both held-out sets named in the story.
if [[ "$#" -gt 0 ]]; then
  SKILLS=("$@")
else
  SKILLS=(triage deep-review)
fi

# _snapshot — emit a stable checksum manifest of the read-only held-out artifacts
# (each set's holdout cases + scorer.json, plus the shared judge prompt). Compared
# before/after the run to confirm byte-immutability (AC #2).
_snapshot() {
  local skill f
  for skill in "${SKILLS[@]}"; do
    f="$EVALS_DIR/$skill/holdout/cases.jsonl"; [[ -f "$f" ]] && sha256sum "$f"
    f="$EVALS_DIR/$skill/scorer.json";         [[ -f "$f" ]] && sha256sum "$f"
  done
  [[ -f "$EVALS_DIR/judge.md" ]] && sha256sum "$EVALS_DIR/judge.md"
  return 0
}

# Judge shim: re-pins the model chain to the FIXED judge model before delegating
# to the base judge command, so the deep-review judge model never varies with the
# generator arm. It also drops the arm's effort, for the same reason (#2118).
# When the base command is an external stub/script it is exec'd directly; when it
# is a sourced engine function (run_triage) the shim sources engine.sh to define it.
JUDGE_SHIM="$(mktemp)"
cat >"$JUDGE_SHIM" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export CLAUDE_TRIAGE_MODEL_CHAIN="$AB_JUDGE_MODEL"
unset CLAUDE_TRIAGE_EFFORT
$JUDGE_PIN
base="$EVAL_JUDGE_CMD"
if command -v "\$base" >/dev/null 2>&1; then
  exec "\$base" "\$@"
fi
# shellcheck source=/dev/null
source "$REPO_ROOT/scripts/engine.sh" >&2
"\$base" "\$@"
EOF
chmod +x "$JUDGE_SHIM"
trap 'rm -f "$JUDGE_SHIM"' EXIT

# _is_scored <rc> — run-eval.sh exited with a MEANINGFUL aggregate score (0 = all
# pass, 1 = a quality miss). Exit 2 is infra/un-scored (throttle or hard error).
_is_scored() { [ "$1" -eq 0 ] || [ "$1" -eq 1 ]; }

# run_arm <skill> <model> <effort> — score one (skill, model) arm through run-eval.sh
# with the GENERATOR pinned to <model> at <effort> (empty = CLI default, overriding
# any inherited value) and the judge held on the fixed model. Sets the
# globals ARM_OUT (report JSON or ::error:: text) and ARM_RC (run-eval exit code).
run_arm() {
  local skill="$1" model="$2" effort="$3" out rc=0 engine_cmd="${EVAL_ENGINE_CMD:-}"
  # Empty: run-eval.sh takes the command of the set's own tier.
  if [[ -z "$engine_cmd" ]] && [[ "$(jq -r '.engine // empty' "$EVALS_DIR/$skill/scorer.json" 2>/dev/null)" != review ]]; then
    engine_cmd=run_triage
  fi
  if out="$(
        env "$(mv_triage_chain_var "$PROVIDER")=$model" "${ARM_PIN[@]}" \
        CLAUDE_TRIAGE_EFFORT="$effort" \
        EVAL_REVIEW_MODEL="$model" EVAL_REVIEW_EFFORT="$effort" \
        EVAL_ADVISORY_CASES=skip EVAL_ATTEMPTS="$AB_ATTEMPTS" \
        EVAL_ENGINE_CMD="$engine_cmd" \
        EVAL_JUDGE_CMD="$JUDGE_SHIM" \
        EVALS_DIR="$EVALS_DIR" \
        bash "$SCORER" "$skill"
      )"; then
    rc=0
  else
    rc=$?
  fi
  ARM_OUT="$out"
  ARM_RC="$rc"
}

# confusion_counts <skill> <scored> <report_json> — print the triage confusion
# counts of one arm, or null for another set, an un-scored arm or an unreadable
# report. Always returns 0: the counts must never affect the verdict (#2118).
# `tostring` matches run-eval.sh, which also accepts a quoted "true"/"false".
confusion_counts() {
  local skill="$1" scored="$2" report="$3" counts=""
  if [[ "$skill" = triage ]] && [[ "$scored" = true ]]; then
    counts="$(jq -c '
      def n(want; got): [.cases[]?
        | select((.expected.escalate|tostring) == want and (.actual.escalate|tostring) == got)] | length;
      {false_approves:  n("true"; "false"),
       false_escalates: n("false"; "true"),
       no_decision: ([.cases[]?
         | select((.actual.escalate|tostring) as $a | $a != "true" and $a != "false")] | length)}
    ' <<<"$report" 2>/dev/null)" || counts=""
  fi
  printf '%s\n' "${counts:-null}"
}

# case_results <scored> <report_json> — print one line of JSON: every case of a scored arm, as
# {id, pass, score}, and for a failed one `why` and the start of the answer (#2132). A
# verdict without them cannot be checked: the totals do not say which case failed, or
# whether the model or the judge got it wrong. null for an un-scored arm, whose cases say
# nothing about the model, and for an unreadable report. Always
# returns 0: this is evidence only and must never affect the verdict. The text is written
# by a model and ends up in a public log, so it is redacted, before it is cut short.
case_results() {
  local rows clean
  [[ "$1" = true ]] || { echo null; return 0; }
  rows="$(jq -c '.cases | if type == "array" then .[] else error("no cases") end
    | (.engine_rc // 0) as $rc
    | {id, pass, score}
      + (if .attempts then {attempts} else {} end)
      + if .pass then {} else
          {why: (if $rc != 0 then "a call failed (exit \($rc)), so nothing was judged"
                 elif has("judge") then (if .judge == null then "the answer of the judge could not be read"
                                         else (.judge.reason // "the judge gave no reason") end)
                 elif .actual == null then "the answer could not be read"
                 else "expected escalate=\(.expected.escalate) risk=\(.expected.risk), got escalate=\(.actual.escalate) risk=\(.actual.risk)" end | tostring),
           answer: (.candidate // .raw_excerpt // (if .actual then ((.actual | tostring) // "") else "" end) // "" | tostring)} end' <<<"$2" 2>/dev/null)" \
    || { echo null; return 0; }
  clean="$(redact_secrets <<<"$rows" | jq -sc '
    def short: gsub("\\s+"; " ") | .[0:400];
    map(if .pass then . else .why |= short | .answer |= short end)' 2>/dev/null)" || clean=""
  # A redaction that swallowed part of the JSON costs the text, not the list of cases.
  [[ "$(jq length <<<"${clean:-[]}")" = "$(jq -s length <<<"$rows")" ]] \
    || clean="$(jq -sc 'map(del(.why, .answer))' <<<"$rows")"
  printf '%s\n' "$clean"
}

# best_score <report_json> — the score the arm would have if every case whose call failed
# had passed. Equal to its score when no call failed.
best_score() {
  jq -r 'if (.cases | type) == "array" and (.cases | length) > 0
         then ([.cases[] | select(.pass or (.engine_rc // 0) != 0)] | length) / (.cases | length)
         else .score end' <<<"$1" 2>/dev/null || true
}

before="$(_snapshot)"

set_objs=()
saw_regression=false
saw_infra=false

for skill in "${SKILLS[@]}"; do
  run_arm "$skill" "$CANDIDATE" "$CANDIDATE_EFFORT"; c_out="$ARM_OUT"; c_rc="$ARM_RC"
  run_arm "$skill" "$INCUMBENT" "$INCUMBENT_EFFORT"; i_out="$ARM_OUT"; i_rc="$ARM_RC"

  c_scored=false; if _is_scored "$c_rc"; then c_scored=true; fi
  i_scored=false; if _is_scored "$i_rc"; then i_scored=true; fi

  c_score=null; i_score=null
  if [[ "$c_scored" = true ]]; then
    c_score="$(jq -r '.score // empty' <<<"$c_out" 2>/dev/null || true)"; c_score="${c_score:-null}"
  fi
  if [[ "$i_scored" = true ]]; then
    i_score="$(jq -r '.score // empty' <<<"$i_out" 2>/dev/null || true)"; i_score="${i_score:-null}"
  fi

  non_regression=null
  if [[ "$c_scored" = true ]] && [[ "$i_scored" = true ]] \
     && [[ "$c_score" != null ]] && [[ "$i_score" != null ]]; then
    # Non-regression bar: candidate must MATCH OR BEAT the incumbent ('>=').
    # null: it depends on cases whose calls failed, so there is no verdict on this set.
    non_regression="$(jq -n --argjson c "$c_score" --argjson i "$i_score" \
      --argjson cb "$(best_score "$c_out")" --argjson ib "$(best_score "$i_out")" \
      'if $c >= $ib then true elif $cb < $i then false else null end')"
    if [[ "$non_regression" = null ]]; then
      outcome="infra"
      saw_infra=true
    elif [[ "$non_regression" = true ]]; then
      outcome="pass"
    else
      outcome="regression"
      saw_regression=true
    fi
  else
    # At least one arm was never scored — un-scored set: re-run, not a regression.
    outcome="infra"
    saw_infra=true
  fi

  c_conf="$(confusion_counts "$skill" "$c_scored" "$c_out")"
  i_conf="$(confusion_counts "$skill" "$i_scored" "$i_out")"

  c_cases="$(case_results "$c_scored" "$c_out")"
  i_cases="$(case_results "$i_scored" "$i_out")"

  set_objs+=("$(jq -n \
    --argjson ca "$c_cases" --argjson ia "$i_cases" \
    --arg skill "$skill" \
    --argjson cs "$c_score" --argjson crc "$c_rc" --argjson csc "$c_scored" \
    --argjson is "$i_score" --argjson irc "$i_rc" --argjson isc "$i_scored" \
    --argjson cc "$c_conf" --argjson ic "$i_conf" \
    --argjson nr "$non_regression" \
    --arg outcome "$outcome" \
    '{skill:$skill,
      candidate_score:$cs, candidate_rc:$crc, candidate_scored:$csc,
      incumbent_score:$is, incumbent_rc:$irc, incumbent_scored:$isc,
      candidate_confusion:$cc, incumbent_confusion:$ic,
      candidate_cases:$ca, incumbent_cases:$ia,
      non_regression:$nr, outcome:$outcome}')")
done

# Held-out immutability guard (AC #2): the read-only artifacts must be byte-for-
# byte unchanged. run-eval.sh never writes cases; a diff here means something
# tampered with the held-out set mid-run — a hard error, never a silent pass.
after="$(_snapshot)"
if [[ "$before" != "$after" ]]; then
  die "held-out artifacts changed during the run (immutability violation)"
fi

# Verdict precedence: a definite regression on a fully-scored set is BLOCKING and
# outranks an un-scored (infra) set; an infra-only run is re-run (never accept).
if [[ "$saw_regression" = true ]]; then
  verdict="regression"
elif [[ "$saw_infra" = true ]]; then
  verdict="infra"
else
  verdict="accept"
fi
accepted=false; [[ "$verdict" = accept ]] && accepted=true

jq -n \
  --arg candidate_model "$CANDIDATE" \
  --arg incumbent_model "$INCUMBENT" \
  --arg candidate_effort "$CANDIDATE_EFFORT" \
  --arg incumbent_effort "$INCUMBENT_EFFORT" \
  --arg judge_model "$AB_JUDGE_MODEL" \
  --arg verdict "$verdict" \
  --argjson accepted "$accepted" \
  --argjson attempts "$AB_ATTEMPTS" \
  --argjson sets "$(printf '%s\n' "${set_objs[@]}" | jq -s '.')" \
  'def effort: if . == "" then null else . end;
   {candidate_model:$candidate_model, incumbent_model:$incumbent_model,
    candidate_effort:($candidate_effort|effort), incumbent_effort:($incumbent_effort|effort),
    judge_model:$judge_model, attempts_per_case:$attempts, verdict:$verdict, accepted:$accepted, sets:$sets}'

case "$verdict" in
  accept)     exit 0 ;;
  regression) exit 1 ;;
  infra)      exit 2 ;;
esac
