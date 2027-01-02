#!/usr/bin/env bats
# An advisory reader reads a PR once, and again only after a large change (#3240, part of
# epic #3083): scripts/advisory/last_reads.py, and what scripts/lib/advisory-reads.sh and
# scripts/advisory/advise.py do with its answer.
#
# Each test runs advisory_reads_run with the real scripts, from a copy in which the
# transport's client is a stand-in that notes who was asked, and with a stubbed `gh` that
# serves the artifacts and the old diffs under $API. No network and no key.
# Run: scripts/test-local.sh tests/test_advisory_last_reads.bats

bats_require_minimum_version 1.5.0

OLD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
MID=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
NOW=cccccccccccccccccccccccccccccccccccccccc

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  export API="$BATS_TEST_TMPDIR/api" GH_LOG="$BATS_TEST_TMPDIR/gh.log" ASKED="$BATS_TEST_TMPDIR/asked"
  export GITHUB_REPOSITORY=combsmith/agents
  export ADVISORY_READS_DIR="$BATS_TEST_TMPDIR/reads" PR_REVIEW_ADVISORY_READS=shadow
  export PR_REVIEW_DEADLINE_EPOCH=$(($(date +%s) + 86400)) # the job has time for the reads (#3147)
  export ADVISORY_AZURE_KEY=azure-secretvalue ADVISORY_BEDROCK_KEY=bedrock-secretvalue
  unset PR_REVIEW_ADVISORY_DAY_USD
  ESCALATE=false BASE=main
  mkdir -p "$API/zip" "$API/compare" "$BATS_TEST_TMPDIR/bin" "$BATS_TEST_TMPDIR/repo"
  : > "$GH_LOG"; : > "$ASKED"
  echo '{"total_count":0,"artifacts":[]}' | tee "$API/day" > "$API/list"
  cp -R "$REPO_ROOT/scripts" "$REPO_ROOT/config" "$REPO_ROOT/prompts" "$BATS_TEST_TMPDIR/repo/"
  CONFIG="$BATS_TEST_TMPDIR/repo/config/advisory-readers.json"
  cat >> "$BATS_TEST_TMPDIR/repo/scripts/advisory/transport.py" <<'PY'


class Live:
    def __init__(self, host, key, seconds):
        self.host = host

    def send(self, request):
        import os
        with open(os.environ["ASKED"], "a") as log:
            log.write(("bedrock" if "bedrock" in self.host else "azure") + "\n")
        return {"status": 500, "headers": {}, "body": None}
PY
  cat > "$BATS_TEST_TMPDIR/bin/gh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_LOG"
