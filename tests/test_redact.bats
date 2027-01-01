#!/usr/bin/env bats
# scripts/lib/redact.sh — redact_secrets never lets key material through (#2830).
#
# A private-key header with no footer drops everything after it, so callers that
# append keys or markers after model text redact the model text first (see
# scripts/initiative-planner/apply-plan.sh). These cases came from the security
# reads of #2953.
#
# Every value here is synthetic: the shapes redact_secrets matches, not
# credentials. PEM headers are assembled from pieces so no literal key header is
# committed.

setup() {
  # shellcheck source=../scripts/lib/redact.sh
  source "$BATS_TEST_DIRNAME/../scripts/lib/redact.sh"
  D="-----"
  B="${D}BEGIN RSA PRIVATE KEY${D}"
  E="${D}END RSA PRIVATE KEY${D}"
  M='***REDACTED-PRIVATE-KEY***'
}

# no_key_material <text> — fails if any fake key line or header survived.
no_key_material() {
  [[ "$1" != *FAKEKEYBODY* ]] && [[ "$1" != *"PRIVATE KEY"* ]]
}

@test "a PEM block becomes one marker; the lines around it are kept" {
  out="$(printf '%s\n' before "$B" FAKEKEYBODY1 FAKEKEYBODY2 "$E" after | redact_secrets)"
  [ "$out" = "before
$M
after" ]
}

@test "everything between a header and a later footer is redacted, non-base64 lines included" {
  out="$(printf '%s\n' "$B" filler-line-1 FAKEKEYBODY_X "$E" after | redact_secrets)"
  [ "$out" = "$M
after" ]
}

@test "a header with no footer leaks no key line: LF, CRLF, trailing space, trailing tab" {
  local out
  out="$(printf '%s\n%s\n%s\n' "$B" FAKEKEYBODY1 tail | redact_secrets)";             no_key_material "$out"
  out="$(printf '%s\r\n%s\r\n%s\r\n' "$B" FAKEKEYBODY1 tail | redact_secrets)";       no_key_material "$out"
  out="$(printf '%s \n%s\n%s\n' "$B" FAKEKEYBODY1 tail | redact_secrets)";            no_key_material "$out"
  out="$(printf '%s\t\n%s\n%s\n' "$B" FAKEKEYBODY1 tail | redact_secrets)";           no_key_material "$out"
}

@test "a header with no footer leaks no key line: one line, quoted, JSON lines, escaped newlines" {
  local out
  out="$(printf '%s\n' "x $B FAKEKEYBODY1 FAKEKEYBODY2" | redact_secrets)";                 no_key_material "$out"
  out="$(printf '%s\n' "> $B" '> FAKEKEYBODY1' tail | redact_secrets)";                       no_key_material "$out"
  out="$(printf '%s\n' "\"$B\"," '"FAKEKEYBODY1",' '"FAKEKEYBODY2"' | redact_secrets)";      no_key_material "$out"
  out="$(printf '%s\n' "x ${B}\\nFAKEKEYBODY1\\nFAKEKEYBODY2" | redact_secrets)";            no_key_material "$out"
  out="$(printf '%s\n' "x ${B}\\\\nFAKEKEYBODY1\\\\nFAKEKEYBODY2" | redact_secrets)";        no_key_material "$out"
}

@test "an encrypted PEM block (Proc-Type, DEK-Info, blank line) is redacted whole" {
  out="$(printf '%s\n' "$B" 'Proc-Type: 4,ENCRYPTED' 'DEK-Info: AES-128-CBC,FAKE' '' FAKEKEYBODY "$E" after | redact_secrets)"
  [ "$out" = "$M
after" ]
}

@test "sk- keys are caught after JSON escapes, quotes, underscores and letters" {
  out="$(printf '%s\n' \
    '{"t":"line\nsk-FAKEFAKEFAKEFAKEFAKEFAKE\tsk-ant-FAKEFAKEFAKEFAKEFAKEFAKE-0000"}' \
    'KEY_sk-FAKEFAKEFAKEFAKEFAKEFAKE "sk-FAKEFAKEFAKEFAKEFAKEFAKE" Xsk-FAKEFAKEFAKEFAKEFAKEFAKE' \
    | redact_secrets)"
  [[ "$out" != *"sk-FAKE"* ]]
  [[ "$out" != *"sk-ant-FAKE"* ]]
}

@test "text with no secret passes through unchanged" {
  text='## Review
- <!-- pr-review-agent v1 sha=abc decision=approved risk=LOW -->
- plain prose, `code`, and a path/to/file.sh:12'
  [ "$(printf '%s\n' "$text" | redact_secrets)" = "$text" ]
}

@test "a complete block on one line is redacted and the text after it is kept" {
  out="$(printf 'a %s FAKEKEYBODY %s tail\nnext line\n' "$B" "$E" | redact_secrets)"
  [ "$out" = "a $M tail
next line" ]
}

@test "a footer line that opens a second key does not leak the second body" {
  out="$(printf '%s\n' "$B" AAA "$E $B" SECRET2 "$E" after | redact_secrets)"
  ! grep -q SECRET2 <<<"$out" || false
  ! grep -q AAA <<<"$out" || false
}

# pr-review escalation on #2953 (claim 3): a token rule whose class holds '-'
# (sk-, sk-ant-, ya29., Bearer, AIza) ate the dashes of a header it touched, so
# the header no longer matched and the key body passed through. The header is
# now fenced off from the token rules; nothing else about the order changed.
@test "a token run on into a key header does not hide the header (sk-, sk-ant-, ya29., Bearer, AIza, gh, PAT)" {
  local pre out
  for pre in sk-FAKEFAKEFAKEFAKEFAKEFAKE sk-ant-FAKEFAKEFAKEFAKEFAKEFAKE ya29.FAKE \
             "Bearer FAKEFAKEFAKEFAKEFAKEFAKE" AIzaFAKEFAKEFAKEFAKEFAKEFAKEFAKEFA \
             ghp_FAKEFAKEFAKEFAKEFAKEFAKE github_pat_FAKEFAKEFAKEFAKEFAKE; do
    out="$(printf '%s\n' before "$pre$B" FAKEKEYBODY1 FAKEKEYBODY2 "$E" after | redact_secrets)"
    no_key_material "$out"
    [ "$out" = "before
$M
after" ]
  done
}

@test "a token run on into a key footer still keeps the block open (fail closed), as before" {
  # The broken footer does not close the block, so the lines up to the next
  # clean footer are dropped too, as they were before the header fence.
  out="$(printf '%s\n' "$B" FAKEKEYBODY1 "sk-FAKEFAKEFAKEFAKEFAKEFAKE$E" FAKEKEYBODY2 "$E" after | redact_secrets)"
  [ "$out" = "$M
after" ]
  out="$(printf '%s\n' "$B" FAKEKEYBODY1 "$E ghp_FAKEFAKEFAKEFAKEFAKEFAKE" FAKEKEYBODY2 "$E" after | redact_secrets)"
  [ "$out" = "$M
after" ]
}

@test "a one-line block touched by a token on both sides is redacted, glued fragments too" {
  out="$(printf '%s\n' "x ya29.FAKE${B}FAKEKEYBODY${E}sk-FAKEFAKEFAKEFAKEFAKEFAKE" | redact_secrets)"
  no_key_material "$out"
  [[ "$out" != *"sk-FAKE"* && "$out" != *"ya29.FAKE"* ]]
  # A fragment below its rule's length, glued to the header: the old rules
  # counted the header's dashes toward the length and redacted it.
  out="$(printf '%s\n' "x sk-FAKEFAKEFAKEFAKEFAK${B}FAKEKEYBODY${E} tail" | redact_secrets)"
  [ "$out" = "x $M tail" ]
}

@test "redact_for_markdown: a short token fragment glued to a one-line block goes with it (#2953)" {
  out="$(printf '%s\n' "x sk-FAKEFAKEFAKEFAKEFAK${B}FAKEKEYBODY${E} tail" | redact_for_markdown)"
  [ "$out" = "x $M tail" ]
}

@test "two one-line blocks and the text between them on one line become one marker" {
  out="$(printf '%s\n' "a ${B}K1${E} mid ${B}K2${E} z" | redact_secrets)"
  [ "$out" = "a $M z" ]
}

@test "a PGP private key block is redacted: whole block, no footer, one line (#2953)" {
  PB="${D}BEGIN PGP PRIVATE KEY BLOCK${D}"
  PE="${D}END PGP PRIVATE KEY BLOCK${D}"
  out="$(printf '%s\n' before "$PB" FAKEKEYBODY1 FAKEKEYBODY2 "$PE" after | redact_secrets)"
  [ "$out" = "before
$M
after" ]
  # No footer: the rest is dropped and one marker printed at the end (#2963).
  out="$(printf '%s\n' before "$PB" FAKEKEYBODY1 | redact_secrets)"
  [ "$out" = "before
$M" ]
  out="$(printf '%s\n' "a ${PB}FAKEKEYBODY${PE} z" | redact_secrets)"
  [ "$out" = "a $M z" ]
}

@test "redact_strip_html_comments: a token split by a comment is caught by redact, strip, redact (#2953)" {
  tok="ghp_FAKEFAKEFAKEFAKEFAKE"
  out="$(printf '%s\n' "x ${tok}<!--x-->FAKEFAKE y" | redact_secrets | redact_strip_html_comments | redact_secrets)"
  [[ "$out" != *"ghp_FAKE"* ]]
  out="$(printf '%s\n' "x ${tok}<!--x" "y-->FAKEFAKE z" | redact_secrets | redact_strip_html_comments | redact_secrets)"
  [[ "$out" != *"ghp_FAKE"* ]]
}

@test "redact_strip_html_comments: a key header inside a comment is redacted when redacting first (#2953)" {
  out="$(printf '%s\n' "a <!-- ${B}" FAKEKEYBODY1 "-->" after | redact_secrets | redact_strip_html_comments | redact_secrets)"
  no_key_material "$out"
  [[ "$out" != *FAKEKEYBODY1* ]]
}

@test "a key start with no footer on the line of a complete block does not let the first key's body through (#2953)" {
  out="$(printf '%s\n' "${B} ${B}FAKEKEYBODY0${E}" FAKEKEYBODY1 "$E" after | redact_secrets)"
  no_key_material "$out"
}

@test "redact_for_markdown: a token split by a comment leaves no part behind, long and short first part (#2953)" {
  out="$(printf '%s\n' "x ghp_FAKEFAKEFAKEFAKEFAKEFAKE<!-- x -->TAILTAILTAIL1234 y" | redact_for_markdown)"
  [[ "$out" != *TAILTAIL* ]]
  [[ "$out" != *ghp_FAKE* ]]
  out="$(printf '%s\n' "x ghp_FAKE<!-- x -->TAILTAILTAILTAILTAIL1234 y" | redact_for_markdown)"
  [[ "$out" != *TAILTAIL* ]]
  [[ "$out" != *ghp_FAKE* ]]
}

@test "redact_for_markdown: a split token whose suffix is itself a token leaves no prefix behind" {
  out="$(printf '%s\n' "x ghp_FAKEFIRST<!-- s -->ghp_FAKESECONDFAKESECONDFAKESECOND" | redact_for_markdown)"
  [[ "$out" != *FAKEFIRST* ]]
  [[ "$out" != *FAKESECOND* ]]
  out="$(printf '%s\n' "x sk-FAKEFIRST<!-- s -->sk-FAKESECONDFAKESECONDFAKESECOND" | redact_for_markdown)"
  [[ "$out" != *FAKEFIRST* ]]
  [[ "$out" != *FAKESECOND* ]]
  # The review's case: a first part at its rule's length is gone too.
  out="$(printf '%s\n' "x ghp_PREFIX123456789012<!-- -->ghp_FAKEFAKEFAKEFAKEFAKEFAKE y" | redact_for_markdown)"
  [ "$out" = "x ***REDACTED-GH-TOKEN*** y" ]
}

@test "redact_for_markdown: a key header hidden in a comment is still redacted (#2953)" {
  out="$(printf '%s\n' "a <!-- ${B}" FAKEKEYBODY1 "-->" after | redact_for_markdown)"
  no_key_material "$out"
}

# Never less than redact_secrets: a comment can sit between two tokens, and
# removing it glues them, so the first token's rule ran on into the second
# token's keyword (`bearer`, `_ya29`) and left the second token's value
# unredacted. redact_secrets on the same text redacts both.
@test "redact_for_markdown: two tokens a comment separates are both redacted, as redact_secrets does" {
  in="ghp_FAKEFAKEFAKE<!-- x -->FAKEFAKEbearer FAKEBEARERFAKEBEARERFAKE1"
  [[ "$(printf '%s\n' "$in" | redact_secrets)" != *FAKEBEARER* ]]
  out="$(printf '%s\n' "$in" | redact_for_markdown)"
  [[ "$out" != *FAKEBEARER* ]]
  in="sk-FAKEFAKEFAKE<!---->FAKEFAKE_ya29.FAKEOAUTHFAKEOAUTHFAKE"
  [[ "$(printf '%s\n' "$in" | redact_secrets)" != *FAKEOAUTH* ]]
  out="$(printf '%s\n' "$in" | redact_for_markdown)"
  [[ "$out" != *FAKEOAUTH* ]]
  in="sk-ant-FAKEFAKEFAKEFAKEFAKEFAKE<!-- c -->bearer FAKEBEARERFAKEBEARERFAKE2"
  out="$(printf '%s\n' "$in" | redact_for_markdown)"
  [[ "$out" != *FAKEBEARER* ]]
}

@test "redact_for_markdown: text glued to a redaction marker after a comment goes with it" {
  out="$(printf '%s\n' "x sk-FAKEFAKEFAKEFAKEFAKEFAKE<!-- x -->TAILTAILTAIL1234 y" | redact_for_markdown)"
  [ "$out" = "x ***REDACTED-API-KEY*** y" ]
}

# A comment inside a key header (or its dashes) forms the header only once it is
# removed; the token pass before the strip could eat its dashes, so this fails
# closed to one marker. Cases from the security read of this fix.
@test "redact_for_markdown: a key header a comment splits never lets the body through" {
  for pre in "x ya29." "sk-FAKEFAKEFAKEFAKEFAKEFAKE" "Bearer fakefakefakefakefake" "AIzaFAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKEFA"; do
    for hdr in "${D}BEGIN RSA <!-- -->PRIVATE KEY${D}" "--<!-- -->---BEGIN RSA PRIVATE KEY${D}" "${D}BEGIN<!-- --> RSA PRIVATE KEY${D}"; do
      out="$(printf '%s\n' "${pre}${hdr}" FAKEKEYBODY1 "$E" after | redact_for_markdown)"
      no_key_material "$out"
      [[ "$out" != *FAKEFAKE* && "$out" != *fakefake* ]]
    done
  done
}

@test "redact_for_markdown: keeps NUL-separated tokens apart and fails on a failed stage" {
  out="$(printf 'ghp_FAKEFAKEFAKEFAKEFAKEFAKE\0bearer FAKEBEARERFAKEBEARERFAKE3\n' | redact_for_markdown | tr -d '\0')"
  [[ "$out" != *FAKEBEARER* ]]
  redact_strip_html_comments() { return 1; }
  run redact_for_markdown <<<"text"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

@test "redact_for_markdown: a token run on into a comment's close fails closed, with and without pipefail" {
  in="ghp_FAKE<!-- sk-FAKEFAKEFAKEFAKEFAKEFAKE-->TAILTAILTAILTAILTAIL22 end"
  out="$(printf '%s\n' "$in" | redact_for_markdown)"
  [[ "$out" != *TAILTAIL* && "$out" != *ghp_FAKE* ]]
  out="$(set -o pipefail; printf '%s\n' "$in" | redact_for_markdown)"
  [[ "$out" != *TAILTAIL* && "$out" != *ghp_FAKE* ]]
  # Plain text with no comment at all is kept, under pipefail too.
  out="$(set -o pipefail; printf '%s\n' "plain text" | redact_for_markdown)"
  [ "$out" = "plain text" ]
}

# A grep error (exit 2 or more) on either `-->` count fails the run with no
# output, whatever the caller's pipefail; callers such as dev-lead-pr-body.sh
# source this without it. No match (exit 1) is a count of 0.
@test "redact_for_markdown: a grep error on a delimiter count fails closed, with and without pipefail" {
  in="ghp_FAKE<!-- sk-FAKEFAKEFAKEFAKEFAKEFAKE-->TAILTAILTAILTAILTAIL22 end"
  for f in blocks tokens; do
    for po in +o -o; do
      out="$(set "$po" pipefail
        FAIL_ON="$f"
        grep() { case " $* " in *" -- --> "*"/$FAIL_ON "*) return 2 ;; esac; command grep "$@"; }
        printf '%s\n' "$in" | redact_for_markdown)" && rc=0 || rc=$?
      [ "$rc" -ne 0 ]
      [ -z "$out" ]
    done
  done
  out="$(set +o pipefail; printf '%s\n' "plain text" | redact_for_markdown)"
  [ "$out" = "plain text" ]
}

@test "redact_for_markdown: a failed last stage returns 1 with no output" {
  # The second strip call is the last stage's; it writes part of its text first.
  n=0
  redact_strip_html_comments() { n=$((n + 1)); if (( n > 1 )); then cat > /dev/null; printf 'PARTIAL\n'; return 1; fi; cat; }
  run redact_for_markdown <<<"text"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  source "$BATS_TEST_DIRNAME/../scripts/lib/redact.sh"
  # The glue-drop sed at the end of that stage.
  # Each mock reads its input first: one that exits without reading gives the
  # stage before it a broken pipe, and where SIGPIPE is ignored (GitHub Actions)
  # that stage writes an error that `run` captures.
  sed() { case "$*" in *'REDACTED[A-Z-]'*) cat > /dev/null; printf 'PARTIAL\n'; return 1 ;; esac; command sed "$@"; }
  run redact_for_markdown <<<"text"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  source "$BATS_TEST_DIRNAME/../scripts/lib/redact.sh"
  unset -f sed
  # The redact_secrets in the middle of that stage (its second call).
  eval "real_$(declare -f redact_secrets)"
  m=0
  redact_secrets() { m=$((m + 1)); if (( m > 1 )); then cat > /dev/null; printf 'PARTIAL\n'; return 1; fi; real_redact_secrets; }
  run redact_for_markdown <<<"text"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

# Stdout is opened read-only, so every write to it fails. A closed stdout is not
# used: a file the function opens can take fd 1, and then writes succeed.
@test "redact_for_markdown: a failed write returns 1, on the marker path and the text path" {
  run bash -c 'source "$1"; printf "%s\n" "x ${2}BEGIN RSA <!-- -->PRIVATE KEY${2}" | redact_for_markdown 1</dev/null' _ \
    "$BATS_TEST_DIRNAME/../scripts/lib/redact.sh" "$D"
  [ "$status" -ne 0 ]
  run bash -c 'source "$1"; printf "%s\n" "plain text" | redact_for_markdown 1</dev/null' _ \
    "$BATS_TEST_DIRNAME/../scripts/lib/redact.sh"
  [ "$status" -ne 0 ]
}

@test "redact_for_markdown: under a caller's errexit a failed last stage still cleans up, with no output" {
  tmp="$BATS_TEST_TMPDIR/rfm"
  mkdir -p "$tmp"
  run env TMPDIR="$tmp" bash -c 'set -euo pipefail; source "$1"
    n=0
    redact_strip_html_comments() { n=$((n + 1)); if (( n > 1 )); then cat > /dev/null; return 7; fi; cat; }
    printf "%s\n" "text" | redact_for_markdown
    echo NOT-REACHED' _ "$BATS_TEST_DIRNAME/../scripts/lib/redact.sh"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  [ -z "$(ls -A "$tmp")" ]
}
