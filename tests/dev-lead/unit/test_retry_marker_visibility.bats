#!/usr/bin/env bats
# dev-lead's state comments must not render blank, and spent ones must not pile
# up on the PR (#2200).
#
# The retry sweep and the fix-reviews pass record state as PR comments that used
# to be nothing but an HTML comment, which GitHub shows as an empty box. These
# tests pin:
#   • every body dev-lead-retry.sh posts, and the fix-reviews start marker, has
#     text a maintainer can see;
#   • every reader treats the new body as it treated the bare marker;
#   • the sweep minimizes a marker once the window it guards has passed, and
#     only our own, whole-body markers.

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
RETRY_SCRIPT="$SCRIPT_DIR/scripts/dev-lead-retry.sh"
FIX_REVIEWS_SCRIPT="$SCRIPT_DIR/scripts/dev-lead-fix-reviews.sh"

REPO_SLUG='combsmith/.github-private'
AUTOMATION='don-petry,donpetry-bot'
NOW='2026-10-02T01:00:00Z'
NOW_EPOCH=1790902800
VERSION='2026-10-01T23:05:43Z'

setup() {
  export MOCK_BIN="$BATS_TEST_TMPDIR/bin" BODIES="$BATS_TEST_TMPDIR/bodies"
  export GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  mkdir -p "$MOCK_BIN" "$BODIES"
  : > "$GH_LOG"
  export PATH="$MOCK_BIN:$PATH" NOW_ISO="$NOW" DRY_RUN=false
  export DEV_LEAD_USER=don-petry PR_REVIEW_USER=donpetry-bot
  export TRUSTED_BOTS='cubic-dev-ai[bot],coderabbitai[bot]'
  export BOT_COMMENT_RETRY_CLAIM_SETTLE_SEC=0 BOT_COMMENT_RETRY_RUN_LOOKUP_WAIT_SEC=0
  export COMMENTS='[]' THREADS='[]'
  export PR_JSON='{"state":"open","head":{"sha":"abc","ref":"x","repo":{"full_name":"combsmith/.github-private"}},"user":{"login":"don-petry"},"labels":[]}'
  # Saves the body of every comment it is asked to write as one file in $BODIES.
  cat > "$MOCK_BIN/gh" <<'GHEOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
prev=""
for a in "$@"; do
  case "$a" in body=*) printf '%s' "${a#body=}" > "$(mktemp "$BODIES/b.XXXXXX")" ;; esac
  if [ "$prev" = "--body" ]; then printf '%s' "$a" > "$(mktemp "$BODIES/b.XXXXXX")"; fi
  prev="$a"
done
page() { jq -nc --arg k "$1" --argjson n "$2" '{data:{repository:{pullRequest:{($k):{pageInfo:{hasNextPage:false,endCursor:null},nodes:$n}}}}}'; }
case "$*" in
  *"/dispatches"*) cat > /dev/null ;;
  *minimizeComment*) [ -z "${MINIMIZE_FAILS:-}" ] || exit 1; echo '{}' ;;
  *"api graphql"*reviewThreads*) page reviewThreads "$THREADS" ;;
  *"api graphql"*) [ -z "${COMMENTS_FAIL:-}" ] || exit 1; page comments "$COMMENTS" ;;
  *"--method POST"*"/comments"*"author_association"*) echo "888 don-petry OWNER" ;;
  *"--method POST"*"/comments"*) echo 888 ;;
  *"comments?per_page"*"{id, created_at}"*) echo '{"id":888,"created_at":"2026-10-02T01:00:00Z"}' ;;
  *"comments?per_page"*"dev-lead-bot-comment-retry id="*) echo 888 ;;
  *"/actions/runs "*) echo '{"total_count":1,"workflow_runs":[{"id":9001,"event":"repository_dispatch","display_title":"dev-lead-reviews-retry","path":".github/workflows/dev-lead.yml","created_at":"2026-10-02T01:00:02Z"}]}' ;;
  *"/pulls/"*) printf '%s' "$PR_JSON" ;;
  *) echo '[]' ;;