env | grep -q 'secretvalue' && echo "LEAK" >> "$GH_LOG"
serve() { if [ -e "$1" ]; then cat "$1"; else echo '{"message":"Server Error"}'; exit 1; fi; }
for arg in "$@"; do
  case "$arg" in
    repos/combsmith/example) echo public ;;
    */contents/*) echo rules ;;
    */actions/artifacts\?name=advisory-reads\&*) serve "$API/day" ;;
    */actions/artifacts\?name=advisory-read-combsmith-example-17\&*) serve "$API/list" ;;
    */actions/artifacts/*/zip) id="${arg%/zip}"; serve "$API/zip/${id##*/}" ;;
    repos/combsmith/example/compare/*...*) serve "$API/compare/${arg##*...}" ;;
  esac
done
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

# file <path> <first> <last> [<word>] — one new file's diff, its lines numbered.
file() {
  printf 'diff --git a/%s b/%s\n--- /dev/null\n+++ b/%s\n@@ -0,0 +1,%d @@\n' "$1" "$1" "$1" $(($3 - $2 + 1))
  seq -f "+${4:-line} %g" "$2" "$3"
}

now() { cat > "$BATS_TEST_TMPDIR/diff"; }        # the PR's diff now, from stdin
was() { cat > "$API/compare/$1"; }               # the PR's diff at an old head, from stdin

# result <completed|incomplete|failed> [<parts read>] [<head_read>] — an advice.<reader>.json.
result() {
  jq -nc --arg s "$1" --argjson read "${2:-null}" --arg head "${3:-}" '{status: $s,
    reason: (if $s == "completed" then null elif $head != "" then "already_read" else "timed_out" end)}
    + (if $read == null then {} else {parts: {count: 3, read: $read, not_read: []}} end)
    + (if $head == "" then {} else {head_read: $head} end)'
}

# artifact <id> <created_at> <head> [<reader>=<Result>...] — one the PR's earlier job left.
# PR=<owner/name/number> and ORIGIN=<head repository id> change whose it is.
artifact() {
  python3 - "$API/zip/$1" "${PR:-combsmith/example/17}/$3" "${@:4}" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as held:
    held.writestr(sys.argv[2] + "/cost.json", "{}")
    for each in sys.argv[3:]:
        name, text = each.split("=", 1)
        held.writestr("%s/advice.%s.json" % (sys.argv[2], name), text)
PY
  jq --argjson id "$1" --arg at "$2" --argjson head "${ORIGIN:-1}" '.total_count += 1
    | .artifacts += [{id: $id, name: "advisory-read-combsmith-example-17", expired: false, created_at: $at,
                      workflow_run: {id: 5, repository_id: 1, head_repository_id: $head}}]' "$API/list" > "$API/list.new"
  mv "$API/list.new" "$API/list"
}

# reads [<head>] — one review's advisory step.
reads() {
  local head="${1:-$NOW}"
  OUT="$ADVISORY_READS_DIR/combsmith/example/17/$head"
  run bash -c '
    set -euo pipefail
    classify_triage_type() { echo logic; }
    emit_token_record() { echo "TOKEN $*"; }
    DEEP_TIMEOUT_SEC=2400 # engine.sh sets it
    source "$1/scripts/lib/advisory-reads.sh"
    advisory_reads_init
    advisory_reads_run "https://github.com/combsmith/example/pull/17" "$2" "$5" "{\"escalate\":$4,\"risk\":\"LOW\"}" "$3"
    echo "THE REVIEW GOES ON"' _ "$BATS_TEST_TMPDIR/repo" "$head" "$BATS_TEST_TMPDIR/diff" "$ESCALATE" "$BASE"
  echo "$output" >&2
  [ "$status" -eq 0 ]
  [[ "$output" == *"THE REVIEW GOES ON"* ]]
  ! grep LEAK "$GH_LOG" || false
}

# asked <family>... — exactly these hosts were asked, once each.
asked() { [ "$(sort "$ASKED")" = "$(printf '%s\n' "$@" | sort)" ]; }
nobody() { [ ! -s "$ASKED" ]; }

# already <reader> <head> — its Result says that it read that head, at no cost.
already() {
  jq -e --arg r "$1" --arg h "$2" '.reader == $r and .reason == "already_read" and .head_read == $h
    and .findings == [] and .usage.asks == 0' "$OUT/advice.$1.json"
  jq -e --arg r "$1" '.final and .readers[$r].asks == 0 and .readers[$r].cost_usd == 0' "$OUT/cost.json"
}

lists() { grep -c 'name=advisory-read-' "$GH_LOG" || true; }

# ── The rule ─────────────────────────────────────────────────────────────────

@test "once: a PR not read before is asked about, after one list call" {
  file a.sh 1 100 | now
  reads
  asked bedrock
  [ "$(lists)" -eq 1 ]
  ! grep -E '/zip|/compare/' "$GH_LOG" || false
}

@test "once: the same head again, in another job, is not asked, and no old diff is fetched" {
  file a.sh 1 100 | now
  artifact 1 2026-12-30T10:00:00Z "$NOW" "kimi=$(result completed)"
  reads
  nobody
  already kimi "$NOW"
  ! grep '/compare/' "$GH_LOG" || false
}

@test "once: a small push is not asked about; the log has one line with the share, and no token record" {
  file a.sh 1 100 | was "$OLD"
  file a.sh 1 110 | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  reads
  nobody
  already kimi "$OLD"
  [ "$(grep -c "already_read.*$OLD.*changed=9.1%" <<< "$output")" -eq 1 ]
  [[ "$output" != *TOKEN* ]]
  # Nobody is to be asked, so the day's spend is not looked up.
  ! grep 'name=advisory-reads&' "$GH_LOG" || false
}

@test "once: exactly a third is asked about, a line less is not" {
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  file a.sh 1 200 | was "$OLD"
  file a.sh 1 299 | now
  reads
  nobody
  rm -rf "$ADVISORY_READS_DIR"
  file a.sh 1 300 | now
  reads
  asked bedrock
}

@test "once: small pushes add up, since the base is the last head that was read" {
  file a.sh 1 100 | was "$OLD"
  file a.sh 1 130 | was "$MID"
  file a.sh 1 160 | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  # The push between was small: that job asked nobody, and says what had been read.
  artifact 2 2026-12-30T11:00:00Z "$MID" "kimi=$(result incomplete null "$OLD")"
  reads
  asked bedrock
  grep -q "compare/main\.\.\.$OLD" "$GH_LOG"
  ! grep "$MID" "$GH_LOG" || false
}

@test "once: a rewrite is asked about" {
  file a.sh 1 100 before | was "$OLD"
  file a.sh 1 100 after | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  reads
  asked bedrock
}

@test "once: a rebase that leaves the PR's diff as it was is no change" {
  # Other line numbers and blobs, the same lines.
  file a.sh 1 100 | sed 's/^@@ .*/@@ -7,0 +8,100 @@ other/; 1a index 1111111..2222222 100644' | was "$OLD"
  file a.sh 1 100 | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  BASE=release/1.x reads
  nobody
  [[ "$output" == *"changed=0.0%"* ]]
  grep -qF "repos/combsmith/example/compare/release%2F1.x...$OLD" "$GH_LOG"
}

