# shellcheck shell=bash
# scripts/lib/triage-shadow.sh — shadow triage: run a candidate triage model next
# to the incumbent on real PRs, log what it decides, never act on it (#2121).
#
# Off by default. Two Actions variables, both required, turn it on:
#   TRIAGE_SHADOW_MODEL     one concrete claude-* id (the candidate). Unsetting it
#                           is the kill switch.
#   TRIAGE_SHADOW_END_DATE  YYYY-MM-DD, the last UTC day the shadow runs. It may be
#                           at most shadow.window_cap_days (14) ahead of today
#                           (config/model-rollout-policy.yml). A missing, invalid
#                           or more distant date means no shadow run, so a
#                           forgotten variable cannot keep spending.
# A third is optional (#2127):
#   TRIAGE_SHADOW_EFFORT    the candidate's reasoning effort: low, medium, high, xhigh
#                           or max. Unset means the CLI default, whatever effort the
#                           incumbent runs at. It never reaches the incumbent's call.
#
# Each run appends to TOKEN_LOG_FILE:
#   - a priced token record under tier "triage-shadow" with the candidate's model
#     id (written by run_triage for answered and refused calls);
#   - one kind:"triage_shadow" record: the candidate's outcome and decision next to
#     the incumbent's, with a `comparison` from shadow-compare.sh (sc_classify);
#   - when the PR went on to deep review, one kind:"triage_shadow_deep" record with
#     that tier's decision (triage_shadow_deep_result, #2122).
# scripts/triage_shadow_report.sh turns these records into a report.
#
# Isolation: the caller runs triage_shadow_run in a subshell with `|| true`, after
# the incumbent's result is validated. The call gets its own API-key marker and
# writes no rate-limit reset sidecar, so a throttled or refused candidate leaves no
# state that a later tier reads. It makes one attempt, with a short timeout, because
# the job's time budget is shared with the real reviews.
#
# Sourced by review-one-pr.sh after engine.sh. Defines functions only.

_TS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=shadow-compare.sh
source "$_TS_LIB_DIR/shadow-compare.sh"
# shellcheck source=effort-levels.sh
source "$_TS_LIB_DIR/effort-levels.sh"

