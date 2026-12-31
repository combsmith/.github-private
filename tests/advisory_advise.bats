#!/usr/bin/env bats
# Tests for the advisory reads' command (#3088, part of epic #3083):
# scripts/advisory/advise.py.
#
# The cases are in tests/advisory/test_advise.py, one class to a rule, and each
# class is one test here. No network: every reader is asked through a stand-in
# transport, and the one run of the real command below has no key to ask with.
# Needs python3 and nothing installed. Run:
#   scripts/test-local.sh tests/advisory_advise.bats

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  PY="${REPO_ROOT}/scripts/advisory/advise.py"
  CASES="${REPO_ROOT}/tests/advisory/test_advise.py"
}

# Runs one class of cases; its output is shown only when it fails.
rule() {
  run python3 -B "$CASES" "$1"
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "advise: a path asks its own readers and writes a Result for each" {
  rule PathsAndFiles
}

@test "advise: Azure and Bedrock are asked at the same time" {
  rule SameTime
}

@test "advise: a background response is polled, cancelled when late, and always deleted" {
  rule Background
}

@test "advise: a rate limit that billed nothing is retried once, after up to 90 s" {
  rule RateLimit
}

@test "advise: the fallback is asked only where its first bought nothing" {
  rule Fallback
}

@test "advise: no key, a prompt too large and no budget each skip a reader" {
  rule Skipped
}

@test "advise: a reader that raises is its own loss" {
  rule Raises
}

@test "advise: the command ends within 25 minutes, whatever hangs" {
  rule Time
}

@test "advise: a key goes to its own host, and the log holds codes and counts" {
  rule KeysAndLog
}

@test "advise: cost.json holds the worst case until the end" {
  rule CostFile
}

@test "advise: a diff over the limit is read in parts, and one Result holds them all" {
  rule Parts
}

@test "advise: no sequence of parts passes a ceiling, and cost.json never understates" {
  rule PartsMoney
}

@test "advise: a part is asked about only while enough of the turn is left" {
  rule PartsTime
}

@test "advise: the fallback takes over only a part that billed nothing" {
  rule PartsFallback
}

@test "advise: every class of cases is run by a test above" {
  diff <(sed -n '/^class Long(/d; s/^class \([A-Za-z]*\)(\(Case\|Long\)):$/\1/p' "$CASES" | sort) \
       <(sed -n 's/^  rule \([A-Za-z]*\)$/\1/p' "$BATS_TEST_FILENAME" | sort)
}

@test "advise: the command as the caller runs it, with no key" {
  printf 'diff --git a/x b/x\n' > "$BATS_TEST_TMPDIR/diff"
  run env -u ADVISORY_AZURE_KEY -u ADVISORY_BEDROCK_KEY python3 "$PY" --path deep --effort critical \
    --rules /dev/null --diff "$BATS_TEST_TMPDIR/diff" --out "$BATS_TEST_TMPDIR/out"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'reason=no_key' <<< "$output")" -eq 3 ]
  [ "$(jq -r .reason "$BATS_TEST_TMPDIR"/out/advice.*.json | sort -u)" = no_key ]
  jq -e '.final and .asks == 0 and .cost_usd == 0' "$BATS_TEST_TMPDIR/out/cost.json"
}

@test "advise: an unknown path is refused" {
  run python3 "$PY" --path triage --effort critical --rules /dev/null --diff /dev/null --out "$BATS_TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  [ ! -e "$BATS_TEST_TMPDIR/out" ]
}
