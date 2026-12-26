# shellcheck shell=bash
# scripts/lib/adjudicate.sh — tier 4 "adjudicate" of the PR-review cascade (#2495).
#
# The cascade hands a PR to a human when its verdict would escalate
# (post-pr-review.sh's decision=escalate branch) or when the review-cycle cap is
# reached (review-one-pr.sh). Tier 4 puts a second opinion from the strongest
# model, Fable, in front of both. Fable sees the diff and every prior tier's
# output and returns the same JSON contract as the other tiers. Only a confirmed
# `escalate` goes on to the human. An `approve` or `request_changes` replaces
# the verdict that gets posted.
#
# Guardrails:
#   - Opt-in: the Actions variable PR_REVIEW_ADJUDICATE=true. Anything else is off.
#   - The model is `ai_model_for_family fable`, never a hard-pinned id.
#   - The verdict is read only from $OUTPUT_FILE and validated strictly. It is
#     never parsed out of the model's discussion text, under the model sandbox
#     too: there Fable writes one file (model_sandbox_call_file, #2522).
#   - A rate limit, an error or invalid JSON falls back to today's human
#     escalation. Tier 4 never approves by default.
#   - A 25-minute watchdog stops the whole Fable process tree, sandboxed or not,
#     before run_adjudication returns, and each run writes its own output file,
#     so a late write cannot reach a later PR in the same batch (#2522).
#   - HIGH goes to a human: Fable may neither approve nor send to the automated
#     fixer (request_changes) a PR that the security audit, the escalating
#     verdict or Fable itself rated HIGH (#2522).
#   - One completed adjudication per head SHA, recorded by a bot-authored marker:
#       <!-- pr-review-agent adjudicate v1 sha=<SHA> trigger=… outcome=… decision=… overrode=… -->
#     Only `outcome=ok` blocks a re-run at that SHA. A rate-limited or failed run
#     does not, so tier 4 can run again once a human clears the hold (#2522).
#     On the cycle-cap path tier 4 also never re-runs itself: once it has run
#     since the last reset (the same reset events as the cycle cap), the cap goes
#     straight to a human.
#
# Out of scope (these go straight to a human, as before): a single-review failure
# after retries, a label-write failure, and the dev-lead guards.
#
# Sourced by review-one-pr.sh and post-pr-review.sh. Defines functions only.

_ADJ_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Reset-event definitions (_REVIEW_CYCLE_JQ_DEFS) and AUTOMATION_BOT_LOGINS.
if [[ -z "${_REVIEW_CYCLE_JQ_DEFS:-}" ]]; then
  # shellcheck source=review-cycle.sh
  source "$_ADJ_LIB_DIR/review-cycle.sh"
fi

ADJUDICATE_MARKER_PREFIX='<!-- pr-review-agent adjudicate v1 sha='
: "${ADJUDICATE_PROMPT:=$_ADJ_LIB_DIR/../../prompts/adjudicate.md}"
# Per-section cap on the context inlined into the adjudication prompt.
: "${ADJUDICATE_CONTEXT_MAX_CHARS:=40000}"
# A non-numeric or zero cap would make `head -c` abort the review: fall back.
if [[ ! "$ADJUDICATE_CONTEXT_MAX_CHARS" =~ ^[1-9][0-9]*$ ]]; then
  ADJUDICATE_CONTEXT_MAX_CHARS=40000
fi

# adjudicate_enabled — 0 only when PR_REVIEW_ADJUDICATE is the literal `true`.
adjudicate_enabled() {
  [[ "${PR_REVIEW_ADJUDICATE:-false}" == "true" ]]
}

# adjudicate_escalates_to_human <decision> <risk>
#   0 when post-pr-review.sh would hand this verdict to a human: an `escalate`
#   that does not qualify for an automated fix-request (AI delegation on, review
#   cycles left, risk not HIGH). The single source of that rule for both scripts.
adjudicate_escalates_to_human() {
  local decision="${1:-}" risk="${2:-}"
  [[ "$decision" == "escalate" ]] || return 1
  if [[ "${AI_DELEGATION_ENABLED:-false}" == "true" ]] \
     && [ "${REVIEW_CYCLE:-0}" -lt "${MAX_REVIEW_CYCLES:-3}" ] \
     && [[ "$risk" != "HIGH" ]]; then
    return 1
  fi
  return 0
}