esac
GHEOF
  chmod +x "$MOCK_BIN/gh"
}

_sweep() {
  # shellcheck source=/dev/null
  source "$RETRY_SCRIPT"
  # The hold and budget gate makes its own API reads; it is covered elsewhere.
  pr_resume_suppressed() { return 1; }
}

# _comment <id> <body> [createdAt] [login] [association] [isMinimized] [typename]
_comment() {
  jq -nc --arg id "$1" --arg b "$2" --arg c "${3:-2026-10-01T10:00:00Z}" --arg l "${4:-don-petry}" \
    --arg a "${5:-OWNER}" --argjson m "${6:-false}" --arg t "${7:-User}" '
    {id:$id, author:{login:$l,__typename:$t}, authorAssociation:$a, body:$b, createdAt:$c,
     lastEditedAt:null, isMinimized:$m, minimizedReason:(if $m then "outdated" else null end)}'
}
_list() { jq -sc '.' <<< "$*"; }
_bot() { _comment IC_cr 'Potential issue: unquoted variable.' "$VERSION" coderabbitai NONE false Bot; }

# _visible <body> — what is left once GitHub drops the HTML comments.
_visible() { printf '%s' "$1" | jq -Rrs 'gsub("<!--.*?-->"; ""; "m") | gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "")'; }

# _assert_bodies_visible <count> — exactly <count> bodies were written, none blank.
_assert_bodies_visible() {
  local f n=0
  for f in "$BODIES"/b.*; do
    [ -e "$f" ] || continue
    n=$((n + 1))
    if [ -z "$(_visible "$(cat "$f")")" ]; then echo "blank body: $(cat "$f")"; return 1; fi
  done
  [ "$n" -eq "$1" ] || { echo "expected $1 bodies, saw $n"; return 1; }
}

# ── no body renders blank ────────────────────────────────────────────────────

@test "#2200: the dispatch guard has visible text" {
  _sweep
  post_dispatch_guard "$REPO_SLUG" 7 abc
  _assert_bodies_visible 1
}

@test "#2200: the bot-comment retry marker has visible text, and keeps it when the run id is recorded" {
  _sweep
  COMMENTS="$(_list "$(_bot)")"
  run scan_pr_for_undispositioned_bot_comments "$REPO_SLUG" 7
  [ "${lines[-1]}" = 1 ]
  grep -q -- '--method PATCH' "$GH_LOG"
  _assert_bodies_visible 2
  grep -lq 'run=9001 -->' "$BODIES"/b.*
}

@test "#2200: the bot-thread retry marker has visible text" {
  _sweep
  THREADS='[{"id":"PRRT_a","isResolved":false,"isOutdated":false,"path":"a.sh","line":1,"comments":{"totalCount":1,"nodes":[{"author":{"login":"cubic-dev-ai","__typename":"Bot"},"body":"x","createdAt":"2026-10-01T12:00:00Z"}]}}]'
  run scan_pr_for_unreplied_bot_threads "$REPO_SLUG" 7
  [ "${lines[-1]}" = 1 ]
  _assert_bodies_visible 1
}

@test "#2200: the thread exhaustion notice has visible text" {
  _sweep
  run post_bot_thread_exhausted_notice "$REPO_SLUG" 7 \
    '{"threads":[{"id":"PRRT_a","path":"a.sh","line":1,"login":"cubic-dev-ai"}],"exhausted_unnoticed":["PRRT_a"]}'
  [ "$status" -eq 0 ]
  _assert_bodies_visible 1
}

@test "#2200: the QA advisory retry marker and escalated disposition have visible text" {
  _sweep
  local adv='<!-- persona:qa-lead -->
**What I'"'"'d shore up**
- add a test
**Escalate?** '
  COMMENTS="$(_list "$(_comment IC_adv "${adv}no" 2026-10-01T12:00:00Z)")"
  run scan_pr_for_qa_advisories "$REPO_SLUG" 7
  [ "${lines[-1]}" = 1 ]
  _assert_bodies_visible 1
  COMMENTS="$(_list "$(_comment IC_adv "${adv}yes" 2026-10-01T12:00:00Z)")"
  run scan_pr_for_qa_advisories "$REPO_SLUG" 7
  _assert_bodies_visible 2
}

