#!/usr/bin/env bats
# Unit tests for scripts/sweep-stuck-reviews.sh (issue #573).
#
# The sweep closes the event-driven re-trigger gap: PRs that the cascade
# legitimately skipped as ci-pending/ci-failing, but whose CI later settled
# green, never get a fresh review because no event re-fires. The sweep
# enumerates open PRs, selects the ones that are REVIEW_REQUIRED + CI passing +
# not already reviewed at head, and re-dispatches pr-review-trigger.yml for each.
#
# gh is fully mocked: `gh pr view <url>` returns a per-PR fixture and
# `gh workflow run ...` is logged so we can assert on the dispatched command.
#
# Run with: bats tests/test_sweep_stuck_reviews.bats

SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/scripts/sweep-stuck-reviews.sh"

setup() {
  MOCK_BIN="$(mktemp -d)"
  FIXTURE_DIR="$(mktemp -d)"
  GH_LOG="$(mktemp)"
  PRS_FILE="$(mktemp)"
  export MOCK_BIN FIXTURE_DIR GH_LOG
  export PATH="$MOCK_BIN:$PATH"
  export SWEEP_PRS_FILE="$PRS_FILE"
  export AGENT_REPO="combsmith/.github-private"
  # On a CI runner these hold the runner's own ref and summary file. Tests that
  # need them set them explicitly.
  unset GITHUB_REF GITHUB_STEP_SUMMARY
  # The comment-gate pre-check (#2530) is exercised by its own tests below. These
  # fixtures' marker comments carry no author (live ones come from donpetry-bot,
  # outside the gate's scope), so the shared suite runs with it off.
  export SKIP_GATE_HELD=false
  # Delayed retries are armed only for pr-review consumers (#2533). The fixtures'
  # combsmith/demo stands in for one; combsmith/outsider is not one.
  export CONSUMER_MANIFEST="$FIXTURE_DIR/consumer-manifest.json"
  cat > "$CONSUMER_MANIFEST" <<'EOF'
{"consumers": [
  {"repo": "combsmith/.github-private", "refs": [".github-private/.github/workflows/pr-review.yml"]},
  {"repo": "combsmith/demo", "refs": [".github-private/.github/workflows/pr-review.yml"]},
  {"repo": "combsmith/outsider", "refs": [".github-private/.github/workflows/dev-lead-reusable.yml"]}
]}
EOF

  cat > "$MOCK_BIN/gh" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  pr)
    # gh pr view <url> --json ...
    if [ "$2" = "view" ]; then
      url="$3"
      num="${url##*/}"
      f="$FIXTURE_DIR/pr_${num}.json"
      if [ -f "$f" ]; then cat "$f"; exit 0; fi
      echo "no fixture for $url" >&2
      exit 1
    fi
    ;;
  workflow)
    printf '%s\n' "$*" >> "$GH_LOG"
    exit 0
    ;;
  run)
    # gh run list --json status,displayTitle → runs.json when a test writes one.
    [ -f "$FIXTURE_DIR/runs.json" ] && cat "$FIXTURE_DIR/runs.json"
    exit 0
    ;;
  api)
    # Head-commit lookup (#2533, and the advisory gate's head age): answer from
    # head_<num>.json ({oid, date}); a failure when the PR has none. Honours --jq.
    case "$*" in
      *graphql*committer*)
        url=""; jqf=""; prev=""
        for a in "$@"; do
          case "$a" in url=*) url="${a#url=}" ;; esac
          [ "$prev" = "--jq" ] && jqf="$a"
          prev="$a"
        done
        f="$FIXTURE_DIR/head_${url##*/}.json"
        [ -f "$f" ] || exit 1
        out=$(jq -c '{data:{resource:{commits:{nodes:[{commit:{oid:.oid, committer:{date:.date}}}]}}}}' "$f")
        if [ -n "$jqf" ]; then jq -r "$jqf" <<< "$out"; else printf '%s\n' "$out"; fi
        exit 0
        ;;
    esac
    case "$2" in
      repos/*/actions/workflows/*)
        # gh api repos/<owner>/<repo>/actions/workflows/<file> --jq '.state // ""'
        # → that file's state from wf_<owner>__<repo>.json; a 404 when not listed.
        r="${2#repos/}"; file="${r##*/}"; r="${r%%/actions/*}"
        f="$FIXTURE_DIR/wf_${r%%/*}__${r#*/}.json"
        [ -f "$f" ] || exit 1
        state=$(jq -r --arg p ".github/workflows/$file" 'first(.workflows[] | select(.path == $p) | .state) // empty' "$f")
        [ -n "$state" ] || exit 1
        echo "$state"; exit 0
        ;;
      repos/*/contents/.github/workflows/*)
        # gh api repos/<owner>/<repo>/contents/.github/workflows/<file> → wfc_<owner>__<repo>__<file>
        r="${2#repos/}"; file="${r##*/}"; r="${r%%/contents/*}"
        f="$FIXTURE_DIR/wfc_${r%%/*}__${r#*/}__${file}"
        if [ -f "$f" ]; then cat "$f"; exit 0; fi
        exit 1
        ;;
      rate_limit) echo "4990 4980"; exit 0 ;;
      graphql)
        # The comment-gate edit-time/author-type lookup: answer from the PR fixture,
        # typing a "[bot]" login as Bot and anything else as User.
        [ -z "${GH_GRAPHQL_FAIL:-}" ] || exit 1
        url=""
        for a in "$@"; do case "$a" in url=*) url="${a#url=}" ;; esac; done
        f="$FIXTURE_DIR/pr_${url##*/}.json"
        nodes='[]'
        [ -f "$f" ] && nodes=$(jq -c '[(.comments // [])[] | select(.id != null)
          | {id, lastEditedAt: (.lastEditedAt // null),
             author: {__typename: (if ((.author.login // "") | endswith("[bot]")) then "Bot" else "User" end)}}]' "$f")
        jq -cn --argjson n "$nodes" '{data:{resource:{comments:{pageInfo:{hasNextPage:false,endCursor:null},nodes:$n}}}}'
        exit 0
        ;;
    esac
    ;;
esac
exit 0
EOF
  chmod +x "$MOCK_BIN/gh"
}

teardown() {
  rm -rf "${MOCK_BIN:-}" "${FIXTURE_DIR:-}"
  rm -f "${GH_LOG:-}" "${PRS_FILE:-}"
}

# write_pr <num> <reviewDecision> <rollup-json> [head] [reviews-json] [comments-json] [labels-json]
# labels-json is a JSON array of label-name strings (default: none).
write_pr() {
  local num="$1" decision="$2" rollup="$3" head="${4-deadbeef}" reviews="${5:-[]}" comments="${6:-[]}" labels="${7:-[]}"
  jq -n --arg d "$decision" --argjson r "$rollup" --arg h "$head" \
        --argjson rv "$reviews" --argjson cm "$comments" --argjson lb "$labels" \
    '{headRefOid:$h, reviewDecision:$d, statusCheckRollup:$r, reviews:$rv, comments:$cm, labels:($lb | map({name:.}))}' \
    > "$FIXTURE_DIR/pr_${num}.json"
}

# Common rollups
ROLLUP_PASS='[{"name":"CI","status":"COMPLETED","conclusion":"SUCCESS"}]'
ROLLUP_PENDING='[{"name":"CI","status":"IN_PROGRESS","conclusion":null}]'
ROLLUP_FAIL='[{"name":"CI","status":"COMPLETED","conclusion":"FAILURE"}]'
# Own pr-review check still pending alongside a green external check.
ROLLUP_OWN_PENDING='[{"name":"review","status":"IN_PROGRESS","conclusion":null},{"name":"CI","status":"COMPLETED","conclusion":"SUCCESS"}]'

url_for() { echo "https://github.com/combsmith/demo/pull/$1"; }

@test "stuck-green PR (REVIEW_REQUIRED + passing + no marker) is dispatched" {
  write_pr 569 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  url_for 569 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF "workflow run pr-review-trigger.yml" "$GH_LOG"
  grep -qF -- "--repo combsmith/.github-private" "$GH_LOG"
  grep -qF -- "-f pr_url=$(url_for 569)" "$GH_LOG"
}

@test "PR with CI still pending is NOT dispatched" {
  write_pr 570 "REVIEW_REQUIRED" "$ROLLUP_PENDING"
  url_for 570 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "PR with CI failing is NOT dispatched" {
  write_pr 571 "REVIEW_REQUIRED" "$ROLLUP_FAIL"
  url_for 571 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "PR that is not REVIEW_REQUIRED is NOT dispatched" {
  write_pr 572 "APPROVED" "$ROLLUP_PASS"
  url_for 572 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "PR already reviewed at head (marker present) is NOT dispatched" {
  local comments='[{"body":"<!-- pr-review-agent v1 sha=deadbeef --> <!-- decision=fix-requested risk=low -->"}]'
  write_pr 573 "REVIEW_REQUIRED" "$ROLLUP_PASS" "deadbeef" "[]" "$comments"
  url_for 573 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "marker for a DIFFERENT (stale) head does not block re-dispatch" {
  local comments='[{"body":"<!-- pr-review-agent v1 sha=0ldsha00 -->"}]'
  write_pr 574 "REVIEW_REQUIRED" "$ROLLUP_PASS" "deadbeef" "[]" "$comments"
  url_for 574 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 574)" "$GH_LOG"
}

@test "own pr-review pending check is filtered — green external still dispatches" {
  write_pr 575 "REVIEW_REQUIRED" "$ROLLUP_OWN_PENDING"
  url_for 575 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 575)" "$GH_LOG"
}

@test "DRY_RUN=true selects but does not dispatch" {
  write_pr 576 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  url_for 576 > "$SWEEP_PRS_FILE"
  export DRY_RUN=true

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"$(url_for 576)"* ]]
}

@test "MAX_DISPATCH caps the number of dispatches" {
  write_pr 580 "REVIEW_REQUIRED" "$ROLLUP_PASS" "sha580"
  write_pr 581 "REVIEW_REQUIRED" "$ROLLUP_PASS" "sha581"
  { url_for 580; url_for 581; } > "$SWEEP_PRS_FILE"
  export MAX_DISPATCH=1

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'workflow run' "$GH_LOG")" -eq 1 ]
}

@test "mixed batch: only the stuck-green PR is dispatched" {
  write_pr 590 "REVIEW_REQUIRED" "$ROLLUP_PASS"   "sha590"   # stuck-green
  write_pr 591 "REVIEW_REQUIRED" "$ROLLUP_PENDING" "sha591"  # pending
  write_pr 592 "APPROVED"        "$ROLLUP_PASS"    "sha592"  # already approved
  { url_for 590; url_for 591; url_for 592; } > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'workflow run' "$GH_LOG")" -eq 1 ]
  grep -qF -- "-f pr_url=$(url_for 590)" "$GH_LOG"
}

@test "a PR that cannot be fetched is skipped without aborting the sweep" {
  # 595 has no fixture (gh pr view fails); 596 is stuck-green and must still run.
  write_pr 596 "REVIEW_REQUIRED" "$ROLLUP_PASS" "sha596"
  { url_for 595; url_for 596; } > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 596)" "$GH_LOG"
}

@test "empty candidate list is a clean no-op" {
  : > "$SWEEP_PRS_FILE"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

# ───────────────────────────────────────────────────────────────────────────
# Escalated-PR skip (issue #946)
#
# A PR that hit the per-PR automation budget (#928) carries the
# needs-human-review label (and the cascade has paused). The sweep must NOT
# re-review it — re-dispatching would re-ignite the runaway the breaker stops
# (the #860 "amplifier" failure mode). Re-engagement is human-gated: a human
# removing the label re-enables the sweep, even though the immutable
# `<!-- pr-automation-budget exhausted -->` marker comment remains.
# ───────────────────────────────────────────────────────────────────────────

@test "escalated PR (needs-human-review label) is NOT re-reviewed even when stuck-green (#946)" {
  write_pr 946 "REVIEW_REQUIRED" "$ROLLUP_PASS" "sha946" "[]" "[]" '["needs-human-review"]'
  url_for 946 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"needs-human-review"* ]]
}

@test "removing needs-human-review re-enables the sweep despite a lingering budget marker (#946 AC3)" {
  # No label (human removed it) but the exhaustion marker comment still exists.
  # Gating on the label — not the marker — means this stuck-green PR re-dispatches.
  local comments='[{"body":"<!-- pr-automation-budget exhausted -->\n\nbudget note"}]'
  write_pr 947 "REVIEW_REQUIRED" "$ROLLUP_PASS" "sha947" "[]" "$comments" '[]'
  url_for 947 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 947)" "$GH_LOG"
}

@test "passes GITHUB_REF when it is a branch (feature-branch testing)" {
  write_pr 600 "REVIEW_REQUIRED" "$ROLLUP_PASS" "sha600"
  url_for 600 > "$SWEEP_PRS_FILE"
  export GITHUB_REF="refs/heads/feature-x"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "--ref refs/heads/feature-x" "$GH_LOG"
}

@test "ignores GITHUB_REF when it is a pull-request ref" {
  write_pr 601 "REVIEW_REQUIRED" "$ROLLUP_PASS" "sha601"
  url_for 601 > "$SWEEP_PRS_FILE"
  export GITHUB_REF="refs/pull/12/merge"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  ! grep -qF -- "--ref" "$GH_LOG"
}

# ───────────────────────────────────────────────────────────────────────────
# Rate-limited withhold retry (issue #711)
#
# A pr-review run that withholds approval because advisory bots were
# rate-limited leaves a distinct marker:
#   <!-- pr-review-agent rate-limited v1 sha=<HEAD> status=rate-limited reset=<ISO> -->
# Once the embedded reset has passed (and the PR has NOT since been reviewed at
# head), the sweep re-dispatches it — even when the CI rollup is not "passing"
# (unrelated cancelled/failed sibling checks must not suppress the retry).
# ───────────────────────────────────────────────────────────────────────────

# rl_comment <head> <reset-iso>: a rate-limited withhold marker comment, written by
# pr-review's own account (the sweep ignores one from anybody else).
rl_comment() {
  printf '[{"author":{"login":"donpetry-bot"},"body":"<!-- pr-review-agent rate-limited v1 sha=%s status=rate-limited reset=%s -->\\n\\nAdvisory bots were rate-limited."}]' "$1" "$2"
}
PAST_RESET='2000-01-01T00:00:00Z'
FUTURE_RESET='2999-01-01T00:00:00Z'

@test "rate-limited marker with elapsed reset is re-dispatched (CI passing)" {
  write_pr 711 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl711" "[]" "$(rl_comment rl711 "$PAST_RESET")"
  url_for 711 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 711)" "$GH_LOG"
  # Retry uses the normal trigger path — never force_review (the advisory gate
  # must stay armed so we never approve while bots are still rate-limited).
  ! grep -qF -- "force_review" "$GH_LOG"
}

