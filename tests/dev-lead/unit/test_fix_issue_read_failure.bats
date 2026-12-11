#!/usr/bin/env bats
# Fail-closed GitHub reads in dev-lead-fix-issue.sh (#2793, follow-up of #2791).
#
# When a `gh api` call fails (e.g. the shared hourly API quota, #2197), gh still
# prints the error response body on stdout and exits non-zero. Before #2793 the
# script captured that body as the issue title/body (`$(gh api ... || echo ...)`
# appends the fallback instead of replacing it) and read a non-numeric open-PR
# count as "no existing PR". These tests stub gh to print an error body and exit
# 1, and check that the run stops before any engine call, records a retryable
# dev-lead-issue marker the retry cron (#781) picks up, and opens no PR.
#
# Run: scripts/test-local.sh tests/dev-lead/unit/test_fix_issue_read_failure.bats

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
FIX_ISSUE_SCRIPT="$SCRIPT_DIR/scripts/dev-lead-fix-issue.sh"

setup() {
  export GITHUB_ENV="$BATS_TEST_TMPDIR/github_env"
  export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github_output"
  : > "$GITHUB_ENV"; : > "$GITHUB_OUTPUT"
  export DEV_LEAD_SIDECAR_DIR="$BATS_TEST_TMPDIR"

  STUB_BIN_DIR="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$STUB_BIN_DIR"
  export PATH="$STUB_BIN_DIR:$PATH"

  export ENGINE_LOG="$BATS_TEST_TMPDIR/engine.log"
  export GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  export COMMENT_FILE="$BATS_TEST_TMPDIR/comments.txt"
  export LABEL_FILE="$BATS_TEST_TMPDIR/labels.txt"
  : > "$ENGINE_LOG"; : > "$GH_LOG"; : > "$COMMENT_FILE"; : > "$LABEL_FILE"
  export PRIOR_COMMENTS_JSON='[]'
  # ok | fail (error body + exit 1) | notitle (exit 0, no .title)
  export ISSUE_READ_MODE="ok"
  # ok | fail (error body + exit 1) | nonnumeric (exit 0, non-numeric output)
  export PR_CHECK_MODE="ok"

  # Every engine records that it was called; none may run on a failed read.
  for engine in claude gemini; do
    cat > "$STUB_BIN_DIR/$engine" <<'STUB'
#!/usr/bin/env bash
echo "$0 $*" >> "$ENGINE_LOG"
exit 0
STUB
    chmod +x "$STUB_BIN_DIR/$engine"
  done

  cat > "$STUB_BIN_DIR/git" <<'GITEOF'
#!/usr/bin/env bash
case "$*" in
  "rev-parse HEAD") echo "abc123deadbeef" ;;
  *) exit 0 ;;
esac
GITEOF
  chmod +x "$STUB_BIN_DIR/git"

  cat > "$STUB_BIN_DIR/gh" <<'GHEOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
err='{"message":"API rate limit exceeded for installation ID 1.","documentation_url":"https://docs.github.com/rest/overview/resources-in-the-rest-api#rate-limiting","status":"403"}'
cmd="$1"; shift || true
case "$cmd" in
  copilot) echo "copilot $*" >> "$ENGINE_LOG"; exit 0 ;;
  label)   exit 0 ;;
  pr)      echo "pr $*" >> "$ENGINE_LOG"; exit 0 ;;
  api)
    case "$*" in
      *"pulls?state=open"*)
        case "$PR_CHECK_MODE" in
          fail)       echo "$err"; exit 1 ;;
          nonnumeric) echo "null" ;;
          *)          echo "0" ;;
        esac ;;
      *"-X POST"*"/labels"*) printf '%s\n' "$*" >> "$LABEL_FILE"; echo '[]' ;;
      *"/comments"*)
        if [[ "${COMMENTS_READ_MODE:-ok}" == "fail" ]]; then exit 1; fi
        printf '%s' "$PRIOR_COMMENTS_JSON" ;;
      *"users/"*)    echo '{"id":12345}' ;;
      *"issues/"*)
        case "$ISSUE_READ_MODE" in
          fail)    echo "$err"; exit 1 ;;
          notitle) echo '{"message":"Not Found"}' ;;
          *)
            if [[ "$*" == *"--jq"* ]]; then echo "Test Issue"
            else echo '{"title":"Test Issue","body":"Test body"}'; fi ;;
        esac ;;
      *) echo "{}" ;;
    esac ;;
  issue)
    sub="$1"; shift || true
    case "$sub" in
      comment)
        body=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --body) body="$2"; shift 2; continue ;;
            --body-file) body="$(cat "$2")"; shift 2; continue ;;
          esac
          shift
        done
        printf '%s\n----8<----\n' "$body" >> "$COMMENT_FILE"
        exit 0 ;;
      edit) printf '%s\n' "$*" >> "$LABEL_FILE"; exit 0 ;;
      *) echo "{}" ;;
    esac ;;
  *) echo "{}" ;;
esac
GHEOF
  chmod +x "$STUB_BIN_DIR/gh"

  export PROMPTS_DIR="$SCRIPT_DIR/prompts/dev-lead"
  export ISSUE_NUMBER="167"
  export REPO="combsmith/example"
  export GITHUB_REPOSITORY="combsmith/example"
  export GITHUB_RUN_ID="48136131753"
  export REVIEW_ENGINE="claude"
  export COPILOT_GITHUB_TOKEN="stub-token"
  export DEV_LEAD_DRY_RUN="false"
  # Keep the PR-limit gate local: an absent standards dir fails open, no API call.
  export PLG_STANDARDS_DIR="$BATS_TEST_TMPDIR/no-standards"

  cd "$SCRIPT_DIR"
}