@test "#2200: the stale-disposition hold notice has visible text" {
  _sweep
  fetch_pr_comment_nodes() { echo '[{}]'; }
  stale_disposition_needs_dispatch() { return 3; }
  run scan_pr_for_rate_limits "$REPO_SLUG" 7
  [ "$status" -eq 0 ]
  _assert_bodies_visible 1
}

@test "#2200: every place dev-lead-retry.sh writes a comment body is covered above" {
  # guard, hold notice, bot-comment marker and its run= edit, thread marker,
  # exhaustion notice, escalated disposition, advisory marker. A new one needs a
  # visible-text test here before this number goes up.
  [ "$(grep -cE -- '-f body=' "$RETRY_SCRIPT")" -eq 8 ]
  ! grep -nE 'gh (pr|issue) comment|--body' "$RETRY_SCRIPT" || false
}

@test "#2200: the fix-reviews pass start marker has visible text" {
  run bash -c "
    export REPO=o/r PR_NUMBER=54 HEAD_SHA=ddd444 STALE_LATEST_EDIT=$VERSION PASS_STARTED_AT=$NOW
    eval \"\$(sed -n '/^post_stale_pass_start()/,/^}/p' '$FIX_REVIEWS_SCRIPT')\"
    post_stale_pass_start"
  [ "$status" -eq 0 ]
  _assert_bodies_visible 1
}

# ── every reader still reads the marker ──────────────────────────────────────

# _bodies — one body of each kind, as posted now.
_bodies() {
  dispatch_guard_body abc "$NOW"; printf '\0'
  bcr_retry_body IC_cr "$VERSION" 2 "$NOW" 9001; printf '\0'
  btr_retry_body PRRT_a,PRRT_b 1 "$NOW"; printf '\0'
  qa_advisory_retry_body IC_adv 1 "$NOW"; printf '\0'
}

@test "#2200: each body starts with its unchanged marker and mentions nobody" {
  _sweep
  [[ "$(dispatch_guard_body abc "$NOW")" == "<!-- dev-lead-dispatch-guard sha=abc at=$NOW -->"$'\n'* ]]
  [[ "$(bcr_retry_body IC_cr "$VERSION" 2 "$NOW" 9001)" == "$(bcr_retry_marker IC_cr "$VERSION" 2 "$NOW" 9001)"$'\n'*"attempt 2"* ]]
  [[ "$(btr_retry_body PRRT_a 1 "$NOW")" == "$(btr_retry_marker PRRT_a 1 "$NOW")"$'\n'*"attempt 1"* ]]
  [[ "$(qa_advisory_retry_body IC_adv 1 "$NOW")" == "$(qa_advisory_retry_marker IC_adv 1 "$NOW")"$'\n'*"attempt 1"* ]]
  # An @mention in a comment can start a pass or notify someone.
  ! _bodies | grep -qa '@' || false
}

@test "#2200: the retry decisions read the new bodies as pending retries" {
  _sweep
  local out threads='[{"id":"PRRT_a","isResolved":false,"isOutdated":false,"comments":{"totalCount":1,"nodes":[{"author":{"login":"cubic-dev-ai","__typename":"Bot"},"body":"x","createdAt":"2026-10-01T12:00:00Z"}]}}]'
  local at=2026-10-02T00:30:00Z bcr btr
  bcr="$(_comment IC_m "$(bcr_retry_body IC_cr "$VERSION" 1 "$at")" "$at")"
  btr="$(_comment IC_t "$(btr_retry_body PRRT_a 1 "$at")" "$at")"
  # Each kind holds its own target and the other's (one lane per PR).
  for m in "$bcr" "$btr"; do
    out="$(bcr_retry_decisions "$(_list "$(_bot)" "$m")" "$TRUSTED_BOTS" '{}' "$NOW_EPOCH" "$AUTOMATION")"
    [ "$(jq -r '.[0].reason' <<< "$out")" = retry-pending ]
    out="$(btr_retry_decisions "$threads" "$(_list "$m")" "$TRUSTED_BOTS" "$NOW_EPOCH" "$AUTOMATION")"
    [ "$(jq -r '.threads[0].reason' <<< "$out")" = retry-pending ]
  done
  has_dispatch_guard "$(jq -nc --arg b "$(dispatch_guard_body abc "$NOW")" '[$b]')" abc
}