@test "rate-limited retry fires even when a sibling check is FAILING (issue #711 AC3)" {
  write_pr 712 "REVIEW_REQUIRED" "$ROLLUP_FAIL" "rl712" "[]" "$(rl_comment rl712 "$PAST_RESET")"
  url_for 712 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 712)" "$GH_LOG"
}

@test "rate-limited retry fires even when a sibling check is CANCELLED" {
  local rollup_cancelled='[{"name":"CI","status":"COMPLETED","conclusion":"SUCCESS"},{"name":"dev-lead / dispatch","status":"COMPLETED","conclusion":"CANCELLED"}]'
  write_pr 713 "REVIEW_REQUIRED" "$rollup_cancelled" "rl713" "[]" "$(rl_comment rl713 "$PAST_RESET")"
  url_for 713 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 713)" "$GH_LOG"
}

@test "rate-limited marker whose reset is still in the future is NOT re-dispatched" {
  write_pr 714 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl714" "[]" "$(rl_comment rl714 "$FUTURE_RESET")"
  url_for 714 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "rate-limited marker is ignored once the PR has been reviewed at head" {
  # An idempotency marker at the same head means a real review already landed —
  # the rate-limited state is resolved, so the retry must NOT fire.
  local comments
  comments='[{"author":{"login":"donpetry-bot"},"body":"<!-- pr-review-agent rate-limited v1 sha=rl715 status=rate-limited reset=2000-01-01T00:00:00Z -->"},{"body":"<!-- pr-review-agent v1 sha=rl715 --> <!-- decision=fix-requested risk=low -->"}]'
  write_pr 715 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl715" "[]" "$comments"
  url_for 715 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "rate-limited marker for a DIFFERENT (stale) head does not trigger a retry" {
  # Marker is for an old head; current head has no marker and CI is failing, so
  # neither the rate-limited branch nor the normal stuck-green branch fires.
  write_pr 716 "REVIEW_REQUIRED" "$ROLLUP_FAIL" "rl716NEW" "[]" "$(rl_comment rl716OLD "$PAST_RESET")"
  url_for 716 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "rate-limited marker pasted by someone else does not trigger a retry" {
  local comments
  comments=$(rl_comment rl7150 "$PAST_RESET" | jq -c '.[0].author.login = "someone-else"')
  write_pr 7150 "REVIEW_REQUIRED" "$ROLLUP_FAIL" "rl7150" "[]" "$comments"
  url_for 7150 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "rate-limited retry honours DRY_RUN" {
  write_pr 717 "REVIEW_REQUIRED" "$ROLLUP_FAIL" "rl717" "[]" "$(rl_comment rl717 "$PAST_RESET")"
  url_for 717 > "$SWEEP_PRS_FILE"
  export DRY_RUN=true

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"$(url_for 717)"* ]]
}

# ---------------------------------------------------------------------------
# Deterministic delayed-retry arming (issue #1994).
#
# When the sweep DEFERS a PR on an un-elapsed rate-limit marker whose reset is
# within DELAYED_RETRY_HORIZON_SEC (default 3600s), it ARMS a delayed retry by
# dispatching pr-review-delayed-retry.yml with -f pr_url / -f head_sha /
# -f not_before=<reset>. A reset BEYOND the horizon falls back to the cron sweep
# (no arm). Arming is suppressed when ARM_DELAYED_RETRY=false — the path the
# delayed retry itself takes when it delegates back to the sweep, so it can never
# re-arm itself into a loop. All existing future-reset tests use FUTURE_RESET
# (year 2999), which is far beyond any horizon, so they never arm.
# ---------------------------------------------------------------------------

# A reset ~30 minutes out — inside the default 3600s arming horizon.
near_reset() {
  date -u -d '+30 minutes' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || date -u -v+30M +%Y-%m-%dT%H:%M:%SZ
}

@test "near-reset defer arms exactly one delayed retry (not an immediate review)" {
  local reset; reset="$(near_reset)"
  write_pr 1994 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl1994" "[]" "$(rl_comment rl1994 "$reset")"
  url_for 1994 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c -- 'workflow run pr-review-delayed-retry.yml' "$GH_LOG")" -eq 1 ]
  grep -qF -- "-f pr_url=$(url_for 1994)" "$GH_LOG"
  grep -qF -- "-f head_sha=rl1994" "$GH_LOG"
  grep -qF -- "-f not_before=$reset" "$GH_LOG"
  # Deferred, so the review itself is NOT re-dispatched now.
  ! grep -qF -- "workflow run pr-review-trigger.yml" "$GH_LOG"
}

@test "far-reset defer arms no delayed retry (falls back to the cron sweep)" {
  write_pr 19941 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl19941" "[]" "$(rl_comment rl19941 "$FUTURE_RESET")"
  url_for 19941 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"defer"* ]]
}

@test "configurable horizon: a reset beyond DELAYED_RETRY_HORIZON_SEC does not arm" {
  local reset; reset="$(near_reset)"   # ~30 min out
  write_pr 19942 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl19942" "[]" "$(rl_comment rl19942 "$reset")"
  url_for 19942 > "$SWEEP_PRS_FILE"
  export DELAYED_RETRY_HORIZON_SEC=60   # 1-min horizon; a 30-min reset is beyond it

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"defer"* ]]
}

@test "ARM_DELAYED_RETRY=false suppresses arming (the retry-delegation path)" {
  local reset; reset="$(near_reset)"
  write_pr 19943 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl19943" "[]" "$(rl_comment rl19943 "$reset")"
  url_for 19943 > "$SWEEP_PRS_FILE"
  export ARM_DELAYED_RETRY=false

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"defer"* ]]
}

@test "near-reset arming honours DRY_RUN (logs intent, dispatches nothing)" {
  local reset; reset="$(near_reset)"
  write_pr 19944 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl19944" "[]" "$(rl_comment rl19944 "$reset")"
  url_for 19944 > "$SWEEP_PRS_FILE"
  export DRY_RUN=true

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  # Assert on the dry-run arming INTENT, not the always-printed summary line: the
  # old `*"arm"*` match also hit "... delayed retries armed." so it passed even if
  # the dry-run branch were dropped entirely.
  [[ "$output" == *"dry-run: would arm delayed retry"* ]]
}

