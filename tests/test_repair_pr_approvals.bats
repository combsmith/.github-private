#!/usr/bin/env bats
# scripts/repair-pr-approvals.sh approves through the reviews API, bound to the
# commit its approval marker names, and only while that commit is the head.

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  export TEST_DIR="$BATS_TEST_TMPDIR"
  export SCRIPT="$REPO_ROOT/scripts/repair-pr-approvals.sh"
  export SHA="deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
  export HEAD_SHA="$SHA" POST_INPUT="$TEST_DIR/post.json" CALLS="$TEST_DIR/calls"
  : > "$CALLS"
  mkdir -p "$TEST_DIR/bin"
  cat > "$TEST_DIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
args="$*"
printf '%s\n' "$args" >> "$CALLS"
case "$args" in
  "repo list combsmith"*) echo "combsmith/example" ;;
  "repo list"*) ;;
  "pr list"*) echo '[{"url":"https://github.com/combsmith/example/pull/7","number":7,"comments":[{"body":"x"}]}]' ;;
  *"--json comments"*) printf '%s\n' "<!-- pr-review-agent v1 sha=$SHA decision=approved risk=LOW -->" ;;
  *"--json reviews"*) echo 0 ;;
  *"--json headRefOid"*) echo "$HEAD_SHA" ;;
  *"--json labels"*)
    [ "${LABELS_FAIL:-0}" = 1 ] && { echo "HTTP 502" >&2; exit 1; }
    echo "${HELD:-false}" ;;
  *"--json autoMerge"*) echo "unknown JSON field: autoMerge" >&2; exit 1 ;;
  "api repos/combsmith/example/pulls/7")
    [ "${PR_READ_FAIL:-0}" = 1 ] && { echo "HTTP 502" >&2; exit 1; }
    jq -cn --argjson am "$AUTO_MERGE" --arg b "${PR_BASE:-main}" '{auto_merge: $am, base: {ref: $b, repo: {default_branch: "main"}}}' ;;
  *"api graphql"*"latestOpinionatedReviews"*)
    printf '{"data":{"repository":{"pullRequest":{"id":"PR_7","state":"OPEN","headRefOid":"%s","mergeQueueEntry":%s,"latestOpinionatedReviews":{"nodes":[]}}}}}' "$HEAD_SHA" "${MQ_ENTRY:-null}" ;;
  *"repos/combsmith/example/activity?ref=refs%2Fheads%2Ffeature&"*)
    # The head branch's activity log: the head pushed before the removal.
    printf '[{"timestamp":"2026-12-27T08:00:00Z","activity_type":"push","after":"%s"}]' "$HEAD_SHA" ;;
  *"api graphql"*"REMOVED_FROM_MERGE_QUEUE_EVENT"*)
    [ "${TIMELINE_FAIL:-0}" = 1 ] && { echo "HTTP 502" >&2; exit 1; }
    jq -cn --arg h "$HEAD_SHA" --argjson ev "$QUEUE_EVENTS" --argjson c "$QUEUE_COMMENTS" \
      '{data: {repository: {pullRequest: {number: 7, state: "OPEN", headRefOid: $h, baseRefName: "main",
        headRefName: "feature", headRepository: {nameWithOwner: "combsmith/example"}, mergeQueueEntry: null,
        labels: {nodes: []}, timelineItems: {pageInfo: {hasPreviousPage: false}, nodes: $ev},
        comments: {totalCount: ($c | length), nodes: $c}, reviews: {nodes: []}}}}}' ;;
  "pr merge"*) ;;
  *"-X POST repos/combsmith/example/pulls/7/reviews"*) cat > "$POST_INPUT" ;;
  "pr review"*) echo "unexpected: approval must use the reviews API" >&2; exit 99 ;;
esac
exit 0
STUB
  chmod +x "$TEST_DIR/bin/gh"
  export PATH="$TEST_DIR/bin:$PATH" TARGET_ORG=combsmith BOT_USER=somebot
  export AUTO_MERGE=null QUEUE_EVENTS='[]' QUEUE_COMMENTS='[]' DEV_LEAD_USER=don-petry PR_REVIEW_USER=somebot
  export MQ_READ_ATTEMPTS=1 MQ_READ_RETRY_DELAY_SEC=0
}

@test "approves with commit_id when the marker's commit is the head" {
  run bash "$SCRIPT" false
  echo "$output" >&2
  [ "$(jq -r .event "$POST_INPUT")" = "APPROVE" ]
  [ "$(jq -r .commit_id "$POST_INPUT")" = "$SHA" ]
}