@test "once: the share is a setting" {
  file a.sh 1 100 | was "$OLD"
  file a.sh 1 110 | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  jq '.read_again_share = 0.05' "$CONFIG" > "$CONFIG.new" && mv "$CONFIG.new" "$CONFIG"
  reads
  asked bedrock
}

# ── Each reader by itself ────────────────────────────────────────────────────

@test "reader: a PR read on the single path and now on the deep one is read by Astra alone" {
  file a.sh 1 100 | tee "$API/compare/$OLD" | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)" "kimiazure=$(result incomplete)"
  ESCALATE=true reads
  asked azure
  already kimi "$OLD"
  [ "$(jq -r .reason "$OUT/advice.kimiazure.json")" = not_called ]
  [ "$(jq -r .reason "$OUT/advice.astra.json")" = transport ]
}

@test "reader: Astra's read is found behind newer ones of the single path" {
  file a.sh 1 100 | tee "$API/compare/$OLD" | tee "$API/compare/$MID" | now
  # Listed out of order: the time of creation counts.
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)" "astra=$(result completed)"
  artifact 2 2026-12-30T11:00:00Z "$MID" "kimi=$(result completed)"
  ESCALATE=true reads
  nobody
  already kimi "$MID"
  already astra "$OLD"
}

@test "reader: the artifacts are read newest first, and no further than needed" {
  file a.sh 1 100 | tee "$API/compare/$MID" | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  artifact 2 2026-12-30T11:00:00Z "$MID" "kimi=$(result completed)"
  reads
  nobody
  already kimi "$MID"
  [ "$(grep -c '/zip' "$GH_LOG")" -eq 1 ]
}

@test "reader: a Result with no answer does not count, and one before it does" {
  file a.sh 1 100 | tee "$API/compare/$OLD" | now
  artifact 2 2026-12-30T11:00:00Z "$MID" "kimi=$(result incomplete)" "kimiazure=$(result failed 0)"
  reads
  asked bedrock
  : > "$ASKED"; rm -rf "$ADVISORY_READS_DIR"
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  reads
  nobody
  already kimi "$OLD"
}

@test "reader: a partial read counts where one part was read" {
  file a.sh 1 100 | tee "$API/compare/$OLD" | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result incomplete 1)"
  reads
  nobody
  already kimi "$OLD"
}

@test "reader: what Kimi's fallback read, Kimi has read" {
  file a.sh 1 100 | tee "$API/compare/$OLD" | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result incomplete)" "kimiazure=$(result completed)"
  reads
  nobody
  already kimi "$OLD"
}

@test "reader: a head read before in the same job counts, though it is not uploaded yet" {
  file a.sh 1 100 | tee "$API/compare/$OLD" | now
  mkdir -p "$ADVISORY_READS_DIR/combsmith/example/17/$OLD"
  result completed > "$ADVISORY_READS_DIR/combsmith/example/17/$OLD/advice.kimi.json"
  echo '{"final":true,"cost_usd":0.1,"readers":{}}' > "$ADVISORY_READS_DIR/combsmith/example/17/$OLD/cost.json"
  reads
  nobody
  already kimi "$OLD"
}