@test "MAX_DISPATCH is a shared budget across dispatches and delayed arms (not 2x)" {
  # One stuck-green PR (dispatch) + one near-reset PR (arm). With MAX_DISPATCH=1,
  # once the dispatch is spent the arm must be skipped — a single sweep may issue
  # at most MAX_DISPATCH requests TOTAL, never MAX_DISPATCH of each.
  local reset; reset="$(near_reset)"
  write_pr 19945 "REVIEW_REQUIRED" "$ROLLUP_PASS" "sg19945"                                  # stuck-green → dispatch
  write_pr 19946 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl19946" "[]" "$(rl_comment rl19946 "$reset")"  # near-reset → arm
  { url_for 19945; url_for 19946; } > "$SWEEP_PRS_FILE"
  export MAX_DISPATCH=1

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'workflow run' "$GH_LOG")" -eq 1 ]
  grep -qF -- "-f pr_url=$(url_for 19945)" "$GH_LOG"
  ! grep -qF -- "workflow run pr-review-delayed-retry.yml" "$GH_LOG"
}

@test "MAX_DISPATCH caps armed retries too (two near-reset PRs, only one arms)" {
  local reset; reset="$(near_reset)"
  write_pr 19947 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl19947" "[]" "$(rl_comment rl19947 "$reset")"
  write_pr 19948 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl19948" "[]" "$(rl_comment rl19948 "$reset")"
  { url_for 19947; url_for 19948; } > "$SWEEP_PRS_FILE"
  export MAX_DISPATCH=1

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c -- 'workflow run pr-review-delayed-retry.yml' "$GH_LOG")" -eq 1 ]
}

@test "a failed arm attempt still spends a MAX_DISPATCH slot (no retry storm on dispatch errors)" {
  local reset; reset="$(near_reset)"
  write_pr 19950 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl19950" "[]" "$(rl_comment rl19950 "$reset")"
  write_pr 19951 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl19951" "[]" "$(rl_comment rl19951 "$reset")"
  { url_for 19950; url_for 19951; } > "$SWEEP_PRS_FILE"
  export MAX_DISPATCH=1

  # Every `gh workflow run` fails: the first arm attempt must consume the only
  # slot so the second PR is not attempted at all.
  cat > "$MOCK_BIN/gh" <<'EOF2'
#!/usr/bin/env bash
case "$1" in
  pr)
    if [ "$2" = "view" ]; then
      url="$3"; num="${url##*/}"; f="$FIXTURE_DIR/pr_${num}.json"
      if [ -f "$f" ]; then cat "$f"; exit 0; fi
      echo "no fixture for $url" >&2; exit 1
    fi ;;
  run) printf '[]'; exit 0 ;;
  workflow) printf '%s\n' "$*" >> "$GH_LOG"; exit 1 ;;
esac
exit 0
EOF2
  chmod +x "$MOCK_BIN/gh"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c -- 'workflow run pr-review-delayed-retry.yml' "$GH_LOG")" -eq 1 ]
  [[ "$output" == *"failed to arm delayed retry"* ]]
}

@test "defer does not re-arm when a delayed retry is already in flight (#1994 dedup)" {
  local reset; reset="$(near_reset)"
  write_pr 19949 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl19949" "[]" "$(rl_comment rl19949 "$reset")"
  url_for 19949 > "$SWEEP_PRS_FILE"

  # gh run list reports an in-progress retry whose run-name (displayTitle) ends in
  # "<pr_url> @ <head_sha>" for this exact (PR, head) — so arm_delayed_retry must
  # dedup and dispatch nothing new.
  cat > "$MOCK_BIN/gh" <<EOF
#!/usr/bin/env bash
case "\$1" in
  pr)
    if [ "\$2" = "view" ]; then
      url="\$3"; num="\${url##*/}"; f="\$FIXTURE_DIR/pr_\${num}.json"
      if [ -f "\$f" ]; then cat "\$f"; exit 0; fi
      echo "no fixture for \$url" >&2; exit 1
    fi ;;
  run)
    # gh run list --json status,displayTitle ...
    printf '%s' '[{"status":"in_progress","displayTitle":"pr-review-delayed-retry $(url_for 19949) @ rl19949"}]'
    exit 0 ;;
  workflow)
    printf '%s\n' "\$*" >> "\$GH_LOG"; exit 0 ;;
esac
exit 0
EOF
  chmod +x "$MOCK_BIN/gh"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"arm skipped"* ]]
  [[ "$output" == *"already in flight"* ]]
}

# ---------------------------------------------------------------------------
# Event-driven fast path (#898): a `workflow_run: completed` kick scopes the
# sweep to the completing run's PR(s) via the event payload, so a PR that just
# went green is re-reviewed in seconds instead of waiting for the cron backstop.
# The same REVIEW_REQUIRED + CI-green + not-reviewed-at-head gate still decides.
# ---------------------------------------------------------------------------

# write_event <file> <repo_full_name> <pr-numbers-json-array>
write_event() {
  local file="$1" repo="$2" prs="$3"
  jq -n --arg repo "$repo" --argjson prs "$prs" \
    '{repository:{full_name:$repo}, workflow_run:{pull_requests: ($prs | map({number: .}))}}' \
    > "$file"
}

# In the event path the script derives the PR url as
# https://github.com/<repo>/pull/<N>; the gh mock keys the fixture off the
# trailing <N>, so pr_<N>.json must exist.
ghp_event_url() { echo "https://github.com/combsmith/.github-private/pull/$1"; }

@test "workflow_run kick: ci-pending→green PR (REVIEW_REQUIRED + green + no marker) is dispatched, scoped to the event" {
  unset SWEEP_PRS_FILE
  local ev="$FIXTURE_DIR/event.json"
  write_event "$ev" "combsmith/.github-private" '[898]'
  export GITHUB_EVENT_NAME=workflow_run
  export GITHUB_EVENT_PATH="$ev"
  write_pr 898 "REVIEW_REQUIRED" "$ROLLUP_PASS" "greensha"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF "workflow run pr-review-trigger.yml" "$GH_LOG"
  grep -qF -- "-f pr_url=$(ghp_event_url 898)" "$GH_LOG"
}

@test "workflow_run kick: empty pull_requests (fork PR / branch push) is a clean no-op" {
  unset SWEEP_PRS_FILE
  local ev="$FIXTURE_DIR/event.json"
  write_event "$ev" "combsmith/.github-private" '[]'
  export GITHUB_EVENT_NAME=workflow_run
  export GITHUB_EVENT_PATH="$ev"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "workflow_run kick: event PR with CI still pending is NOT dispatched (too-early fire backstopped by cron)" {
  unset SWEEP_PRS_FILE
  local ev="$FIXTURE_DIR/event.json"
  write_event "$ev" "combsmith/.github-private" '[899]'
  export GITHUB_EVENT_NAME=workflow_run
  export GITHUB_EVENT_PATH="$ev"
  write_pr 899 "REVIEW_REQUIRED" "$ROLLUP_PENDING" "pendsha"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "workflow_run kick: already-reviewed-at-head event PR is NOT re-dispatched" {
  unset SWEEP_PRS_FILE
  local ev="$FIXTURE_DIR/event.json"
  write_event "$ev" "combsmith/.github-private" '[900]'
  export GITHUB_EVENT_NAME=workflow_run
  export GITHUB_EVENT_PATH="$ev"
  local comments='[{"body":"<!-- pr-review-agent v1 sha=donesha --> <!-- decision=fix-requested risk=low -->"}]'
  write_pr 900 "REVIEW_REQUIRED" "$ROLLUP_PASS" "donesha" "[]" "$comments"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "workflow_run kick: multiple PRs on the run are each evaluated" {
  unset SWEEP_PRS_FILE
  local ev="$FIXTURE_DIR/event.json"
  write_event "$ev" "combsmith/.github-private" '[901,902]'
  export GITHUB_EVENT_NAME=workflow_run
  export GITHUB_EVENT_PATH="$ev"
  write_pr 901 "REVIEW_REQUIRED" "$ROLLUP_PASS" "g901"          # green → dispatch
  write_pr 902 "REVIEW_REQUIRED" "$ROLLUP_FAIL" "f902"          # failing → skip

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(ghp_event_url 901)" "$GH_LOG"
  ! grep -qF -- "-f pr_url=$(ghp_event_url 902)" "$GH_LOG"
}

# ───────────────────────────────────────────────────────────────────────────
# Scheduled-path narrowing (#1408): on the schedule (cron) event the sweep is
# the GUARANTEED backstop for genuinely un-eventable cases — GitHub-App /
# cross-repo checks like SonarCloud that emit no workflow_run (no workflowName in
# the rollup). A PR whose green state is fully determined by EVENTABLE GitHub
# Actions checks (each carrying a workflowName) belongs to the workflow_run fast
# path, so the cron must NOT re-dispatch it. The narrowing is scheduled-only:
# the fast path, workflow_dispatch, and explicit-file paths are unchanged.
# ───────────────────────────────────────────────────────────────────────────

# Eventable rollup: every passing check is a GitHub Actions check (workflowName).
ROLLUP_PASS_EVENTABLE='[{"name":"build","workflowName":"CI","status":"COMPLETED","conclusion":"SUCCESS"}]'
# Un-eventable rollup: a SonarCloud-style check with no workflowName (emits no
# workflow_run this repo can key on) — only the cron re-reviews it.
ROLLUP_PASS_UNEVENTABLE='[{"context":"SonarCloud","state":"SUCCESS"}]'
# Mixed: an eventable CI check plus the un-eventable SonarCloud residue.
ROLLUP_PASS_MIXED='[{"name":"build","workflowName":"CI","status":"COMPLETED","conclusion":"SUCCESS"},{"context":"SonarCloud","state":"SUCCESS"}]'

@test "scheduled path: stuck-green PR with ONLY eventable checks is NOT dispatched (fast path owns it)" {
  write_pr 1408 "REVIEW_REQUIRED" "$ROLLUP_PASS_EVENTABLE" "evt1408"
  url_for 1408 > "$SWEEP_PRS_FILE"
  export GITHUB_EVENT_NAME=schedule

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "scheduled path: stuck-green PR with an un-eventable (SonarCloud) check IS dispatched" {
  write_pr 1409 "REVIEW_REQUIRED" "$ROLLUP_PASS_UNEVENTABLE" "unev1409"
  url_for 1409 > "$SWEEP_PRS_FILE"
  export GITHUB_EVENT_NAME=schedule

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 1409)" "$GH_LOG"
}

@test "scheduled path: mixed eventable + un-eventable residue IS dispatched" {
  write_pr 1410 "REVIEW_REQUIRED" "$ROLLUP_PASS_MIXED" "mix1410"
  url_for 1410 > "$SWEEP_PRS_FILE"
  export GITHUB_EVENT_NAME=schedule

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 1410)" "$GH_LOG"
}

@test "scheduled path: mixed batch keeps only the un-eventable residue on the cron" {
  write_pr 1411 "REVIEW_REQUIRED" "$ROLLUP_PASS_EVENTABLE"   "evt1411"   # fast-path → skip on cron
  write_pr 1412 "REVIEW_REQUIRED" "$ROLLUP_PASS_UNEVENTABLE" "unev1412"  # un-eventable → dispatch
  { url_for 1411; url_for 1412; } > "$SWEEP_PRS_FILE"
  export GITHUB_EVENT_NAME=schedule

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'workflow run' "$GH_LOG")" -eq 1 ]
  grep -qF -- "-f pr_url=$(url_for 1412)" "$GH_LOG"
  run grep -qF -- "-f pr_url=$(url_for 1411)" "$GH_LOG"
  [ "$status" -eq 1 ]
}

@test "fast path is UNCHANGED: workflow_run kick dispatches an eventable-only PR" {
  # The narrowing must not touch the fast path — a PR that just went green on an
  # eventable CI workflow is exactly what the workflow_run path is for.
  unset SWEEP_PRS_FILE
  local ev="$FIXTURE_DIR/event.json"
  write_event "$ev" "combsmith/.github-private" '[1413]'
  export GITHUB_EVENT_NAME=workflow_run
  export GITHUB_EVENT_PATH="$ev"
  write_pr 1413 "REVIEW_REQUIRED" "$ROLLUP_PASS_EVENTABLE" "evt1413"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(ghp_event_url 1413)" "$GH_LOG"
}

@test "non-scheduled path is UNCHANGED: eventable-only PR still dispatches (no narrowing)" {
  # Default invocation (no GITHUB_EVENT_NAME) is not the scheduled backstop, so
  # the un-eventable narrowing must not apply.
  write_pr 1414 "REVIEW_REQUIRED" "$ROLLUP_PASS_EVENTABLE" "evt1414"
  url_for 1414 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 1414)" "$GH_LOG"
}

