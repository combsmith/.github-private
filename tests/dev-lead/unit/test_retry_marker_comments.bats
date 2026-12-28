#!/usr/bin/env bats
# #2200: dev-lead's dedup marker comments show one visible line, every reader still
# recognises them, and the retry sweep minimizes them once they are spent.

bats_require_minimum_version 1.5.0

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
RETRY_SCRIPT="$SCRIPT_DIR/scripts/dev-lead-retry.sh"
FIX_REVIEWS_SCRIPT="$SCRIPT_DIR/scripts/dev-lead-fix-reviews.sh"
H1="1111111111111111111111111111111111111111"
AUTO="don-petry,donpetry-bot"

setup() {
  export NOW_ISO="2026-10-02T12:00:00Z" DRY_RUN=false
  export DEV_LEAD_USER="don-petry" PR_REVIEW_USER="donpetry-bot" TRUSTED_BOTS="coderabbitai[bot]"
  export BOT_COMMENT_RETRY_CLAIM_SETTLE_SEC=0 QA_ADVISORY_POST_RETRY_SLEEP=0
  BODIES="$BATS_TEST_TMPDIR/bodies"
  GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  mkdir -p "$BODIES"
  : > "$GH_LOG"
  COMMENTS='[]' THREADS='[]' RUNS='{"total_count":0,"workflow_runs":[]}' MINIMIZE_FAILS=""
  # shellcheck source=/dev/null
  source "$RETRY_SCRIPT"
  # The automation-budget gate needs its own API reads; it is covered elsewhere.
  pr_resume_suppressed() { return 1; }
  NOW_EPOCH=$(get_now_epoch)
}

# A gh stand-in: records every call, and the full body of every comment posted or
# edited, one file each.
gh() {
  local args="$*" a
  printf '%s\n' "$args" >> "$GH_LOG"
  if [[ "$args" == *"--method POST"*"/comments"* || "$args" == *"--method PATCH"*"/issues/comments/"* ]]; then
    for a in "$@"; do
      if [[ "$a" == body=* ]]; then
        printf '%s' "${a#body=}" > "$(mktemp "$BODIES/XXXXXX")"
      fi
    done
  fi
  case "$args" in
    *"/dispatches"*) cat > /dev/null ;;
    *minimizeComment*) [ -z "$MINIMIZE_FAILS" ] ;;
    *"api graphql"*reviewThreads*)
      jq -cn --argjson n "$THREADS" '{data:{repository:{pullRequest:{reviewThreads:{pageInfo:{hasNextPage:false,endCursor:null},nodes:$n}}}}}' ;;
    *"api graphql"*)
      jq -cn --argjson n "$COMMENTS" '{data:{repository:{pullRequest:{comments:{pageInfo:{hasNextPage:false,endCursor:null},nodes:$n}}}}}' ;;
    *"--method POST"*"/comments"*author_association*) echo "777 don-petry OWNER" ;;
    *"--method POST"*"/comments"*user.login*) echo "777 don-petry" ;;
    *"--method POST"*"/comments"*) echo "777" ;;
    # The claim's re-listing: this scan's own marker is the only one.
    *"comments?per_page"*"dev-lead-bot-comment-retry id="*"{id, created_at}"*)
      echo '{"id":777,"created_at":"2026-10-02T12:00:00Z"}' ;;
    *"comments?per_page"*"{id, created_at}"*) ;;
    *"comments?per_page"*"dev-lead-bot-comment-retry id="*) echo "777" ;;
    *"/actions/runs"*) printf '%s' "$RUNS" ;;
    *"/pulls/"*)
      jq -cn --arg h "$H1" '{state:"open",head:{sha:$h,repo:{full_name:"o/r"}},user:{login:"don-petry"},labels:[]}' ;;
    *) echo "[]" ;;
  esac
}

