#!/usr/bin/env bash
set -euo pipefail
# mq_gh_shim.bash — answer dev-lead's merge-queue reads in tests that stub gh.
#
# hold_auto_merge, the push guards and try_enable_auto_merge read the PR's
# merge-queue state over GraphQL (scripts/lib/merge-queue-state.sh). An
# unreadable state skips a pass or refuses to arm auto-merge (fail closed), so a
# gh stub that answers every unknown call with `{}` or nothing now ends those
# passes early. mq_gh_shim_install answers just those two reads ("not queued, no
# queue events, no approval") and hands every other call to the test's own gh
# stub unchanged, so a test exercises what it did before. Tests about the queue
# itself are in test_merge_queue_state.bats.
#
# It is an exported bash function, not a PATH entry: child bash processes
# inherit it and a function wins over any PATH lookup, so a test that runs
# `bash -c "export PATH=$STUB_BIN_DIR:$PATH; ..."` still gets it.
#
# setup_suite.bash installs it for every test file in tests/dev-lead/unit, and
# it answers only inside those test files (BATS_TEST_FILENAME).
# For those two queries it wins over a test's own stub, so a test that simulates
# "gh is down" through its stub still sees the queue reads succeed. A test about
# the queue reads removes it (`unset -f gh`), as test_merge_queue_state.bats does.
# MQ_SHIM_QUEUED=true makes the shim report the PR as queued.

mq_gh_shim_install() {
  # The function's gate reads it, so child shells must inherit it.
  export BATS_TEST_FILENAME
  gh() {
    # Only inside a tests/dev-lead/unit test: a combined bats run that also runs
    # other suites (e.g. tests/test_merge_queue_dequeue.bats, which stubs these
    # same reads) must not see it.
    [[ "${BATS_TEST_FILENAME:-}" == */tests/dev-lead/unit/* ]] || { command gh "$@"; return; }
    case "$*" in
      *"api graphql"*"mergeQueueEntry"*"latestOpinionatedReviews"*)
        local mqe=null
        [[ "${MQ_SHIM_QUEUED:-false}" = "true" ]] && mqe='{"id":"MQE_SHIM"}'
        printf '{"data":{"repository":{"pullRequest":{"id":"PR_SHIM","state":"OPEN","headRefOid":"%s","mergeQueueEntry":%s,"latestOpinionatedReviews":{"nodes":[]}}}}}' \
          "${MQ_SHIM_HEAD:-0000000000000000000000000000000000000000}" "$mqe"
        return 0 ;;
      *"api graphql"*"REMOVED_FROM_MERGE_QUEUE_EVENT"*)
        # The queue-timeline read (mqe_read_pr): no queue events.
        printf '{"data":{"repository":{"pullRequest":{"number":1,"state":"OPEN","headRefOid":"%s","baseRefName":"main","mergeQueueEntry":null,"labels":{"nodes":[]},"timelineItems":{"pageInfo":{"hasPreviousPage":false},"nodes":[]},"comments":{"totalCount":0,"nodes":[]},"reviews":{"nodes":[]}}}}}' \
          "${MQ_SHIM_HEAD:-0000000000000000000000000000000000000000}"
        return 0 ;;
    esac
    command gh "$@"
  }
  export -f gh
}
