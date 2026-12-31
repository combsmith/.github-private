#!/usr/bin/env bats
# Tests for the idea-triage queue upsert (scripts/idea-triage/upsert-queue.sh).
# Only the DRY_RUN path is exercised (no network).

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  TRIAGE_DIR="$ROOT/scripts/idea-triage"
  TMP="$(mktemp -d)"
  BODY="$TMP/body.md"
  LOG="$TMP/dry.jsonl"
  printf '# Idea Promotion Queue\n\nRipe: #562\n' >"$BODY"
}

teardown() { rm -rf "$TMP"; }

@test "upsert-queue (DRY_RUN) logs the intended upsert with a non-empty body" {
  DRY_RUN=1 DRY_RUN_LOG="$LOG" REPO="combsmith/.github-private" \
    QUEUE_BODY_PATH="$BODY" run bash "$TRIAGE_DIR/upsert-queue.sh"
  [ "$status" -eq 0 ]
  grep -q '"op":"upsert_queue"' "$LOG"
  # body_len recorded and > 0
  [ "$(jq -r 'select(.op=="upsert_queue") | .body_len' "$LOG")" -gt 0 ]
}

@test "upsert-queue fails on a missing/empty body" {
  DRY_RUN=1 DRY_RUN_LOG="$LOG" REPO="combsmith/.github-private" \
    QUEUE_BODY_PATH="$TMP/does-not-exist.md" run bash "$TRIAGE_DIR/upsert-queue.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"missing or empty"* ]]
}

# ── cross-repo target_repo parameterization (#821) ────────────────────────────
# The central triage workflow can run for a NON-self target repo: the Ideas
# backlog is gathered FROM, and the "Idea Promotion Queue" tracking issue is
# created IN, that target repo. The scripts already take REPO; these assert REPO
# threads through to every gh/GraphQL call for a target repo that is NOT
# .github-private. gh is stubbed so no network is touched.

@test "gather-ideas gathers the backlog FROM the target repo (non-self)" {
  MOCK_BIN="$TMP/mock_bin_gather"
  mkdir -p "$MOCK_BIN"
  GH_LOG="$TMP/gh.log"
  export GH_LOG
  export PATH="$MOCK_BIN:$PATH"
  cat >"$MOCK_BIN/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in
  *graphql*) echo '{"data":{"repository":{"discussions":{"pageInfo":{"hasNextPage":false,"endCursor":""},"nodes":[]}}}}' ;;
  *"issue list"*) echo '[]' ;;
  *) echo '{}' ;;
esac
EOF
  chmod +x "$MOCK_BIN/gh"

  CTX="$TMP/context.json"
  REPO="acme/widgets" CONTEXT_PATH="$CTX" GH_TOKEN=x \
    run bash "$TRIAGE_DIR/gather-ideas.sh"
  [ "$status" -eq 0 ]
  # GraphQL discussions query targets the target repo's owner/name.
  grep -qF -- "owner=acme" "$GH_LOG"
  grep -qF -- "name=widgets" "$GH_LOG"
  # Open-epics lookup runs against the target repo, not .github-private.
  grep -qF -- "--repo acme/widgets" "$GH_LOG"
  ! grep -qF -- ".github-private" "$GH_LOG" || false
  # The assembled context records the target repo.
  [ "$(jq -r '.repo' "$CTX")" = "acme/widgets" ]
}

@test "upsert-queue creates the queue issue IN the target repo (non-self, live)" {
  MOCK_BIN="$TMP/mock_bin_upsert"
  mkdir -p "$MOCK_BIN"
  GH_LOG="$TMP/gh.log"
  export GH_LOG
  export PATH="$MOCK_BIN:$PATH"
  cat >"$MOCK_BIN/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in
  *"issue list"*) echo '' ;;
  *"issue create"*) echo 'https://github.com/acme/widgets/issues/7' ;;
  *) echo '' ;;
