#!/usr/bin/env bats
# The advisory reads stop for the day at a dollar ceiling (#3090, part of epic #3083,
# ADR-0026): scripts/advisory/day_spend.py, and what scripts/lib/advisory-reads.sh and
# scripts/advisory/advise.py do with its answer.
#
# Each test runs advisory_reads_run with the real scripts, from a copy in which the
# transport's client is a stand-in that notes who was asked, and with a stubbed `gh` that
# serves the artifacts under $API. No network and no key.
# Run: scripts/test-local.sh tests/test_advisory_day_spend.bats
#
# A single-path review's worst case is 2.04 (kimi) + 1.139995 (kimiazure) = 3.179995.

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  export API="$BATS_TEST_TMPDIR/api" GH_LOG="$BATS_TEST_TMPDIR/gh.log" ASKED="$BATS_TEST_TMPDIR/asked"
  export GITHUB_REPOSITORY=combsmith/agents
  export ADVISORY_READS_DIR="$BATS_TEST_TMPDIR/reads" PR_REVIEW_ADVISORY_READS=shadow
  export PR_REVIEW_DEADLINE_EPOCH=$(($(date +%s) + 86400)) # the job has time for the reads (#3147)
  export ADVISORY_AZURE_KEY=azure-secretvalue ADVISORY_BEDROCK_KEY=bedrock-secretvalue
  unset PR_REVIEW_ADVISORY_DAY_USD
  LIST="repos/combsmith/agents/actions/artifacts?name=advisory-reads&per_page=100&page="
  mkdir -p "$API/zip" "$BATS_TEST_TMPDIR/bin" "$BATS_TEST_TMPDIR/repo"
  : > "$GH_LOG"; : > "$ASKED"
  cp -R "$REPO_ROOT/scripts" "$REPO_ROOT/config" "$REPO_ROOT/prompts" "$BATS_TEST_TMPDIR/repo/"
  CONFIG="$BATS_TEST_TMPDIR/repo/config/advisory-readers.json"
  cat >> "$BATS_TEST_TMPDIR/repo/scripts/advisory/transport.py" <<'PY'


class Live:
    def __init__(self, host, key, seconds):
        self.host = host

    def send(self, request):
        import os
        with open(os.environ["ASKED"], "a") as log:
            log.write(self.host + "\n")
        return {"status": 500, "headers": {}, "body": None}
PY
  cat > "$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_LOG"
env | grep -q 'secretvalue' && echo "LEAK" >> "$GH_LOG"
case "$2" in
  repos/combsmith/example) echo public ;;
  */contents/*) echo rules ;;
  */actions/artifacts\?*)
    page="${2##*&page=}"
    if [ -e "$API/page.$page" ]; then cat "$API/page.$page"; else echo '{"message":"Server Error"}'; exit 1; fi ;;
  */actions/artifacts/*/zip)
    id="${2%/zip}"; id="${id##*/}"
    if [ -e "$API/zip/$id" ]; then cat "$API/zip/$id"; else echo '{"message":"Gone"}'; exit 1; fi ;;
esac
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  printf 'diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -0,0 +1 @@\n+x\n' > "$BATS_TEST_TMPDIR/diff"
  # Both edges of the UTC day.
  TODAY="$(date -u +%Y-%m-%d)T00:00:00Z"
  YESTERDAY="$(date -u -d yesterday +%Y-%m-%d)T23:59:59Z"
}

# page <number> <total_count> [<id>=<created_at>...]
page() {
  local n="$1" total="$2"; shift 2
  printf '%s\n' "$@" | jq -Rn --argjson total "$total" '{total_count: $total, artifacts: [inputs
    | select(. != "") | split("=") | {id: (.[0] | tonumber), name: "advisory-reads", expired: false, created_at: .[1]}]}' \
    > "$API/page.$n"
}

# artifact <id> <text of cost.json> [<text of a second PR's cost.json>]
artifact() {
  python3 - "$API/zip/$1" "${@:2}" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as held:
    for n, text in enumerate(sys.argv[2:]):
        held.writestr("combsmith/.github-private/%d/sha/advice.kimi.json" % n, "{}")
        held.writestr("combsmith/.github-private/%d/sha/cost.json" % n, text)
PY
}

# cost <usd or null>: a cost.json whose one read, by kimi, cost that.
cost() { printf '{"final":true,"cost_usd":%s,"readers":{"kimi":{"family":"bedrock","asks":1,"cost_usd":%s}}}' "$1" "$1"; }

# reads [<PR number>]: one review's advisory step.
reads() {
  OUT="$ADVISORY_READS_DIR/combsmith/example/${1:-17}/abc"
  run bash -c '
    set -euo pipefail
    classify_triage_type() { echo logic; }
    emit_token_record() { :; }
    DEEP_TIMEOUT_SEC=2400 # engine.sh sets it
    source "$1/scripts/lib/advisory-reads.sh"
    advisory_reads_init
    advisory_reads_run "https://github.com/combsmith/example/pull/$2" abc main "{\"escalate\":false,\"risk\":\"LOW\"}" "$3"
    echo "THE REVIEW GOES ON"' _ "$BATS_TEST_TMPDIR/repo" "${1:-17}" "$BATS_TEST_TMPDIR/diff"
  echo "$output" >&2
  SAID="$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"THE REVIEW GOES ON"* ]]
  run ! grep LEAK "$GH_LOG"
}

