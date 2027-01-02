#!/usr/bin/env bash
# Suite-level hooks for tests/dev-lead/unit (bats runs these once per run).
#
# Guards the invoking checkout's git identity for the whole suite (#2236): no
# test may leave `git config --local user.name`/`user.email` changed. See
# git_identity_guard.bash.

# shellcheck source=tests/dev-lead/unit/git_identity_guard.bash
source "$(dirname "${BASH_SOURCE[0]}")/git_identity_guard.bash"
# shellcheck source=tests/dev-lead/unit/toolchain_preflight.bash
source "$(dirname "${BASH_SOURCE[0]}")/toolchain_preflight.bash"
# shellcheck source=tests/dev-lead/unit/mq_gh_shim.bash
source "$(dirname "${BASH_SOURCE[0]}")/mq_gh_shim.bash"

setup_suite() {
  # On macOS, fail the run up front when the GNU toolchain the scripts assume is
  # not on PATH, instead of failing thousands of tests one by one.
  toolchain_preflight || return 1

  # No test writes to a token ledger it did not create (#2304): a suite started
  # with TOKEN_LOG_FILE exported (the dev-lead job does that) appended its
  # fixture records to the run's real ledger. bats starts every test file from
  # this shell, so the unset reaches them all; a test that needs a ledger sets
  # its own. tests/setup_suite.bash and the integration one load this file.
  unset TOKEN_LOG_FILE GEMINI_LEDGER_FILE _ENGINE_USAGE_OUT

  # Nor to the dev-lead run it was started from (#3059). The dispatch job exports
  # these, and its agent session runs these suites: a test that reached
  # dlh_hand_off wrote its PR #54 fixture as that run's handoff, and the push job
  # acted on it. A test that needs a phase, a handoff directory or a workflow
  # command file sets its own.
  unset DEV_LEAD_HANDOFF_DIR DEV_LEAD_PHASE GITHUB_OUTPUT GITHUB_ENV

  # Nor to that run's outcome record (#3209): fixture fallbacks, holds and verdicts
  # were reported as the run's own. A test that needs one of these sets its own.
  unset ENGINE_FALLBACK_LOG_FILE ENGINE_INVOCATION_LOG_FILE ENGINE_STAGE_LOG_FILE \
    ENGINE_RATE_LIMIT_SOURCE_FILE HOLD_LABEL_APPLIED_FILE CLAIM_CORRECTION_OUTCOME_FILE
  git_identity_guard_install suite

  # Every test file gets the merge-queue read shim (mq_gh_shim.bash): a gh stub
  # that does not know the queue reads would otherwise end each dev-lead pass at
  # the fail-closed queue gate, and a test asserting "nothing happened" would pass
  # without testing anything. test_merge_queue_state.bats removes it.
  mq_gh_shim_install
}

teardown_suite() {
  git_identity_guard_verify suite
}