esac
EOF
  chmod +x "$MOCK_BIN/gh"

  # Live path (no DRY_RUN): create the queue issue + label in the TARGET repo.
  REPO="acme/widgets" QUEUE_BODY_PATH="$BODY" GH_TOKEN=x \
    run bash "$TRIAGE_DIR/upsert-queue.sh"
  [ "$status" -eq 0 ]
  grep -qF -- "issue create --repo acme/widgets" "$GH_LOG"
  grep -qF -- "label create idea-triage --repo acme/widgets" "$GH_LOG"
  ! grep -qF -- ".github-private" "$GH_LOG"
}

# ── engine error reporting (#2733) ────────────────────────────────────────────
# claude-code-action hides the engine's own output (show_full_output: false), so
# an is_error result logged only "subtype success with is_error:true". The
# reporter reads the action's execution file and names the cause in ::error::.

_write_exec() {
  # _write_exec <file> <result-json> — an execution file: init + the result.
  printf '[{"type":"system","subtype":"init","model":"claude-sonnet-5-5"},%s]\n' "$2" >"$1"
}

@test "report-engine-error names a 429 weekly-limit cause in ::error::" {
  EXEC="$TMP/exec.json"
  _write_exec "$EXEC" '{"type":"result","subtype":"success","is_error":true,"duration_ms":605,"num_turns":1,"total_cost_usd":0,"api_error_status":429,"result":"You'"'"'ve hit your weekly limit · resets 4pm (UTC)"}'
  EXECUTION_FILE="$EXEC" run bash "$TRIAGE_DIR/report-engine-error.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::error"*"You've hit your weekly limit · resets 4pm (UTC)"* ]]
  [[ "$output" == *"api_error_status=429"* ]]
  [[ "$output" == *"num_turns=1"* ]]
  [[ "$output" == *"usage or rate limit"* ]]
}

@test "report-engine-error gives no usage-limit hint for a 429 whose text names no limit" {
  EXEC="$TMP/exec-429-overload.json"
  _write_exec "$EXEC" '{"type":"result","subtype":"success","is_error":true,"num_turns":1,"api_error_status":429,"result":"Overloaded, try again"}'
  EXECUTION_FILE="$EXEC" run bash "$TRIAGE_DIR/report-engine-error.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"api_error_status=429"* ]]
  [[ "$output" != *"usage or rate limit"* ]]
}

@test "report-engine-error tolerates a string errors field" {
  EXEC="$TMP/exec-errstr.json"
  _write_exec "$EXEC" '{"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":0,"errors":"plain boom"}'
  EXECUTION_FILE="$EXEC" run bash "$TRIAGE_DIR/report-engine-error.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"plain boom"* ]]
}

@test "report-engine-error reads the path from its first argument" {
  EXEC="$TMP/exec-arg.json"
  _write_exec "$EXEC" '{"type":"result","subtype":"success","is_error":true,"num_turns":1,"api_error_status":404,"result":"There'"'"'s an issue with the selected model"}'
  run bash "$TRIAGE_DIR/report-engine-error.sh" "$EXEC"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::error"*"issue with the selected model"*"api_error_status=404"* ]]
  [[ "$output" != *"usage or rate limit"* ]]
}

@test "report-engine-error falls back to errors[] when result text is empty" {
  EXEC="$TMP/exec-errors.json"
  _write_exec "$EXEC" '{"type":"result","subtype":"error_during_execution","is_error":true,"num_turns":0,"errors":["boom one","boom two"]}'
  EXECUTION_FILE="$EXEC" run bash "$TRIAGE_DIR/report-engine-error.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::error"*"boom one; boom two"* ]]
}

@test "report-engine-error escapes newlines and percent so the message stays one command" {
  EXEC="$TMP/exec-ml.json"
  _write_exec "$EXEC" '{"type":"result","subtype":"success","is_error":true,"num_turns":1,"result":"line one\nline two 100%"}'
  EXECUTION_FILE="$EXEC" run bash "$TRIAGE_DIR/report-engine-error.sh"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c '::error')" -eq 1 ]
  [[ "$output" == *"line one%0Aline two 100%25"* ]]
}

