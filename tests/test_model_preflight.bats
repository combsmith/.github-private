#!/usr/bin/env bats
# Tests for the candidate preflight (#2119): the decisions in
# scripts/lib/model-preflight.sh, and scripts/model-preflight.sh end to end with
# stubbed `claude` and `curl` CLIs. No network, no tokens.
#
# Run with: bats tests/test_model_preflight.bats

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  T="$BATS_TEST_TMPDIR"
  # shellcheck source=/dev/null
  source "$ROOT/scripts/lib/model-preflight.sh"
  # The capabilities shape of GET /v1/models/<id> (API reference, 2026-12-27).
  jq -n '{supported: true} as $y | {id: "claude-candidate-9", type: "model", capabilities: {
    effort: {supported: true, low: $y, medium: $y, high: $y, max: $y, xhigh: null},
    structured_outputs: $y,
    thinking: {supported: true, types: {adaptive: $y, disabled: $y, enabled: {supported: false}}}}}' > "$T/record.json"
  mp_engine_params > "$T/params.json"
}

# _edit <file> <jq filter>
_edit() { jq -c "$2" "$T/$1" > "$T/edit" && mv "$T/edit" "$T/$1"; }
_compat() { run --separate-stderr mp_compatibility "$T/record.json" "$T/params.json" "$@"; }
_is() { jq -e "$1" <<<"$output" >/dev/null || { echo "not true: $1 in $output"; return 1; }; }

# ── Compatibility ─────────────────────────────────────────────────────────────

@test "compatibility: a compatible record passes with what the engine sends today" {
  _compat
  [ "$status" -eq 0 ]
  _is '. == {status: "PASS", mismatches: []}'
}

@test "compatibility: a sampling parameter is a named mismatch" {
  _edit params.json '(.[] | select(.tier == "triage") | .sampling) = ["temperature", "top_k"]'
  _compat
  _is '.status == "MISMATCH" and ([.mismatches[].name] == ["sampling", "sampling"])'
  _is '[.mismatches[].tiers] == [["triage"], ["triage"]]'
  _is '[.mismatches[].detail] | any(startswith("temperature ")) and any(startswith("top_k "))'
}

@test "compatibility: an assistant prefill is a named mismatch" {
  _edit params.json '(.[] | select(.tier == "action") | .prefill) = true'
  _compat
  _is '.status == "MISMATCH" and .mismatches[0].name == "prefill" and .mismatches[0].tiers == ["action"]'
}

@test "compatibility: an unsupported effort level names the tiers that send it" {
  _edit record.json '.capabilities.effort.high.supported = false'
  _compat
  _is '.mismatches | length == 1 and .[0].name == "effort" and .[0].tiers == ["deep", "audit", "single"]'
}

@test "compatibility: a record without capabilities does not vouch for effort" {
  _edit record.json '.capabilities = null'
  _compat
  _is '.status == "MISMATCH" and .mismatches[0].name == "effort"'
}

@test "compatibility: thinking type and structured output are compared when sent" {
  _edit params.json '.[0].thinking = "adaptive" | .[0].structured_output = true'
  _compat
  _is '.status == "PASS"'
  _edit params.json '.[0].thinking = "enabled"'
  _edit record.json '.capabilities.structured_outputs.supported = false'
  _compat
  _is '[.mismatches[].name] == ["structured_output", "thinking"]'
}

@test "compatibility: data retention mismatches only on a longer listed need or a refusal" {
  _compat "" 30 0;  _is '.status == "PASS"'
  _compat 30 30 0;  _is '.status == "PASS"'
  _compat 31 30 0;  _is '.status == "MISMATCH" and .mismatches[0].name == "data_retention"'
  _compat "" 30 1;  _is '.status == "MISMATCH" and .mismatches[0].name == "data_retention"'
}

@test "compatibility: an unread record is NOT_RUN, never PASS; bad input fails" {
  echo null > "$T/record.json"
  _compat;          _is '. == {status: "NOT_RUN", mismatches: []}'
  _compat 90 30 0;  _is '.status == "MISMATCH"'
  _compat 30 null 0
  [ "$status" -ne 0 ]
  echo '{"type":"error"}' > "$T/record.json"
  _compat
  [ "$status" -ne 0 ]
  : > "$T/record.json"
  _compat
  [ "$status" -ne 0 ]
}

