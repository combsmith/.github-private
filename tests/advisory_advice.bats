#!/usr/bin/env bats
# Tests for the advisory reads' prompt and parser (#3087, part of epic #3083):
# scripts/advisory/advice.py and prompts/pr-review/advisory-reader.md.
#
# The cases are in tests/advisory/test_advice.py, one class to a rule, and each
# class is one test here. No network: every answer is written out in the case.
# Needs python3 and nothing installed. Run:
#   scripts/test-local.sh tests/advisory_advice.bats

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  PY="${REPO_ROOT}/scripts/advisory/advice.py"
  CASES="${REPO_ROOT}/tests/advisory/test_advice.py"
}

# Runs one class of cases; its output is shown only when it fails.
rule() {
  run python3 -B "$CASES" "$1"
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "advice: the prompt is the instruction, and the rules and the diff between coded markers" {
  rule Prompt
}

@test "advice: a fake marker in the diff does not hold the review's code" {
  rule FakeMarker
}

@test "advice: the instruction asks for the seven fields the parser takes, and for no severity" {
  rule Instruction
}

@test "advice: a clean read is completed with no findings" {
  rule CleanRead
}

@test "advice: findings are kept, and one off the change is dropped and counted" {
  rule Findings
}

@test "advice: the changed paths come from the diff's headers, never from a hunk" {
  rule ChangedPaths
}

@test "advice: a diff over the limit is split into parts that fit, with no changed line lost or renumbered" {
  rule Split
}

@test "advice: the files of a long diff are put in the order they matter" {
  rule Ordered
}

@test "advice: an answer cut short is no read" {
  rule CutShort
}

@test "advice: a content filter's refusal is told apart" {
  rule ContentFilter
}

@test "advice: another model's answer is no read" {
  rule AnotherModel
}

@test "advice: broken JSON is no read" {
  rule BrokenJson
}

@test "advice: a finding badly formed in a small way is repaired and counted" {
  rule Repaired
}

@test "advice: a finding that cannot be used is dropped and counted, and the others stay" {
  rule Dropped
}

@test "advice: an answer that is no read has a code that says why" {
  rule Faults
}

@test "advice: a host's fault has a code from the list" {
  rule HostFault
}

@test "advice: a cost not known is null, never 0" {
  rule Cost
}

@test "advice: a reader not asked has its reason" {
  rule NotAsked
}

@test "advice: every class of cases is run by a test above" {
  diff <(sed -n 's/^class \([A-Za-z]*\)(Case):$/\1/p' "$CASES" | sort) \
       <(sed -n 's/^  rule \([A-Za-z]*\)$/\1/p' "$BATS_TEST_FILENAME" | sort)
}

@test "advice: it imports the standard library alone, and nothing that reaches a network" {
  run python3 -B - "$PY" <<'PYTHON'
import ast, sys
tree = ast.parse(open(sys.argv[1], encoding="utf-8").read())
names = {a.name for n in ast.walk(tree) if isinstance(n, ast.Import) for a in n.names}
names |= {"." * n.level + (n.module or "") for n in ast.walk(tree) if isinstance(n, ast.ImportFrom)}
other = sorted(names - {"__future__", "json", "pathlib", "re", "secrets"})
print("not expected:", other)
sys.exit(1 if other or not names else 0)
PYTHON
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "advice: _vanishes agrees with handover.cleaned on every code point" {
  run python3 -B - "$REPO_ROOT/scripts/advisory" <<'PYTHON'
import sys
sys.path.insert(0, sys.argv[1])
import advice, handover
bad = [hex(i) for i in range(0x110000) if advice._vanishes(chr(i)) != (handover.cleaned(chr(i)) == "")]
print("disagree on:", bad[:20])
sys.exit(1 if bad else 0)
PYTHON
  echo "$output"
  [ "$status" -eq 0 ]
}