# triage_shadow_window_cap_days [policy_file]
#   Print shadow.window_cap_days from the rollout policy; 1 when it is unreadable.
triage_shadow_window_cap_days() {
  local policy="${1:-$_TS_LIB_DIR/../../config/model-rollout-policy.yml}" days=""
  [[ -r "$policy" ]] || return 1
  days="$(awk '
    /^[^[:space:]#]/ { in_shadow = ($1 == "shadow:") }
    in_shadow && $1 == "window_cap_days:" { print $2; exit }
  ' "$policy")"
  [[ "$days" =~ ^[1-9][0-9]*$ ]] || return 1
  printf '%s' "$days"
}

# _ts_epoch_day <YYYY-MM-DD> — print the date as UTC epoch seconds; 1 when it is
# not a real calendar date in exactly that form.
_ts_epoch_day() {
  [[ "${1:-}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
  local s
  # GNU date first, then BSD date (macOS). BSD date rolls 2026-02-30 over to
  # March, so the result is round-tripped to reject a non-calendar date.
  s="$(date -u -d "$1" +%s 2>/dev/null || date -u -j -f "%Y-%m-%d" "$1" +%s 2>/dev/null)" || return 1
  [[ "$(date -u -d "@$s" +%Y-%m-%d 2>/dev/null || date -u -r "$s" +%Y-%m-%d 2>/dev/null)" == "$1" ]] || return 1
  printf '%s\n' "$s"
}

# triage_shadow_gate [today]
#   0 when a shadow triage may run now. Otherwise 1, with the reason on stdout
#   (nothing when the variable is unset: the default is silent).
triage_shadow_gate() {
  local today="${1:-$(date -u +%Y-%m-%d)}" end="${TRIAGE_SHADOW_END_DATE:-}"
  local model="${TRIAGE_SHADOW_MODEL:-}" cap today_s end_s
  [[ -n "$model" ]] || return 1
  if [[ ! "$model" =~ ^claude-[A-Za-z0-9._-]+$ ]]; then
    printf 'TRIAGE_SHADOW_MODEL must be one claude-* model id\n'
    return 1
  fi
  # Running at another effort than the one asked for would test the wrong thing.
  if [[ -n "${TRIAGE_SHADOW_EFFORT:-}" ]] && ! effort_level_valid "$TRIAGE_SHADOW_EFFORT"; then
    printf 'TRIAGE_SHADOW_EFFORT must be one of: %s\n' "$EFFORT_LEVELS"
    return 1
  fi
  # The candidate is pinned through CLAUDE_TRIAGE_MODEL_CHAIN, which the other
  # engines ignore: they would run their own model under the candidate's name.
  if [[ "${REVIEW_ENGINE:-}" != "claude" ]]; then
    printf 'the active engine is not claude\n'
    return 1
  fi
  if [[ -z "${TOKEN_LOG_FILE:-}" ]]; then
    printf 'TOKEN_LOG_FILE is unset, so nothing would be recorded\n'
    return 1
  fi
  if ! end_s="$(_ts_epoch_day "$end")" || ! today_s="$(_ts_epoch_day "$today")"; then
    printf 'TRIAGE_SHADOW_END_DATE must be set to a valid YYYY-MM-DD date\n'
    return 1
  fi
  if [ "$today_s" -gt "$end_s" ]; then
    printf 'the shadow window ended on %s\n' "$end"
    return 1
  fi
  if ! cap="$(triage_shadow_window_cap_days)"; then
    printf 'shadow.window_cap_days is not readable in config/model-rollout-policy.yml\n'
    return 1
  fi
  if [ $(( (end_s - today_s) / 86400 )) -gt "$cap" ]; then
    printf 'TRIAGE_SHADOW_END_DATE is more than %s days away\n' "$cap"
    return 1
  fi
}

# triage_shadow_decision <text>
#   Print {"escalate":…,"risk":…} when <text> (markdown fences allowed) is one
#   triage JSON object with a boolean escalate and a known risk; 1 otherwise.
#   Only these two validated fields ever leave the candidate's output.
triage_shadow_decision() {
  printf '%s' "${1:-}" | sed -E '/^```[a-zA-Z]*$/d; /^```$/d' | jq -ces '
    if length == 1 and (.[0] | type) == "object" then .[0] else empty end
    | select((.escalate | type) == "boolean")
    | select(.risk == "LOW" or .risk == "MEDIUM" or .risk == "HIGH")
    | {escalate, risk}' 2>/dev/null
}

# triage_shadow_outcome <rc> <stdout> <stderr> <decision>
#   Print ok | refusal | rate-limited | timeout | error | invalid-json.
#   Exit 2 is the engine's own "throttled" verdict; its text is not re-scanned,
#   since a failed call's JSON envelope can match the pattern by accident.
triage_shadow_outcome() {
  local rc="$1" out="$2" err="$3" decision="$4"
  if [ "$rc" -eq 0 ] && [[ -n "$decision" ]]; then
    printf 'ok'
  elif [ "$rc" -eq 2 ]; then
    printf 'rate-limited'
  elif grep -qiE '"stop_reason"[[:space:]]*:[[:space:]]*"refusal"|violates? our usage policy|unable to respond to this request' \
      <<<"$out"$'\n'"$err"; then
    printf 'refusal'
  else
    case "$rc" in
      0)       printf 'invalid-json' ;;
      2)       printf 'rate-limited' ;;
      124)     printf 'timeout' ;;
      *)       printf 'error' ;;
    esac
  fi
}

# _ts_incumbent_model — the model that served this PR's incumbent triage, from its
# token record (a chain fallback may have answered); else the tier's default.
_ts_incumbent_model() {
  local model=""
  model="$(jq -rs --arg pr "${PR_URL:-}" '
    [.[] | select(.tier == "triage" and .context == $pr)] | last | .model // empty
  ' "$TOKEN_LOG_FILE" 2>/dev/null || true)"
  printf '%s' "${model:-${ENGINE_TRIAGE_MODEL:-}}"
}