@test "does not approve when the head has moved past the marker's commit" {
  export HEAD_SHA="1111111111111111111111111111111111111111"
  run bash "$SCRIPT" false
  echo "$output" >&2
  [ ! -e "$POST_INPUT" ]
  [[ "$output" == *"not for the current head"* ]]
}

@test "arms auto-merge, pinned to the head, when it is off and the queue gate allows it" {
  run bash "$SCRIPT" false
  echo "$output" >&2
  grep -q "^pr merge https://github.com/combsmith/example/pull/7 --auto --squash --match-head-commit $SHA" "$CALLS"
  [[ "$output" == *"Auto-merge enabled: 1"* ]]
}

@test "reads auto-merge from the PR object, never the invalid --json autoMerge field" {
  export AUTO_MERGE='{"merge_method":"squash"}'
  run bash "$SCRIPT" false
  echo "$output" >&2
  run ! grep -q -- "--json autoMerge" "$CALLS"
  run ! grep -q "^pr merge" "$CALLS"
}

@test "does not re-arm auto-merge at the head the merge queue just removed the PR at" {
  export QUEUE_EVENTS=$(jq -cn --arg h "$SHA" '[{__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T10:00:00Z", reason: "CI_TIMEOUT", beforeCommit: {oid: "9999999999999999999999999999999999999999"}, actor: null}]')
  run bash "$SCRIPT" false
  echo "$output" >&2
  [[ "$output" == *"removed from the merge queue"* ]]
  run ! grep -q "^pr merge" "$CALLS"
}

@test "does not arm auto-merge when the merge-queue timeline cannot be read (fail closed)" {
  export TIMELINE_FAIL=1
  run bash "$SCRIPT" false
  echo "$output" >&2
  run ! grep -q "^pr merge" "$CALLS"
}

@test "arms auto-merge once for dev-lead's authorised re-enqueue after a queue timeout" {
  export QUEUE_EVENTS=$(jq -cn --arg h "$SHA" '[{__typename: "RemovedFromMergeQueueEvent", createdAt: "2026-12-27T10:00:00Z", reason: "CI_TIMEOUT", beforeCommit: {oid: "9999999999999999999999999999999999999999"}, actor: null}]')
  export QUEUE_COMMENTS=$(jq -cn --arg b "<!-- dev-lead-mq-ejection removal=2026-12-27T10:00:00Z sha=$SHA class=timeout action=reenqueue -->" \
    '[{author: {login: "don-petry"}, authorAssociation: "OWNER", createdAt: "2026-12-27T10:01:00Z", lastEditedAt: null, isMinimized: false, body: $b}]')
  run bash "$SCRIPT" false
  echo "$output" >&2
  [ "$(grep -c "^pr merge https://github.com/combsmith/example/pull/7 --auto --squash --match-head-commit $SHA" "$CALLS")" -eq 1 ]
}

@test "does not arm auto-merge into a non-default base, on an unreadable PR, or on a queued PR" {
  PR_BASE=release run bash "$SCRIPT" false
  echo "$output" >&2
  [[ "$output" == *"base is not the default branch"* ]]
  run ! grep -q "^pr merge" "$CALLS"
  PR_READ_FAIL=1 run bash "$SCRIPT" false
  echo "$output" >&2
  [[ "$output" == *"base is not the default branch (or unreadable)"* ]]
  run ! grep -q "^pr merge" "$CALLS"
  MQ_ENTRY='{"id":"MQE_7"}' run bash "$SCRIPT" false
  echo "$output" >&2
  [[ "$output" == *"merge queue"* ]]
  run ! grep -q "^pr merge" "$CALLS"
}

@test "#3158: does not approve or arm auto-merge on a PR labelled needs-human-review" {
  export HELD=true
  run bash "$SCRIPT" false
  echo "$output" >&2
  [ "$status" -eq 0 ]
  [ ! -e "$POST_INPUT" ]
  [[ "$output" == *"needs-human-review"* ]]
  run ! grep -q "^pr merge" "$CALLS"
}

@test "#3158: does not approve when the labels cannot be read" {
  export LABELS_FAIL=1
  run bash "$SCRIPT" false
  echo "$output" >&2
  [ "$status" -eq 0 ]
  [ ! -e "$POST_INPUT" ]
}