# ───────────────────────────────────────────────────────────────────────────
# Rate-limit retry + scheduled narrowing (#1408 + #711 interaction)
#
# When the scheduled sweep encounters a PR with an elapsed rate-limit marker it
# must still apply the un-eventable narrowing before dispatching: an eventable-only
# PR should be skipped (the workflow_run fast path covers it once the rate limit
# clears), while a PR with any un-eventable check must be re-dispatched.
# ───────────────────────────────────────────────────────────────────────────

@test "scheduled path: rate-limited marker (elapsed) with eventable-only rollup is NOT dispatched (#1408+#711)" {
  write_pr 1415 "REVIEW_REQUIRED" "$ROLLUP_PASS_EVENTABLE" "rl1415" "[]" "$(rl_comment rl1415 "$PAST_RESET")"
  url_for 1415 > "$SWEEP_PRS_FILE"
  export GITHUB_EVENT_NAME=schedule

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"un-eventable-only"* ]]
}

@test "scheduled path: rate-limited marker (elapsed) with un-eventable rollup IS dispatched" {
  write_pr 1416 "REVIEW_REQUIRED" "$ROLLUP_PASS_UNEVENTABLE" "rl1416" "[]" "$(rl_comment rl1416 "$PAST_RESET")"
  url_for 1416 > "$SWEEP_PRS_FILE"
  export GITHUB_EVENT_NAME=schedule

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 1416)" "$GH_LOG"
}

@test "non-scheduled path: rate-limited retry with eventable-only rollup still dispatches (narrowing is schedule-only)" {
  write_pr 1417 "REVIEW_REQUIRED" "$ROLLUP_PASS_EVENTABLE" "rl1417" "[]" "$(rl_comment rl1417 "$PAST_RESET")"
  url_for 1417 > "$SWEEP_PRS_FILE"
  # No GITHUB_EVENT_NAME → not the scheduled backstop → narrowing must not apply.

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 1417)" "$GH_LOG"
}

# ───────────────────────────────────────────────────────────────────────────
# Rate-limit-only hold recovery (issue #1550)
#
# A PR held ONLY for advisory-bot rate limiting — it carries needs-human-review
# AND a rate-limited withhold marker at head, but NO genuine-escalation marker
# (budget exhaustion / cycle cap) — must NOT be paused by the label: the sweep
# exempts it so the marker's "will re-review after <reset>" promise comes true
# (AC#1). A genuine escalation (budget exhaustion, churn-breaker cap) still
# pauses everything, even with a co-present rate-limit marker (AC#3). For every
# held PR it skips, the sweep logs WHICH hold it honored (AC#5).
# ───────────────────────────────────────────────────────────────────────────

# rl_and_escalation <head> <reset> <escalation-marker-body>
#   comments array carrying BOTH a rate-limited marker and an escalation marker.
rl_and_escalation() {
  printf '[{"author":{"login":"donpetry-bot"},"body":"<!-- pr-review-agent rate-limited v1 sha=%s status=rate-limited reset=%s -->"},{"body":"%s"}]' \
    "$1" "$2" "$3"
}

@test "rate-limit-only hold (needs-human-review + elapsed marker, no escalation) recovers (#1550 AC1)" {
  write_pr 1550 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl1550" "[]" \
    "$(rl_comment rl1550 "$PAST_RESET")" '["needs-human-review"]'
  url_for 1550 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  # Assert on $output BEFORE any `run`, which would overwrite it.
  [[ "$output" == *"rate-limit-only"* ]]
  grep -qF -- "-f pr_url=$(url_for 1550)" "$GH_LOG"
  # Strict exit 1 (pattern absent), not just non-zero — a missing/unreadable
  # GH_LOG returns 2 and would otherwise false-pass this negative assertion.
  run grep -qF -- "force_review" "$GH_LOG"
  [ "$status" -eq 1 ]
}

@test "budget-escalation hold (needs-human-review + budget marker + rate-limit marker) does NOT recover (#1550 AC3)" {
  write_pr 1551 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl1551" "[]" \
    "$(rl_and_escalation rl1551 "$PAST_RESET" "<!-- pr-automation-budget exhausted -->")" \
    '["needs-human-review"]'
  url_for 1551 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"budget-exhaustion"* ]]
}

@test "cycle-cap hold (needs-human-review + escalation marker + rate-limit marker) does NOT recover (#1550 AC3)" {
  write_pr 1552 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl1552" "[]" \
    "$(rl_and_escalation rl1552 "$PAST_RESET" "<!-- pr-review-agent escalation -->")" \
    '["needs-human-review"]'
  url_for 1552 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"cycle-cap"* ]]
}

@test "manual hold (needs-human-review, no rate-limit marker) skip log names the honored hold (#1550 AC5)" {
  write_pr 1553 "REVIEW_REQUIRED" "$ROLLUP_PASS" "sha1553" "[]" "[]" '["needs-human-review"]'
  url_for 1553 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"needs-human-review"* ]]
  [[ "$output" == *"manual"* ]]
}

@test "rate-limit-only hold whose reset is still in the FUTURE is exempt from the pause but deferred, not dispatched (#1550)" {
  write_pr 1554 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl1554" "[]" \
    "$(rl_comment rl1554 "$FUTURE_RESET")" '["needs-human-review"]'
  url_for 1554 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"defer"* ]]
}

# ───────────────────────────────────────────────────────────────────────────
# Orphaned idempotency marker (issue #1548)
#
# A review can stamp the reviewed-at-head marker `<!-- pr-review-agent v1
# sha=<HEAD> -->` and then CRASH (Claude 429 usage-limit, or a 429 between the
# escalation review and its follow-through) before posting any VERDICT — no
# approval, no fix-request, no escalation `decision=` token. The old sweep keyed
# only on the marker, so it skipped the PR as "already reviewed" forever. The
# sweep now distinguishes a genuine verdict (a marker whose body also carries a
# `decision=(approved|escalated|fix-requested)` token) from an orphaned marker,
# and re-dispatches the orphan WITH force_review — an unforced re-dispatch would
# hit review-one-pr.sh's idempotency no-op on that very marker. The rescue runs
# BEFORE the scheduled-narrowing gate so a strand is recovered even on the cron.
# ───────────────────────────────────────────────────────────────────────────

@test "orphaned marker at head (no verdict) IS re-dispatched WITH force_review (#1548)" {
  local comments='[{"body":"<!-- pr-review-agent v1 sha=orph1 -->"}]'
  write_pr 1548 "REVIEW_REQUIRED" "$ROLLUP_PASS" "orph1" "[]" "$comments"
  url_for 1548 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 1548)" "$GH_LOG"
  grep -qF -- "force_review=true" "$GH_LOG"
}

@test "orphaned marker in a crashed REVIEW (no decision token) IS re-dispatched WITH force (#1548)" {
  local reviews='[{"state":"COMMENTED","body":"<!-- pr-review-agent v1 sha=orph2 -->"}]'
  write_pr 1549 "REVIEW_REQUIRED" "$ROLLUP_PASS" "orph2" "$reviews"
  url_for 1549 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 1549)" "$GH_LOG"
  grep -qF -- "force_review=true" "$GH_LOG"
}

