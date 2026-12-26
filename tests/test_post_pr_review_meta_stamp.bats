#!/usr/bin/env bats
# Issue #1551: the writer half. When a fix-requested verdict is metadata-only,
# scripts/post-pr-review.sh must stamp a PR-metadata digest into the marker
# (`meta=<digest>`) and tell the author the re-arm condition includes a metadata
# change (AC4). A code-change / unflagged fix-request carries no `meta=` and the
# footer keeps the commit-only wording — otherwise a body edit could re-arm a
# code-change finding (AC3).

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  export POST_SCRIPT="$REPO_ROOT/scripts/post-pr-review.sh"

  export SHA="8203876e5b0718dd3d672fed4eec8394e5d3729d"
  export PR_URL="https://github.com/combsmith/.github-private/pull/1531"

  export TEST_DIR="$BATS_TEST_TMPDIR"
  mkdir -p "$TEST_DIR/bin"
  cd "$TEST_DIR"

  export COMMENT_OUT="$TEST_DIR/posted_comment.txt"
  : > "$COMMENT_OUT"

  # gh stub: capture the fix-request comment body; answer the metadata fetch used
  # to compute the digest; no-op everything else.
  cat > "$TEST_DIR/bin/gh" <<'GHEOF'
#!/bin/bash
if [ "$1" = "pr" ] && [ "$2" = "comment" ]; then
  prev=""
  for a in "$@"; do
    [ "$prev" = "--body" ] && printf '%s' "$a" > "$COMMENT_OUT"
    prev="$a"
  done
  exit 0
fi
if [ "$1" = "pr" ] && [ "$2" = "view" ]; then
  jqf=""; prev=""
  for a in "$@"; do
    [ "$prev" = "--jq" ] && jqf="$a"
    prev="$a"
  done
  meta='{"body":"Refs #1493","closingIssuesReferences":[],"labels":[{"name":"enhancement"}]}'
  if [ -n "$jqf" ]; then printf '%s' "$meta" | jq -r "$jqf"; else printf '%s' "$meta"; fi
  exit 0
fi
exit 0
GHEOF
  chmod +x "$TEST_DIR/bin/gh"
  export PATH="$TEST_DIR/bin:$PATH"

  export PR_HEAD_SHA="$SHA"
  export DRY_RUN="false"
  export AI_DELEGATION_ENABLED="true"
  export REVIEW_CYCLE="0"
  export MAX_REVIEW_CYCLES="3"
}

teardown() { rm -rf "$TEST_DIR"; }

write_verdict() {
  # $1 = metadata_only value ("true"/"false"), or "omit" to leave the field out.
  local mo="$1" f="$TEST_DIR/verdict.json"
  if [ "$mo" = "omit" ]; then
    jq -n '{decision:"escalate", risk:"LOW", summary:"s", body:"- finding", escalate_to_ai:true}' > "$f"
  else
    jq -n --argjson mo "$mo" '{decision:"escalate", risk:"LOW", summary:"s", body:"- finding", metadata_only:$mo, escalate_to_ai:true}' > "$f"
  fi
  echo "$f"
}

@test "metadata_only=true → marker carries meta=<digest> and metadata-change footer" {
  local vf; vf=$(write_verdict true)
  run bash "$POST_SCRIPT" "$PR_URL" "$vf" "false"
  echo "$output" >&2
  echo "--- posted ---" >&2; cat "$COMMENT_OUT" >&2

  grep -qE 'decision=fix-requested risk=LOW meta=[a-f0-9]{16}' "$COMMENT_OUT"
  grep -qi 'PR body, labels, or linked issues' "$COMMENT_OUT"
}

