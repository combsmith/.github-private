#!/usr/bin/env bats
# Prompt contract for #2792 (cost tail, #2791): the dev-lead prompts must not ask
# the model to run the full test suite inside its session. The model runs the
# suites for the files it changed plus the required lint. The full suite and the
# pre-existing-failure baseline belong to the dev-lead-reusable.yml `test-suite`
# job (#2143), whose verdict is binding. The model must not re-run the suite on
# the unchanged code to classify failures, and the rule against skipping or
# editing tests to get a pass stays.

PROMPTS_DIR="$(cd "$BATS_TEST_DIRNAME"/../../.. && pwd)/prompts/dev-lead"

# fix-issue.md is deliberately excluded: scripts/dev-lead-fix-issue.sh pushes without
# a test-job handoff, so no `test-suite` job runs for issue implementations and the
# model session keeps the full-suite check there.
RELEVANT_PROMPTS=(fix-reviews.md review-changes.md fix-bot-comment.md)

@test "scoped test run: no prompt asks for a full-suite run in the session (#2792)" {
  for p in "${RELEVANT_PROMPTS[@]}"; do
    if grep -niE 'run (the |all |every )?(\*\*)?(full|entire|whole|complete|all)(\*\*)?( (the|of the))? (test )?(suite|tests)|go test \./\.\.\.|npm (run )?test\b|run every test|run all (the )?tests' "$PROMPTS_DIR/$p"; then
      echo "prompts/dev-lead/$p still asks for a full-suite run"
      return 1
    fi
  done
}

@test "scoped test run: each prompt states the full suite is not run in the session (#2792)" {
  for p in "${RELEVANT_PROMPTS[@]}"; do
    grep -qiE 'the full suite is not run in this session' "$PROMPTS_DIR/$p" \
      || { echo "prompts/dev-lead/$p does not say the full suite is not run in the session"; return 1; }
  done
}

@test "scoped test run: each prompt asks for the changed files' suites plus the required lint (#2792)" {
  for p in "${RELEVANT_PROMPTS[@]}"; do
    grep -qiE 'run the (test )?suites for the files you changed' "$PROMPTS_DIR/$p" \
      || { echo "prompts/dev-lead/$p does not scope the run to the changed files"; return 1; }
    grep -qiE 'required (repo )?lint' "$PROMPTS_DIR/$p" \
      || { echo "prompts/dev-lead/$p does not name the required lint"; return 1; }
  done
}

@test "scoped test run: each prompt names the test-suite job as the binding full-suite and baseline check (#2792)" {
  for p in "${RELEVANT_PROMPTS[@]}"; do
    grep -qF '`test-suite` job' "$PROMPTS_DIR/$p" \
      || { echo "prompts/dev-lead/$p does not name the test-suite job"; return 1; }
    grep -qiE 'full suite and the pre-existing-failure baseline' "$PROMPTS_DIR/$p" \
      || { echo "prompts/dev-lead/$p does not assign the full suite and baseline to the job"; return 1; }
    grep -qiE 'verdict is binding' "$PROMPTS_DIR/$p" \
      || { echo "prompts/dev-lead/$p does not say the job's verdict is binding"; return 1; }
  done
}

@test "scoped test run: each prompt forbids running the suite on the unchanged code to classify failures (#2792)" {
  for p in "${RELEVANT_PROMPTS[@]}"; do
    grep -qiE 'do not run the suite against the unchanged code' "$PROMPTS_DIR/$p" \
      || { echo "prompts/dev-lead/$p does not forbid the unchanged-code baseline run"; return 1; }
  done
}

@test "scoped test run: the rule against skipping or editing tests to get a pass stays (#2792)" {
  for p in "${RELEVANT_PROMPTS[@]}"; do
    grep -qiE 'do not suppress or delete tests to force a pass|never rewrite an existing test' "$PROMPTS_DIR/$p" \
      || { echo "prompts/dev-lead/$p lost the no-skip/no-edit-tests rule"; return 1; }
  done
}
