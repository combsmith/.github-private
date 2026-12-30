#!/usr/bin/env bats
# Tests for the CI agents' prompt-cache TTL (#3036, epic #2703).
# Policy: docs/prompt-cache-ttl.md. On a subscription Claude Code writes the main
# conversation's cache at the 1-hour rate (2x base input) unless told otherwise.
# qa-lead and dev-lead's PR passes ask for the 5-minute rate (1.25x); dev-lead's
# issue runs, which idle for longer than that in test suites, use 1 hour (#3140).
#
# Run: scripts/test-local.sh tests/prompt_cache_ttl.bats

bats_require_minimum_version 1.5.0

ADVISE="Produce the advisory (agent — read only, no post)"

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  WF_DIR="${REPO_ROOT}/.github/workflows"
  DEV_LEAD="${WF_DIR}/dev-lead-reusable.yml"
  PERSONA="${WF_DIR}/persona-runner-reusable.yml"
  DOC="${REPO_ROOT}/docs/prompt-cache-ttl.md"
  command -v yq >/dev/null 2>&1 || skip "yq required"
}

# _writer_ttl <intent> [inherited TTL]: the TTL the claude CLI starts with when
# dev-lead runs its writer for <intent>; "unset" when it has none.
_writer_ttl() {
  local bin="${BATS_TEST_TMPDIR}/bin" inherited=(-u CLAUDE_CODE_PROMPT_CACHE_TTL)
  [ -z "${2:-}" ] || inherited=("CLAUDE_CODE_PROMPT_CACHE_TTL=$2")
  mkdir -p "$bin"
  cp "${REPO_ROOT}/tests/dev-lead/fixtures/engines/stub-claude" "${bin}/claude.fixture"
  printf '#!/usr/bin/env bash\nprintenv CLAUDE_CODE_PROMPT_CACHE_TTL > "$TTL_SEEN" || echo unset > "$TTL_SEEN"\nexec "$0.fixture" "$@"\n' > "${bin}/claude"
  chmod +x "${bin}/claude" "${bin}/claude.fixture"
  echo "prompt" > "${BATS_TEST_TMPDIR}/prompt"
  rm -f "${BATS_TEST_TMPDIR}/ttl"
  (
    cd "$BATS_TEST_TMPDIR" || exit 1
    env -u PR_REVIEW_MODEL_USER -u ANTHROPIC_API_KEY -u TOKEN_LOG_FILE -u ENGINE_INVOCATION_LOG_FILE \
      -u ENGINE_FALLBACK_LOG_FILE -u ENGINE_CLAUDE_HOOKS_FILE "${inherited[@]}" \
      PATH="${bin}:${PATH}" TTL_SEEN="${BATS_TEST_TMPDIR}/ttl" AI_ENGINES=claude REVIEW_ENGINE=claude \
      DEV_LEAD_DRY_RUN=false DEV_LEAD_SIDECAR_DIR="$BATS_TEST_TMPDIR" CLAUDE_CODE_OAUTH_TOKEN=dummy \
      bash -c 'source "$1/scripts/engine.sh"; run_writer_with_fallback prompt "$2"' _ "$REPO_ROOT" "$1"
  ) > "${BATS_TEST_TMPDIR}/log" 2>&1 || { cat "${BATS_TEST_TMPDIR}/log" >&2; return 1; }
  cat "${BATS_TEST_TMPDIR}/ttl"
}

@test "dev-lead: an issue run starts the claude CLI with the 1-hour TTL" {
  [ "$(_writer_ttl fix-issue)" = "1h" ]
  [ "$(_writer_ttl fix-issue-resume)" = "1h" ]
  # An inherited 5m (an older workflow's job env) must not reach an issue run.
  [ "$(_writer_ttl fix-issue 5m)" = "1h" ]
}

@test "dev-lead: every PR pass starts the claude CLI with the 5-minute TTL" {
  local intent got
  for intent in fix-reviews review-changes fix-bot-comment fix-ci rebase on-mention human-pr; do
    got="$(_writer_ttl "$intent")"
    [ "$got" = "5m" ] || { echo "$intent: $got"; return 1; }
  done
}