# _adj_bots_json — automation logins (AUTOMATION_BOT_LOGINS plus BOT_USER) as JSON.
_adj_bots_json() {
  printf '%s %s' "${AUTOMATION_BOT_LOGINS:-}" "${BOT_USER:-donpetry-bot}" \
    | jq -R 'split(" ") | map(select(. != "")) | unique' 2>/dev/null || echo '[]'
}

# adjudicate_done_at_sha <items_json> <sha>
#   0 when an automation-authored review/comment already records a COMPLETED
#   adjudication (outcome=ok) at <sha>. A rate-limited, errored or otherwise failed
#   run does not count, so it can be retried at the same SHA (#2522). A marker
#   pasted by anyone else does not count either.
adjudicate_done_at_sha() {
  local items="${1:-[]}" sha="${2:-}"
  [[ "$sha" =~ ^[0-9A-Fa-f]+$ ]] || return 1
  jq -e --argjson bots "$(_adj_bots_json)" \
    --arg re "<!-- pr-review-agent adjudicate v1 sha=${sha} [^>]*outcome=ok[ -]" \
    "$_REVIEW_CYCLE_JQ_DEFS"'
    any(.[]; is_automation_author($bots) and ((.body // "") | test($re)))
  ' <<<"$items" >/dev/null 2>&1
}

# _ADJ_RESET_JQ — jq that binds $reset to the latest cycle-cap reset event (a
# human approval or a human escalation), exactly as compute_review_cycle does.
_ADJ_RESET_JQ='
  map(select(.when != null and .when != ""))
  | ([.[] | select(is_human_approval($bots)) | .when] | max // "") as $last_approval
  | ([.[] | select(is_escalation) | (escalation_reset_ts($bots) // .when)] | max // "") as $last_escalation
  | (if $last_approval > $last_escalation then $last_approval else $last_escalation end) as $reset
'

# adjudicate_since_reset <items_json>
#   0 when tier 4 already ran (bot-authored marker) after the latest reset event,
#   so a cap reached after tier 4's own verdict goes straight to a human. A marker
#   inside an escalation comment does not count: that comment IS a reset event, and
#   its createdAt can trail its own `reset=` stamp, so its tier-4 run belongs to the
#   window it closed, not the next one.
adjudicate_since_reset() {
  local items="${1:-[]}"
  jq -e --argjson bots "$(_adj_bots_json)" --arg m "$ADJUDICATE_MARKER_PREFIX" \
    "$_REVIEW_CYCLE_JQ_DEFS$_ADJ_RESET_JQ"'
    | any(.[]; is_automation_author($bots) and ((.body // "") | contains($m))
               and (is_escalation | not) and (.when > $reset))
  ' <<<"$items" >/dev/null 2>&1
}

# adjudicate_prior_reviews <items_json>
#   Print the cascade's own verdicts since the latest reset (the prior cycles the
#   cap counted), oldest first, the last five, each capped.
adjudicate_prior_reviews() {
  local items="${1:-[]}"
  jq -r --argjson bots "$(_adj_bots_json)" "$_REVIEW_CYCLE_JQ_DEFS$_ADJ_RESET_JQ"'
    | [.[] | select(is_automation_author($bots) and has_marker and (.when > $reset))]
    | sort_by(.when) | .[-5:] | .[]
    | "--- \(.when) ---\n\((.body // "") | .[0:6000])\n"
  ' <<<"$items" 2>/dev/null || true
}

# adjudicate_prior_high_risk <items_json>
#   0 when any automation-authored verdict marker since the latest reset carries
#   risk=HIGH. Human comments and pre-reset history are ignored; unlike
#   adjudicate_prior_reviews the window is not capped at five entries.
adjudicate_prior_high_risk() {
  local items="${1:-[]}"
  jq -e --argjson bots "$(_adj_bots_json)" "$_REVIEW_CYCLE_JQ_DEFS$_ADJ_RESET_JQ"'
    | any(.[]; is_automation_author($bots) and has_marker and (.when > $reset)
        and ((.body // "") | test("<!-- decision=[a-z-]+ risk=HIGH -->|<!-- pr-review-agent v1 [^>]*risk=HIGH -->")))
  ' <<<"$items" >/dev/null 2>&1
}

# adjudicate_validate <file>
#   0 when <file> holds the tier-4 contract: an object with decision
#   approve|request_changes|escalate, risk LOW|MEDIUM|HIGH, a non-empty summary
#   string and a findings array. Anything else is invalid and never approves.
adjudicate_validate() {
  local f="${1:-}"
  [[ -f "$f" ]] && [[ ! -L "$f" ]] && [[ -s "$f" ]] || return 1
  jq -e '
    type == "object"
    and ((.decision // "") | IN("approve", "request_changes", "escalate"))
    and ((.risk // "") | IN("LOW", "MEDIUM", "HIGH"))
    and ((.summary | type) == "string") and ((.summary | length) > 0)
    and ((.findings | type) == "array")
  ' "$f" >/dev/null 2>&1
}

# adjudicate_guard <decision> [<risk> ...]
#   Echo the decision after the guardrails: an approve or a request_changes becomes
#   escalate unless every given risk is empty, LOW or MEDIUM (any case). Callers
#   pass the security audit's risk (empty when no audit ran), the escalating
#   verdict's own risk and Fable's risk, so a HIGH from any of them, or a value the
#   guard does not know, keeps the PR with a human. request_changes is guarded too
#   (#2522): it posts a fix-request for the automated fixer, and HIGH never
#   delegates, the same rule adjudicate_escalates_to_human applies without tier 4.
adjudicate_guard() {
  local decision="${1:-}" r
  shift || true
  if [ "$decision" = "approve" ] || [ "$decision" = "request_changes" ]; then
    for r in "$@"; do
      case "$(printf '%s' "$r" | tr '[:lower:]' '[:upper:]')" in
        ''|LOW|MEDIUM) ;;
        *) echo "escalate"; return 0 ;;
      esac
    done
  fi
  echo "$decision"
}

# adjudicate_context_append <ctx_file> <label> <file>
#   Append <file> to the prompt context under a heading, capped. Absent or empty
#   files are skipped.
adjudicate_context_append() {
  local ctx="$1" label="$2" f="$3"
  [[ -s "$f" ]] || return 0
  {
    printf '### %s\n\n```\n' "$label"
    head -c "$ADJUDICATE_CONTEXT_MAX_CHARS" "$f"
    printf '\n```\n\n'
  } >> "$ctx"
}

# _adj_is_rate_limited <text> — engine.sh's is_rate_limited when loaded.
_adj_is_rate_limited() {
  if declare -F is_rate_limited >/dev/null 2>&1; then
    is_rate_limited "$1"
  else
    printf '%s\n' "$1" | grep -qiE 'rate.?limit|usage limit|429|overloaded'
  fi
}

# _adj_sandboxed — 0 when review models run as the sandbox user (model-sandbox.sh).
_adj_sandboxed() {
  declare -F model_sandbox_enabled >/dev/null 2>&1 && model_sandbox_enabled
}

# _adj_stop_tree <pid> — print <pid> and every descendant, parents first,
# stopping each as it is found so none can fork a child the walk would miss.
# A process the runner may not signal (the root-owned sudo of the model sandbox
# and what runs under it) is listed but not stopped; _adj_kill_tree reaps those.
_adj_stop_tree() {
  local pid="$1" child
  kill -STOP "$pid" 2>/dev/null || true
  printf '%s\n' "$pid"
  for child in $(pgrep -P "$pid" 2>/dev/null); do
    _adj_stop_tree "$child"
  done
}

# _adj_kill_tree <pid> — the watchdog's kill: stop the whole tree under <pid>,
# kill everything still running as the sandbox's model user (the runner cannot
# signal it directly), then SIGKILL the tree. Signalling only direct children
# would miss the claude CLI, a grandchild (#2522).
_adj_kill_tree() {
  local pids p
  pids="$(_adj_stop_tree "$1")"
  if _adj_sandboxed; then
    model_sandbox_reap
  fi
  for p in $pids; do
    kill -KILL "$p" 2>/dev/null || true
  done
}

# run_adjudication <trigger> <context_file> <out_file>
#   Run Fable over the adjudicate prompt plus <context_file>, which writes its
#   verdict to <out_file> ($OUTPUT_FILE). Sets:
#     ADJ_MODEL    the resolved Fable id (ai_model_for_family fable)
#     ADJ_OUTCOME  ok | rate-limited | error | invalid-json | engine-unsupported
#   Returns 0 only when <out_file> holds a valid verdict. A failure never exits
#   the caller and never produces a verdict, so the caller escalates to a human.
#   Token records go to TOKEN_LOG_FILE through run_agentic under tier `adjudicate`.
#   The model writes to a per-run file, moved to <out_file> only once valid, so a
#   process left over from an earlier run cannot supply this one's verdict.
run_adjudication() {
  local trigger="$1" ctx="$2" out="$3"
  local dir prompt stdout_f stderr_f rc=0 so se run_pid watchdog_pid run_out fired
  ADJ_OUTCOME="" ADJ_MODEL=""
  if ! declare -F ai_model_for_family >/dev/null 2>&1; then
    # shellcheck source=engine-models.sh
    source "$_ADJ_LIB_DIR/engine-models.sh"
  fi
  ADJ_MODEL="$(ai_model_for_family fable 2>/dev/null)" || ADJ_MODEL=""
  if [[ "${REVIEW_ENGINE:-claude}" != "claude" ]]; then
    echo "    [tier4] Fable needs the claude engine (REVIEW_ENGINE=${REVIEW_ENGINE:-}) — not adjudicating"
    ADJ_OUTCOME="engine-unsupported"
    return 1
  fi
  if [[ -z "$ADJ_MODEL" ]] || ! declare -F run_agentic >/dev/null 2>&1; then
    echo "::warning::[tier4] could not resolve the Fable model or the engine is not loaded — not adjudicating"
    ADJ_OUTCOME="error"
    return 1
  fi

  dir="$(dirname "$out")"
  mkdir -p "$dir"
  prompt="$dir/adjudicate-prompt.md"
  stdout_f="$dir/adjudicate-stdout.txt"
  stderr_f="$dir/adjudicate.log"
  {
    cat "$ADJUDICATE_PROMPT"
    printf '\n\n## Adjudication context\n\n'
    printf 'PR_URL: %s\n' "${PR_URL:-}"
    printf 'PR_HEAD_SHA: %s\n' "${PR_HEAD_SHA:-}"
    printf 'ADJUDICATION_TRIGGER: %s\n\n' "$trigger"
    cat "$ctx" 2>/dev/null || true
  } > "$prompt"
  rm -f "$out"
  if ! run_out="$(mktemp "$dir/adjudicate-run.XXXXXXXX")" || ! fired="$(mktemp -u "$dir/adjudicate-watchdog.XXXXXXXX")"; then
    echo "::warning::[tier4] could not create the run's output file — not adjudicating"
    [[ -n "${run_out:-}" ]] && rm -f "$run_out"
    ADJ_OUTCOME="error"
    return 1
  fi

  # A non-numeric or zero override would make `sleep` fail and kill the watchdog.
  local adj_timeout="${ADJUDICATE_TIMEOUT_SECS:-1500}"
  [[ "$adj_timeout" =~ ^[0-9]{1,7}$ ]] && adj_timeout=$((10#$adj_timeout)) || adj_timeout=0
  [[ "$adj_timeout" -gt 0 ]] || adj_timeout=1500

  # A subshell keeps the caller's OUTPUT_FILE untouched. Under the model sandbox
  # the verdict comes only from the one file Fable may write; outside it Fable
  # writes $OUTPUT_FILE with its shell tool. Neither parses its messages.
  # Bound tier 4 to 25 minutes, reserving ~35 minutes in a 60-minute job for
  # earlier tiers and the fallback human escalation. `timeout` cannot exec a shell
  # function (run_agentic), so a watchdog stops the subshell's whole process tree.
  ( export OUTPUT_FILE="$run_out"
    if _adj_sandboxed; then
      model_sandbox_call_file _run_agentic_direct "$prompt" "$ADJ_MODEL" adjudicate
    else
      run_agentic "$prompt" "$ADJ_MODEL" adjudicate
    fi ) >"$stdout_f" 2>"$stderr_f" &
  run_pid=$!
  ( _s=""
    trap '[[ -n "$_s" ]] && kill "$_s" 2>/dev/null; exit 0' TERM
    sleep "$adj_timeout" & _s=$!
    wait "$_s" || exit 0
    trap - TERM
    : > "$fired"
    _adj_kill_tree "$run_pid" ) >/dev/null 2>&1 3>&- &
  watchdog_pid=$!
  wait "$run_pid" || rc=$?
  if [[ -e "$fired" ]]; then
    # The watchdog fired: let it finish, so the tree is gone before we return.
    wait "$watchdog_pid" 2>/dev/null || true
    echo "::warning::[tier4] the watchdog stopped Fable after ${adj_timeout}s"
    [[ "$rc" -ne 0 ]] || rc=124
  else
    kill -TERM "$watchdog_pid" 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true
  fi
  rm -f "$fired"
  so="$(cat "$stdout_f" 2>/dev/null || true)"
  se="$(cat "$stderr_f" 2>/dev/null || true)"

  if [[ "$rc" -ne 0 ]]; then
    if _adj_is_rate_limited "$so" || _adj_is_rate_limited "$se"; then
      ADJ_OUTCOME="rate-limited"
    else
      ADJ_OUTCOME="error"
    fi
    echo "::warning::[tier4] adjudication run failed (exit $rc, $ADJ_OUTCOME) — falling back to human escalation"
    [[ -n "$se" ]] && printf '    [tier4] stderr: %s\n' "${se:0:2000}"
    rm -f "$run_out"
    return 1
  fi
  if ! adjudicate_validate "$run_out"; then
    if [ ! -s "$run_out" ] && { _adj_is_rate_limited "$so" || _adj_is_rate_limited "$se"; }; then
      ADJ_OUTCOME="rate-limited"
    else
      ADJ_OUTCOME="invalid-json"
    fi
    echo "::warning::[tier4] adjudication did not write a valid verdict to OUTPUT_FILE ($ADJ_OUTCOME) — falling back to human escalation"
    rm -f "$run_out"
    return 1
  fi
  if ! mv -f "$run_out" "$out"; then
    rm -f "$run_out"
    ADJ_OUTCOME="error"
    echo "::warning::[tier4] could not keep the verdict — falling back to human escalation"
    return 1
  fi
  ADJ_OUTCOME="ok"
  return 0
}

# _adj_safe <value> — <value> if it is a plain token, else `invalid`, so nothing
# read back from a verdict can close the marker comment or inject markup.
_adj_safe() {
  local v="${1:-}"
  if [[ "$v" =~ ^[A-Za-z0-9._:/@-]*$ ]]; then printf '%s' "$v"; else printf 'invalid'; fi
}

# adjudicate_record_json <trigger> <model> <outcome> <decision> <overrode> <guard>
#   The structured record attached to a verdict as `.adjudication`. <decision> is
#   empty when no valid verdict came back; <guard> is `audit-high` or empty.
adjudicate_record_json() {
  jq -cn --arg t "${1:-}" --arg m "${2:-}" --arg o "${3:-}" --arg d "${4:-}" \
    --arg ov "${5:-false}" --arg g "${6:-}" \
    '{trigger:$t, model:$m, outcome:$o, decision:$d, overrode:($ov == "true"), guard:$g}'
}

# _adj_field <record_json> <field>
_adj_field() {
  local v
  v="$(jq -r --arg f "$2" '.[$f] | if . == null then "" else tostring end' <<<"$1" 2>/dev/null || true)"
  _adj_safe "$v"
}

# adjudicate_note <record_json> <sha>
#   The marker plus a markdown line stating that tier 4 ran, its model, its
#   decision and whether it overrode the escalation (or why it fell back).
adjudicate_note() {
  local rec="$1" sha t m o d ov g dw yn line
  sha="$(_adj_safe "$2")"
  t="$(_adj_field "$rec" trigger)"; m="$(_adj_field "$rec" model)"
  o="$(_adj_field "$rec" outcome)"; d="$(_adj_field "$rec" decision)"
  ov="$(_adj_field "$rec" overrode)"; g="$(_adj_field "$rec" guard)"
  [[ "$ov" == "true" ]] || ov="false"
  dw="${d:-none}"
  [[ "$ov" == "true" ]] && yn="yes" || yn="no"
  printf '%s%s trigger=%s outcome=%s decision=%s overrode=%s -->\n' \
    "$ADJUDICATE_MARKER_PREFIX" "$sha" "${t:-unknown}" "${o:-unknown}" "$dw" "$ov"
  case "$o" in
    ok)
      line="**Tier 4 (adjudicate):** ran on \`${m:-unknown}\` (trigger: ${t:-unknown}) — decision: **${dw}**; overrode the human escalation: **${yn}**. FINAL_TIER=adjudicate"
      if [ "$g" = "audit-high" ]; then
        line="$line"$'\n\n'"Fable returned **approve** or **request_changes**, but the escalating verdict, the security audit or Fable itself rated the PR HIGH risk (or gave a risk the guard could not read), so it still escalates to a human (guardrail): a HIGH-risk PR is never approved by tier 4 and never goes to the automated fixer."
      fi
      ;;
    rate-limited) line="**Tier 4 (adjudicate):** ran on \`${m:-unknown}\` but was rate-limited — falling back to human escalation (no override)." ;;
    invalid-json) line="**Tier 4 (adjudicate):** ran on \`${m:-unknown}\` but returned invalid JSON — falling back to human escalation (no override)." ;;
    engine-unsupported) line="**Tier 4 (adjudicate):** could not run \`${m:-unknown}\`: Fable needs the claude engine — falling back to human escalation (no override)." ;;
    post-failed) line="**Tier 4 (adjudicate):** ran on \`${m:-unknown}\`, but its verdict could not be posted — falling back to human escalation (no override)." ;;
    context-error) line="**Tier 4 (adjudicate):** could not gather the PR context for \`${m:-unknown}\` — falling back to human escalation (no override)." ;;
    *) line="**Tier 4 (adjudicate):** ran on \`${m:-unknown}\` but errored — falling back to human escalation (no override)." ;;
  esac
  printf '%s\n' "$line"
}

# adjudicate_log_line <record_json> — the run-log line for tier 4.
adjudicate_log_line() {
  local rec="$1" g
  g="$(_adj_field "$rec" guard)"
  printf '    [tier4] adjudicate ran: model=%s trigger=%s outcome=%s decision=%s overrode=%s%s\n' \
    "$(_adj_field "$rec" model)" "$(_adj_field "$rec" trigger)" "$(_adj_field "$rec" outcome)" \
    "$(d="$(_adj_field "$rec" decision)"; printf '%s' "${d:-none}")" \
    "$(_adj_field "$rec" overrode)" "${g:+ guard=$g}"
}

# adjudicate_strip <verdict_file>
#   Remove any `.adjudication` a model wrote into its own verdict, in place. Only
#   tier 4 (this file) may attach the record; post-pr-review.sh acts on it, so a
#   self-claimed record could otherwise turn a human escalation into a fix-request.
#   A verdict without the field is left byte-identical.
adjudicate_strip() {
  local v="$1" tmp
  jq -e 'type == "object" and has("adjudication")' "$v" >/dev/null 2>&1 || return 0
  tmp="$(mktemp)" || return 1
  if jq 'del(.adjudication)' "$v" > "$tmp" 2>/dev/null; then
    mv "$tmp" "$v"
  else
    rm -f "$tmp"
    return 1
  fi
}

# adjudicate_attach <verdict_file> <record_json> — add `.adjudication` in place.
adjudicate_attach() {
  local v="$1" rec="$2" tmp
  tmp="$(mktemp)" || return 1
  if jq --argjson a "$rec" '. + {adjudication: $a}' "$v" > "$tmp" 2>/dev/null; then
    mv "$tmp" "$v"
  else
    rm -f "$tmp"
    return 1
  fi
}

# adjudicate_build_verdict <adj_out> <final_decision> <record_json> <sha> <prior_tier> <out_verdict>
#   Build the verdict that replaces an escalation. The marker and layout are built
#   here, never taken from model text. HTML comments are stripped from the model's
#   summary and findings, so they cannot smuggle a marker into the body.
#     approve          → decision approve with a complete approval marker
#     request_changes  → decision escalate tagged `.adjudication.decision`, which
#                        post-pr-review.sh posts as a fix-request
adjudicate_build_verdict() {
  local adj="$1" final="$2" rec="$3" sha="$4" prior="$5" outv="$6" meta="${7:-}" model
  # Omitted seventh argument (e.g. the cycle-cap caller): derive from the adjudication JSON.
  [[ -n "$meta" ]] || meta="$(jq -r 'if .metadata_only == true then "true" else "false" end' "$adj" 2>/dev/null || echo false)"
  [[ "$meta" == "true" ]] || meta=false
  model="$(_adj_field "$rec" model)"
  jq --arg final "$final" --arg sha "$sha" --arg prior "$(_adj_safe "$prior")" \
     --arg model "$model" --argjson rec "$rec" --argjson meta "$meta" '
    def clean: tostring | gsub("<!--[\\s\\S]*?-->"; "") | gsub("<!--[\\s\\S]*$"; "");
    (.summary | clean) as $summary
    | ((.findings // []) | map(if type == "object" then
          {severity: ((.severity // "INFO") | clean), description: ((.description // tostring) | clean)}
        else {severity: "INFO", description: clean} end)) as $findings
    | ($findings | map("- **\(.severity)**: \(.description)") | join("\n")) as $ftext
    | (if $ftext == "" then "- No specific findings" else $ftext end) as $ftext
    | .risk as $risk
    | if $final == "approve" then
        {decision: "approve", risk: $risk, summary: $summary, findings: $findings,
         escalate_to_ai: false, metadata_only: false, adjudication: $rec,
         body: ("<!-- pr-review-agent v1 sha=\($sha) decision=approved risk=\($risk) -->\n\n"
           + "## Automated review — APPROVED ✓ (adjudicated)\n\n"
           + "**Risk:** \($risk)\n**Reviewed commit:** `\($sha)`\n"
           + "**Cascade:** triage → \(if $prior == "" then "cascade" else $prior end) → adjudicate (\($model))\n"
           + "`FINAL_TIER: adjudicate`\n\n"
           + "### Summary\n\($summary)\n\n### Findings\n\($ftext)\n\n---\n"
           + "_Tier 4 (adjudicate) replaced an escalation to a human with this approval. Reply if you need a human review._")}
      else
        {decision: "escalate", risk: $risk, summary: $summary, findings: $findings,
         escalate_to_ai: true, metadata_only: $meta, adjudication: $rec,
         body: ("**Adjudication (tier 4, \($model)):** \($summary)\n\n\($ftext)\n\n`FINAL_TIER: adjudicate`")}
      end
  ' "$adj" > "$outv"
}

# adjudicate_cascade_verdict <verdict_file> <audit_risk> <items_json> <diff_file> [<label>|<file> ...]
#   Tier 4 on a cascade verdict that would escalate to a human (review-one-pr.sh's
#   post_cascade_verdict). Rewrites <verdict_file> in place:
#     - Fable approve / request_changes → the replacement verdict (FINAL_TIER is
#       exported as `adjudicate`);
#     - a confirmed escalate, an approve or request_changes blocked by a HIGH
#       risk (adjudicate_guard), or any failure → the original verdict plus an `.adjudication` record, so
#       post-pr-review.sh still escalates and states what tier 4 did;
#     - already adjudicated at this head SHA → untouched (one per head SHA).
#   <audit_risk> is the security audit's risk, empty when tier 3 did not run. The
#   context is every "<label>|<file>" prior-tier output plus the verdict and diff.
adjudicate_cascade_verdict() {
  local verdict="$1" audit_risk="${2:-}" items="${3:-[]}" diff="${4:-}"
  shift 4 || shift $#
  local dir ctx out entry raw final guard="" rec meta vrisk frisk
  # The escalating verdict's own risk, read before the file can be replaced. An
  # unreadable value fails closed in adjudicate_guard.
  vrisk=$(jq -r '.risk // ""' "$verdict" 2>/dev/null) || vrisk="UNREADABLE"
  [ -n "$vrisk" ] || vrisk="UNREADABLE"
  # Carry a metadata-only classification from the cascade verdict into a
  # request_changes replacement so the fix-request can re-arm on metadata edits.
  meta=$(jq -r 'if .metadata_only == true then "true" else "false" end' "$verdict" 2>/dev/null || echo false)
  dir="${ADJUDICATE_WORK_DIR:-/tmp/cascade}"
  ctx="$dir/adjudicate-context.md"
  out="$dir/adjudicate.json"
  if adjudicate_done_at_sha "$items" "${PR_HEAD_SHA:-}"; then
    echo "    [tier4] adjudicate skipped: tier 4 already ran at ${PR_HEAD_SHA:-} (one adjudication per head SHA) — escalating to a human"
    return 0
  fi
  echo "    [tier4] the cascade verdict would escalate to a human — adjudicating"
  mkdir -p "$dir"
  : > "$ctx"
  for entry in "$@"; do
    adjudicate_context_append "$ctx" "${entry%%|*}" "${entry#*|}"
  done
  adjudicate_context_append "$ctx" "cascade verdict (would escalate to a human)" "$verdict"
  # Validate diff: reject empty or whitespace-only diff before calling run_adjudication
  if [[ -n "$diff" ]] && [[ -s "$diff" ]] && grep -qvE '^[[:space:]]*$' "$diff" 2>/dev/null; then
    adjudicate_context_append "$ctx" "PR diff (truncated to 3000 lines)" "$diff"
  elif [[ -n "$diff" ]]; then
    # Diff was empty or whitespace-only: context error
    ADJ_MODEL="$(ai_model_for_family fable 2>/dev/null || true)"
    rec=$(adjudicate_record_json cascade-escalate "$ADJ_MODEL" context-error "" false "")
    echo "::warning::[tier4] PR diff is empty or whitespace-only — cannot adjudicate without context"
    adjudicate_log_line "$rec"
    adjudicate_attach "$verdict" "$rec" || true
    return 0
  fi
  if run_adjudication cascade-escalate "$ctx" "$out"; then
    raw=$(jq -r '.decision' "$out")
    frisk=$(jq -r '.risk // ""' "$out" 2>/dev/null) || frisk="UNREADABLE"
    final=$(adjudicate_guard "$raw" "$audit_risk" "$vrisk" "$frisk")
    [[ "$raw" != "$final" ]] && guard="audit-high"
    if [[ "$final" == "approve" ]] || [[ "$final" == "request_changes" ]]; then
      rec=$(adjudicate_record_json cascade-escalate "$ADJ_MODEL" ok "$final" true "")
      adjudicate_build_verdict "$out" "$final" "$rec" "${PR_HEAD_SHA:-}" "${FINAL_TIER:-single}" "$verdict" "$([[ "$final" == "request_changes" ]] && echo "$meta" || echo false)"
      export FINAL_TIER="adjudicate"
    else
      rec=$(adjudicate_record_json cascade-escalate "$ADJ_MODEL" ok escalate false "$guard")
      adjudicate_attach "$verdict" "$rec" || true
      # Tier 4 judged the PR and still escalated: its verdict supersedes the
      # cascade's CI-only classification unless Tier 4 itself sets the flag. Its risk
      # and findings are not kept on the record, so the flag cannot be trusted
      # otherwise (a substantive concern must reach a human, not a CI-only retry).
      if [[ "$(jq -r '.ci_pending_only == true' "$out" 2>/dev/null)" != "true" ]]; then
        local tmpv
        tmpv="$(mktemp)"
        if jq '.ci_pending_only = false' "$verdict" > "$tmpv" 2>/dev/null; then
          mv "$tmpv" "$verdict"
        else
          rm -f "$tmpv"
        fi
      fi
    fi
  else
    rec=$(adjudicate_record_json cascade-escalate "$ADJ_MODEL" "$ADJ_OUTCOME" "" false "")
    adjudicate_attach "$verdict" "$rec" || true
  fi
  adjudicate_log_line "$rec"
}