@test "metadata_only=false → no meta= and commit-only footer (AC3)" {
  local vf; vf=$(write_verdict false)
  run bash "$POST_SCRIPT" "$PR_URL" "$vf" "false"
  echo "$output" >&2
  cat "$COMMENT_OUT" >&2

  # Assert grep's exit is exactly 1 (no match) — a bare `! grep` would also pass
  # on status 2 (e.g. an unreadable/missing file), masking a real failure.
  run grep -q 'meta=' "$COMMENT_OUT"
  [ "$status" -eq 1 ]
  grep -q 'after new commits are pushed' "$COMMENT_OUT"
}

@test "metadata_only absent → defaults to no meta= (unchanged behavior)" {
  local vf; vf=$(write_verdict omit)
  run bash "$POST_SCRIPT" "$PR_URL" "$vf" "false"
  cat "$COMMENT_OUT" >&2

  # Assert grep's exit is exactly 1 (no match) rather than any non-zero status.
  run grep -q 'meta=' "$COMMENT_OUT"
  [ "$status" -eq 1 ]
  grep -q 'after new commits are pushed' "$COMMENT_OUT"
}

# ── #2945: a verdict withheld only for unfinished CI ─────────────────────────

# ci_verdict <rollup-json> [jq-edit] — a ci_pending_only verdict, with the live rollup
# the gh stub returns.
ci_verdict() {
  printf '%s' "$1" > "$TEST_DIR/rollup.json"
  mv "$TEST_DIR/bin/gh" "$TEST_DIR/bin/gh-base"
  cat > "$TEST_DIR/bin/gh" <<EOF
#!/bin/bash
case "\$*" in *statusCheckRollup*) cat "$TEST_DIR/rollup.json"; exit 0 ;; esac
exec "$TEST_DIR/bin/gh-base" "\$@"
EOF
  chmod +x "$TEST_DIR/bin/gh"
  jq -n '{decision:"escalate", risk:"LOW", summary:"s", body:"CI still running", escalate_to_ai:true,
          ci_pending_only:true, findings:[{severity:"info", category:"ci-pending"}]}' \
    | jq "${2:-.}" > "$TEST_DIR/verdict.json"
}
RUNNING='[{"name":"bats","status":"IN_PROGRESS","conclusion":null}]'
FINISHED='[{"name":"bats","status":"COMPLETED","conclusion":"SUCCESS"}]'

@test "withheld only for unfinished CI → ci-withheld marker, not a fix-request (#2945)" {
  export CI_RED_AT_GATE_JSON='["template-drift"]'
  ci_verdict "$RUNNING"
  run bash "$POST_SCRIPT" "$PR_URL" "$TEST_DIR/verdict.json" "false"
  cat "$COMMENT_OUT" >&2
  [ "$status" -eq 0 ]
  head -n1 "$COMMENT_OUT" | grep -qF "<!-- pr-review-agent v1 sha=$SHA --> <!-- decision=ci-withheld risk=LOW red="
  ! grep -q 'decision=fix-requested' "$COMMENT_OUT" || false
  source "$REPO_ROOT/scripts/lib/ci-withheld.sh"
  run ci_withheld_red "$(cat "$COMMENT_OUT")" "$SHA"
  [ "$output" = '["template-drift"]' ]
}

@test "a CI-only claim with no unfinished check stays an ordinary fix-request (#2945)" {
  ci_verdict "$FINISHED"
  run bash "$POST_SCRIPT" "$PR_URL" "$TEST_DIR/verdict.json" "false"
  [ "$status" -eq 0 ]
  grep -q 'decision=fix-requested' "$COMMENT_OUT"
  ! grep -q 'ci-withheld' "$COMMENT_OUT" || false
}

@test "a CI-only claim beside a real finding stays an ordinary fix-request (#2945)" {
  ci_verdict "$RUNNING" '.findings += [{severity:"major", category:"correctness"}]'
  run bash "$POST_SCRIPT" "$PR_URL" "$TEST_DIR/verdict.json" "false"
  [ "$status" -eq 0 ]
  grep -q 'decision=fix-requested' "$COMMENT_OUT"
  ! grep -q 'ci-withheld' "$COMMENT_OUT" || false
}