@test "#2200: a minimized retry marker still counts as an attempt" {
  _sweep
  local out n nodes=("$(_bot)")
  for n in 1 2; do
    nodes+=("$(_comment "IC_m$n" "$(bcr_retry_body IC_cr "$VERSION" "$n" "2026-10-01T1$n:00:00Z")" \
      "2026-10-01T1$n:00:00Z" don-petry OWNER true)")
  done
  out="$(bcr_retry_decisions "$(_list "${nodes[@]}")" "$TRUSTED_BOTS" '{}' "$NOW_EPOCH" "$AUTOMATION")"
  [ "$(jq -r '.[0].reason' <<< "$out")" = retry-attempts-exhausted ]
}

@test "#2200: the maintainer-comment gate and the automation budget still treat each body as automation" {
  _sweep
  local body json n=0
  while IFS= read -r -d '' body; do
    n=$((n + 1))
    json="$(jq -nc --arg b "$body" '{comments:[{author:{login:"don-petry"},authorAssociation:"OWNER",body:$b,createdAt:"2026-10-02T01:00:00Z",isMinimized:false,minimizedReason:""}]}')"
    run check_maintainer_comments "$json"
    [ "$status" -eq 0 ] || { echo "$body"; echo "$output"; return 1; }
    [[ "$body" =~ $PR_BUDGET_AGENT_MARKER_RE ]]
  done < <(_bodies)
  [ "$n" -eq 4 ]
}

# ── spent markers are minimized ──────────────────────────────────────────────

@test "#2200: a marker is spent once the window it guards has passed, bare or with text" {
  _sweep
  local recent=2026-10-02T00:45:00Z old=2026-10-01T20:00:00Z out
  out="$(rmc_spent_marker_ids "$(_list \
    "$(_comment G_old "$(dispatch_guard_body abc "$recent")" "$recent")" \
    "$(_comment G_new "$(dispatch_guard_body abc "$NOW")" "$NOW")" \
    "$(_comment C_old "$(bcr_retry_marker IC_cr "$VERSION" 1 "$old")" "$old")" \
    "$(_comment C_new "$(bcr_retry_body IC_cr "$VERSION" 2 "$recent")" "$recent")" \
    "$(_comment T_old "$(btr_retry_body PRRT_a 1 "$old")" "$old")" \
    "$(_comment T_new "$(btr_retry_body PRRT_a 2 "$recent")" "$recent")" \
    "$(_comment Q_old "$(qa_advisory_retry_body IC_adv 1 "$old")" "$old")" \
    "$(_comment S_old "<!-- dev-lead-fix-reviews-start pr=7 intent=fix-reviews edit=$old -->" "$old")" \
    "$(_comment S_new "<!-- dev-lead-fix-reviews-start pr=7 intent=fix-reviews edit=$old -->" "$recent")" \
    )" "$NOW_EPOCH" "$AUTOMATION" | sort | paste -sd, -)"
  [ "$out" = 'C_old,G_old,Q_old,S_old,T_old' ]
}

