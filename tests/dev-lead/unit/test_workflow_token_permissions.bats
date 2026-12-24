#!/usr/bin/env bats
# OpenSSF Scorecard Token-Permissions (#216): the top-level `permissions:` of a
# workflow must be read-only, and any write scope must sit on the job that needs it.
#
# Scorecard scores the top-level block: a top-level `contents: write`,
# `actions: write` or `packages: write` scores the check 0/10, and `write-all`, or
# no top-level block at all, does too. Write scopes set on a job are allowed.
# A job-level `permissions:` block replaces the top-level one (omitted scopes become
# `none`), so a migrated job must list every scope it needs, read scopes included,
# and any job without its own block loses a write scope moved off the top level.
#
# Read with awk, not a YAML library: the unit job installs only Bats (#2162).

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
WORKFLOW_DIR="$SCRIPT_DIR/.github/workflows"

# top_level_permissions <file> — print the top-level permissions value(s), one per
# line: the inline value (`{}`, `read-all`, `write-all`) or each `scope: level`
# of the block form, with comments stripped. Prints MISSING when there is no
# top-level `permissions:` key.
top_level_permissions() {
  awk '
    # A `scope:` with its level on the next line is joined to it; a multi-line
    # flow map is read to its last line, so no write grant hides after line one.
    function emit(s) {
      if (carry != "") { s = carry " " s; carry = "" }
      if (s ~ /:$/) { carry = s; return }
      print s
    }
    # Track open flow-map braces so an unindented continuation line inside
    # `permissions: {` ... `}` is still read, not taken for the next top-level key.
    function track(s,   t) {
      t = s; depth += gsub(/\{/, "", t)
      t = s; depth -= gsub(/\}/, "", t)
    }
    /^["'"'"']?permissions["'"'"']?[[:space:]]*:/ {
      found = 1
      v = $0
      sub(/^["'"'"']?permissions["'"'"']?[[:space:]]*:[[:space:]]*/, "", v)
      sub(/[[:space:]]*#.*$/, "", v)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
      inblock = 1
      depth = 0
      track(v)
      if (v != "") emit(v)
      next
    }
    inblock && /^[[:space:]]*(#.*)?$/ { next }
    inblock && depth <= 0 && /^[^[:space:]]/ { inblock = 0; exit }
    inblock {
      sub(/[[:space:]]+#.*$/, "")
      gsub(/^[[:space:]]+|[[:space:]]+$/, "")
      track($0)
      emit($0)
    }
    END { if (carry != "") print carry; if (!found) print "MISSING" }
  ' "$1"
}

# grants_write <perms> — succeed when the parser output grants a write scope. Quotes,
# flow-map braces and commas are normalised first, so `{contents: write}` and
# `contents: "write"` count the same as `contents: write`.
grants_write() {
  printf '%s\n' "$1" | tr -d "\"'{}" | tr ',' '\n' |
    sed -E 's/^[[:space:]]+|[[:space:]]+$//g' |
    grep -qE '(^write-all$|:[[:space:]]*write$)'
}

@test "the top-level permissions parser reads the block, inline and missing forms" {
  local f="$BATS_TEST_TMPDIR/wf.yml"
  printf 'on: push\npermissions:\n  contents: read  # why\n\n  issues: write\njobs: {}\n' >"$f"
  [ "$(top_level_permissions "$f")" = "$(printf 'contents: read\nissues: write')" ]
  printf 'on: push\npermissions: write-all # all of it\njobs: {}\n' >"$f"
  [ "$(top_level_permissions "$f")" = "write-all" ]
  printf 'on: push\njobs:\n  a:\n    permissions:\n      contents: write\n' >"$f"
  [ "$(top_level_permissions "$f")" = "MISSING" ]
  printf 'on: push\n"permissions": {}\njobs: {}\n' >"$f"
  [ "$(top_level_permissions "$f")" = "{}" ]
}

@test "the top-level permissions parser trims trailing whitespace from an inline value" {
  local f="$BATS_TEST_TMPDIR/wf.yml"
  printf 'on: push\npermissions: write-all  \njobs: {}\n' >"$f"
  [ "$(top_level_permissions "$f")" = "write-all" ]
}

@test "grants_write rejects write grants in flow maps and quoted values" {
  grants_write 'contents: write'
  grants_write '{contents: write}'
  grants_write '{issues: read, contents: write}'
  grants_write 'contents: "write"'
  grants_write "contents: 'write'"
  grants_write 'write-all'
  run grants_write 'contents: read'
  [ "$status" -ne 0 ]
  run grants_write '{contents: read, issues: read}'
  [ "$status" -ne 0 ]
  run grants_write '{}'
  [ "$status" -ne 0 ]
}

@test "Scorecard Token-Permissions (#216): no workflow grants a write scope at the top level" {
  local f perms bad=""
  for f in "$WORKFLOW_DIR"/*.yml "$WORKFLOW_DIR"/*.yaml; do
    [ -f "$f" ] || continue
    perms="$(top_level_permissions "$f")"
    if [ "$perms" = "MISSING" ]; then
      bad+="${f#"$SCRIPT_DIR"/}: no top-level permissions block"$'\n'
    elif grants_write "$perms"; then
      bad+="${f#"$SCRIPT_DIR"/}: $(printf '%s' "$perms" | tr '\n' ',')"$'\n'
    fi
  done
  if [ -n "$bad" ]; then
    printf 'Top-level permissions must be read-only; move each write scope to its job:\n%s' "$bad" >&2
    return 1
  fi
}

@test "the top-level permissions parser sees a write grant in a multi-line flow map or split block" {
  local f="$BATS_TEST_TMPDIR/wf.yml" p
  printf 'on: push\npermissions: {contents: read,\n  issues: write}\njobs: {}\n' >"$f"
  p="$(top_level_permissions "$f")"
  grants_write "$p"
  printf 'on: push\npermissions:\n  contents:\n    write\njobs: {}\n' >"$f"
  p="$(top_level_permissions "$f")"
  [ "$p" = "contents: write" ]
  grants_write "$p"
}

@test "the top-level permissions parser reads an unindented continuation inside a flow map" {
  local f="$BATS_TEST_TMPDIR/wf.yml" p
  printf 'on: push\npermissions: {\ncontents: write}\njobs: {}\n' >"$f"
  p="$(top_level_permissions "$f")"
  grants_write "$p"
  # A job-level permissions block after the flow map stays excluded.
  printf 'on: push\npermissions: {\ncontents: read}\njobs:\n  a:\n    permissions:\n      contents: write\n' >"$f"
  p="$(top_level_permissions "$f")"
  run grants_write "$p"
  [ "$status" -ne 0 ]
}

@test "the top-level permissions parser accepts single-quoted keys and a space before the colon" {
  local f="$BATS_TEST_TMPDIR/wf.yml" p
  printf "on: push\n'permissions':\n  contents: write\njobs: {}\n" >"$f"
  grants_write "$(top_level_permissions "$f")"
  printf 'on: push\npermissions : write-all\njobs: {}\n' >"$f"
  [ "$(top_level_permissions "$f")" = "write-all" ]
  printf 'on: push\n"permissions" : {contents: write}\njobs: {}\n' >"$f"
  grants_write "$(top_level_permissions "$f")"
}