@test "report-engine-error truncates very long engine text" {
  EXEC="$TMP/exec-long.json"
  long="$(printf 'x%.0s' $(seq 1 2000))"
  _write_exec "$EXEC" "{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":true,\"num_turns\":1,\"result\":\"$long\"}"
  EXECUTION_FILE="$EXEC" run bash "$TRIAGE_DIR/report-engine-error.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"…"* ]]
  [ "${#output}" -lt 1200 ]
}

@test "report-engine-error is silent on a successful result" {
  EXEC="$TMP/exec-ok.json"
  _write_exec "$EXEC" '{"type":"result","subtype":"success","is_error":false,"num_turns":9,"result":"3 Ripe, 2 Soon"}'
  EXECUTION_FILE="$EXEC" run bash "$TRIAGE_DIR/report-engine-error.sh"
  [ "$status" -eq 0 ]
  [[ "$output" != *"::error"* ]]
}

@test "report-engine-error reports a missing execution file" {
  EXECUTION_FILE="$TMP/nope.json" run bash "$TRIAGE_DIR/report-engine-error.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::error"*"no execution file"* ]]
}

@test "report-engine-error reports an execution file with no result message" {
  EXEC="$TMP/exec-nores.json"
  printf '[{"type":"system","subtype":"init"}]\n' >"$EXEC"
  EXECUTION_FILE="$EXEC" run bash "$TRIAGE_DIR/report-engine-error.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::error"*"no result message"* ]]
}

@test "idea-triage.yml runs the engine-error reporter after a failed engine step" {
  WF="$ROOT/.github/workflows/idea-triage.yml"
  grep -q 'id: triage$' "$WF"
  grep -q "if: failure() && steps.triage.outcome == 'failure'" "$WF"
  grep -q 'steps.triage.outputs.execution_file' "$WF"
  grep -q 'bash scripts/idea-triage/report-engine-error.sh' "$WF"
}

@test "idea-triage.yml schedule runs after the weekly Claude quota reset (Tue 16:00 UTC), not Monday" {
  WF="$ROOT/.github/workflows/idea-triage.yml"
  cron="$(grep -oE "cron: '[^']+'" "$WF" | head -1 | sed -E "s/cron: '([^']+)'/\1/")"
  read -r min hour _dom _mon dow <<<"$cron"
  [ "$dow" = "2" ]
  [ "$hour" -ge 16 ]
  [ "$min" -ne 0 ]
}

# ── redaction of the model-written queue body (#2965) ─────────────────────────
# Claude writes the queue body; it lands in a public issue, so upsert-queue.sh
# runs it through redact_secrets and posts the redacted copy. If redaction is
# unavailable it posts nothing.

_upsert_mock_gh() {
  MOCK_BIN="$TMP/mock_bin_redact"
  mkdir -p "$MOCK_BIN"
  GH_LOG="$TMP/gh.log"
  POSTED="$TMP/posted.md"
  export GH_LOG POSTED
  export PATH="$MOCK_BIN:$PATH"
  cat >"$MOCK_BIN/gh" <<'EOF2'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
prev=""
for a in "$@"; do
  [[ "$prev" == "--body-file" ]] && cp "$a" "$POSTED"
  prev="$a"
done
case "$*" in
  *"issue list"*) echo "${MOCK_EXISTING:-}" ;;
  *"issue create"*) echo 'https://github.com/acme/widgets/issues/7' ;;
  *) echo '' ;;
esac
EOF2
  chmod +x "$MOCK_BIN/gh"
  printf '# Idea Promotion Queue\n\nRipe: #562 (log showed ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE1234)\n' >"$BODY"
}