@test "#2200: only our own, un-minimized, whole-body markers are ever selected" {
  _sweep
  local g; g="$(dispatch_guard_body abc 2026-10-01T10:00:00Z)"
  run rmc_spent_marker_ids "$(_list \
    "$(_comment M "$g" '' mallory MEMBER)" \
    "$(_comment N "$g" '' don-petry NONE)" \
    "$(_comment Z "$g" '' don-petry OWNER true)" \
    "$(_comment H "$g"$'\nPlease look at this before merging.')" \
    "$(_comment P "Quoting: $g")" \
    "$(_comment E "$(btr_exhausted_marker PRRT_a)")" \
    "$(_comment R '<!-- dev-lead-fix-reviews pr=7 sha=abc intent=fix-reviews status=applied -->')" \
    )" "$NOW_EPOCH" "$AUTOMATION"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "#2200: unreadable input selects nothing and fails" {
  _sweep
  run rmc_spent_marker_ids 'not json' "$NOW_EPOCH" "$AUTOMATION"
  [ "$status" -ne 0 ]
  run rmc_spent_marker_ids '[]' "$NOW_EPOCH" ''
  [ "$status" -ne 0 ]
}

@test "#2200: the sweep minimizes spent markers OUTDATED and never deletes them" {
  _sweep
  COMMENTS="$(_list "$(_comment G_1 "$(dispatch_guard_body abc x)")" "$(_comment G_2 "$(dispatch_guard_body abc x)" "$NOW")")"
  run minimize_spent_retry_markers "$REPO_SLUG" 7
  [ "$status" -eq 0 ]
  [ "$(grep -c 'minimizeComment' "$GH_LOG")" -eq 1 ]
  grep 'minimizeComment' "$GH_LOG" | grep 'classifier:OUTDATED' | grep -q 'id=G_1'
  ! grep -q -- '-X DELETE' "$GH_LOG" || false
}

@test "#2200: one scan minimizes at most RETRY_MARKER_MINIMIZE_MAX markers, oldest first" {
  _sweep
  COMMENTS="$(_list "$(_comment G_3 "$(dispatch_guard_body a x)" 2026-10-01T03:00:00Z)" \
    "$(_comment G_1 "$(dispatch_guard_body a x)" 2026-10-01T01:00:00Z)" \
    "$(_comment G_2 "$(dispatch_guard_body a x)" 2026-10-01T02:00:00Z)")"
  RETRY_MARKER_MINIMIZE_MAX=2 run minimize_spent_retry_markers "$REPO_SLUG" 7
  [ "$(grep -o 'id=G_[0-9]' "$GH_LOG" | paste -sd, -)" = 'id=G_1,id=G_2' ]
}

@test "#2200: dry run, an unreadable PR and a refused minimize never fail the scan" {
  _sweep
  COMMENTS="$(_list "$(_comment G_1 "$(dispatch_guard_body a x)")" "$(_comment G_2 "$(dispatch_guard_body a x)")")"
  DRY_RUN=true run minimize_spent_retry_markers "$REPO_SLUG" 7
  [ "$status" -eq 0 ]
  [[ "$output" == *"[dry-run]"* ]]
  ! grep -q minimizeComment "$GH_LOG" || false
  COMMENTS_FAIL=1 run minimize_spent_retry_markers "$REPO_SLUG" 7
  [ "$status" -eq 0 ]
  ! grep -q minimizeComment "$GH_LOG" || false
  # A refusal is most likely the token's, so the rest are not tried.
  MINIMIZE_FAILS=1 run minimize_spent_retry_markers "$REPO_SLUG" 7
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::"* ]]
  [ "$(grep -c minimizeComment "$GH_LOG")" -eq 1 ]
}

@test "#2200: scan_repo cleans up every open PR, held or not, after its retries" {
  _sweep
  scan_pr_for_rate_limits() { echo "RETRY $2" >&2; echo "$(( $2 == 7 ))"; }
  scan_pr_for_undispositioned_bot_comments() { echo 0; }
  scan_pr_for_unreplied_bot_threads() { echo 0; }
  scan_pr_for_qa_advisories() { echo 0; }
  minimize_spent_retry_markers() { echo "CLEAN $2" >&2; return 1; }
  scan_repo_issues() { :; }
  gh() { echo '[{"number":7,"head_sha":"a"},{"number":8,"head_sha":"b"}]'; }
  run scan_repo "$REPO_SLUG"
  [ "$status" -eq 0 ]
  [[ "$output" == *"RETRY 7"*"CLEAN 7"*"RETRY 8"*"CLEAN 8"*"dispatched 1 PR retries"* ]]
}
