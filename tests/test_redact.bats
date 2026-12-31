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
  out="$(printf '%s\n' before "$PB" FAKEKEYBODY1 | redact_secrets)"
  [ "$out" = "before" ]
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
  [[ "$out" != *TAILTAIL* ]] && [[ "$out" != *ghp_FAKE* ]]
  out="$(printf '%s\n' "x ghp_FAKE<!-- x -->TAILTAILTAILTAILTAIL1234 y" | redact_for_markdown)"
  [[ "$out" != *TAILTAIL* ]] && [[ "$out" != *ghp_FAKE* ]]
}

@test "redact_for_markdown: a key header hidden in a comment is still redacted (#2953)" {
  out="$(printf '%s\n' "a <!-- ${B}" FAKEKEYBODY1 "-->" after | redact_for_markdown)"
  no_key_material "$out"
}

# ── #3196: overlapping private keys, and other valid Bearer forms ─────────────

@test "#3196: two overlapping keys: no line of either is printed, the text after both is kept" {
  out="$(printf '%s\n' before "$B" FAKEKEYBODY1 "$B" FAKEKEYBODY2 "$E" FAKEKEYBODY3 "$E" after | redact_secrets)"
  [ "$out" = "before
$M
after" ]
  out="$(printf '%s\n' before "$B" FAKEKEYBODY1 "$B" FAKEKEYBODY2 "$E" FAKEKEYBODY3 "$E" after | redact_for_markdown)"
  [ "$out" = "before
$M
after" ]
}

@test "#3196: three overlapping keys, and overlapping keys of two types" {
  out="$(printf '%s\n' "$B" "$B" "$B" FAKEKEYBODY1 "$E" FAKEKEYBODY2 "$E" FAKEKEYBODY3 "$E" after | redact_secrets)"
  [ "$out" = "$M
after" ]
  out="$(printf '%s\n' "$B" FAKEKEYBODY1 "${D}BEGIN PGP PRIVATE KEY BLOCK${D}" FAKEKEYBODY2 "$E" FAKEKEYBODY3 \
    "${D}END PGP PRIVATE KEY BLOCK${D}" after | redact_secrets)"
  [ "$out" = "$M
after" ]
}

@test "#3196: overlapping keys with a footer missing withhold the rest of the text" {
  out="$(printf '%s\n' before "$B" FAKEKEYBODY1 "$B" FAKEKEYBODY2 "$E" FAKEKEYBODY3 | redact_secrets)"
  [ "$out" = "before" ]
}

@test "#3196: two key starts left on one line make the order unclear, so the rest is withheld" {
  out="$(printf '%s\n' before "$B $B" FAKEKEYBODY1 "$E" FAKEKEYBODY2 "$E" FAKEKEYBODY3 | redact_secrets)"
  [ "$out" = "before" ]
}

@test "#3196: a one-line block inside an open key does not close that key" {
  out="$(printf '%s\n' "$B" FAKEKEYBODY1 "${B}FAKEKEYBODY2${E}" FAKEKEYBODY3 "$E" after | redact_secrets)"
  [ "$out" = "$M
after" ]
}

@test "#3196: keys one after the other, joined on the footer line or not, keep the text around them" {
  out="$(printf '%s\n' "$B" FAKEKEYBODY1 "$E" between "$B" FAKEKEYBODY2 "$E" after | redact_secrets)"
  [ "$out" = "$M
between
$M
after" ]
  out="$(printf '%s\n' "$B" FAKEKEYBODY1 "$E$B" FAKEKEYBODY2 "$E" after | redact_secrets)"
  [ "$out" = "$M
after" ]
}

@test "#3196: many key starts are handled in linear time" {
  local out
  out="$( { for _ in $(seq 1 20000); do printf '%s' "$B "; done; printf '\nFAKEKEYBODY1\n'; } | timeout 60 bash -c 'source "$1"; redact_secrets' _ "$BATS_TEST_DIRNAME/../scripts/lib/redact.sh")"
  no_key_material "$out"
  out="$( { for _ in $(seq 1 20000); do printf '%s\n' "$B"; done; printf 'FAKEKEYBODY1\n%s\nFAKEKEYBODY2\n' "$E"; } | timeout 60 bash -c 'source "$1"; redact_secrets' _ "$BATS_TEST_DIRNAME/../scripts/lib/redact.sh")"
  no_key_material "$out"
}

@test "#3196: a Bearer token is redacted in any letter case, after any spaces or tabs" {
  local tok=FAKEFAKEFAKEFAKEFAKEFAKE pre out
  for pre in "Bearer " "bearer " "BEARER " "bEaReR " "Bearer  " "BEARER   " $'Bearer\t' $'bearer \t '; do
    out="$(printf 'Authorization: %s%s end\n' "$pre" "$tok" | redact_secrets)"
    [ "$out" = "Authorization: Bearer ***REDACTED*** end" ]
  done
}

@test "#3196: a Bearer variant glued to a one-line key goes with it" {
  out="$(printf 'x BEARER  FAKE%s tail\n' "${B}FAKEKEYBODY${E}" | redact_secrets)"
  [ "$out" = "x $M tail" ]
}

@test "#3196: prose about a bearer is unchanged" {
  [ "$(printf 'the BEARER  of news, a bearer token\n' | redact_secrets)" = "the BEARER  of news, a bearer token" ]
}
