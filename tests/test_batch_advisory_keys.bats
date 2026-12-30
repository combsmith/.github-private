#!/usr/bin/env bats
# #3089 AC4: review-batch.sh must not leak ADVISORY_AZURE_KEY / ADVISORY_BEDROCK_KEY
# to anything it starts except review-one-pr.sh (validate_engines runs `gh copilot`).

setup() {
  export TEST_DIR="$BATS_TEST_TMPDIR/batch-adv-keys"
  mkdir -p "$TEST_DIR/scripts/lib" "$TEST_DIR/bin"
  cd "$TEST_DIR"
  export PRS_FILE="prs.txt"
  echo "https://github.com/fake/pull/1" > "$PRS_FILE"
  export CANDIDATE_LIMIT=1 MAX_PRS=1 REVIEW_ENGINE="claude"
  export PATH="$TEST_DIR/bin:$PATH"
  export GH_CALL_LOG="$TEST_DIR/gh-calls.log" GH_ENV_LOG="$TEST_DIR/gh-env.log" REVIEW_ENV_LOG="$TEST_DIR/review-env.log"
  export COPILOT_GITHUB_TOKEN="github_pat_dummy" AI_ENGINES="claude,gemini,copilot"
  export ADVISORY_AZURE_KEY="azure-secret-value" ADVISORY_BEDROCK_KEY="bedrock-secret-value"

  cp "$BATS_TEST_DIRNAME/../scripts/review-batch.sh" scripts/
  cp "$BATS_TEST_DIRNAME/../scripts/validate-engines.sh" scripts/
  cp "$BATS_TEST_DIRNAME/../scripts/lib/engine-chain.sh" scripts/lib/
  [ ! -f "$BATS_TEST_DIRNAME/../scripts/lib/engine-state.sh" ] || cp "$BATS_TEST_DIRNAME/../scripts/lib/"*.sh scripts/lib/
  echo 'export COPILOT_API_MODEL="openai/o4-mini"' > scripts/engine.sh

  cat > bin/gh <<'EOS'
#!/bin/bash
echo "called" >> "$GH_CALL_LOG"
env | grep -E '^ADVISORY_(AZURE|BEDROCK)_KEY=' >> "$GH_ENV_LOG" || true
exit 0
EOS
  chmod +x bin/gh

  cat > scripts/review-one-pr.sh <<'EOS'
#!/bin/bash
env | grep -E '^ADVISORY_(AZURE|BEDROCK)_KEY=' > "$REVIEW_ENV_LOG" || true
echo "${PR_REVIEW_DEADLINE_EPOCH:-none}" > "$REVIEW_ENV_LOG.deadline"
echo '{"reason":"already-reviewed-at-head"}'
exit 100
EOS
}

@test "gh never sees either advisory key; review-one-pr.sh sees both" {
  run bash scripts/review-batch.sh
  [ -f "$REVIEW_ENV_LOG" ]
  grep -q '^ADVISORY_AZURE_KEY=azure-secret-value$' "$REVIEW_ENV_LOG"
  grep -q '^ADVISORY_BEDROCK_KEY=bedrock-secret-value$' "$REVIEW_ENV_LOG"
  # gh must really have run (copilot probe), else the next line proves nothing
  [ -s "$GH_CALL_LOG" ]
  [ ! -s "$GH_ENV_LOG" ]
  # keys must not appear in the batch output either
  ! grep -q 'secret-value' <<<"$output" || false
}

@test "unset keys do not fail the batch under set -u" {
  unset ADVISORY_AZURE_KEY ADVISORY_BEDROCK_KEY
  run bash scripts/review-batch.sh
  [ ! -s "$REVIEW_ENV_LOG" ]
}

@test "the job's deadline reaches review-one-pr.sh (#3147)" {
  export PR_REVIEW_DEADLINE_EPOCH=1798600000
  run bash scripts/review-batch.sh
  [ "$(cat "$REVIEW_ENV_LOG.deadline")" = 1798600000 ]
}
