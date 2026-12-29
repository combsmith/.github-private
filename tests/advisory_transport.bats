#!/usr/bin/env bats
# Tests for the advisory reads' transport (#3085, part of epic #3083):
# scripts/advisory/transport.py, a port of software-factory's adapters/azure.py.
#
# The cases are in tests/advisory/test_transport.py, one class to a rule, and
# each class is one test here:
#   - the host matches a family's form whole;
#   - Azure gets `api-key`, Bedrock a Bearer token, picked by the host;
#   - Bedrock is asked for a chat completion only, Azure also for a response's
#     create, read, cancel and delete;
#   - no redirect is followed and no proxy is used;
#   - TLS is verified by the file's own context;
#   - a body that JSON would write otherwise than it reads is not sent;
#   - each kind of failure has its own code;
#   - an answer that is not strict JSON of JSON's type is text;
#   - an answer too large, badly framed or past its deadline is refused;
#   - neither the key nor the host appears in an error.
#
# No network: every opener, socket and look-up is a stand-in, and one that is
# not stood in for raises. Needs python3 and nothing installed. Run:
#   scripts/test-local.sh tests/advisory_transport.bats

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  PY="${REPO_ROOT}/scripts/advisory/transport.py"
  CASES="${REPO_ROOT}/tests/advisory/test_transport.py"
}

# Runs one class of cases; its output is shown only when it fails.
rule() {
  run python3 -B "$CASES" "$1"
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "transport: the host must match a family's form whole" {
  rule HostForm
}

@test "transport: the host picks the key's header, api-key or Bearer" {
  rule KeyHeader
}

@test "transport: Bedrock is asked a chat alone, Azure a response's four acts too" {
  rule RequestsAllowed
}

@test "transport: no redirect is followed and no proxy is used" {
  rule NoRedirectNoProxy
}

@test "transport: TLS is verified by the file's own context" {
  rule OwnTls
}

@test "transport: an answer too large, badly framed or past its deadline is refused" {
  rule BoundedAnswer
}

@test "transport: a body JSON would write otherwise than it reads is not sent" {
  rule BodyChecks
}

@test "transport: each kind of failure has its own code" {
  rule FailureCodes
}

@test "transport: an answer that is not strict JSON of JSON's type is text" {
  rule AnswerChecks
}

@test "transport: neither the key nor the host is in any error" {
  rule NothingNamed
}

@test "transport: every class of cases is run by a test above" {
  diff <(sed -n 's/^class \([A-Za-z]*\)(Offline):$/\1/p' "$CASES" | sort) \
       <(sed -n 's/^  rule \([A-Za-z]*\)$/\1/p' "$BATS_TEST_FILENAME" | sort)
}

@test "transport: the header names the source file and its commit" {
  run python3 -B -c 'import ast, sys; print(ast.get_docstring(ast.parse(open(sys.argv[1], encoding="utf-8").read())))' "$PY"
  [ "$status" -eq 0 ]
  [[ "$output" == *"software-factory"*"adapters/azure.py"* ]]
  [[ "$output" == *"edc4a4ad2ba203468f2a7d2d6407e542a8b6852b"* ]]
}

@test "transport: it imports the standard library alone" {
  run python3 -B - "$PY" <<'PYTHON'
import ast, sys
tree = ast.parse(open(sys.argv[1], encoding="utf-8").read())
names = {a.name for n in ast.walk(tree) if isinstance(n, ast.Import) for a in n.names}
names |= {"." * n.level + (n.module or "") for n in ast.walk(tree) if isinstance(n, ast.ImportFrom)}
stdlib = getattr(sys, "stdlib_module_names", {"__future__", "http", "io", "json", "re", "socket", "ssl", "urllib", "time"})
other = sorted(n for n in names if n.split(".")[0] not in stdlib)
print("not of the standard library:", other)
sys.exit(1 if other or not names else 0)
PYTHON
  echo "$output"
  [ "$status" -eq 0 ]
}