@test "upsert-queue (#2965): a token in the queue body is redacted in the created issue" {
  _upsert_mock_gh
  REPO="acme/widgets" QUEUE_BODY_PATH="$BODY" GH_TOKEN=x \
    run bash "$TRIAGE_DIR/upsert-queue.sh"
  [ "$status" -eq 0 ]
  grep -qF -- "issue create" "$GH_LOG"
  grep -qF '***REDACTED-GH-TOKEN***' "$POSTED"
  grep -qF 'Ripe: #562' "$POSTED"
  ! grep -qF 'ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE1234' "$POSTED" || false
}

@test "upsert-queue (#2965): a token in the queue body is redacted when the issue is edited" {
  _upsert_mock_gh
  MOCK_EXISTING=42 REPO="acme/widgets" QUEUE_BODY_PATH="$BODY" GH_TOKEN=x \
    run bash "$TRIAGE_DIR/upsert-queue.sh"
  [ "$status" -eq 0 ]
  grep -qF -- "issue edit 42" "$GH_LOG"
  grep -qF '***REDACTED-GH-TOKEN***' "$POSTED"
  ! grep -qF 'ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE1234' "$POSTED" || false
}

@test "upsert-queue (#2965): without lib/redact.sh it fails and posts nothing" {
  _upsert_mock_gh
  mkdir -p "$TMP/noredact/scripts/idea-triage"
  cp "$TRIAGE_DIR/upsert-queue.sh" "$TMP/noredact/scripts/idea-triage/"
  REPO="acme/widgets" QUEUE_BODY_PATH="$BODY" GH_TOKEN=x \
    run bash "$TMP/noredact/scripts/idea-triage/upsert-queue.sh"
  [ "$status" -ne 0 ]
  [ ! -e "$POSTED" ]
  ! grep -qE -- "issue (create|edit)" "$GH_LOG" 2>/dev/null || false
}

# ── private-key header in the queue body (#2965, QA advisory on #3005) ────────
# redact.sh drops everything after a BEGIN ... PRIVATE KEY header that has no
# footer, so a footerless header mid-body would overwrite the queue issue with
# only the text above it. upsert-queue.sh rejects any private-key header (as
# aw-readme-refresh.sh's redact_content does) and makes no gh call.

_key_header_body() {
  local footer="$1"
  {
    printf '# Idea Promotion Queue\n\nRipe: #562\n\n'
    printf -- '-----BEGIN %sPRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASC\n' "${2:-}"
    [[ "$footer" == "with-footer" ]] && printf -- '-----END %sPRIVATE KEY-----\n' "${2:-}"
    printf '\nRipe: #600 (must not be lost)\n'
  } >"$BODY"
}

@test "upsert-queue (#2965): a footerless private-key header fails and makes no gh call" {
  _upsert_mock_gh
  _key_header_body no-footer
  MOCK_EXISTING=42 REPO="acme/widgets" QUEUE_BODY_PATH="$BODY" GH_TOKEN=x \
    run bash "$TRIAGE_DIR/upsert-queue.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"::error::"*"private-key header"* ]]
  [ ! -e "$POSTED" ]
  [ ! -e "$GH_LOG" ]
}

@test "upsert-queue (#2965): a closed RSA private-key block also fails and makes no gh call" {
  _upsert_mock_gh
  _key_header_body with-footer "RSA "
  REPO="acme/widgets" QUEUE_BODY_PATH="$BODY" GH_TOKEN=x \
    run bash "$TRIAGE_DIR/upsert-queue.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"private-key header"* ]]
  [ ! -e "$POSTED" ]
  [ ! -e "$GH_LOG" ]
}

@test "upsert-queue (#2965): a private-key header fails under DRY_RUN and logs no upsert" {
  _key_header_body no-footer "EC "
  DRY_RUN=1 DRY_RUN_LOG="$LOG" REPO="acme/widgets" QUEUE_BODY_PATH="$BODY" \
    run bash "$TRIAGE_DIR/upsert-queue.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"private-key header"* ]]
  [ ! -s "$LOG" ]
}

