#!/usr/bin/env bats
# How the token records are read from GitHub: the artifact listing goes page by page and
# only as far back as the window, a failure says why without naming a signed URL, and a
# caller that needs a complete collection gets a second read of what failed.
# No network: `gh` is a stub on PATH. Run locally: bats tests/token_report_listing.bats

setup() {
  FIX="$BATS_TEST_TMPDIR/fix"; BIN="$BATS_TEST_TMPDIR/bin"; OUT="$BATS_TEST_TMPDIR/out"
  mkdir -p "$FIX" "$BIN" "$OUT"
  export FIX
  cat > "$BIN/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$FIX/gh.log"
case "${2:-}" in
  orgs/*/repos*) echo combsmith/busy:main ;;
  repos/*/actions/artifacts/*/zip)
    # fails-<id> holds how many more downloads of it fail
    id="${2%/zip}"; id="${id##*/}"; n="$(cat "$FIX/fails-$id" 2>/dev/null || echo 0)"
    if [ "$n" -gt 0 ]; then
      echo "$((n - 1))" > "$FIX/fails-$id"
      cat "$FIX/stderr" >&2; exit 1
    fi
    cat "$FIX/record.zip" ;;
  repos/*/actions/runs/*)
    if [ -e "$FIX/run-fails" ]; then rm "$FIX/run-fails"; exit 1; fi
    echo '{"id":7,"repository":{"id":1},"head_repository":{"id":1},"actor":{"login":"a"},"triggering_actor":{"login":"a"}}' ;;
  repos/*/actions/artifacts*--paginate*|repos/*/actions/artifacts) echo "the whole listing in one call" >&2; exit 1 ;;
  repos/*/actions/artifacts\?*)
    page="${2##*page=}"
    # page-<n>.fails holds the exit codes of its next calls, one per line; empty: always 1
    f="$FIX/page-$page.fails"
    if [ -e "$f" ]; then
      rc="$(head -n 1 "$f")"
      if [ -n "$rc" ]; then sed -i 1d "$f"; [ -s "$f" ] || rm "$f"; fi
      cat "$FIX/stderr" >&2; exit "${rc:-1}"
    fi
    cat "$FIX/page-$page.json" ;;
  *) exit 1 ;;
esac
STUB
  chmod +x "$BIN/gh"
  PATH="$BIN:$PATH"
  export ORG=combsmith LOOKBACK_DAYS=7 COLLECT_CONCURRENCY=2 ARTIFACT_OP_TIMEOUT=0 COLLECT_RETRY_DELAY=0
  export COLLECT_STATS_FILE="$BATS_TEST_TMPDIR/stats"
  echo 'gh: Forbidden (HTTP 403)' > "$FIX/stderr"
  python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1], "w").writestr("t.jsonl", "{\"model\":\"m\"}\n")' "$FIX/record.zip"
  NEW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  OLD=2020-01-01T00:00:00Z
}

# _page <number> <count> <first id> <token records> <created_at> [<created_at of the first>]
_page() {
  jq -n --argjson n "$2" --argjson id "$3" --argjson t "$4" --arg at "$5" --arg first "${6:-$5}" --arg b "${BRANCH:-main}" '
    {artifacts: [range($n) | {id: ($id + .), name: (if . < $t then "token-usage-\(.)" else "logs-\(.)" end), expired: false,
      created_at: (if . == 0 then $first else $at end),
      workflow_run: {id: 7, repository_id: 1, head_repository_id: 1, head_branch: $b}}]}' > "$FIX/page-$1.json"
}

_collect() {
  # shellcheck source=/dev/null
  run bash -c 'source "$1"; collect_org_jsonl "$2"' _ "$BATS_TEST_DIRNAME/../scripts/token_report.sh" "$OUT"
  [ "$status" -eq 0 ]
}

@test "the listing is read page by page and ends at a page older than the window" {
  _page 1 100 1000 1 "$NEW"
  _page 2 100 2000 1 "$NEW"
  _page 3 100 3000 1 "$OLD"
  _page 4 100 4000 1 "$OLD"
  _collect
  [ "$(cat "$COLLECT_STATS_FILE")" = "2 0 0 0 0" ]
  [ -s "$OUT/1000-t.jsonl" ] && [ -s "$OUT/2000-t.jsonl" ]
  grep -q 'page=3' "$FIX/gh.log"
  run ! grep -qE 'page=4|artifacts.*--paginate' "$FIX/gh.log"
}

@test "one old entry on a page does not end the listing: it is only roughly newest first" {
  _page 1 100 1000 2 "$NEW" "$OLD"
  _page 2 5 2000 1 "$NEW"
  _collect
  [ "$(cat "$COLLECT_STATS_FILE")" = "2 0 0 0 0" ]
  [ -s "$OUT/1001-t.jsonl" ] && [ -s "$OUT/2000-t.jsonl" ]
}

@test "an artifact that moves onto the next page while the listing is read counts once" {
  _page 1 100 1000 100 "$NEW"
  _page 2 1 1099 1 "$NEW"
  _collect
  [ "$(cat "$COLLECT_STATS_FILE")" = "100 0 0 0 0" ]
}