was_asked() { [ -s "$ASKED" ]; [ "$(jq -r .reason "$OUT/advice.kimi.json")" = transport ]; }

# not_asked <reason>: nobody was asked, and every Result says why.
not_asked() {
  [ ! -s "$ASKED" ]
  [ "$(jq -r .reason "$OUT"/advice.*.json)" = "$(printf '%s\n%s' "$1" "$1")" ]
  [ "$(jq -r .cost_usd "$OUT/cost.json")" = 0 ] || [ "$(jq -r .cost_usd "$OUT/cost.json")" = 0.0 ]
}

downloads() { grep -c '/zip$' "$GH_LOG" || true; }

# ── The sum ──────────────────────────────────────────────────────────────────

@test "day: under the ceiling the readers are asked, and only this feature's artifacts are listed" {
  page 1 2 "11=$TODAY" "10=$TODAY"
  artifact 11 "$(cost 1.5)"; artifact 10 "$(cost 0)"
  reads
  was_asked
  [ "$(grep 'actions/artifacts?' "$GH_LOG")" = "api ${LIST}1" ]
}

@test "day: no artifact today is a day with nothing spent" {
  page 1 0
  reads
  was_asked
}

@test "day: exactly at the ceiling is asked, a millionth over is not" {
  page 1 1 "11=$TODAY"
  artifact 11 "$(cost 46.820005)"
  reads
  was_asked
  : > "$ASKED"; rm -rf "$ADVISORY_READS_DIR"*
  artifact 11 "$(cost 46.820006)"
  reads
  not_asked budget
}

@test "day: every PR's cost.json in every artifact counts" {
  page 1 2 "11=$TODAY" "10=$TODAY"
  artifact 11 "$(cost 16)" "$(cost 16)"; artifact 10 "$(cost 16)"
  reads
  not_asked budget
}

@test "day: a null cost counts as that read's worst case" {
  page 1 1 "11=$TODAY"
  export PR_REVIEW_ADVISORY_DAY_USD=5.219995   # 2.04 + 3.179995
  artifact 11 "$(cost null)"
  reads
  was_asked
  : > "$ASKED"; rm -rf "$ADVISORY_READS_DIR"*
  export PR_REVIEW_ADVISORY_DAY_USD=5.219994
  reads
  not_asked budget
}

@test "day: a null cost of a reader the config does not have cannot be counted" {
  page 1 1 "11=$TODAY"
  artifact 11 '{"cost_usd":null,"readers":{"gone":{"asks":1,"cost_usd":null}}}'
  reads
  not_asked budget_unreadable
}

@test "day: a review before this one in the same job counts, though it is not uploaded yet" {
  page 1 0
  mkdir -p "$ADVISORY_READS_DIR/combsmith/.github-private/1/sha"
  cost 47 > "$ADVISORY_READS_DIR/combsmith/.github-private/1/sha/cost.json"
  reads
  not_asked budget
}

# ── The pages ────────────────────────────────────────────────────────────────

@test "day: a second page is read and counts" {
  page 1 2 "11=$TODAY"; page 2 2 "10=$TODAY"
  artifact 11 "$(cost 24)"; artifact 10 "$(cost 24)"
  reads
  not_asked budget
  [ "$(downloads)" -eq 2 ]
}

@test "day: paging stops at the first artifact older than today, which is not downloaded" {
  page 1 500 "11=$TODAY" "10=$YESTERDAY"
  artifact 11 "$(cost 1)"; artifact 10 "$(cost 49)"
  reads
  was_asked
  [ "$(downloads)" -eq 1 ]
  run ! grep 'page=2' "$GH_LOG"
}

@test "day: an artifact on two pages, as when one was added meanwhile, counts once" {
  page 1 2 "11=$TODAY"; page 2 3 "11=$TODAY" "10=$TODAY"
  artifact 11 "$(cost 24)"; artifact 10 "$(cost 1)"
  reads
  was_asked
  [ "$(downloads)" -eq 2 ]
}

@test "day: a second PR in the same job downloads no artifact again" {
  page 1 1 "11=$TODAY"
  artifact 11 "$(cost 1)"
  reads 17
  reads 18
  was_asked
  [ "$(downloads)" -eq 1 ]
  # What it keeps is beside the uploaded directory, never in it.
  [ "$(find "$ADVISORY_READS_DIR" -type f ! -name 'advice.*' ! -name cost.json | wc -l)" -eq 0 ]
}

# ── What cannot be read ──────────────────────────────────────────────────────

@test "day: an API error on the list, or on a later page, asks nobody" {
  reads
  not_asked budget_unreadable
  rm -rf "$ADVISORY_READS_DIR"*
  page 1 2 "11=$TODAY"
  artifact 11 "$(cost 1)"
  reads
  not_asked budget_unreadable
}