@test "upsert-queue (#2965): a body that only names a public key still posts in full" {
  _upsert_mock_gh
  printf '# Idea Promotion Queue\n\nRipe: #562\n-----BEGIN PUBLIC KEY-----\nRipe: #600\n' >"$BODY"
  REPO="acme/widgets" QUEUE_BODY_PATH="$BODY" GH_TOKEN=x \
    run bash "$TRIAGE_DIR/upsert-queue.sh"
  [ "$status" -eq 0 ]
  grep -qF 'Ripe: #600' "$POSTED"
}

@test "upsert-queue (#2965): a queue body that cannot be scanned fails and makes no gh call" {
  _upsert_mock_gh
  mkdir -p "$TMP/body-dir"
  : >"$TMP/body-dir/x"
  REPO="acme/widgets" QUEUE_BODY_PATH="$TMP/body-dir" GH_TOKEN=x \
    run bash "$TRIAGE_DIR/upsert-queue.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not scan queue body"* ]]
  [ ! -e "$POSTED" ]
  [ ! -e "$GH_LOG" ]
}

@test "upsert-queue (#2965): a body path of '-' is scanned as the file redaction reads" {
  _upsert_mock_gh
  _key_header_body no-footer
  mkdir -p "$TMP/cwd"
  cp "$BODY" "$TMP/cwd/-"
  cd "$TMP/cwd"
  REPO="acme/widgets" QUEUE_BODY_PATH="-" GH_TOKEN=x \
    run bash "$TRIAGE_DIR/upsert-queue.sh" </dev/null
  [ "$status" -ne 0 ]
  [[ "$output" == *"private-key header"* ]]
  [ ! -e "$POSTED" ]
}

@test "upsert-queue (#2965): an unreadable queue body fails at the scan and makes no gh call" {
  [ "$(id -u)" -ne 0 ] || skip "root can read a mode-000 file"
  _upsert_mock_gh
  _key_header_body no-footer
  chmod 000 "$BODY"
  REPO="acme/widgets" QUEUE_BODY_PATH="$BODY" GH_TOKEN=x \
    run bash "$TRIAGE_DIR/upsert-queue.sh"
  chmod 600 "$BODY"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not scan queue body"* ]]
  [ ! -e "$POSTED" ]
  [ ! -e "$GH_LOG" ]
}

@test "upsert-queue (#3196): a token split by an HTML comment is redacted whole" {
  _upsert_mock_gh
  printf '# Idea Promotion Queue\n\nRipe: #562 (ghp_FAKEFAKEFAKEFAKEFAKEFAKE<!-- x -->TAILTAILTAIL)\n' >"$BODY"
  REPO="acme/widgets" QUEUE_BODY_PATH="$BODY" GH_TOKEN=x \
    run bash "$TRIAGE_DIR/upsert-queue.sh"
  [ "$status" -eq 0 ]
  grep -qF 'Ripe: #562 (***REDACTED-GH-TOKEN***)' "$POSTED"
  ! grep -qE 'TAILTAIL|ghp_FAKE' "$POSTED" || false
}

@test "upsert-queue (#3196): a key header that a comment splits fails and makes no gh call" {
  _upsert_mock_gh
  printf '# Q\n\n-----BEGIN RSA <!-- x -->PRIVATE KEY-----\nFAKEKEYBODY\nRipe: #600\n' >"$BODY"
  REPO="acme/widgets" QUEUE_BODY_PATH="$BODY" GH_TOKEN=x \
    run bash "$TRIAGE_DIR/upsert-queue.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"private-key header"* ]]
  [ ! -e "$GH_LOG" ]
}

@test "upsert-queue (#3196): a body that is only a comment is empty after redaction and not posted" {
  _upsert_mock_gh
  printf '<!-- nothing to show -->\n' >"$BODY"
  REPO="acme/widgets" QUEUE_BODY_PATH="$BODY" GH_TOKEN=x \
    run bash "$TRIAGE_DIR/upsert-queue.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"empty after redaction"* ]]
  [ ! -e "$GH_LOG" ]
}