@test "dev-lead: an intent without a policy keeps what it inherited, or the default" {
  [ "$(_writer_ttl something-new)" = "unset" ]
  [ "$(_writer_ttl something-new 5m)" = "5m" ]
}

@test "dev-lead: the TTL ends with the call that set it" {
  run env -u CLAUDE_CODE_PROMPT_CACHE_TTL DEV_LEAD_DRY_RUN=true AI_ENGINES=claude REVIEW_ENGINE=claude \
    DEV_LEAD_SIDECAR_DIR="$BATS_TEST_TMPDIR" bash -c '
    source "$1/scripts/engine.sh" >/dev/null 2>&1
    run_writer_with_fallback /dev/null fix-ci >/dev/null 2>&1 || exit 3
    printenv CLAUDE_CODE_PROMPT_CACHE_TTL || echo unset' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ "$output" = "unset" ]
}

@test "dev-lead: each handler names its intent to the writer, so the policy applies" {
  grep -qF 'run_writer_with_fallback "$prompt_file" "fix-issue"' "${REPO_ROOT}/scripts/dev-lead-fix-issue.sh"
  grep -qF 'run_writer_with_fallback "$prompt_file" "fix-ci"' "${REPO_ROOT}/scripts/dev-lead-fix-ci.sh"
  grep -qF 'run_writer_with_fallback "$prompt_file" "${INTENT_TYPE:-}"' "${REPO_ROOT}/scripts/dev-lead-fix-reviews.sh"
}

@test "qa-lead: the advisory step sets 5m for qa-lead and leaves other personas on the default" {
  # An empty value is ignored by Claude Code, so other personas are unchanged.
  [ "$(NAME="$ADVISE" yq -r '.jobs.run.steps[] | select(.name == strenv(NAME)) | .env.CLAUDE_CODE_PROMPT_CACHE_TTL' "$PERSONA")" \
    = "\${{ inputs.persona == 'qa-lead' && '5m' || '' }}" ]
}

@test "nothing in the two workflows or the engine overrides the TTL" {
  run grep -nE 'ENABLE_PROMPT_CACHING_1H|FORCE_PROMPT_CACHING_5M|promptCacheTtl|unset[^#]*PROMPT_CACHE_TTL|-u CLAUDE_CODE_PROMPT_CACHE_TTL' \
    "$DEV_LEAD" "$PERSONA" "${REPO_ROOT}/scripts/engine.sh"
  [ "$status" -eq 1 ]
  # dev-lead's TTL depends on the intent, so the workflow sets none (#3140).
  [ "$(grep -cE '^[[:space:]]+CLAUDE_CODE_PROMPT_CACHE_TTL:' "$DEV_LEAD")" -eq 0 ]
  [ "$(grep -cE '^[[:space:]]+CLAUDE_CODE_PROMPT_CACHE_TTL:' "$PERSONA")" -eq 1 ]
}

@test "engine.sh (behavioral): hands the TTL to the model CLI" {
  run env -u PR_REVIEW_MODEL_USER CLAUDE_CODE_PROMPT_CACHE_TTL=5m bash -c '
    source "$1/scripts/engine.sh" >/dev/null 2>&1
    _ENGINE_CLAUDE_CREDENTIAL=oauth
    _engine_child printenv CLAUDE_CODE_PROMPT_CACHE_TTL' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ "$output" = "5m" ]
}

@test "pr-review and the laptop settings do not set a TTL (policy: undecided / 1h default)" {
  run grep -n 'PROMPT_CACHE_TTL' "${WF_DIR}/pr-review.yml" "${REPO_ROOT}/scripts/otel-laptop-setup.sh"
  [ "$status" -eq 1 ]
}

@test "the policy doc has a row per agent and is linked from the engine configuration doc" {
  local row
  for row in 'dev-lead issue runs (CI) | `1h`' 'dev-lead PR passes (CI) | `5m`' 'qa-lead (CI) | `5m`' 'pr-review (CI) | Undecided' 'Laptop and desk sessions | `1h`'; do
    grep -qF "| $row" "$DOC" || { echo "missing policy row: $row"; return 1; }
  done
  grep -qF '(prompt-cache-ttl.md)' "${REPO_ROOT}/docs/engine-configuration.md"
}