@test "day: a page that ends the list early asks nobody" {
  page 1 2 "11=$TODAY"; page 2 2
  artifact 11 "$(cost 1)"
  reads
  not_asked budget_unreadable
}

@test "day: a list that is not the one expected asks nobody" {
  for said in '' 'null' '[]' '{}' '{"total_count":1}' '{"total_count":1,"artifacts":[{}]}' \
      '{"total_count":1,"artifacts":[{"id":"11/../12","created_at":"2026-12-29T00:00:00Z"}]}' \
      '{"total_count":1,"artifacts":[{"id":11,"created_at":"today"}]}'; do
    echo "said: $said" >&2
    printf '%s' "$said" > "$API/page.1"
    rm -rf "$ADVISORY_READS_DIR"*
    reads
    not_asked budget_unreadable
  done
}

@test "day: an artifact that cannot be downloaded or read asks nobody" {
  page 1 1 "11=$TODAY"
  reads
  not_asked budget_unreadable
  for said in 'not json' '[]' '{}' '{"cost_usd":1}' "$(cost '"1"')" "$(cost -1)" "$(cost NaN)" "$(cost true)" \
      '{"cost_usd":1,"readers":{"kimi":{}}}'; do
    echo "said: $said" >&2
    artifact 11 "$said"
    rm -rf "$ADVISORY_READS_DIR"*
    reads
    not_asked budget_unreadable
  done
  echo 'not a zip' > "$API/zip/11"
  rm -rf "$ADVISORY_READS_DIR"*
  reads
  not_asked budget_unreadable
}

@test "day: an artifact with a review that has no cost.json asks nobody" {
  page 1 1 "11=$TODAY"
  python3 - "$API/zip/11" "$(cost 1)" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as held:
    held.writestr("o/r/1/sha/cost.json", sys.argv[2])
    held.writestr("o/r/2/sha/advice.kimi.json", "{}")
PY
  reads
  not_asked budget_unreadable
}

@test "day: no repository to look in asks nobody" {
  unset GITHUB_REPOSITORY
  reads
  not_asked budget_unreadable
}

# ── The ceiling ──────────────────────────────────────────────────────────────

@test "day: the ceiling is the config's, until the variable replaces it" {
  page 1 1 "11=$TODAY"
  artifact 11 "$(cost 10)"
  jq '.ceiling_usd_per_day = 13' "$CONFIG" > "$CONFIG.new" && mv "$CONFIG.new" "$CONFIG"
  reads
  not_asked budget
  rm -rf "$ADVISORY_READS_DIR"*
  export PR_REVIEW_ADVISORY_DAY_USD=13.5
  reads
  was_asked
}

@test "day: 0 and 500 are ceilings, and 0 needs no look at the day" {
  page 1 1 "11=$TODAY"
  artifact 11 "$(cost 496)"
  export PR_REVIEW_ADVISORY_DAY_USD=500
  reads
  was_asked
  : > "$ASKED"; : > "$GH_LOG"; rm -rf "$ADVISORY_READS_DIR"*
  export PR_REVIEW_ADVISORY_DAY_USD=0
  reads
  not_asked budget
  run ! grep 'actions/artifacts' "$GH_LOG"
}

@test "day: a variable that is not a number from 0 to 500 asks nobody, with a warning" {
  page 1 0
  for bad in abc -1 500.01 501 1000 NaN Infinity 1e2 '$50' '50 ' ' ' '5,0' '٥' $'50\n'; do
    echo "bad: $bad" >&2
    export PR_REVIEW_ADVISORY_DAY_USD="$bad"
    rm -rf "$ADVISORY_READS_DIR"*
    reads
    not_asked budget_unreadable
    [[ "$SAID" == *"::warning::"*"PR_REVIEW_ADVISORY_DAY_USD is not a number from 0 to 500"* ]]
  done
}

# ── When it is not needed ────────────────────────────────────────────────────

@test "day: with no key nothing is looked up, and the Results still say no_key" {
  unset ADVISORY_AZURE_KEY ADVISORY_BEDROCK_KEY
  reads
  not_asked no_key
  run ! grep 'actions/artifacts' "$GH_LOG"
}

# ── The workflow ─────────────────────────────────────────────────────────────

@test "day: the workflow passes the repository variable to the review step" {
  run python3 -c 'import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["review"]["steps"]
print(next(s for s in steps if s.get("name") == "Review each PR (cascade)")["env"]["PR_REVIEW_ADVISORY_DAY_USD"])' \
    "$REPO_ROOT/.github/workflows/pr-review.yml"
  [ "$output" = "\${{ vars.PR_REVIEW_ADVISORY_DAY_USD }}" ]
}

@test "day: the review model is not given the variable" {
  run bash -c 'source "$1/scripts/lib/advisory-reads.sh"
    export PR_REVIEW_ADVISORY_DAY_USD=5; advisory_reads_init; env' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  # Not its bare name, which bash leaves in `_`.
  [[ "$output" == *"PATH="* ]]
  [[ "$output" != *PR_REVIEW_ADVISORY_DAY_USD=* ]]
}
