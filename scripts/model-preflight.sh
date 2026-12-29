#!/usr/bin/env bash
set -euo pipefail
# scripts/model-preflight.sh — check one candidate model before it is trusted
# with real work (#2119, epic #2113): is its model record compatible with what
# scripts/engine.sh sends, and does it answer through the real engine path?
#
#   model-preflight.sh <candidate model id> <output.json> [claude|gemini]
#
# For Gemini (#2131) it reads Google's model record and makes two calls through the Gemini
# CLI: liveness and triage. engine.sh sends Gemini no effort and reads no rate-limit header
# from it, so those checks are NOT_USED.
#
# This file does the I/O; every decision is in scripts/lib/model-preflight.sh.
# It makes one model-record request and six small model calls, one at a time.
#
# Environment:
#   CLAUDE_CODE_OAUTH_TOKEN  runs the CLI probes, as it runs the A/B
#   ANTHROPIC_API_KEY        reads the model record and sends the raw headroom request;
#                            without it those two are NOT_RUN. The CLI probes use it
#                            only when there is no OAuth token
#   GOOGLE_API_KEY, GEMINI_API_KEY   the same for a Gemini candidate: record and calls
#   PROBE_TIMEOUT_SECS       bound of each call (default 300)
#   PROBE_KILL_AFTER         grace before SIGKILL (default 30s)
#   GITHUB_STEP_SUMMARY, GITHUB_OUTPUT   written when set
#   MODEL_ROLLOUT_POLICY     policy file override, for tests
#
# Exit 0 when a report was written, whatever it says; 2 on a usage error; 1 when no
# report could be made. The caller decides what a failed check means.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/model-preflight.sh
source "$ROOT/scripts/lib/model-preflight.sh"
# shellcheck source=scripts/lib/model-provider.sh
source "$ROOT/scripts/lib/model-provider.sh"

CANDIDATE="${1:-}"
OUT="${2:-}"
PROVIDER="${3:-claude}"
if [[ -z "$OUT" ]] || ! mp_is_model_id "$CANDIDATE" || ! mv_known "$PROVIDER"; then
  echo "::error::usage: model-preflight.sh <candidate model id> <output.json> [claude|gemini]" >&2
  exit 2
fi

POLICY="${MODEL_ROLLOUT_POLICY:-$ROOT/config/model-rollout-policy.yml}"
PROBE_TIMEOUT="${PROBE_TIMEOUT_SECS:-300}"
PROBE_KILL_AFTER="${PROBE_KILL_AFTER:-30s}"
API_KEY="${ANTHROPIC_API_KEY:-}"
[[ -z "${CLAUDE_CODE_OAUTH_TOKEN:-}" ]] || unset ANTHROPIC_API_KEY

# engine.sh reads these when it is sourced. One attempt: the probe's bound is the
# whole budget. No token log: a probe is not part of the A/B's cost evidence.
export REVIEW_ENGINE="$PROVIDER" RETRY_MAX_ATTEMPTS=1
export "$(mv_triage_chain_var "$PROVIDER")=$CANDIDATE"
[[ "$PROVIDER" = claude ]] || export AI_ENGINES="$PROVIDER"
export TRIAGE_TIMEOUT_SEC="$PROBE_TIMEOUT" ENGINE_KILL_AFTER="$PROBE_KILL_AFTER"
# No inherited triage effort: the probe sends what mp_engine_params declares.
unset TOKEN_LOG_FILE CLAUDE_TRIAGE_EFFORT
# shellcheck source=scripts/engine.sh
source "$ROOT/scripts/engine.sh"
# AI_ENGINES can swap the engine; run_triage would then call another model.
ENGINE_IS_PROVIDER=1
if [[ "${REVIEW_ENGINE:-}" != "$PROVIDER" ]]; then
  ENGINE_IS_PROVIDER=0
  echo "::warning::model preflight: ${PROVIDER^} is not an enabled engine (REVIEW_ENGINE=${REVIEW_ENGINE:-}), so the triage probe is not run"
fi
# shellcheck source=scripts/lib/triage-shadow.sh
source "$ROOT/scripts/lib/triage-shadow.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

bounded() {
  timeout --kill-after="$PROBE_KILL_AFTER" "$PROBE_TIMEOUT" "$@"
}

# log_failure <probe> <result> <file>... — why a probe did not pass, for the job log
# only: the report holds fixed words, never provider text.
log_failure() {
  local name="$1" result="$2"
  shift 2
  [[ "$result" != PASS* ]] || return 0
  echo "::warning::model preflight: $name for '$CANDIDATE': ${result/$'\t'/ }"
  # One line behind a `|`, so provider text can never start a workflow command.
  { cat "$@" 2>/dev/null || true; } | redact_secrets | tr '\r\n' '  ' | cut -c1-1000 | sed 's/^/| /' || true
  echo
}