@test "genuine APPROVED verdict at head is NOT re-dispatched (#1548)" {
  # reviewDecision stays REVIEW_REQUIRED (the bot approval doesn't satisfy a
  # required human/CODEOWNER reviewer) yet the cascade posted its verdict — this
  # is exactly the strand scenario, and a verdict must suppress re-review.
  local reviews='[{"state":"APPROVED","body":"<!-- pr-review-agent v1 sha=appr1 decision=approved risk=LOW -->"}]'
  write_pr 1550 "REVIEW_REQUIRED" "$ROLLUP_PASS" "appr1" "$reviews"
  url_for 1550 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "escalated verdict at head is NOT re-dispatched (#1548)" {
  local reviews='[{"state":"COMMENTED","body":"<!-- pr-review-agent v1 sha=esc1 decision=escalated risk=HIGH -->"}]'
  write_pr 1553 "REVIEW_REQUIRED" "$ROLLUP_PASS" "esc1" "$reviews"
  url_for 1553 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "orphan marker with non-canonical decision= prose is still force-dispatched (verdict must be a canonical marker token) (#1548)" {
  # The head marker crashed before a verdict, but the same body quotes an
  # unrelated `decision=approved` string (e.g. a reviewer pasting a marker). The
  # decision token is NOT part of the canonical marker relationship, so it must
  # NOT count as a verdict — otherwise the orphan is skipped as reviewed forever.
  local comments='[{"body":"<!-- pr-review-agent v1 sha=orphq --> quoting an old note: decision=approved risk=LOW"}]'
  write_pr 1554 "REVIEW_REQUIRED" "$ROLLUP_PASS" "orphq" "[]" "$comments"
  url_for 1554 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 1554)" "$GH_LOG"
  grep -qF -- "force_review=true" "$GH_LOG"
}

@test "scheduled path: orphaned marker with eventable-only rollup IS still force-dispatched (strand rescue bypasses narrowing) (#1548)" {
  local comments='[{"body":"<!-- pr-review-agent v1 sha=orph3 -->"}]'
  write_pr 1551 "REVIEW_REQUIRED" "$ROLLUP_PASS_EVENTABLE" "orph3" "[]" "$comments"
  url_for 1551 > "$SWEEP_PRS_FILE"
  export GITHUB_EVENT_NAME=schedule

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 1551)" "$GH_LOG"
  grep -qF -- "force_review=true" "$GH_LOG"
}

@test "normal stuck-green dispatch does NOT force_review (idempotency/advisory gate stays armed) (#1548)" {
  write_pr 1552 "REVIEW_REQUIRED" "$ROLLUP_PASS" "sg1552"
  url_for 1552 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 1552)" "$GH_LOG"
  # Assert the exact "no match" status (1), not merely non-zero: a grep error
  # (status 2) would satisfy `! grep` and pass falsely.
  run grep -qF -- "force_review" "$GH_LOG"
  [ "$status" -eq 1 ]
}

# ───────────────────────────────────────────────────────────────────────────
# Marker ≠ standing approval (issue #1665)
#
# The stop condition must be true ONLY when an approving review actually STANDS
# at head — a non-dismissed state==APPROVED review carrying the approval marker.
# A `decision=approved` MARKER STRING is not, by itself, proof of a standing
# approval: it can survive in a DISMISSED review or be posted as a plain issue
# COMMENT. Either way GitHub still wants a review (reviewDecision stays
# REVIEW_REQUIRED), the PR is green + auto-merge-armed, and no event re-fires —
# so the sweep MUST re-dispatch instead of stranding it. Terminal escalated /
# fix-requested verdicts are unaffected (they still suppress). Fail open: an
# indeterminate review state must never masquerade as a standing approval.
# ───────────────────────────────────────────────────────────────────────────

@test "dismissed approval marker at head does NOT stop the sweep — PR is re-dispatched (#1665 AC2)" {
  local reviews='[{"state":"DISMISSED","body":"<!-- pr-review-agent v1 sha=h1665a decision=approved risk=LOW -->"}]'
  write_pr 16651 "REVIEW_REQUIRED" "$ROLLUP_PASS" "h1665a" "$reviews"
  url_for 16651 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 16651)" "$GH_LOG"
}

@test "approval marker in an ISSUE COMMENT does NOT stop the sweep — PR is re-dispatched (#1665 AC3)" {
  local comments='[{"body":"<!-- pr-review-agent v1 sha=h1665b decision=approved risk=LOW -->"}]'
  write_pr 16652 "REVIEW_REQUIRED" "$ROLLUP_PASS" "h1665b" "[]" "$comments"
  url_for 16652 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 16652)" "$GH_LOG"
}

@test "indeterminate review state carrying the approval marker fails open — PR is re-dispatched (#1665 AC5)" {
  # A review with a MISSING state must never be treated as a standing approval.
  local reviews='[{"body":"<!-- pr-review-agent v1 sha=h1665c decision=approved risk=LOW -->"}]'
  write_pr 16653 "REVIEW_REQUIRED" "$ROLLUP_PASS" "h1665c" "$reviews"
  url_for 16653 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 16653)" "$GH_LOG"
}