# _c <id> <body> [createdAt] [login] [association] [isMinimized]
_c() {
  jq -cn --arg id "$1" --arg b "$2" --arg t "${3-2026-10-02T00:00:00Z}" --arg l "${4:-don-petry}" \
    --arg a "${5:-OWNER}" --argjson m "${6:-false}" \
    '{id:$id, author:{login:$l, __typename:(if $l == "coderabbitai" then "Bot" else "User" end)}, authorAssociation:$a,
      body:$b, createdAt:$t, lastEditedAt:null, isMinimized:$m, minimizedReason:null}'
}
_arr() { jq -sc . <<< "$*"; }

# _visible <body>: what is left once HTML comments are taken out.
_visible() { python3 -c 'import re,sys; print(re.sub(r"<!--.*?-->", "", sys.argv[1], flags=re.S).strip())' "$1"; }

# _assert_bodies_visible <count>: exactly <count> bodies were written, each with
# visible text that mentions nobody (a mention could start a pass).
_assert_bodies_visible() {
  local n=0 f text
  for f in "$BODIES"/*; do
    [ -f "$f" ] || continue
    n=$((n + 1))
    text=$(_visible "$(cat "$f")")
    [ -n "$text" ] || { echo "renders blank: $(cat "$f")"; return 1; }
    if grep -qE '(^|[^`])@[a-z]' <<< "$text"; then echo "mentions someone: $text"; return 1; fi
  done
  [ "$n" -eq "$1" ] || { echo "expected $1 bodies, got $n"; cat "$GH_LOG"; return 1; }
}

# Marker comments, as the scripts write them.
_guard() {
  local BODIES
  BODIES=$(mktemp -d "$BATS_TEST_TMPDIR/guard.XXXXXX")
  post_dispatch_guard o/r 7 "$H1"
  cat "$BODIES"/*
}
_start_marker() {
  bash -c '
    gh() { while [ "$#" -gt 0 ]; do [ "$1" = --body ] && printf "%s" "$2" >&3; shift; done; }
    REPO=o/r PR_NUMBER=7 HEAD_SHA=abc STALE_LATEST_EDIT=2026-10-02T11:00:00Z PASS_STARTED_AT=2026-10-02T12:00:00Z
    eval "$(sed -n "/^post_stale_pass_start()/,/^}/p" "$1")"
    post_stale_pass_start' _ "$FIX_REVIEWS_SCRIPT" 3>&1
}
_thread_body() { retry_marker_comment_body "$(btr_retry_marker "$@")" "automatic retry."; }

THREAD='[{"id":"PRRT_a","isResolved":false,"isOutdated":false,"path":"a.sh","line":1,"comments":{"totalCount":1,"nodes":[{"author":{"login":"coderabbitai","__typename":"Bot"},"body":"x","createdAt":"2026-10-02T00:00:00Z"}]}}]'
ADVISORY="<!-- persona:qa-lead -->
**What I'd shore up**
- add a test

**Escalate?** "

# ── every posted body is visible ─────────────────────────────────────────────

@test "every comment dev-lead-retry.sh posts comes from a function covered below" {
  # A new call that posts a comment must be added here, with a test of its body.
  run awk '/^[a-z_]+\(\) \{/{fn=$1}
    /--method POST "repos\/.*\/comments"/ || /^[^#]*gh (pr|issue) comment/ {print fn}' "$RETRY_SCRIPT"
  [ "$output" = "post_dispatch_guard()
scan_pr_for_rate_limits()
scan_pr_for_undispositioned_bot_comments()
post_bot_thread_exhausted_notice()
scan_pr_for_unreplied_bot_threads()
scan_pr_for_qa_advisories()
scan_pr_for_qa_advisories()
_mqe_post_marker()" ]
}

@test "visible: the dispatch guard" {
  post_dispatch_guard o/r 7 "$H1"
  _assert_bodies_visible 1
}

@test "visible: the stale-disposition hold notice" {
  fetch_pr_comment_nodes() { echo '[]'; }
  stale_disposition_needs_dispatch() { return 3; }
  scan_pr_for_rate_limits o/r 7
  _assert_bodies_visible 1
}

@test "visible: the bot-comment retry marker, and its edit that records the run" {
  COMMENTS=$(_arr "$(_c IC_cr 'Walkthrough: a finding' 2026-10-02T00:00:00Z coderabbitai NONE)")
  RUNS=$(jq -cn --arg t "$BCR_RETRY_EVENT_TYPE" --arg p "$BCR_RETRY_WORKFLOW_PATH" \
    '{total_count:1, workflow_runs:[{id:9001, event:"repository_dispatch", display_title:$t, path:$p, created_at:"2026-10-02T12:00:01Z"}]}')
  run scan_pr_for_undispositioned_bot_comments o/r 7
  [ "${lines[-1]}" = "1" ]
  _assert_bodies_visible 2
  grep -q 'run=9001 -->' "$BODIES"/*
}

@test "visible: the bot-thread retry marker" {
  THREADS="$THREAD"
  run scan_pr_for_unreplied_bot_threads o/r 7
  [ "${lines[-1]}" = "1" ]
  _assert_bodies_visible 1
}

@test "visible: the bot-thread exhaustion notices" {
  # These name an at-mention on purpose, so only visibility is checked.
  local f
  post_bot_thread_exhausted_notice o/r 7 \
    '{"exhausted_unnoticed":["PRRT_a"],"threads":[{"id":"PRRT_a","path":"a.sh","line":1,"login":"coderabbitai"}]}'
  post_bot_thread_exhausted_notice o/r 7 \
    '{"exhausted_unnoticed":["IC_a"],"threads":[{"id":"IC_a","path":"pr-review fix request","line":null,"login":"donpetry-bot"}]}'
  [ "$(find "$BODIES" -type f | wc -l)" -eq 2 ]
  for f in "$BODIES"/*; do
    [ -n "$(_visible "$(cat "$f")")" ] || return 1
  done
}

@test "visible: the QA advisory retry marker and the escalated disposition" {
  COMMENTS=$(_arr "$(_c IC_adv "${ADVISORY}no")")
  run scan_pr_for_qa_advisories o/r 7
  [ "${lines[-1]}" = "1" ]
  _assert_bodies_visible 1
  COMMENTS=$(_arr "$(_c IC_adv "${ADVISORY}yes")")
  run scan_pr_for_qa_advisories o/r 7
  _assert_bodies_visible 2
}

@test "visible: the merge-queue ejection markers" {
  # Two marker comments, each with its dispatch guard.
  _mqe_act o/r 7 "$(mqe_marker 2026-10-02T10:00:00Z "$H1" failed fix-ci)" fix-ci "$H1" '[]'
  _mqe_act o/r 7 "$(mqe_marker 2026-10-02T10:00:00Z "$H1" conflict rebase)" rebase "$H1"
  _assert_bodies_visible 4
}

@test "visible: the merge-queue escalation notice" {
  apply_hold_label() { :; }
  disable_auto_merge_for_hold() { :; }
  _mqe_escalate o/r 7 "$H1" 2026-10-02T10:00:00Z unknown unknown-reason "Detail."
  _assert_bodies_visible 1
}

@test "visible: the fix-reviews start marker" {
  body=$(_start_marker)
  [[ "$body" == "<!-- dev-lead-fix-reviews-start pr=7 "* ]]
  [ -n "$(_visible "$body")" ]
}

# ── every reader still recognises the new bodies ─────────────────────────────

@test "readers: the maintainer gate and the automation budget treat each body as automation" {
  local body
  for body in "$(_guard)" "$(bot_comment_retry_body IC_cr 2026-10-02T00:00:00Z 1 "$NOW_ISO" 9001)" \
      "$(_thread_body PRRT_a 1 "$NOW_ISO")" "$(_start_marker)" \
      "$(retry_marker_comment_body "$(qa_advisory_retry_marker IC_adv 1 "$NOW_ISO")" "x.")" \
      "$(retry_marker_comment_body "$(mqe_marker 2026-10-02T10:00:00Z "$H1" failed fix-ci)" "x.")"; do
    [ -n "$(_visible "$body")" ]
    pr_budget_body_is_agent_marked "$body" || { echo "budget: $body"; return 1; }
    # The visible line alone would block, so the marker is what clears it.
    run maintainer_gate_open_comment_ids "$(_arr "$(_c IC_plain "$(_visible "$body")")")" donpetry-bot
    [[ "$output" == *IC_plain* ]] || { echo "control: $output"; return 1; }
    run maintainer_gate_open_comment_ids "$(_arr "$(_c IC_m "$body")")" donpetry-bot
    [ "$status" -eq 0 ]
    [[ "$output" != *IC_m* ]] || { echo "gate: $body"; return 1; }
  done
}

@test "readers: a recent dispatch guard still holds, for its own sha and window only" {
  local bodies
  bodies=$(jq -cn --arg b "$(_guard)" '[$b]')
  has_dispatch_guard "$bodies" "$H1"
  run ! has_dispatch_guard "$bodies" 2222222222222222222222222222222222222222
  NOW_ISO=2026-10-02T12:10:00Z
  run ! has_dispatch_guard "$bodies" "$H1"
}

@test "readers: a minimized retry marker still counts as an attempt" {
  local bot marker1 marker2
  bot=$(_c IC_cr 'Walkthrough: a finding' 2026-10-02T00:00:00Z coderabbitai NONE)
  marker1=$(_c M1 "$(bot_comment_retry_body IC_cr 2026-10-02T00:00:00Z 1 2026-10-02T01:00:00Z)" 2026-10-02T01:00:00Z don-petry OWNER true)
  marker2=$(_c M2 "$(bot_comment_retry_body IC_cr 2026-10-02T00:00:00Z 2 2026-10-02T04:00:00Z)" 2026-10-02T04:00:00Z don-petry OWNER true)
  run bcr_retry_decisions "$(_arr "$bot" "$marker1" "$marker2")" "$TRUSTED_BOTS" '{}' "$NOW_EPOCH" "$AUTO"
  [ "$(jq -r '.[0].reason' <<< "$output")" = "retry-attempts-exhausted" ]

  marker1=$(_c M1 "$(_thread_body PRRT_a 1 2026-10-02T01:00:00Z)" 2026-10-02T01:00:00Z don-petry OWNER true)
  marker2=$(_c M2 "$(_thread_body PRRT_a 2 2026-10-02T04:00:00Z)" 2026-10-02T04:00:00Z don-petry OWNER true)
  run btr_retry_decisions "$THREAD" "$(_arr "$marker1" "$marker2")" "$TRUSTED_BOTS" "$NOW_EPOCH" "$AUTO"
  [ "$(jq -r '.threads[0].reason' <<< "$output")" = "retry-attempts-exhausted" ]

  marker1=$(_c M1 "$(retry_marker_comment_body "$(qa_advisory_retry_marker IC_adv 1 x)" "x.")" 2026-10-02T01:00:00Z don-petry OWNER true)
  marker2=$(_c M2 "$(retry_marker_comment_body "$(qa_advisory_retry_marker IC_adv 2 x)" "x.")" 2026-10-02T04:00:00Z don-petry OWNER true)
  run qa_advisory_decisions "$(_arr "$(_c IC_adv "${ADVISORY}no")" "$marker1" "$marker2")" "$NOW_EPOCH" "$AUTO"
  [ "$(jq -r '.[0].reason' <<< "$output")" = "retry-attempts-exhausted" ]
}

@test "readers: the sweep still counts a visible, minimized start marker as a pass" {
  maintainer_gate_stale_dispositions() { echo '[{"lastEditedAt":"2026-10-02T11:00:00Z"}]'; }
  local nodes
  nodes=$(_arr "$(_c S1 "$(_start_marker)" 2026-10-02T12:00:01Z don-petry OWNER true)")
  STALE_DISPOSITION_MAX_PASSES=1
  run stale_disposition_needs_dispatch "$nodes" 7
  [ "$status" -eq 3 ]
}

@test "readers: the merge-queue marker with its visible line is still trusted and still routes a fix-ci retry" {
  local body pr_json
  body=$(retry_marker_comment_body "$(mqe_marker 2026-10-02T10:00:00Z "$H1" failed fix-ci)" "x.")
  _mqe_fixci_marker_at_head "$(jq -cn --arg b "$body" '[$b]')" "$H1"
  pr_json=$(jq -cn --arg b "$body" '{comments:[{login:"don-petry",at:"x",edited:false,minimized:false,body:$b}]}')
  run jq -r "$(_mqe_jq_defs)"' trusted_markers("don-petry") | length' <<< "$pr_json"
  [ "$output" = "1" ]
}

# ── spent markers ────────────────────────────────────────────────────────────

@test "spent: every kind is selected at its window's end, blank or visible, oldest first" {
  # The guard's window is 600 s, the others' 9000 s.
  run retry_marker_spent_ids "$(_arr \
    "$(_c G "$(_guard)" 2026-10-02T11:50:00Z)" \
    "$(_c C "$(bot_comment_retry_body IC_cr 2026-10-02T00:00:00Z 1 x 9001)" 2026-10-02T09:30:00Z donpetry-bot MEMBER)" \
    "$(_c T "$(_thread_body PRRT_a,PRRT_b 1 x)" 2026-10-02T09:29:00Z)" \
    "$(_c Q "$(qa_advisory_retry_marker IC_adv 1 x)" 2026-10-02T09:28:00Z)" \
    "$(_c S "$(_start_marker)" 2026-10-02T09:27:00Z)" \
    "$(_c B '<!-- dev-lead-dispatch-guard sha=abc at=2026-10-02T00:00:00Z -->' 2026-10-02T09:26:00Z)")" "$NOW_EPOCH" "$AUTO"
  [ "$status" -eq 0 ]
  [ "$(tr '\n' ' ' <<< "$output")" = "B S Q T C G " ]
}

@test "spent: a marker inside its window is not selected" {
  run retry_marker_spent_ids "$(_arr \
    "$(_c G "$(_guard)" 2026-10-02T11:50:01Z)" \
    "$(_c C "$(bot_comment_retry_body IC_cr 2026-10-02T00:00:00Z 1 x)" 2026-10-02T09:30:01Z)" \
    "$(_c T "$(_thread_body PRRT_a 1 x)" 2026-10-02T09:30:01Z)" \
    "$(_c Q "$(qa_advisory_retry_marker IC_adv 1 x)" 2026-10-02T09:30:01Z)" \
    "$(_c S "$(_start_marker)" 2026-10-02T09:30:01Z)")" "$NOW_EPOCH" "$AUTO"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "spent: only our own, unminimized, marker-only comments of a listed kind are selected" {
  local g
  g=$(_guard)
  run retry_marker_spent_ids "$(_arr \
    "$(_c X1 "$g" 2026-10-01T00:00:00Z mallory MEMBER)" \
    "$(_c X2 "$g" 2026-10-01T00:00:00Z don-petry NONE)" \
    "$(_c X3 "$g" 2026-10-01T00:00:00Z don-petry OWNER true)" \
    "$(_c X4 "$g"$'\n\nPlease look at this.' 2026-10-01T00:00:00Z)" \
    "$(_c X5 "See $g" 2026-10-01T00:00:00Z)" \
    "$(_c X6 "$g" "")" \
    "$(_c X7 "$(retry_marker_comment_body "$(mqe_marker 2026-10-02T10:00:00Z "$H1" failed fix-ci)" "x.")" 2026-10-01T00:00:00Z)" \
    "$(_c X8 "$(btr_exhausted_marker PRRT_a)" 2026-10-01T00:00:00Z)" \
    "$(_c X9 '<!-- dev-lead-fix-reviews pr=7 sha=abc intent=fix-reviews status=applied -->' 2026-10-01T00:00:00Z)" \
    "$(_c OK "$g" 2026-10-01T00:00:00Z)")" "$NOW_EPOCH" "$AUTO"
  [ "$status" -eq 0 ]
  [ "$output" = "OK" ]
}

@test "spent: unreadable input selects nothing and fails" {
  run ! retry_marker_spent_ids 'not json' "$NOW_EPOCH" "$AUTO"
  run ! retry_marker_spent_ids '{}' "$NOW_EPOCH" "$AUTO"
  run ! retry_marker_spent_ids '[]' "" "$AUTO"
  run ! retry_marker_spent_ids '[]' "$NOW_EPOCH" ""
}

_spent_three() {
  local g
  g=$(_guard)
  COMMENTS=$(_arr "$(_c G1 "$g")" "$(_c G2 "$g")" "$(_c G3 "$g")" "$(_c LIVE "$g" "$NOW_ISO")")
  : > "$GH_LOG"
}

@test "sweep: minimizes spent markers OUTDATED and leaves a live one" {
  _spent_three
  run minimize_spent_retry_markers o/r 7
  [ "$status" -eq 0 ]
  [ "$(grep -c 'minimizeComment.*classifier:OUTDATED' "$GH_LOG")" -eq 3 ]
  run ! grep -q 'id=LIVE' "$GH_LOG"
}

@test "sweep: the number minimized per PR is capped, and a dry run minimizes nothing" {
  _spent_three
  RETRY_MARKER_MINIMIZE_MAX=2
  run minimize_spent_retry_markers o/r 7
  [ "$(grep -c minimizeComment "$GH_LOG")" -eq 2 ]
  : > "$GH_LOG"
  DRY_RUN=true
  run minimize_spent_retry_markers o/r 7
  [[ "$output" == *"would minimize spent marker comment G1"* ]]
  run ! grep -q minimizeComment "$GH_LOG"
}

@test "sweep: a failed minimize warns and never fails the scan" {
  _spent_three
  MINIMIZE_FAILS=1
  run minimize_spent_retry_markers o/r 7
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::spent markers: could not minimize 3"* ]]
}

# _stub_main — main over two repos with two open PRs each; scans and cleanups are logged.
_stub_main() {
  list_repos_for_org() { echo '["o/r","o/s"]'; }
  DISPATCH_DELAY_SEC=0 DELEGATION_ORGS=""
  dcg_init() { DCG_SWEEP_REF=""; }
  budget_hold_init() { :; }
  scan_repo() { echo "SCAN $1"; }
  minimize_spent_retry_markers() { echo "CLEAN $1 $2"; }
  gh_api_list() { echo '[7,8]'; }
}

@test "sweep: main cleans up every open PR, after every repo's retries" {
  _stub_main
  run main
  [ "$status" -eq 0 ]
  [ "$(grep -oE '^(SCAN|CLEAN) .*' <<< "$output" | tr '\n' ';')" = \
    "SCAN o/r;SCAN o/s;CLEAN o/r 7;CLEAN o/r 8;CLEAN o/s 7;CLEAN o/s 8;" ]
}

@test "sweep: past the deadline main still scans every repo and leaves the cleanup" {
  _stub_main
  RETRY_MARKER_CLEANUP_DEADLINE_SEC=0
  run main
  [ "$status" -eq 0 ]
  [ "$(grep -oE '^(SCAN|CLEAN) .*' <<< "$output" | tr '\n' ';')" = "SCAN o/r;SCAN o/s;" ]
  [[ "$output" == *"leaving any remaining marker cleanup to the next one"* ]]
}

@test "sweep: the deadline is checked before each PR" {
  minimize_spent_retry_markers() { echo "CLEAN $1 $2"; SECONDS=1500; }
  gh_api_list() { echo '[7,8]'; }
  SECONDS=0
  run minimize_repo_spent_markers o/r
  [ "$status" -eq 0 ]
  [ "$output" = "CLEAN o/r 7" ]
}

@test "sweep: comments that cannot be read hide nothing and do not fail the scan" {
  bcr_fetch_pr_comments() { return 1; }
  : > "$GH_LOG"
  run minimize_spent_retry_markers o/r 7
  [ "$status" -eq 0 ]
  [[ "$output" == *"hiding none"* ]]
  run ! grep -q minimizeComment "$GH_LOG"
}

@test "sweep: an unreadable PR list cleans up nothing and does not fail the sweep" {
  run bash -c 'set -euo pipefail; source "$1"; gh() { echo "{}"; return 1; }; minimize_repo_spent_markers o/r; echo after' _ "$RETRY_SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"after"* ]]
}