# credential_unusable <stdout file> <stderr file> — 1 when a failed CLI call says
# nothing about the candidate: the error names the key, or no credential was set.
credential_unusable() {
  if [[ -z "${CLAUDE_CODE_OAUTH_TOKEN:-}$API_KEY" ]] || _claude_hop_credential_unusable "$1" "$2"; then
    echo 1
  else
    echo 0
  fi
}

# cli_probe <name> [claude flags...] — one short call; sets PROBE_RESULT.
cli_probe() {
  local name="$1" rc=0
  shift
  bounded claude --print --model "$CANDIDATE" "$@" --output-format json \
    <<<"Reply with the single word: pong." >"$TMP/$name.out" 2>"$TMP/$name.err" || rc=$?
  PROBE_RESULT="$(mp_cli_result "$rc" "$TMP/$name.out" "$(_claude_hop_failure_class "$TMP/$name.out" "$TMP/$name.err")" \
    "$(credential_unusable "$TMP/$name.out" "$TMP/$name.err")")"
  log_failure "$name" "$PROBE_RESULT" "$TMP/$name.out" "$TMP/$name.err"
}

# gemini_result <rc> <name> — mp_gemini_result for the files of one probe.
gemini_result() {
  local limited=0
  # The file check is for a failed call only: an answer may well mention a limit.
  if [[ "$1" -ne 0 ]] && is_rate_limited_files "$TMP/$2.out" "$TMP/$2.err"; then limited=1; fi
  mp_gemini_result "$1" "$limited" "$TMP/$2.out" "$TMP/$2.err"
}

# gemini_probes — liveness and compatibility of a Gemini candidate.
gemini_probes() {
  local rc=0 code unused='NOT_USED\tengine.sh sends Gemini none'
  echo "Reply with the single word: pong." > "$TMP/liveness.prompt"
  # Through the chain, not _gemini_invoke: it calls no key whose cap for this model is 0.
  _gemini_chain_invoke "$CANDIDATE" "$TMP/liveness.prompt" "$PROBE_TIMEOUT" >"$TMP/liveness.out" 2>"$TMP/liveness.err" || rc=$?
  liveness="$(gemini_result "$rc" liveness)"
  log_failure liveness "$liveness" "$TMP/liveness.out" "$TMP/liveness.err"
  effort_low="$(printf '%b' "$unused")"; effort_medium="$effort_low"; effort_high="$effort_low"
  headroom='{"status":"NOT_USED","reason":"metered from gemini-quota-caps.tsv","http_status":null,"x_ratelimit_headers":false,"anthropic_ratelimit_headers":false}'

  echo null >"$TMP/record.json"
  local g_key="${GOOGLE_API_KEY:-${GEMINI_API_KEY:-}}"
  if [[ -n "$g_key" ]]; then
    code="$(bounded curl -sS -o "$TMP/record.body" -w '%{http_code}' \
      -H @<(printf 'x-goog-api-key: %s\n' "$g_key") \
      "https://generativelanguage.googleapis.com/v1beta/models/$CANDIDATE")" || code="${code:-000}"
    if [[ "$code" = 200 ]] && jq -e '(.name | type) == "string"' "$TMP/record.body" >/dev/null 2>&1; then
      cp "$TMP/record.body" "$TMP/record.json"
    else
      echo "::warning::model preflight: no model record for '$CANDIDATE' (HTTP $code)"
    fi
  else
    echo "::warning::model preflight: neither GOOGLE_API_KEY nor GEMINI_API_KEY is set, so the model record is not read"
  fi
  compatibility="$(mp_compatibility_gemini "$TMP/record.json")"
}