@test "a STANDING approved review at head is NOT re-dispatched (idempotency preserved, #1665 AC6)" {
  local reviews='[{"state":"APPROVED","body":"<!-- pr-review-agent v1 sha=h1665d decision=approved risk=LOW -->"}]'
  write_pr 16654 "REVIEW_REQUIRED" "$ROLLUP_PASS" "h1665d" "$reviews"
  url_for 16654 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "a terminal escalated verdict at head still stops the sweep (#1665 — no regression to #1548)" {
  local reviews='[{"state":"COMMENTED","body":"<!-- pr-review-agent v1 sha=h1665e decision=escalated risk=HIGH -->"}]'
  write_pr 16655 "REVIEW_REQUIRED" "$ROLLUP_PASS" "h1665e" "$reviews"
  url_for 16655 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "rate-limited branch: a DISMISSED approval does not resolve the retry — it still fires (#1665 AC4)" {
  # Both call sites must key on a STANDING approval, not the marker. Here the
  # rate-limited retry must not be suppressed by a dismissed approval marker.
  local reviews='[{"state":"DISMISSED","body":"<!-- pr-review-agent v1 sha=h1665f decision=approved risk=LOW -->"}]'
  write_pr 16656 "REVIEW_REQUIRED" "$ROLLUP_PASS" "h1665f" "$reviews" "$(rl_comment h1665f "$PAST_RESET")"
  url_for 16656 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 16656)" "$GH_LOG"
}

@test "rate-limited branch: a STANDING approval at head DOES resolve the retry — it does not fire (#1665 AC4)" {
  local reviews='[{"state":"APPROVED","body":"<!-- pr-review-agent v1 sha=h1665g decision=approved risk=LOW -->"}]'
  write_pr 16657 "REVIEW_REQUIRED" "$ROLLUP_PASS" "h1665g" "$reviews" "$(rl_comment h1665g "$PAST_RESET")"
  url_for 16657 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

# ── Fleet routing, round-robin and the comment-gate pre-check (#2530) ─────────

# load_sweep_fn <name> — source one top-level helper from the sweep script without
# running the script itself.
load_sweep_fn() {
  local f
  f="$(mktemp)"
  sed -n "/^$1() {/,/^}/p" "$SCRIPT" > "$f"
  # shellcheck disable=SC1090
  source "$f"
  rm -f "$f"
}

# A caller that takes the sweep's dispatch: workflow_dispatch with pr_url, calling
# the pr-review reusable (the shape of the standard stub and markets' ingress).
DISPATCHABLE_CALLER='on:
  workflow_dispatch:
    inputs:
      pr_url:
        type: string
      force_review:
        type: string
jobs:
  pr-review:
    uses: combsmith/.github-private/.github/workflows/pr-review.yml@pr-review/v1-stable
    with:
      pr_url: ${{ inputs.pr_url || '"''"' }}
      force_review: ${{ inputs.force_review || '"''"' }}'
# Declares force_review but never forwards it to the reusable.
CALLER_DROPS_FORCE='on:
  workflow_dispatch:
    inputs:
      pr_url:
        type: string
      force_review:
        type: string
jobs:
  pr-review:
    uses: combsmith/.github-private/.github/workflows/pr-review.yml@pr-review/v1-stable
    with:
      pr_url: ${{ inputs.pr_url }}'
# Forwards force_review, but only in a job that does not call pr-review.
CALLER_FORWARDS_FORCE_ELSEWHERE='on:
  workflow_dispatch:
    inputs:
      pr_url:
        type: string
      force_review:
        type: string
jobs:
  other:
    uses: combsmith/.github/.github/workflows/something-reusable.yml@x/v1-stable
    with:
      force_review: ${{ inputs.force_review }}
  pr-review:
    uses: combsmith/.github-private/.github/workflows/pr-review.yml@pr-review/v1-stable
    with:
      pr_url: ${{ inputs.pr_url }}'
# Takes pr_url but not force_review.
CALLER_WITHOUT_FORCE='on:
  workflow_dispatch:
    inputs:
      pr_url:
        type: string
jobs:
  pr-review:
    uses: combsmith/.github-private/.github/workflows/pr-review.yml@pr-review/v1-stable'
# pr_url only as a reusable input under `with:`, never a dispatch input.
CALLER_PR_URL_ONLY_IN_WITH='on:
  workflow_dispatch:
jobs:
  pr-review:
    uses: combsmith/.github-private/.github/workflows/pr-review.yml@pr-review/v1-stable
    with:
      pr_url: ""'
# The reference ingress shape: no workflow_dispatch, no pr-review job.
UNDISPATCHABLE_INGRESS='on:
  pull_request:
jobs:
  dev-lead:
    uses: combsmith/.github-private/.github/workflows/dev-lead-reusable.yml@dev-lead/v139-stable'

# write_workflows <owner/repo> <file:state>... — the repo's actions/workflows
# listing. Each listed pr-review.yml / agent-ingress.yml also gets DISPATCHABLE_CALLER
# as its contents; write_workflow_file overrides that.
write_workflows() {
  local repo="$1" json='[]' p
  shift
  for p in "$@"; do
    json=$(jq -c --arg path ".github/workflows/${p%%:*}" --arg state "${p#*:}" '. + [{path:$path, state:$state}]' <<< "$json")
    case "${p%%:*}" in
      pr-review.yml|agent-ingress.yml) write_workflow_file "$repo" "${p%%:*}" "$DISPATCHABLE_CALLER" ;;
    esac
  done
  jq -n --argjson w "$json" '{total_count: ($w | length), workflows: $w}' \
    > "$FIXTURE_DIR/wf_${repo%%/*}__${repo#*/}.json"
}

# write_workflow_file <owner/repo> <file> <contents>
write_workflow_file() {
  printf '%s\n' "$3" > "$FIXTURE_DIR/wfc_${1%%/*}__${1#*/}__$2"
}

@test "interleave_by_repo: round-robins across repos, keeping each repo's order and the repos' first-seen order" {
  load_sweep_fn interleave_by_repo
  run interleave_by_repo <<'IN'
https://github.com/o/.github-private/pull/1
https://github.com/o/.github-private/pull/2
https://github.com/o/.github-private/pull/3

https://github.com/o/app/pull/9
https://github.com/o/lib/pull/4
https://github.com/o/app/pull/10
IN
  [ "$status" -eq 0 ]
  [ "$output" = "https://github.com/o/.github-private/pull/1
https://github.com/o/app/pull/9
https://github.com/o/lib/pull/4
https://github.com/o/.github-private/pull/2
https://github.com/o/app/pull/10
https://github.com/o/.github-private/pull/3" ]
}

@test "entrypoint_dispatches_pr_review: needs workflow_dispatch, a pr_url input and the pr-review reusable" {
  load_sweep_fn entrypoint_dispatch_inputs
  load_sweep_fn entrypoint_dispatches_pr_review
  entrypoint_dispatches_pr_review "$DISPATCHABLE_CALLER"
  run entrypoint_dispatches_pr_review "$UNDISPATCHABLE_INGRESS"
  [ "$status" -ne 0 ]
  run entrypoint_dispatches_pr_review "${DISPATCHABLE_CALLER/pr_url:/dry_run:}"
  [ "$status" -ne 0 ]
  run entrypoint_dispatches_pr_review "${DISPATCHABLE_CALLER/pr-review.yml@/dev-lead-reusable.yml@}"
  [ "$status" -ne 0 ]
  run entrypoint_dispatches_pr_review ""
  [ "$status" -ne 0 ]
}

@test "sweep_cost_line: reports points spent, or unknown when unreadable or the window reset" {
  load_sweep_fn sweep_cost_line
  [ "$(sweep_cost_line "5000 4000" "4990 3980")" = "GraphQL 10, REST 20" ]
  [ "$(sweep_cost_line "" "4990 3980")" = "unknown" ]
  [ "$(sweep_cost_line "100 100" "4999 4999")" = "unknown" ]
}

@test "routing: a consumer PR is dispatched to that repo's own pr-review.yml, without the feature-branch ref" {
  write_workflows combsmith/demo pr-review.yml:active
  write_pr 2601 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  url_for 2601 > "$SWEEP_PRS_FILE"
  export GITHUB_REF=refs/heads/some-feature

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF "workflow run pr-review.yml --repo combsmith/demo -f pr_url=$(url_for 2601)" "$GH_LOG"
  ! grep -qF -- "--ref" "$GH_LOG" || false
  ! grep -qF "pr-review-trigger.yml" "$GH_LOG" || false
  [[ "$output" == *"Dispatches by repo: combsmith/demo=1"* ]]
}

@test "routing: a repo on the ADR-0007 ingress stub is dispatched through agent-ingress.yml" {
  write_workflows combsmith/demo agent-ingress.yml:active ci.yml:active
  write_pr 2602 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  url_for 2602 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF "workflow run agent-ingress.yml --repo combsmith/demo -f pr_url=$(url_for 2602)" "$GH_LOG"
}

@test "routing: the orphaned-marker rescue keeps force_review when routed to a consumer" {
  write_workflows combsmith/demo pr-review.yml:active
  write_pr 2603 "REVIEW_REQUIRED" "$ROLLUP_PASS" "orph2603" "[]" '[{"body":"<!-- pr-review-agent v1 sha=orph2603 -->"}]'
  url_for 2603 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF "workflow run pr-review.yml --repo combsmith/demo -f pr_url=$(url_for 2603) -f force_review=true" "$GH_LOG"
}

@test "routing: a repo with no pr-review entrypoint, or an unreadable workflow list, keeps the agent-repo trigger and its ref" {
  write_workflows combsmith/demo ci.yml:active
  write_pr 2604 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  write_pr 2605 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  printf '%s\n' "$(url_for 2604)" "https://github.com/combsmith/nolist/pull/2605" > "$SWEEP_PRS_FILE"
  export GITHUB_REF=refs/heads/some-feature

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF "workflow run pr-review-trigger.yml --repo combsmith/.github-private --ref refs/heads/some-feature -f pr_url=$(url_for 2604)" "$GH_LOG"
  grep -qF "workflow run pr-review-trigger.yml --repo combsmith/.github-private --ref refs/heads/some-feature -f pr_url=https://github.com/combsmith/nolist/pull/2605" "$GH_LOG"
}

@test "routing: an ingress that cannot take a pr_url dispatch is not used; the agent-repo trigger is" {
  write_workflows combsmith/demo agent-ingress.yml:active
  write_workflow_file combsmith/demo agent-ingress.yml "$UNDISPATCHABLE_INGRESS"
  write_pr 2608 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  url_for 2608 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF "workflow run pr-review-trigger.yml --repo combsmith/.github-private -f pr_url=$(url_for 2608)" "$GH_LOG"
  [[ "$output" == *"agent-ingress.yml does not take a pr_url dispatch"* ]]
}

@test "routing: a pr-review.yml that cannot take the dispatch falls through to a dispatchable agent-ingress.yml" {
  write_workflows combsmith/demo pr-review.yml:active agent-ingress.yml:active
  write_workflow_file combsmith/demo pr-review.yml "$UNDISPATCHABLE_INGRESS"
  write_pr 2609 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  url_for 2609 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF "workflow run agent-ingress.yml --repo combsmith/demo -f pr_url=$(url_for 2609)" "$GH_LOG"
}

@test "routing: a disabled pr-review.yml is skipped for an active agent-ingress.yml" {
  write_workflows combsmith/demo pr-review.yml:disabled_manually agent-ingress.yml:active
  write_pr 2615 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  url_for 2615 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF "workflow run agent-ingress.yml --repo combsmith/demo -f pr_url=$(url_for 2615)" "$GH_LOG"
}

@test "routing: ROUTE_TO_REPO_ENTRYPOINT=false sends a consumer PR through the agent-repo trigger" {
  write_workflows combsmith/demo pr-review.yml:active
  write_pr 2606 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  url_for 2606 > "$SWEEP_PRS_FILE"
  export ROUTE_TO_REPO_ENTRYPOINT=false

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF "workflow run pr-review-trigger.yml --repo combsmith/.github-private -f pr_url=$(url_for 2606)" "$GH_LOG"
}

@test "routing: an agent-repo PR always uses the trigger, even if a pr-review.yml listing exists" {
  write_workflows combsmith/.github-private pr-review.yml:active
  write_pr 2607 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  echo "https://github.com/combsmith/.github-private/pull/2607" > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF "workflow run pr-review-trigger.yml --repo combsmith/.github-private -f pr_url=https://github.com/combsmith/.github-private/pull/2607" "$GH_LOG"
}

# A maintainer's finding posted as a PR issue comment, never dispositioned.
GATE_OPEN_COMMENT='[{"id":"IC_open","author":{"login":"a-maintainer"},"authorAssociation":"OWNER","body":"This drops the exit status on line 42.","isMinimized":false,"minimizedReason":null}]'
# The same comment after dev-lead's verified disposition: minimized RESOLVED.
GATE_RESOLVED_COMMENT='[{"id":"IC_done","author":{"login":"a-maintainer"},"authorAssociation":"OWNER","body":"This drops the exit status on line 42.","isMinimized":true,"minimizedReason":"RESOLVED"}]'

@test "comment gate: a PR the gate would hold is not dispatched, and does not spend MAX_DISPATCH" {
  export SKIP_GATE_HELD=true MAX_DISPATCH=1
  write_pr 2610 "REVIEW_REQUIRED" "$ROLLUP_PASS" "held2610" "[]" "$GATE_OPEN_COMMENT"
  write_pr 2611 "REVIEW_REQUIRED" "$ROLLUP_PASS" "free2611"
  printf '%s\n' "$(url_for 2610)" "$(url_for 2611)" > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  ! grep -qF -- "-f pr_url=$(url_for 2610)" "$GH_LOG" || false
  grep -qF -- "-f pr_url=$(url_for 2611)" "$GH_LOG"
  [[ "$output" == *"held at the maintainer-comment gate"* ]]
  [[ "$output" == *"1 review(s) dispatched"*"1 held at the comment gate."* ]]
}

@test "comment gate: a dispositioned (minimized RESOLVED) comment does not hold the PR" {
  export SKIP_GATE_HELD=true
  write_pr 2612 "REVIEW_REQUIRED" "$ROLLUP_PASS" "done2612" "[]" "$GATE_RESOLVED_COMMENT"
  url_for 2612 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 2612)" "$GH_LOG"
}

@test "comment gate: our own marker comments do not hold the PR (the orphan rescue still fires)" {
  export SKIP_GATE_HELD=true
  write_pr 2613 "REVIEW_REQUIRED" "$ROLLUP_PASS" "orph2613" "[]" \
    '[{"id":"IC_m","author":{"login":"donpetry-bot"},"authorAssociation":"NONE","body":"<!-- pr-review-agent v1 sha=orph2613 -->","isMinimized":false,"minimizedReason":null}]'
  url_for 2613 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 2613) -f force_review=true" "$GH_LOG"
}

@test "comment gate: SKIP_GATE_HELD=false dispatches a held PR as before" {
  export SKIP_GATE_HELD=false
  write_pr 2614 "REVIEW_REQUIRED" "$ROLLUP_PASS" "held2614" "[]" "$GATE_OPEN_COMMENT"
  url_for 2614 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 2614)" "$GH_LOG"
}

@test "round-robin: with MAX_DISPATCH=2, a second repo is reached before the first repo's backlog" {
  write_pr 2620 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  write_pr 2621 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  write_pr 2622 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  write_pr 2623 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  printf '%s\n' \
    "https://github.com/combsmith/.github-private/pull/2620" \
    "https://github.com/combsmith/.github-private/pull/2621" \
    "https://github.com/combsmith/.github-private/pull/2622" \
    "https://github.com/combsmith/other/pull/2623" > "$SWEEP_PRS_FILE"
  export MAX_DISPATCH=2

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=https://github.com/combsmith/.github-private/pull/2620" "$GH_LOG"
  grep -qF -- "-f pr_url=https://github.com/combsmith/other/pull/2623" "$GH_LOG"
  [ "$(grep -c . "$GH_LOG")" -eq 2 ]
}

@test "summary: the job summary reports the counts, dispatches by repo and API points spent" {
  write_workflows combsmith/demo pr-review.yml:active
  write_pr 2630 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  url_for 2630 > "$SWEEP_PRS_FILE"
  export GITHUB_STEP_SUMMARY="$FIXTURE_DIR/summary.md"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF "| 1 | 1 | 0 | 0 | GraphQL 0, REST 0 |" "$GITHUB_STEP_SUMMARY"
  grep -qF "Dispatches by repo: combsmith/demo=1" "$GITHUB_STEP_SUMMARY"
  # The metrics parser's anchor survives.
  [[ "$output" == *"1 review(s) dispatched"* ]]
}