@test "the declared parameters match what engine.sh sends for each tier" {
  run bash -c '
    set -euo pipefail
    unset TOKEN_LOG_FILE REVIEW_MCP_CONFIG MODEL_SANDBOX_USER CLAUDE_TRIAGE_EFFORT
    export REVIEW_ENGINE=claude
    source "$1/scripts/engine.sh" >/dev/null
    _claude_chain_invoke() { shift 3; printf "%s\n" "$*"; }
    echo x > "$2/p"
    for tier in triage deep audit action single; do
      if [ "$tier" = triage ]; then args="$(run_triage "$2/p")"
      else args="$(_run_agentic_direct "$2/p" m "$tier")"; fi
      effort="$(sed -nE "s/.*--effort ([a-z]+).*/\1/p" <<<"$args")"
      echo "$tier ${effort:-null}"
    done' _ "$ROOT" "$T"
  [ "$status" -eq 0 ]
  [ "$output" = "$(jq -r '.[] | "\(.tier) \(.effort)"' "$T/params.json")" ]
  # The declaration says none of these is sent anywhere.
  _is_none="$(jq '[.[] | .thinking, .structured_output, .prefill, .sampling[]] | any' "$T/params.json")"
  [ "$_is_none" = false ]
  run ! grep -nE 'temperature|top_[kp]|--json-schema|--thinking|"thinking"|"role\\?":\\?"assistant' "$ROOT/scripts/engine.sh"
}

# ── Probe results ─────────────────────────────────────────────────────────────

@test "cli result: each kind of outcome" {
  _r() { printf '%s' "$2" > "$T/o"; run mp_cli_result "$1" "$T/o" "$3"; [ "$output" = "$4"$'\t'"$5" ] || { echo "got: $output, want $4 $5"; return 1; }; }
  _r 0 '{"type":"result","is_error":false,"result":"pong"}' error PASS ok
  _r 0 '{"type":"result","is_error":false,"result":" "}' error FAIL empty-result
  _r 0 '' error FAIL empty-result
  _r 0 '{"type":"result","is_error":true,"api_error_status":400,"result":"API Error"}' invalid_request FAIL invalid_request
  _r 1 '{"type":"result","is_error":true,"api_error_status":400,"result":"x"}' invalid_request FAIL invalid_request
  _r 1 '{"type":"result","is_error":true,"api_error_status":404,"result":"x"}' model_unavailable FAIL model_unavailable
  _r 1 '{"type":"result","is_error":true,"api_error_status":401,"result":"x"}' error INCONCLUSIVE credential
  _r 1 '{"type":"result","is_error":true,"api_error_status":null,"stop_reason":"refusal","result":"x"}' error REFUSAL refusal
  _r 1 'limit' rate_limit INCONCLUSIVE rate_limit
  _r 1 '' server_error INCONCLUSIVE server_error
  _r 124 '' error INCONCLUSIVE timeout
  _r 137 '' error INCONCLUSIVE timeout
}

@test "headroom result: 2xx with the engine's headers passes, 400 fails" {
  _h() { printf '%b' "$2" > "$T/h"; run mp_headroom_result "$1" "$T/h"; }
  _h 0 'HTTP/1.1 100 Continue\r\n\r\nHTTP/2 200 \r\nX-RateLimit-Limit-Tokens: 100\r\nx-ratelimit-remaining-tokens: 90\r\n'
  _is '.status == "PASS" and .http_status == 200 and .x_ratelimit_headers'
  _h 0 'HTTP/2 200 \r\nanthropic-ratelimit-tokens-limit: 100\r\nanthropic-ratelimit-tokens-remaining: 90\r\n'
  _is '.status == "NO_HEADERS" and (.x_ratelimit_headers | not) and .anthropic_ratelimit_headers'
  _h 0 'HTTP/2 400 \r\nx-ratelimit-limit-tokens: 100\r\nx-ratelimit-remaining-tokens: 90\r\n'
  _is '.status == "FAIL" and .reason == "http-400"'
  _h 0 'HTTP/2 429 \r\n';  _is '.status == "INCONCLUSIVE"'
  _h 0 'HTTP/2 401 \r\n';  _is '.status == "INCONCLUSIVE"'
  printf 'HTTP/2 400 \r\n' > "$T/h"; run mp_headroom_result 0 "$T/h" 1
  _is '.status == "INCONCLUSIVE" and .reason == "credential" and .http_status == 400'
  _h 124 '';               _is '.status == "INCONCLUSIVE" and .reason == "timeout" and .http_status == null'
}