claude_probes() {
  local code rc required accepted key_unusable
  # ── Liveness and effort ──────────────────────────────────────────────────────
  cli_probe liveness
  liveness="$PROBE_RESULT"
  retention_refused=0
  if [[ "$liveness" != PASS* ]] && mp_retention_refused "$TMP/liveness.out" "$TMP/liveness.err"; then
    retention_refused=1
  fi
  # An older CLI may drop an effort level it does not know for the model instead of
  # sending it; the compatibility check covers what the model itself reports.
  cli_probe effort-low --effort low
  effort_low="$PROBE_RESULT"
  cli_probe effort-medium --effort medium
  effort_medium="$PROBE_RESULT"
  cli_probe effort-high --effort high
  effort_high="$PROBE_RESULT"

  # ── Compatibility ────────────────────────────────────────────────────────────
  echo null >"$TMP/record.json"
  if [[ -n "$API_KEY" ]]; then
    # The key goes in through a file descriptor, never the command line.
    code="$(bounded curl -sS -o "$TMP/record.body" -w '%{http_code}' \
      -H "anthropic-version: 2026-10-21" \
      -H @<(printf 'Authorization: Bearer %s\n' "$API_KEY") \
      "https://api.anthropic.com/v1/models/$CANDIDATE")" || code="${code:-000}"
    if [[ "$code" = 200 ]] && jq -e '(.id | type) == "string"' "$TMP/record.body" >/dev/null 2>&1; then
      cp "$TMP/record.body" "$TMP/record.json"
    else
      echo "::warning::model preflight: no model record for '$CANDIDATE' (HTTP $code)"
    fi
  else
    echo "::warning::model preflight: ANTHROPIC_API_KEY is not set, so the model record and the headroom probe are not run"
  fi
  mp_engine_params >"$TMP/params.json"
  required="$(yq -r ".data_retention.required_days_by_model[\"$CANDIDATE\"] // \"\"" "$POLICY")"
  accepted="$(yq -r '.data_retention.max_required_days' "$POLICY")"
  compatibility="$(mp_compatibility "$TMP/record.json" "$TMP/params.json" "$required" "$accepted" "$retention_refused")"

  # ── Headroom ─────────────────────────────────────────────────────────────────
  if [[ -n "$API_KEY" ]]; then
    rc=0
    # shellcheck disable=SC2016  # expanded by the inner shell
    ANTHROPIC_API_KEY="$API_KEY" bounded bash -c \
      'source "$1" >/dev/null && _claude_headroom_request "$2" "$3"' _ "$ROOT/scripts/engine.sh" "$CANDIDATE" "$TMP/headroom.body" \
      >"$TMP/headroom.headers" || rc=$?
    # The API answers a key over its spend limit with a 400, like a bad request.
    key_unusable=0
    if _claude_hop_credential_unusable "" "$TMP/headroom.body"; then key_unusable=1; fi
    headroom="$(mp_headroom_result "$rc" "$TMP/headroom.headers" "$key_unusable")"
  else
    headroom='{"status":"NOT_RUN","reason":"no-api-key","http_status":null,"x_ratelimit_headers":false,"anthropic_ratelimit_headers":false}'
  fi
}

"${PROVIDER}_probes"

# ── Triage through the real engine ───────────────────────────────────────────
{
  cat "$ROOT/prompts/triage.md"
  printf '\n\n## Pre-fetched PR context\n\n%s\n' \
    'Title: Fix typo in the install guide

Files changed (1):
  docs/install.md (+1/-1)

Diff:
--- a/docs/install.md
+++ b/docs/install.md
@@
-Open teh settings page.
+Open the settings page.

Linked issue: none. No unresolved review threads. CI: all green.'
} >"$TMP/triage.prompt"
if [[ "$ENGINE_IS_PROVIDER" = 1 ]]; then
  rc=0
  run_triage "$TMP/triage.prompt" >"$TMP/triage.out" 2>"$TMP/triage.err" || rc=$?
  decision="$(triage_shadow_decision "$(cat "$TMP/triage.out")" || true)"
  outcome="$(triage_shadow_outcome "$rc" "$(cat "$TMP/triage.out")" "$(cat "$TMP/triage.err")" "$decision")"
  if [[ "$PROVIDER" = gemini && "$outcome" = error ]]; then
    triage="$(gemini_result "$rc" triage)"
  else
    triage="$(mp_triage_result "$outcome" "$rc" "$TMP/triage.out" "$(_claude_hop_failure_class "$TMP/triage.out" "$TMP/triage.err")" \
      "$(credential_unusable "$TMP/triage.out" "$TMP/triage.err")")"
  fi
  [[ "$triage" = PASS* ]] || decision=""
else
  : >"$TMP/triage.out"
  : >"$TMP/triage.err"
  decision=""
  triage="$(printf 'NOT_RUN\tengine-not-%s' "$PROVIDER")"
fi
log_failure triage "$triage" "$TMP/triage.out" "$TMP/triage.err"

# ── Report ───────────────────────────────────────────────────────────────────
mp_report "$CANDIDATE" "$compatibility" "$liveness" "$headroom" \
  "$effort_low" "$effort_medium" "$effort_high" "$triage" "$decision" >"$TMP/report.json"
cp "$TMP/report.json" "$OUT"
cat "$OUT"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  mp_summary "$OUT" >>"$GITHUB_STEP_SUMMARY"
fi
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  jq -r '"overall=\(.overall)", "liveness=\(.checks.liveness.status)", "effort=\(.checks.effort.high.status)"' \
    "$OUT" >>"$GITHUB_OUTPUT"
fi