@test "comment gate: a near-reset rate-limited PR the gate holds arms no delayed retry" {
  export SKIP_GATE_HELD=true
  local reset marker comments
  reset="$(near_reset)"
  marker=$(jq -cn --arg b "<!-- pr-review-agent rate-limited v1 sha=rl2640 status=rate-limited reset=$reset -->" \
    '{id:"IC_rl", author:{login:"donpetry-bot"}, authorAssociation:"NONE", body:$b, isMinimized:false, minimizedReason:null}')
  comments=$(jq -c --argjson m "$marker" '[$m] + .' <<< "$GATE_OPEN_COMMENT")
  write_pr 2640 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl2640" "[]" "$comments"
  url_for 2640 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"arm skipped $(url_for 2640) — held at the maintainer-comment gate"* ]]
  [[ "$output" == *"1 held at the comment gate."* ]]
}

@test "comment gate: a near-reset rate-limited PR with only our own marker still arms its retry" {
  export SKIP_GATE_HELD=true
  local reset
  reset="$(near_reset)"
  write_pr 2641 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl2641" "[]" \
    "$(jq -cn --arg b "<!-- pr-review-agent rate-limited v1 sha=rl2641 status=rate-limited reset=$reset -->" \
        '[{id:"IC_rl", author:{login:"donpetry-bot"}, authorAssociation:"NONE", body:$b, isMinimized:false, minimizedReason:null}]')"
  url_for 2641 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c -- 'workflow run pr-review-delayed-retry.yml' "$GH_LOG")" -eq 1 ]
}

@test "entrypoint_dispatch_inputs: lists only the keys under on.workflow_dispatch.inputs" {
  load_sweep_fn entrypoint_dispatch_inputs
  [ "$(entrypoint_dispatch_inputs "$DISPATCHABLE_CALLER" | tr '\n' ' ')" = "pr_url force_review " ]
  [ -z "$(entrypoint_dispatch_inputs "$CALLER_PR_URL_ONLY_IN_WITH")" ]
  [ -z "$(entrypoint_dispatch_inputs "$UNDISPATCHABLE_INGRESS")" ]
  # Inline comments and blank lines are tolerated; a sibling trigger ends the block.
  run entrypoint_dispatch_inputs $'on:\n  workflow_dispatch:   # manual\n    inputs:\n\n      pr_url:\n        description: x\n      dry_run:\n  repository_dispatch:\n    types: [pr_url]'
  [ "$output" = $'pr_url\ndry_run' ]
}

@test "entrypoint_dispatches_pr_review: a pr_url under a job's with: is not a dispatch input" {
  load_sweep_fn entrypoint_dispatch_inputs
  load_sweep_fn entrypoint_dispatches_pr_review
  run entrypoint_dispatches_pr_review "$CALLER_PR_URL_ONLY_IN_WITH"
  [ "$status" -ne 0 ]
}

@test "routing: an orphan rescue keeps the agent-repo trigger when the entrypoint has no force_review input" {
  write_workflows combsmith/demo pr-review.yml:active
  write_workflow_file combsmith/demo pr-review.yml "$CALLER_WITHOUT_FORCE"
  write_pr 2650 "REVIEW_REQUIRED" "$ROLLUP_PASS" "orph2650" "[]" '[{"body":"<!-- pr-review-agent v1 sha=orph2650 -->"}]'
  write_pr 2651 "REVIEW_REQUIRED" "$ROLLUP_PASS"
  printf '%s\n' "$(url_for 2650)" "$(url_for 2651)" > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF "workflow run pr-review-trigger.yml --repo combsmith/.github-private -f pr_url=$(url_for 2650) -f force_review=true" "$GH_LOG"
  # An ordinary dispatch in the same repo still routes to the entrypoint.
  grep -qF "workflow run pr-review.yml --repo combsmith/demo -f pr_url=$(url_for 2651)" "$GH_LOG"
}

@test "comment gate: a failed author-type lookup is undeterminable, so the PR is dispatched" {
  export SKIP_GATE_HELD=true GH_GRAPHQL_FAIL=1
  write_pr 2652 "REVIEW_REQUIRED" "$ROLLUP_PASS" "lk2652" "[]" "$GATE_OPEN_COMMENT"
  url_for 2652 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 2652)" "$GH_LOG"
}

@test "comment gate: a far-reset rate-limited PR is not gate-checked or counted as held (no arm is due)" {
  export SKIP_GATE_HELD=true
  local marker comments
  marker=$(jq -cn --arg b "<!-- pr-review-agent rate-limited v1 sha=rl2660 status=rate-limited reset=$FUTURE_RESET -->" \
    '{id:"IC_rl", author:{login:"donpetry-bot"}, authorAssociation:"NONE", body:$b, isMinimized:false, minimizedReason:null}')
  comments=$(jq -c --argjson m "$marker" '[$m] + .' <<< "$GATE_OPEN_COMMENT")
  write_pr 2660 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl2660" "[]" "$comments"
  url_for 2660 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" != *"arm skipped"* ]]
  [[ "$output" == *"0 held at the comment gate."* ]]
}

@test "routing: an orphan rescue keeps the agent-repo trigger when the entrypoint declares force_review but does not forward it" {
  write_workflows combsmith/demo pr-review.yml:active
  write_workflow_file combsmith/demo pr-review.yml "$CALLER_DROPS_FORCE"
  write_pr 2670 "REVIEW_REQUIRED" "$ROLLUP_PASS" "orph2670" "[]" '[{"body":"<!-- pr-review-agent v1 sha=orph2670 -->"}]'
  url_for 2670 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF "workflow run pr-review-trigger.yml --repo combsmith/.github-private -f pr_url=$(url_for 2670) -f force_review=true" "$GH_LOG"
  [[ "$output" == *"does not take and forward force_review"* ]]
}

@test "pr_review_job_block: returns only the job that calls the pr-review reusable" {
  load_sweep_fn pr_review_job_block
  run pr_review_job_block "$CALLER_FORWARDS_FORCE_ELSEWHERE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"pr-review.yml@"* ]]
  [[ "$output" != *"something-reusable"* ]]
  [[ "$output" != *"force_review"* ]]
}

@test "pr_review_job_block: matches the pr-review-reusable.yml variant" {
  load_sweep_fn pr_review_job_block
  local y=$'jobs:\n  review:\n    uses: combsmith/.github/.github/workflows/pr-review-reusable.yml@main\n    with:\n      force_review: true\n'
  run pr_review_job_block "$y"
  [ "$status" -eq 0 ]
  [[ "$output" == *"pr-review-reusable.yml@"* ]]
  [[ "$output" == *"force_review"* ]]
}

@test "routing: an orphan rescue keeps the agent-repo trigger when only another job forwards force_review" {
  write_workflows combsmith/demo pr-review.yml:active
  write_workflow_file combsmith/demo pr-review.yml "$CALLER_FORWARDS_FORCE_ELSEWHERE"
  write_pr 2680 "REVIEW_REQUIRED" "$ROLLUP_PASS" "orph2680" "[]" '[{"body":"<!-- pr-review-agent v1 sha=orph2680 -->"}]'
  url_for 2680 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF "workflow run pr-review-trigger.yml --repo combsmith/.github-private -f pr_url=$(url_for 2680) -f force_review=true" "$GH_LOG"
}

# ── Deadline-armed retries for consumer repos (#2533) ─────────────────────────
#
# Two waits have a deadline known when the sweep defers a PR: a rate-limit marker's
# reset=, and the advisory gate's head-age timeout (head commit time +
# ADVISORY_HEAD_AGE_TIMEOUT_SEC). The sweep arms pr-review-delayed-retry.yml for
# both, in any pr-review consumer repo, passing the wait kind as -f wait=.

url_in() { echo "https://github.com/$1/pull/$2"; }

# iso_at <epoch> — that instant as an ISO-8601 UTC timestamp.
iso_at() {
  date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ
}

# write_head <num> <oid> <committer-epoch> — the PR's latest commit, as the
# GraphQL head-commit lookup reports it.
write_head() {
  jq -n --arg o "$2" --arg d "$(iso_at "$3")" '{oid:$o, date:$d}' > "$FIXTURE_DIR/head_$1.json"
}

@test "advisory wait: a consumer PR with a young head and no advisory output is deferred and armed for head time + 1200s" {
  local head_epoch; head_epoch=$(( $(date -u +%s) - 300 ))
  write_pr 2533 "REVIEW_REQUIRED" "$ROLLUP_PASS" "adv2533"
  write_head 2533 adv2533 "$head_epoch"
  url_for 2533 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c -- 'workflow run pr-review-delayed-retry.yml' "$GH_LOG")" -eq 1 ]
  grep -qF -- "-f pr_url=$(url_for 2533) -f head_sha=adv2533 -f not_before=$(iso_at $(( head_epoch + 1200 ))) -f wait=advisory-bots" "$GH_LOG"
  # The review would only skip as waiting-for-advisory-bots, so it is not dispatched now.
  ! grep -qF -- "workflow run pr-review-trigger.yml" "$GH_LOG" || false
  ! grep -qF -- "workflow run pr-review.yml" "$GH_LOG" || false
  [[ "$output" == *"defer $(url_for 2533) — waiting for advisory bots"* ]]
}

@test "advisory wait: a head older than the timeout is dispatched as before, with nothing armed" {
  write_pr 2534 "REVIEW_REQUIRED" "$ROLLUP_PASS" "adv2534"
  write_head 2534 adv2534 $(( $(date -u +%s) - 1800 ))
  url_for 2534 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "workflow run pr-review-trigger.yml --repo combsmith/.github-private -f pr_url=$(url_for 2534)" "$GH_LOG"
  ! grep -qF -- "pr-review-delayed-retry.yml" "$GH_LOG" || false
}

@test "advisory wait: a young head the gate already clears (quiescence) is dispatched, not deferred" {
  local now head_epoch reviews
  now=$(date -u +%s)
  head_epoch=$(( now - 900 ))
  reviews=$(jq -cn --arg t "$(iso_at $(( now - 1000 )))" \
    '[{author:{login:"gemini-code-assist"}, state:"COMMENTED", submittedAt:$t, body:"looks fine"}]')
  write_pr 2535 "REVIEW_REQUIRED" "$ROLLUP_PASS" "adv2535" "$reviews"
  write_head 2535 adv2535 "$head_epoch"
  url_for 2535 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "workflow run pr-review-trigger.yml --repo combsmith/.github-private -f pr_url=$(url_for 2535)" "$GH_LOG"
  ! grep -qF -- "pr-review-delayed-retry.yml" "$GH_LOG" || false
}