@test "report: only a full set of passes is a pass" {
  local ok=$'PASS\tok' c='{"status":"PASS","mismatches":[]}' h='{"status":"PASS","reason":"ok"}'
  # Printed, not asserted: a failed check inside $(...) would be lost.
  _o() { run mp_report m "$@"; [ "$status" -eq 0 ] || { echo "exit $status"; return 0; }; jq -r .overall <<<"$output"; }
  [ "$(_o "$c" "$ok" "$h" "$ok" "$ok" "$ok" "$ok" '{"escalate":false,"risk":"LOW"}')" = pass ]
  [ "$(_o "$c" "$ok" '{"status":"NO_HEADERS"}' "$ok" "$ok" "$ok" "$ok")" = pass ]
  [ "$(_o "$c" "$ok" '{"status":"NOT_RUN"}' "$ok" "$ok" "$ok" "$ok")" = inconclusive ]
  [ "$(_o "$c" "$ok" "$h" "$ok" "$ok" "$ok" $'REFUSAL\trefusal')" = inconclusive ]
  [ "$(_o "$c" $'INCONCLUSIVE\ttimeout' "$h" "$ok" $'FAIL\terror' "$ok" "$ok")" = fail ]
  [ "$(_o '{"status":"MISMATCH","mismatches":[]}' "$ok" "$h" "$ok" "$ok" "$ok" "$ok")" = fail ]
}

# ── End to end ────────────────────────────────────────────────────────────────

_stub_clis() {
  mkdir -p "$T/bin"
  cat > "$T/bin/claude" <<'SH'
#!/usr/bin/env bash
prompt="$(cat)"
printf '%s | api_key=%s\n' "$*" "${ANTHROPIC_API_KEY:+set}" >> "$CALLS"
ok() { jq -cn --arg r "$1" '{type: "result", is_error: false, stop_reason: "end_turn", result: $r}'; }
bad() { jq -cn --argjson s "$1" --arg r "$2" '{type: "result", is_error: true, api_error_status: $s, result: $r}'; exit 1; }
case "$* " in
  *--disallowed-tools*)
    [[ "$prompt" == *"## Pre-fetched PR context"* ]] || bad 400 "no context"
    [ -z "${LIVE_ERROR:-}" ] || bad 400 "$LIVE_ERROR"
    case "${TRIAGE:-}" in
      refusal) echo '{"type":"result","is_error":true,"api_error_status":null,"stop_reason":"refusal","result":"no"}'; exit 1 ;;
      prose)   ok "Looks good." ;;
      [45]??)  bad "$TRIAGE" "API error" ;;
      *)       ok $'```json\n{"escalate":false,"risk":"LOW","signals":[],"summary":"typo"}\n```' ;;
    esac ;;
  *"--effort ${REJECT_EFFORT:-none} "*) bad 400 "effort level not supported" ;;
  *--effort*) [ -z "${LIVE_ERROR:-}" ] || bad 400 "$LIVE_ERROR"; ok pong ;;
  *) [ -z "${LIVE_ERROR:-}" ] || bad 400 "$LIVE_ERROR"; [ -z "${HANG:-}" ] || exec sleep 30; ok pong ;;
esac
SH
  cat > "$T/bin/curl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "curl $*" >> "$CALLS"
out=""; prev=""
for a in "$@"; do [ "$prev" = -o ] && out="$a"; prev="$a"; done
case "$*" in
  *"/v1/messages"*) [ -z "$out" ] || printf '%s' "${HEADROOM_BODY:-}" > "$out"
                    printf 'HTTP/2 %s \r\nx-ratelimit-limit-tokens: 100\r\nx-ratelimit-remaining-tokens: 90\r\n' "${HEADROOM_HTTP:-200}" ;;
  *"/v1/models/"*)  cat "$RECORD" > "$out"; printf '%s' "${RECORD_HTTP:-200}" ;;
esac
SH
  chmod +x "$T/bin/claude" "$T/bin/curl"
  export PATH="$T/bin:$PATH" CALLS="$T/calls" RECORD="$T/record.json"
  export CLAUDE_CODE_OAUTH_TOKEN=oauth ANTHROPIC_API_KEY=key TOKEN_LOG_FILE="$T/tokens.jsonl"
  export GITHUB_STEP_SUMMARY="$T/summary.md" GITHUB_OUTPUT="$T/output"
  : > "$CALLS"
  unset RUNNER_TEMP CLAUDE_TRIAGE_EFFORT TRIAGE REJECT_EFFORT LIVE_ERROR HANG HEADROOM_HTTP HEADROOM_BODY RECORD_HTTP \
        AI_ENGINES AI_MODELS_CLAUDE ENGINE_USAGE_JSON MODEL_ROLLOUT_POLICY PROBE_TIMEOUT_SECS PROBE_KILL_AFTER
}
_preflight() {
  run bash "$ROOT/scripts/model-preflight.sh" claude-candidate-9 "$T/report.json"
  echo "$output"
  [ "$status" -eq 0 ]
}
_report() { jq -e "$1" "$T/report.json" >/dev/null || { echo "not true: $1"; cat "$T/report.json"; return 1; }; }