@test "a later page that cannot be read makes the collection incomplete, and says why" {
  _page 1 100 1000 1 "$NEW"
  touch "$FIX/page-2.fails"
  _collect
  [[ "$output" == *"could not fetch artifacts for combsmith/busy (page 2: HTTP 403)"* ]]
  [ "$(cat "$COLLECT_STATS_FILE")" = "0 1 0 0 0" ]
}

@test "an answer that is not a listing is a failed read, not an empty repository" {
  echo '{"message":"moved"}' > "$FIX/page-1.json"
  _collect
  [[ "$output" == *"(page 1: not a listing)"* ]]
  [ "$(cat "$COLLECT_STATS_FILE")" = "0 1 0 0 0" ]
}

@test "a burst longer than the tries of one download is read again at the end" {
  _page 1 2 1000 2 "$NEW"
  echo 3 > "$FIX/fails-1000"
  COLLECT_ATTEMPTS=3 _collect
  [[ "$output" == *"reading 1 artifact(s) that failed once more"* ]]
  [ "$(cat "$COLLECT_STATS_FILE")" = "2 0 0 0 0" ]
  [ "$(grep -c 'artifacts/1001/zip' "$FIX/gh.log")" -eq 1 ]
}

@test "a download that fails both times still makes the collection incomplete" {
  _page 1 1 1000 1 "$NEW"
  echo 99 > "$FIX/fails-1000"
  COLLECT_ATTEMPTS=3 _collect
  [ "$(cat "$COLLECT_STATS_FILE")" = "1 0 1 0 0" ]
  [ "$(grep -c 'artifacts/1000/zip' "$FIX/gh.log")" -eq 6 ]
}

@test "a report that takes one try per read gets no second read" {
  _page 1 1 1000 1 "$NEW"
  echo 1 > "$FIX/fails-1000"
  _collect
  [ "$(cat "$COLLECT_STATS_FILE")" = "1 0 1 0 0" ]
}

@test "a run that could not be looked up is asked about again, and its records are then trusted" {
  BRANCH=topic _page 1 1 1000 1 "$NEW"
  # two failures: both tries of the look-up pass
  sed -i 's#rm "$FIX/run-fails"#sed -i 1d "$FIX/run-fails"; [ -s "$FIX/run-fails" ] || rm "$FIX/run-fails"#' "$BIN/gh"
  printf 'x\nx\n' > "$FIX/run-fails"
  COLLECT_ATTEMPTS=2 _collect
  [ "$(cat "$COLLECT_STATS_FILE")" = "1 0 0 0 0" ]
  jq -e '.provenance.trusted' "$OUT/1000-t.jsonl"
}

@test "the reason of a failed download never shows the signed address" {
  _page 1 1 1000 1 "$NEW"
  echo 1 > "$FIX/fails-1000"
  echo 'Get "https://storage.example/a?sig=SECRET": connection refused' > "$FIX/stderr"
  _collect
  [[ "$output" == *"(exit 1, no HTTP status)"* ]]
  [[ "$output" != *"SECRET"* && "$output" != *"storage.example"* ]]
}

@test "a rate limit is named as one" {
  _page 1 1 1000 1 "$NEW"
  echo 1 > "$FIX/fails-1000"
  echo 'gh: You have exceeded a secondary rate limit (HTTP 403)' > "$FIX/stderr"
  _collect
  [[ "$output" == *"(HTTP 403, rate limit)"* ]]
}

@test "a run that was already looked up is not asked about again for the second read" {
  BRANCH=topic _page 1 1 1000 1 "$NEW"
  echo 3 > "$FIX/fails-1000"
  COLLECT_ATTEMPTS=3 _collect
  [ "$(cat "$COLLECT_STATS_FILE")" = "1 0 0 0 0" ]
  [ "$(grep -c 'actions/runs/7' "$FIX/gh.log")" -eq 1 ]
}

@test "a page that fails once is read again, and both pages count once" {
  _page 1 100 1000 1 "$NEW"
  _page 2 1 2000 1 "$NEW"
  echo 1 > "$FIX/page-2.fails"
  COLLECT_ATTEMPTS=3 _collect
  [ "$(cat "$COLLECT_STATS_FILE")" = "2 0 0 0 0" ]
  [ "$(grep -c 'per_page=100&page=1$' "$FIX/gh.log")" -eq 1 ]
}

@test "a listing that failed every try is read again at the end" {
  _page 1 1 1000 1 "$NEW"
  printf '1\n1\n1\n' > "$FIX/page-1.fails"
  COLLECT_ATTEMPTS=3 _collect
  [[ "$output" == *"listing 1 repositories that failed once more"* ]]
  [ "$(cat "$COLLECT_STATS_FILE")" = "1 0 0 0 0" ]
}

@test "a listing that fails both times still makes the collection incomplete" {
  _page 1 1 1000 1 "$NEW"
  : > "$FIX/page-1.fails"
  COLLECT_ATTEMPTS=3 _collect
  [ "$(cat "$COLLECT_STATS_FILE")" = "0 1 0 0 0" ]
  [ "$(grep -c 'per_page=100&page=1$' "$FIX/gh.log")" -eq 6 ]
}

@test "a page that takes too long is named as timed out" {
  echo 124 > "$FIX/page-1.fails"
  _collect
  [[ "$output" == *"(page 1: timed out)"* ]]
  [ "$(cat "$COLLECT_STATS_FILE")" = "0 1 0 0 0" ]
}
