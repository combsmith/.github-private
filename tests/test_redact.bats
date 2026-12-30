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

# pr-review escalation on #2953 (claim 3): the token rules ran before the PEM
# rules, and a token pattern whose class holds '-' (sk-, sk-ant-, ya29., Bearer,
# AIza) ate the dashes of a header it touched, so the header no longer matched
# and the key body passed through. The PEM rules now run first.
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

@test "a token run on into a key footer still closes the block, and a token on its own line is still redacted" {
  out="$(printf '%s\n' "$B" FAKEKEYBODY1 "sk-FAKEFAKEFAKEFAKEFAKEFAKE$E" after sk-FAKEFAKEFAKEFAKEFAKEFAKE | redact_secrets)"
  [ "$out" = "$M
after
***REDACTED-API-KEY***" ]
}

@test "a one-line block touched by a token on both sides is redacted, and the token after it too" {
  out="$(printf '%s\n' "x ya29.FAKE${B}FAKEKEYBODY${E}sk-FAKEFAKEFAKEFAKEFAKEFAKE" | redact_secrets)"
  no_key_material "$out"
  [[ "$out" != *"sk-FAKE"* && "$out" != *"ya29.FAKE"* ]]
}