@test "advisory wait: an unknown head commit time dispatches as before" {
  write_pr 2536 "REVIEW_REQUIRED" "$ROLLUP_PASS" "adv2536"
  url_for 2536 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "workflow run pr-review-trigger.yml --repo combsmith/.github-private -f pr_url=$(url_for 2536)" "$GH_LOG"
  ! grep -qF -- "pr-review-delayed-retry.yml" "$GH_LOG" || false
}

@test "advisory wait: DEFER_ADVISORY_WAIT=false dispatches a young-head PR as before" {
  write_pr 2537 "REVIEW_REQUIRED" "$ROLLUP_PASS" "adv2537"
  write_head 2537 adv2537 $(( $(date -u +%s) - 300 ))
  url_for 2537 > "$SWEEP_PRS_FILE"
  export DEFER_ADVISORY_WAIT=false

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "workflow run pr-review-trigger.yml --repo combsmith/.github-private -f pr_url=$(url_for 2537)" "$GH_LOG"
  ! grep -qF -- "pr-review-delayed-retry.yml" "$GH_LOG" || false
}

@test "advisory wait: no retry is armed when the head moved since the snapshot" {
  write_pr 2538 "REVIEW_REQUIRED" "$ROLLUP_PASS" "adv2538"
  write_head 2538 newer2538 $(( $(date -u +%s) - 60 ))
  url_for 2538 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"arm skipped $(url_for 2538) — head moved"* ]]
}

@test "advisory wait: no retry is armed when one is already in flight for the same pr_url + head_sha" {
  write_pr 2539 "REVIEW_REQUIRED" "$ROLLUP_PASS" "adv2539"
  write_head 2539 adv2539 $(( $(date -u +%s) - 300 ))
  url_for 2539 > "$SWEEP_PRS_FILE"
  # gh run list reports a queued retry for this exact (PR, head).
  jq -cn --arg t "pr-review-delayed-retry $(url_for 2539) @ adv2539 (advisory-bots)" \
    '[{status:"queued", displayTitle:$t}]' > "$FIXTURE_DIR/runs.json"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"already in flight"* ]]
}

@test "advisory wait: a rate-limit retry in flight at the same head does not suppress the advisory arm" {
  write_pr 2589 "REVIEW_REQUIRED" "$ROLLUP_PASS" "adv2589"
  write_head 2589 adv2589 $(( $(date -u +%s) - 300 ))
  url_for 2589 > "$SWEEP_PRS_FILE"
  jq -cn --arg t "pr-review-delayed-retry $(url_for 2589) @ adv2589" \
    '[{status:"queued", displayTitle:$t}]' > "$FIXTURE_DIR/runs.json"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" != *"already in flight"* ]]
  grep -qF -- "-f wait=advisory-bots" "$GH_LOG"
}

@test "advisory wait: a PR in a repo that is not a pr-review consumer is deferred with nothing armed" {
  write_pr 2540 "REVIEW_REQUIRED" "$ROLLUP_PASS" "adv2540"
  write_head 2540 adv2540 $(( $(date -u +%s) - 300 ))
  url_in combsmith/outsider 2540 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"arm skipped $(url_in combsmith/outsider 2540) — combsmith/outsider is not a pr-review consumer"* ]]
}

@test "advisory wait: ARM_DELAYED_RETRY=false (the retry's own delegation) defers without arming" {
  write_pr 2541 "REVIEW_REQUIRED" "$ROLLUP_PASS" "adv2541"
  write_head 2541 adv2541 $(( $(date -u +%s) - 300 ))
  url_for 2541 > "$SWEEP_PRS_FILE"
  export ARM_DELAYED_RETRY=false

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"defer $(url_for 2541) — waiting for advisory bots"* ]]
}

@test "rate-limit wait: a consumer-repo PR arms its retry for the marker's reset, with wait=rate-limit" {
  local reset; reset="$(near_reset)"
  write_pr 2542 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl2542" "[]" "$(rl_comment rl2542 "$reset")"
  url_for 2542 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c -- 'workflow run pr-review-delayed-retry.yml' "$GH_LOG")" -eq 1 ]
  grep -qF -- "workflow run pr-review-delayed-retry.yml --repo combsmith/.github-private -f pr_url=$(url_for 2542) -f head_sha=rl2542 -f not_before=$reset -f wait=rate-limit" "$GH_LOG"
}

@test "rate-limit wait: a PR in a repo that is not a pr-review consumer arms nothing" {
  local reset; reset="$(near_reset)"
  write_pr 2543 "REVIEW_REQUIRED" "$ROLLUP_PASS" "rl2543" "[]" "$(rl_comment rl2543 "$reset")"
  url_in combsmith/outsider 2543 > "$SWEEP_PRS_FILE"

  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"is not a pr-review consumer"* ]]
}

# ───────────────────────────────────────────────────────────────────────────
# A verdict withheld only for unfinished CI is not final (#2945)
# ───────────────────────────────────────────────────────────────────────────

# withheld_comment <head> <red-json> [author] [createdAt] — one ci-withheld marker comment.
withheld_comment() {
  jq -cn --arg h "$1" --arg red "$(jq -rn --argjson r "$2" '$r | tojson | @base64')" \
    --arg a "${3:-donpetry-bot}" --arg t "${4:-2026-12-23T15:20:00Z}" \
    '{author:{login:$a}, createdAt:$t,
      body:"<!-- pr-review-agent v1 sha=\($h) --> <!-- decision=ci-withheld risk=LOW red=\($red) -->"}'
}
fix_comment() { # <head> <createdAt>
  jq -cn --arg h "$1" --arg t "$2" '{author:{login:"donpetry-bot"}, createdAt:$t,
    body:"<!-- pr-review-agent v1 sha=\($h) --> <!-- decision=fix-requested risk=LOW -->"}'
}

@test "withheld for CI, then green: re-dispatched without force (#2945)" {
  write_pr 2939 "REVIEW_REQUIRED" "$ROLLUP_PASS" "f9ce202" "[]" "[$(withheld_comment f9ce202 '[]')]"
  url_for 2939 > "$SWEEP_PRS_FILE"
  run env -u BOT_USER bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 2939)" "$GH_LOG"
  ! grep -qF "force_review" "$GH_LOG" || false
}

@test "withheld for CI, then green: the scheduled sweep re-dispatches an all-eventable PR (#2945)" {
  local r='[{"name":"bats","workflowName":"Tests","status":"COMPLETED","conclusion":"SUCCESS"}]'
  write_pr 2939 "REVIEW_REQUIRED" "$r" "f9ce202" "[]" "[$(withheld_comment f9ce202 '[]')]"
  url_for 2939 > "$SWEEP_PRS_FILE"
  run env -u BOT_USER GITHUB_EVENT_NAME=schedule bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 2939)" "$GH_LOG"
}

# with_required <context> — make the ruleset require one check, so others are not.
with_required() {
  mv "$MOCK_BIN/gh" "$MOCK_BIN/gh-base"
  cat > "$MOCK_BIN/gh" <<EOF
#!/usr/bin/env bash
case "\$*" in *rules/branches*) echo '["$1"]'; exit 0 ;; esac
exec "$MOCK_BIN/gh-base" "\$@"
EOF
  chmod +x "$MOCK_BIN/gh"
}
set_base_main() { # <num>
  local f="$FIXTURE_DIR/pr_$1.json"
  jq '.baseRefName="main"' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

@test "withheld for CI, then a non-required check fails: NOT dispatched (#2945)" {
  with_required CI
  local r='[{"name":"CI","status":"COMPLETED","conclusion":"SUCCESS"},{"name":"bats","status":"COMPLETED","conclusion":"FAILURE"}]'
  write_pr 2939 "REVIEW_REQUIRED" "$r" "f9ce202" "[]" "[$(withheld_comment f9ce202 '[]')]"
  set_base_main 2939
  url_for 2939 > "$SWEEP_PRS_FILE"
  run env -u BOT_USER bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [[ "$output" == *"failed: bats"* ]]
}

@test "a real finding newer than a ci-withheld verdict is final (#2945)" {
  write_pr 2939 "REVIEW_REQUIRED" "$ROLLUP_PASS" "f9ce202" "[]" \
    "[$(withheld_comment f9ce202 '[]'),$(fix_comment f9ce202 2026-12-23T16:00:00Z)]"
  url_for 2939 > "$SWEEP_PRS_FILE"
  run env -u BOT_USER bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "a ci-withheld verdict newer than a fix-request at the same head is re-dispatched (#2945)" {
  write_pr 2939 "REVIEW_REQUIRED" "$ROLLUP_PASS" "f9ce202" "[]" \
    "[$(fix_comment f9ce202 2026-12-23T15:00:00Z),$(withheld_comment f9ce202 '[]')]"
  url_for 2939 > "$SWEEP_PRS_FILE"
  run env -u BOT_USER bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF -- "-f pr_url=$(url_for 2939)" "$GH_LOG"
}

@test "a ci-withheld marker pasted by someone else does not reopen a real finding (#2945)" {
  write_pr 2939 "REVIEW_REQUIRED" "$ROLLUP_PASS" "f9ce202" "[]" \
    "[$(fix_comment f9ce202 2026-12-23T15:00:00Z),$(withheld_comment f9ce202 '[]' stranger)]"
  url_for 2939 > "$SWEEP_PRS_FILE"
  run env -u BOT_USER bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "a running non-required check defers the sweep only within the bound (#2945)" {
  with_required CI
  local age r
  for age in 60 7200; do
    r=$(jq -cn --argjson t "$(( $(date -u +%s) - age ))" \
      '[{name:"CI",status:"COMPLETED",conclusion:"SUCCESS"},
        {name:"bats",workflowName:"Tests",status:"IN_PROGRESS",conclusion:null,startedAt:($t|todate)}]')
    write_pr "$age" "REVIEW_REQUIRED" "$r" "sha$age"
    set_base_main "$age"
    url_for "$age" >> "$SWEEP_PRS_FILE"
  done
  run env -u BOT_USER GITHUB_EVENT_NAME=schedule bash "$SCRIPT"
  [ "$status" -eq 0 ]
  ! grep -qF -- "-f pr_url=$(url_for 60)" "$GH_LOG" || false
  # Its workflow is eventable, but a stuck check may never send the event.
  grep -qF -- "-f pr_url=$(url_for 7200)" "$GH_LOG"
}