@test "end to end: a healthy candidate passes every check, in the JSON and the summary" {
  _stub_clis
  _preflight
  _report '.overall == "pass" and .candidate == "claude-candidate-9" and .schema_version == 1'
  _report '.checks | .compatibility.status == "PASS" and .headroom.status == "PASS" and ([.effort[].status] == ["PASS","PASS","PASS"])'
  _report '.checks.triage == {status: "PASS", reason: "ok", decision: {escalate: false, risk: "LOW"}}'
  for row in "compatibility" "liveness" "headroom probe" "effort low" "effort medium" "effort high" "run_triage"; do
    grep -E "^\| .*$row.*\*\*PASS\*\*" "$T/summary.md"
  done
  grep -qx 'liveness=PASS' "$T/output"
  # Five CLI calls, all on the candidate and on the OAuth token, like the A/B.
  [ "$(grep -c -- '--model claude-candidate-9 .*api_key=$' "$CALLS")" -eq 5 ]
  [ "$(grep -c -- '--print' "$CALLS")" -eq 5 ]
  # The request check_provider_headroom sends, for the candidate.
  grep -F '{"model":"claude-candidate-9","max_tokens":1,"messages":[{"role":"user","content":"."}]}' "$CALLS"
  # A probe leaves nothing in the A/B's token log.
  [ ! -s "$T/tokens.jsonl" ]
}

@test "end to end: an inherited triage effort does not reach the triage probe" {
  _stub_clis
  export CLAUDE_TRIAGE_EFFORT=high
  _preflight
  grep -F -- '--disallowed-tools' "$CALLS"
  run ! grep -E -- '--disallowed-tools.*--effort|--effort.*--disallowed-tools' "$CALLS"
}

@test "end to end: one rejected effort level is recorded on its own" {
  _stub_clis
  export REJECT_EFFORT=high
  _preflight
  _report '.overall == "fail" and .checks.effort == {low: {status: "PASS", reason: "ok"}, medium: {status: "PASS", reason: "ok"}, high: {status: "FAIL", reason: "invalid_request"}}'
}

@test "end to end: a headroom 400 fails and a mismatch names the parameter" {
  _stub_clis
  export HEADROOM_HTTP=400
  _edit record.json '.capabilities.effort.high.supported = false'
  _preflight
  _report '.overall == "fail" and .checks.headroom.status == "FAIL" and .checks.headroom.http_status == 400'
  _report '.checks.compatibility.mismatches[0].name == "effort"'
  grep -F 'effort (deep, audit, single)' "$T/summary.md"
}

@test "end to end: a headroom 400 for the key's spend limit is inconclusive" {
  _stub_clis
  export HEADROOM_HTTP=400
  _error() { jq -cn --arg m "$1" '{type: "error", error: {type: "invalid_request_error", message: $m}}'; }
  HEADROOM_BODY="$(_error 'You have reached your specified workspace API usage limits. You will regain access on 2027-01-01 at 00:00 UTC.')" _preflight
  _report '.overall == "inconclusive" and .checks.headroom.status == "INCONCLUSIVE" and .checks.headroom.reason == "credential"'
  HEADROOM_BODY="$(_error 'max_tokens: must be at least 16')" _preflight
  _report '.overall == "fail" and .checks.headroom.status == "FAIL" and .checks.headroom.reason == "http-400"'
}

@test "end to end: a triage refusal and a prose answer are told apart" {
  _stub_clis
  TRIAGE=refusal _preflight
  _report '.overall == "inconclusive" and .checks.triage == {status: "REFUSAL", reason: "refusal", decision: null}'
  TRIAGE=prose _preflight
  _report '.overall == "fail" and .checks.triage.reason == "invalid-json"'
}

@test "end to end: a triage call the credential stopped is inconclusive, a rejected one fails" {
  _stub_clis
  for http in 401 403; do
    TRIAGE=$http _preflight
    _report '.overall == "inconclusive" and .checks.triage == {status: "INCONCLUSIVE", reason: "credential", decision: null}'
  done
  TRIAGE=400 _preflight
  _report '.overall == "fail" and .checks.triage == {status: "FAIL", reason: "invalid_request", decision: null}'
}

