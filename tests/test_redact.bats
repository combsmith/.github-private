#!/usr/bin/env bats
# scripts/lib/redact.sh — redact_secrets edge cases (#2830).
#
# Every value here is synthetic: the shapes redact_secrets matches, not
# credentials. PEM headers are assembled from pieces so no literal key header is
# committed.

setup() {
  # shellcheck source=../scripts/lib/redact.sh
  source "$BATS_TEST_DIRNAME/../scripts/lib/redact.sh"
  D="-----"
  BEGIN_RSA="${D}BEGIN RSA PRIVATE KEY${D}"
  END_RSA="${D}END RSA PRIVATE KEY${D}"
  M='***REDACTED-PRIVATE-KEY***'
}

@test "a PEM block on its own lines becomes one marker; text around it is kept" {
  out="$(printf '%s\n' before "$BEGIN_RSA" 'AAAAFAKEBODY+/=' 'BBBBFAKEBODY==' "$END_RSA" after | redact_secrets)"
  [ "$out" = "before
$M
after" ]
}

@test "everything from a header to a later footer is redacted, even non-base64 lines between" {
  out="$(printf '%s\n' "$BEGIN_RSA" 'filler-line-1' 'KEY_BODY_MUST_NOT_LEAK' "$END_RSA" 'after' | redact_secrets)"
  [ "$out" = "$M
after" ]
}

@test "an encrypted PEM block (Proc-Type, DEK-Info, blank line) is redacted whole" {
  out="$(printf '%s\n' "$BEGIN_RSA" 'Proc-Type: 4,ENCRYPTED' 'DEK-Info: AES-128-CBC,FAKE' '' 'AAAAFAKE' "$END_RSA" 'after' | redact_secrets)"
  [ "$out" = "$M
after" ]
}

@test "a header with no footer prints the marker and keeps the lines after the key body" {
  # A sed range would delete to end of input here, cutting off markers and keys
  # that callers append after the model text.
  out="$(printf '%s\n' 'intro' "$BEGIN_RSA" 'AAAAFAKEBODY' 'BBBBFAKEBODY' '<!-- initiative-planner:key abc -->' 'tail' | redact_secrets)"
  [ "$out" = "intro
$M
<!-- initiative-planner:key abc -->
tail" ]
}

@test "a header quoted mid-sentence keeps the rest of the line and the lines after it" {
  out="$(printf '%s\n' "Look for $BEGIN_RSA headers in logs." 'next line' | redact_secrets)"
  [ "$out" = "Look for $M headers in logs.
next line" ]
}

@test "a JSON-escaped key on one line, with its footer, is replaced in place" {
  line="{\"body\":\"x ${BEGIN_RSA}\\nAAAAFAKE\\nBBBB\\n${END_RSA}\\n y\"}"
  out="$(printf '%s\n%s\n' "$line" '<!-- marker -->' | redact_secrets)"
  [ "$out" = "{\"body\":\"x $M\\n y\"}
<!-- marker -->" ]
}

@test "a JSON-escaped key on one line, with no footer, drops only the key material" {
  line="{\"body\":\"x ${BEGIN_RSA}\\nAAAAFAKE\\nBBBB\", \"k\":1}"
  out="$(printf '%s\n%s\n' "$line" '<!-- marker -->' | redact_secrets)"
  [ "$out" = "{\"body\":\"x $M\", \"k\":1}
<!-- marker -->" ]
}

@test "two PEM blocks on one line are both redacted" {
  out="$(printf '%s\n' "a ${BEGIN_RSA}AAAA${END_RSA} b ${BEGIN_RSA}BBBB${END_RSA} c" | redact_secrets)"
  [ "$out" = "a $M b $M c" ]
}

@test "the sk- rule needs a non-alphanumeric before it, so words ending in sk are left alone" {
  out="$(printf '%s\n' 'Add risk-based-prioritization-for-deps' 'task-runner-configuration-option-x' | redact_secrets)"
  [ "$out" = "Add risk-based-prioritization-for-deps
task-runner-configuration-option-x" ]
}

@test "sk- keys at line start, after = and after a space are redacted" {
  out="$(printf '%s\n' 'sk-FAKEFAKEFAKEFAKEFAKEFAKE' 'KEY=sk-ant-FAKEFAKEFAKEFAKEFAKEFAKE-0000 ok' | redact_secrets)"
  [ "$out" = '***REDACTED-API-KEY***
KEY=***REDACTED-API-KEY*** ok' ]
}

@test "text with no secret passes through unchanged" {
  text='## Review
- <!-- pr-review-agent v1 sha=abc decision=approved risk=LOW -->
- plain prose, `code`, and a path/to/file.sh:12'
  [ "$(printf '%s\n' "$text" | redact_secrets)" = "$text" ]
}