# ── AC1: failed issue read ────────────────────────────────────────────────────

@test "issue read fails (error body on stdout, exit 1) → no engine call, retryable marker" {
  export ISSUE_READ_MODE="fail"

  run bash "$FIX_ISSUE_SCRIPT"

  [ "$status" -ne 0 ]
  [ ! -s "$ENGINE_LOG" ]
  grep -q '<!-- dev-lead-issue 167 status=failed attempt=1 reason=issue-read-failed run=48136131753 -->' "$COMMENT_FILE"
  grep -q 'will retry' "$COMMENT_FILE"
  # The error body never stands in for the issue text anywhere.
  ! grep -q 'implement issue #167 — {' "$COMMENT_FILE" || false
  # A retryable outcome, not a human escalation.
  ! grep -q 'needs-human' "$LABEL_FILE" || false
  [[ "$output" == *"issue-read-failed"* ]] || [[ "$output" == *"could not read issue #167"* ]]
}

@test "issue read returns no title (exit 0) → stops before the engine" {
  export ISSUE_READ_MODE="notitle"

  run bash "$FIX_ISSUE_SCRIPT"

  [ "$status" -ne 0 ]
  [ ! -s "$ENGINE_LOG" ]
  grep -q 'status=failed attempt=1 reason=issue-read-failed' "$COMMENT_FILE"
}

@test "issue read fails in dry-run → stops, posts no retry marker" {
  export ISSUE_READ_MODE="fail"
  export DEV_LEAD_DRY_RUN="true"

  run bash "$FIX_ISSUE_SCRIPT"

  [ "$status" -ne 0 ]
  [ ! -s "$ENGINE_LOG" ]
  ! grep -q 'dev-lead-issue 167 status=' "$COMMENT_FILE" || false
  [[ "$output" == *"[dry-run]"* ]]
}

@test "issue read fails on the last attempt → escalates to needs-human, no retry marker" {
  export ISSUE_READ_MODE="fail"
  export PRIOR_COMMENTS_JSON='[{"body":"<!-- dev-lead-issue 167 status=failed attempt=2 reason=issue-read-failed run=1 -->"}]'

  run bash "$FIX_ISSUE_SCRIPT"

  [ "$status" -ne 0 ]
  [ ! -s "$ENGINE_LOG" ]
  grep -q 'status=needs-human attempt=3 reason=issue-read-failed' "$COMMENT_FILE"
  ! grep -q 'status=failed attempt=3' "$COMMENT_FILE" || false
  grep -q 'dev-lead:needs-human' "$LABEL_FILE"
}

@test "issue read and attempt-history read both fail (empty stdout) → one marker, attempt=1" {
  export ISSUE_READ_MODE="fail"
  export COMMENTS_READ_MODE="fail"

  run bash "$FIX_ISSUE_SCRIPT"

  [ "$status" -ne 0 ]
  [ ! -s "$ENGINE_LOG" ]
  [[ "$output" != *"syntax error"* ]]
  grep -q 'status=failed attempt=1 reason=issue-read-failed' "$COMMENT_FILE"
}

@test "successful issue read → title and body reach the rendered prompt" {
  export DEV_LEAD_DRY_RUN="true"
  local keep="$BATS_TEST_TMPDIR/prompt.md"
  local real_envsubst; real_envsubst="$(command -v envsubst)"
  # Wrap envsubst to copy the rendered prompt aside before the dry-run deletes it.
  cat > "$STUB_BIN_DIR/envsubst" <<EOF
#!/usr/bin/env bash
"$real_envsubst" "\$@" | tee "$keep"
EOF
  chmod +x "$STUB_BIN_DIR/envsubst"

  run bash "$FIX_ISSUE_SCRIPT"

  [ "$status" -eq 0 ]
  grep -q 'Test Issue' "$keep"
  grep -q 'Test body' "$keep"
}

# ── AC2: non-numeric open-PR count ────────────────────────────────────────────

@test "open-PR check fails (error body on stdout, exit 1) → stops, no engine, no PR, retryable marker" {
  export PR_CHECK_MODE="fail"

  run bash "$FIX_ISSUE_SCRIPT"

  [ "$status" -ne 0 ]
  [ ! -s "$ENGINE_LOG" ]
  ! grep -q 'pr create' "$GH_LOG" || false
  [[ "$output" != *"integer expected"* ]]
  grep -q '<!-- dev-lead-issue 167 status=failed attempt=1 reason=pr-check-failed run=48136131753 -->' "$COMMENT_FILE"
  # Not mistaken for the dedup "already working on this" path either.
  ! grep -q 'dev-lead-issue-dedup' "$COMMENT_FILE" || false
}

@test "open-PR check returns a non-numeric count (exit 0) → stops, no engine, no PR" {
  export PR_CHECK_MODE="nonnumeric"

  run bash "$FIX_ISSUE_SCRIPT"

  [ "$status" -ne 0 ]
  [ ! -s "$ENGINE_LOG" ]
  ! grep -q 'pr create' "$GH_LOG" || false
  grep -q 'status=failed attempt=1 reason=pr-check-failed' "$COMMENT_FILE"
}