# triage_shadow_run <prompt_file> <incumbent_triage_json>
#   Run the candidate on the incumbent's prompt and record the result. An empty
#   <incumbent_triage_json> means the incumbent refused (#2117). Call it as
#   `( triage_shadow_run … ) || true`: the subshell keeps every variable below,
#   and any failure, away from the review.
triage_shadow_run() {
  local prompt_file="$1" incumbent reason
  if ! reason="$(triage_shadow_gate)"; then
    [[ -z "$reason" ]] || echo "    [shadow] triage shadow not run: $reason"
    return 0
  fi

  local tmp out err decision outcome conclusion=failure comparison incumbent_model
  local rc=0 start duration incumbent_conclusion=success
  [[ -n "${2:-}" ]] || incumbent_conclusion=failure
  tmp="$(mktemp -d)" || return 0
  # The caller runs this in a subshell, so the trap stays out of the review.
  trap 'rm -rf "$tmp"' EXIT
  incumbent="$(triage_shadow_decision "${2:-}" || true)"
  incumbent_model="$(_ts_incumbent_model)"

  start="$(_now_ms)"
  out="$(
    # Carry a spent API key in, but keep the candidate's own marker out.
    if _claude_api_key_exhausted; then export _CLAUDE_API_KEY_EXHAUSTED=1; fi
    export CLAUDE_API_KEY_EXHAUSTED_FILE="$tmp/api-key-exhausted"
    unset ENGINE_MODEL_USED_FILE
    # A throttled candidate must not overwrite the engine's reset-time sidecar.
    # shellcheck disable=SC2317,SC2329
    parse_reset_time_files() { :; }
    # The variables below are read by run_triage and its helpers in engine.sh.
    # shellcheck disable=SC2034
    RETRY_MAX_ATTEMPTS=1
    # shellcheck disable=SC2034
    TRIAGE_TIMEOUT_SEC="${TRIAGE_SHADOW_TIMEOUT_SEC:-120}"
    # shellcheck disable=SC2034
    TRIAGE_TOKEN_TIER="triage-shadow"
    # shellcheck disable=SC2034
    CLAUDE_TRIAGE_MODEL_CHAIN="$TRIAGE_SHADOW_MODEL"
    # shellcheck disable=SC2034
    CLAUDE_TRIAGE_EFFORT="${TRIAGE_SHADOW_EFFORT:-}"
    run_triage "$prompt_file" 2>"$tmp/stderr"
  )" || rc=$?
  duration="$(_elapsed_ms "$start" "$(_now_ms)")"
  err="$(cat "$tmp/stderr" 2>/dev/null || true)"
  rm -rf "$tmp"
  trap - EXIT

  decision="$(triage_shadow_decision "$out" || true)"
  outcome="$(triage_shadow_outcome "$rc" "$out" "$err" "$decision")"
  if [[ "$outcome" = "ok" ]]; then conclusion=success; else decision=""; fi
  comparison="$(sc_classify "$incumbent_conclusion" "$conclusion" "$incumbent" "$decision")"

  emit_triage_shadow_record "${TOKEN_WORKFLOW:-pr-review}" "$REVIEW_ENGINE" \
    "$TRIAGE_SHADOW_MODEL" "$outcome" "$decision" "$incumbent_model" "$incumbent" \
    "$comparison" "$duration" "${PR_URL:-}" "${TRIAGE_SHADOW_EFFORT:-}"
  echo "    [shadow] triage candidate=$TRIAGE_SHADOW_MODEL effort=${TRIAGE_SHADOW_EFFORT:-default} outcome=$outcome decision=${decision:-none} comparison=$comparison (advisory only; the audit row is written only when TOKEN_LOG_FILE is set)"
}

# triage_shadow_deep_result <decision> <risk>
#   Log the deep tier's decision when this run shadowed this PR's triage; otherwise do
#   nothing. Only known values are logged. Call it as `( … ) || true`.
triage_shadow_deep_result() {
  local decision="${1:-}" risk="${2:-}"
  [[ -n "${TOKEN_LOG_FILE:-}" ]] && [[ -r "$TOKEN_LOG_FILE" ]] || return 0
  [[ "$decision" = "approve" ]] || [[ "$decision" = "escalate" ]] || return 0
  [[ "$risk" =~ ^(LOW|MEDIUM|HIGH)$ ]] || risk=""
  jq -e -s --arg pr "${PR_URL:-}" --arg run "${GITHUB_RUN_ID:-}" \
    'any(.[]; .kind == "triage_shadow" and .context == $pr and .run_id == $run)' \
    "$TOKEN_LOG_FILE" >/dev/null 2>&1 || return 0
  emit_triage_shadow_deep_record "${TOKEN_WORKFLOW:-pr-review}" "$decision" "$risk" "${PR_URL:-}"
}