@test "end to end: with Claude switched off, no other engine answers for the candidate" {
  _stub_clis
  cat > "$T/bin/gemini" <<'SH'
#!/usr/bin/env bash
echo "gemini $*" >> "$CALLS"
echo '{"escalate":false,"risk":"LOW"}'
SH
  chmod +x "$T/bin/gemini"
  AI_ENGINES=gemini _preflight
  _report '.overall == "inconclusive" and .checks.triage == {status: "NOT_RUN", reason: "engine-not-claude", decision: null}'
  run ! grep '^gemini' "$CALLS"
}

@test "end to end: every CLI call the key's spend limit stopped is inconclusive" {
  _stub_clis
  export LIVE_ERROR="You have reached your specified workspace API usage limits. You will regain access on 2027-01-01 at 00:00 UTC."
  _preflight
  _report '.overall == "inconclusive" and .checks.liveness == {status: "INCONCLUSIVE", reason: "credential"}'
}

@test "end to end: with no credential at all, a failed call is not held against the candidate" {
  _stub_clis
  unset CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_API_KEY
  cat > "$T/bin/claude" <<'SH'
#!/usr/bin/env bash
cat > /dev/null
echo '{"type":"result","is_error":true,"api_error_status":null,"result":"Not logged in"}'
exit 1
SH
  _preflight
  _report '.overall == "inconclusive" and .checks.liveness == {status: "INCONCLUSIVE", reason: "credential"}'
  _report '([.checks.effort[].reason] | unique) == ["credential"] and .checks.triage.reason == "credential"'
}

@test "end to end: a liveness call refused for data retention is a mismatch" {
  _stub_clis
  export LIVE_ERROR="In order to access this model, your organization or workspace must have data retention enabled."
  _preflight
  _report '.checks.liveness.status == "FAIL" and .checks.compatibility.mismatches[0].name == "data_retention"'
  # Provider text reaches the job log only, and cannot start a workflow command.
  run ! grep -rF "In order to access" "$T/report.json" "$T/summary.md"
  export LIVE_ERROR=$'x\n::add-mask::y'
  _preflight
  run ! grep -E '^[[:space:]]*::add-mask' <<<"$output"
}

@test "end to end: the policy file's retention requirement is applied" {
  _stub_clis
  export MODEL_ROLLOUT_POLICY="$T/policy.yml"
  printf 'data_retention:\n  max_required_days: 30\n  required_days_by_model:\n    claude-candidate-9: 90\n' > "$MODEL_ROLLOUT_POLICY"
  _preflight
  _report '.overall == "fail" and .checks.compatibility.mismatches[0].name == "data_retention"'
  printf 'data_retention:\n  max_required_days: 30\n' > "$MODEL_ROLLOUT_POLICY"
  _preflight
  _report '.checks.compatibility.status == "PASS"'
}

@test "end to end: without an API key, or a readable record, nothing is called a pass" {
  _stub_clis
  RECORD_HTTP=404 _preflight
  _report '.overall == "inconclusive" and .checks.compatibility.status == "NOT_RUN"'
  unset ANTHROPIC_API_KEY
  : > "$CALLS"
  _preflight
  _report '.overall == "inconclusive" and .checks.compatibility.status == "NOT_RUN" and .checks.headroom.status == "NOT_RUN" and .checks.liveness.status == "PASS"'
  run ! grep '^curl' "$CALLS"
}

@test "end to end: a hung candidate is stopped by PROBE_TIMEOUT_SECS" {
  _stub_clis
  export HANG=1 PROBE_TIMEOUT_SECS=2 PROBE_KILL_AFTER=1s
  _preflight
  _report '.checks.liveness == {status: "INCONCLUSIVE", reason: "timeout"}'
}

@test "an unsafe model id is a usage error before any call" {
  _stub_clis
  run bash "$ROOT/scripts/model-preflight.sh" 'a/../b' "$T/report.json"
  [ "$status" -eq 2 ]
  [ ! -s "$CALLS" ]
}

@test "headroom result: a curl failure after headers is inconclusive" {
  printf 'HTTP/1.1 200 Connection established\r\n\r\n' > "$T/h"
  run mp_headroom_result 35 "$T/h"
  _is '.status == "INCONCLUSIVE" and .reason == "request-failed"'
}

@test "cli result: an unusable API key is inconclusive, not a candidate failure" {
  printf '{"type":"result","is_error":true,"api_error_status":400,"result":"You have reached your specified workspace API usage limits."}' > "$T/o"
  run mp_cli_result 1 "$T/o" invalid_request 1
  [ "$output" = $'INCONCLUSIVE\tcredential' ]
  run mp_triage_result error 1 "$T/o" invalid_request 1
  [ "$output" = $'INCONCLUSIVE\tcredential' ]
}