@test "reader: one that has read keeps that reason when the day's ceiling stops another" {
  file a.sh 1 100 | tee "$API/compare/$OLD" | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  PR_REVIEW_ADVISORY_DAY_USD=1 ESCALATE=true reads
  nobody
  already kimi "$OLD"
  [ "$(jq -r .reason "$OUT/advice.astra.json")" = budget ]
  [ "$(jq -r .reason "$OUT/advice.kimiazure.json")" = not_called ]
}

@test "reader: the fallback of a reader that has read is not called, even with no key of its own" {
  unset ADVISORY_AZURE_KEY
  file a.sh 1 100 | tee "$API/compare/$OLD" | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  reads
  nobody
  already kimi "$OLD"
  [ "$(jq -r .reason "$OUT/advice.kimiazure.json")" = not_called ]
}

# ── What counts as code ──────────────────────────────────────────────────────

@test "code: tests, docs and Markdown are left out" {
  { file scripts/a.sh 1 100; file tests/a.bats 1 10; } | was "$OLD"
  { file scripts/a.sh 1 100; file tests/a.bats 1 900; file docs/b.txt 1 900; file prompts/c.md 1 900; } | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  reads
  nobody
  [[ "$output" == *"changed=0.0%"* ]]
}

@test "code: a large change of it counts, however many docs stay as they were" {
  { file scripts/a.sh 1 10; file docs/b.md 1 900; } | was "$OLD"
  { file scripts/a.sh 1 90; file docs/b.md 1 900; } | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  reads
  asked bedrock
}

@test "code: a PR with none is measured by all its files" {
  file docs/b.md 1 100 | was "$OLD"
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  file docs/b.md 1 104 | now
  reads
  nobody
  rm -rf "$ADVISORY_READS_DIR"
  file docs/b.md 1 400 | now
  reads
  asked bedrock
}

@test "code: a line that looks like a file's header is counted" {
  { file a.sql 1 2; printf '%s\n' '+++ plus' '--- minus'; } | was "$OLD"
  file a.sql 1 2 | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  reads
  asked bedrock # 2 of 4 lines
}

# ── A memory that cannot be read ─────────────────────────────────────────────

@test "unreadable: a list that fails, or is not one, asks the reader, with a warning" {
  file a.sh 1 100 | now
  for list in '' '{}' 'not json' '{"artifacts":[7]}'; do
    : > "$ASKED"; rm -rf "$ADVISORY_READS_DIR"
    if [ -n "$list" ]; then echo "$list" > "$API/list"; else rm "$API/list"; fi
    reads
    asked bedrock
    [[ "$output" == *"::warning::[advisory]"* ]]
  done
}

@test "unreadable: an artifact that cannot be read asks the readers not found in a newer one" {
  file a.sh 1 100 | tee "$API/compare/$OLD" | tee "$API/compare/$MID" | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "astra=$(result completed)"
  artifact 2 2026-12-30T11:00:00Z "$MID" "kimi=$(result completed)"
  echo "no zip" > "$API/zip/1"
  ESCALATE=true reads
  asked azure
  already kimi "$MID"

  : > "$ASKED"; rm -rf "$ADVISORY_READS_DIR"
  rm "$API/zip/2"
  reads
  asked bedrock
}

@test "unreadable: a Result that is no JSON object asks the reader" {
  file a.sh 1 100 | tee "$API/compare/$OLD" | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=[1]"
  reads
  asked bedrock
}

@test "unreadable: an old diff that cannot be fetched asks the reader" {
  file a.sh 1 100 | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  reads
  asked bedrock
}

@test "unreadable: one reader's old diff that cannot be fetched does not have the other asked" {
  file a.sh 1 100 | tee "$API/compare/$OLD" | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "astra=$(result completed)"
  artifact 2 2026-12-30T11:00:00Z "$MID" "kimi=$(result completed)"
  ESCALATE=true reads
  asked bedrock
  already astra "$OLD"
}

@test "unreadable: an artifact of a fork's run, of another PR, or expired is not believed" {
  file a.sh 1 100 | tee "$API/compare/$OLD" | now
  ORIGIN=2 artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  # The name joins owner and repository with a dash, so two PRs can share one.
  PR=combsmith-example/x/17 artifact 2 2026-12-30T11:00:00Z "$OLD" "kimi=$(result completed)"
  artifact 3 2026-12-30T12:00:00Z "$OLD" "kimi=$(result completed)"
  jq '.artifacts[2].expired = true' "$API/list" > "$API/list.new" && mv "$API/list.new" "$API/list"
  reads
  asked bedrock
  ! grep -E '/(1|3)/zip' "$GH_LOG" || false
}

@test "unreadable: with no key nothing is looked up" {
  file a.sh 1 100 | now
  unset ADVISORY_AZURE_KEY ADVISORY_BEDROCK_KEY
  reads
  [ "$(lists)" -eq 0 ]
  [[ "$output" != *"could not be read"* ]]
}

# ── What the review says ─────────────────────────────────────────────────────

@test "said: the posted line says who read it before, not that the read is missing" {
  file a.sh 1 100 | tee "$API/compare/$OLD" | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  ESCALATE=true reads
  echo '{"decision":"approve","findings":[],"body":"Fine."}' > "$BATS_TEST_TMPDIR/verdict"
  python3 -B "$REPO_ROOT/scripts/advisory/handover.py" credit --results "$OUT" --verdict "$BATS_TEST_TMPDIR/verdict"
  run jq -r .body "$BATS_TEST_TMPDIR/verdict"
  echo "$output"
  [[ "$output" == *"Read before, and not again since too little has changed: kimi (at \`${OLD:0:10}\`)."* ]]
  [[ "$output" == *"Not read: astra (transport)"* ]]
  [[ "$output" != *"kimi (already_read)"* ]]
  [[ "$output" != *"kimiazure"* ]]
}

@test "said: where every reader read it before, the line does not say that no reader did" {
  file a.sh 1 100 | tee "$API/compare/$OLD" | now
  artifact 1 2026-12-30T10:00:00Z "$OLD" "kimi=$(result completed)"
  reads
  echo '{"decision":"approve","findings":[],"body":"Fine."}' > "$BATS_TEST_TMPDIR/verdict"
  python3 -B "$REPO_ROOT/scripts/advisory/handover.py" credit --results "$OUT" --verdict "$BATS_TEST_TMPDIR/verdict"
  [ "$(jq -r .body "$BATS_TEST_TMPDIR/verdict" | tail -n 1)" = \
    "_Advisory reads: Read before, and not again since too little has changed: kimi (at \`${OLD:0:10}\`)._" ]
}

# ── The PR's own artifact ────────────────────────────────────────────────────

memory_name() { bash -c 'source "$1/scripts/lib/advisory-reads.sh"; advisory_reads_memory_name' _ "$REPO_ROOT"; }

@test "memory: a job that read exactly one PR names its artifact, and any other job does not" {
  [ -z "$(memory_name)" ]
  mkdir -p "$ADVISORY_READS_DIR/combsmith/.github-private/17/$OLD" "$ADVISORY_READS_DIR/combsmith/.github-private/17/$NOW"
  [ "$(memory_name)" = advisory-read-combsmith-.github-private-17 ]
  mkdir -p "$ADVISORY_READS_DIR/combsmith/example/9/$OLD"
  [ -z "$(memory_name)" ]
}

@test "memory: the workflow uploads the same directory a second time, under that name, for 30 days" {
  local wf name reads
  wf="$(python3 -c 'import json,sys,yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1])), default=str))' "$REPO_ROOT/.github/workflows/pr-review.yml")"
  name="$(jq -c '.jobs.review.steps[] | select(.id == "advisory-memory")' <<< "$wf")"
  reads="$(jq -c '.jobs.review.steps[] | select(.with.name? == "advisory-reads") | .with | del(.name)' <<< "$wf")"
  jq -e '.if == "always()" and .["continue-on-error"] == true' <<< "$name"
  jq -e --argjson reads "$reads" '.jobs.review.steps[] | select(.with.name? == "${{ steps.advisory-memory.outputs.name }}")
    | (.with | del(.name)) == $reads and .["continue-on-error"] == true
      and .if == "always() && steps.advisory-memory.outputs.name != '"''"'"' <<< "$wf"

  mkdir -p "$ADVISORY_READS_DIR/combsmith/example/17/$OLD"
  export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github-output"
  (cd "$REPO_ROOT" && bash -e -c "$(jq -r .run <<< "$name")")
  grep -qx 'name=advisory-read-combsmith-example-17' "$GITHUB_OUTPUT"
}
