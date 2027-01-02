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
  # SSH2 (RFC 4716) lines, from pieces too: a literal header in this file would
  # cut a redacted diff of it there.
  S2B="---- BEGIN SSH2 ENCRYPTED PRIV""ATE KEY ----"
  S2E="---- END SSH2 ENCRYPTED PRIV""ATE KEY ----"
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

# Owner ruling after #2953: fail closed as before it. A block that opens and
# closes on one line does not close itself; the lines after it go up to the next
# footer line, as on main before #2953 (3832633a). A block still open at the end
# leaves one marker in redact_secrets (#2963) and none (empty output) in
# redact_private_key_blocks and redact_for_markdown, as sed's c\ did.
@test "a complete block on one line drops the lines after it up to the next footer line (fail closed)" {
  out="$(printf 'a %s FAKEKEYBODY %s tail\nFAKEKEYBODY2\n' "$B" "$E" | redact_secrets)"
  [ "$out" = "$M" ]
  out="$(printf 'a %s FAKEKEYBODY %s tail\nFAKEKEYBODY2\n%s\nafter\n' "$B" "$E" "$E" | redact_secrets)"
  [ "$out" = "$M
after" ]
}

# Security read of #2953 (finding 1): an SSH2 key on the lines after a one-line
# block was posted; main before #2953 dropped it.
@test "an SSH2 key on the lines after a one-line block is not let through" {
  local f
  for f in redact_secrets redact_private_key_blocks redact_for_markdown; do
    out="$(printf '%s\n' "Example: ${D}BEGIN EC PRIVATE KEY${D}MHcCAQEE${D}END EC PRIVATE KEY${D}" \
      "$S2B" FAKEKEYBODYSSH2 "$S2E" | "$f")"
    [ -z "$out" ] || [[ "$f" == redact_secrets && "$out" == "$M" ]]
    out="$(printf '%s\n' "Example: ${D}BEGIN EC PRIVATE KEY${D}MHcCAQEE${D}END EC PRIVATE KEY${D}" \
      "$S2B" FAKEKEYBODYSSH2 "$S2E" "$E" after | "$f")"
    [ "$out" = "$M
after" ]
  done
}

@test "an SSH2 (RFC 4716) block is redacted: whole block, header lines, no footer" {
  for f in redact_secrets redact_private_key_blocks redact_for_markdown; do
    out="$(printf '%s\n' before "$S2B" 'Comment: "fake \' 'key"' \
      FAKEKEYBODY1 FAKEKEYBODY2 "$S2E" after | "$f")"
    [ "$out" = "before
$M
after" ]
    out="$(printf '%s\n' before "$S2B" FAKEKEYBODY1 | "$f")"
    # redact_secrets prints the marker for a block open at the end (#2963);
    # the other two print none (aw.sh rejects the empty result).
    if [ "$f" = redact_secrets ]; then
      [ "$out" = "before
$M" ] || { echo "$f: $out"; return 1; }
    else
      [ "$out" = "before" ] || { echo "$f: $out"; return 1; }
    fi
  done
}

@test "a footer of another kind does not close a block" {
  PE="${D}END PGP PRIVATE KEY BLOCK${D}"
  out="$(printf '%s\n' "$B" FAKEKEYBODY1 "$PE" FAKEKEYBODY2 "$S2E" FAKEKEYBODY3 "$E" after | redact_secrets)"
  [ "$out" = "$M
after" ]
}

@test "a footer line that also holds a header, or a whole block, does not close the block" {
  out="$(printf '%s\n' "$B" FAKEKEYBODY1 "$E x ${B}K${E}" FAKEKEYBODY2 "$E" after | redact_secrets)"
  [ "$out" = "$M
after" ]
  PB="${D}BEGIN PGP PRIVATE KEY BLOCK${D}"
  # The PGP block stays open past the PEM footer: no PGP footer closes it.
  out="$(printf '%s\n' "$PB" FAKEKEYBODY1 "${D}END PGP PRIVATE KEY BLOCK${D} $B" FAKEKEYBODY2 "$E" after | redact_secrets)"
  [ "$out" = "$M" ]
  out="$(printf '%s\n' "$PB" FAKEKEYBODY1 "${D}END PGP PRIVATE KEY BLOCK${D} $B" FAKEKEYBODY2 "$E" FAKEKEYBODY3 "${D}END PGP PRIVATE KEY BLOCK${D}" after | redact_secrets)"
  [ "$out" = "$M
after" ]
}

@test "a PEM footer with a 20-letter word an AWS rule could match does not close the block" {
  out="$(printf '%s\n' "$B" FAKEKEYBODY1 "${D}END AKIAFAKEFAKEFAKEFAKE PRIVATE KEY${D}" FAKEKEYBODY2 "$E" after | redact_secrets)"
  [ "$out" = "$M
after" ]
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
  # The key-only stage (the first pass of redact_for_markdown) keeps it open
  # too, though it runs no token rule (#2953 security read).
  local f
  for f in redact_private_key_blocks redact_for_markdown; do
    out="$(printf '%s\n' "$B" FAKEKEYBODY1 "sk-FAKEFAKEFAKEFAKEFAKEFAKE$E" FAKEKEYBODY2 "$E" after | "$f")"
    [ "$out" = "$M
after" ]
    out="$(printf '%s\n' "$B" FAKEKEYBODY1 "Bearer FAKEFAKEFAKEFAKEFAKEFAKE$E" FAKEKEYBODY2 "$E" after | "$f")"
    [ "$out" = "$M
after" ]
  done
}

@test "a one-line block touched by a token on both sides is redacted, glued fragments too" {
  out="$(printf '%s\n' "x ya29.FAKE${B}FAKEKEYBODY${E}sk-FAKEFAKEFAKEFAKEFAKEFAKE" | redact_secrets)"
  no_key_material "$out"
  [[ "$out" != *"sk-FAKE"* && "$out" != *"ya29.FAKE"* ]]
  # A fragment below its rule's length, glued to the header: the old rules
  # counted the header's dashes toward the length and redacted it.
  out="$(printf '%s\n' "x sk-FAKEFAKEFAKEFAKEFAK${B}FAKEKEYBODY${E} tail" "$E" after | redact_secrets)"
  [ "$out" = "$M
after" ]
}

@test "redact_for_markdown: a short token fragment glued to a one-line block goes with it (#2953)" {
  out="$(printf '%s\n' "x sk-FAKEFAKEFAKEFAKEFAK${B}FAKEKEYBODY${E} tail" "$E" after | redact_for_markdown)"
  [ "$out" = "$M
after" ]
}

@test "two one-line blocks and the text between them on one line become one marker" {
  out="$(printf '%s\n' "a ${B}K1${E} mid ${B}K2${E} z" "$E" after | redact_secrets)"
  [ "$out" = "$M
after" ]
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
  out="$(printf '%s\n' "a ${PB}FAKEKEYBODY${PE} z" FAKEKEYBODY2 "$PE" after | redact_secrets)"
  [ "$out" = "$M
after" ]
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
  # The whole output, NUL included, so text lost after the NUL fails too.
  # (Under the suite's awk, gawk or mawk. BSD awk ends a line at a NUL, so
  # there the text after it is dropped, and a `-->` after it is lost, which
  # shows that comment's text escaped, its tokens still masked.)
  printf 'ghp_FAKEFAKEFAKEFAKEFAKEFAKE\0bearer FAKEBEARERFAKEBEARERFAKE3\nnext\n' | redact_for_markdown \
    > "$BATS_TEST_TMPDIR/nul.out"
  printf '***REDACTED-GH-TOKEN***\0Bearer ***REDACTED***\nnext\n' > "$BATS_TEST_TMPDIR/nul.want"
  cmp "$BATS_TEST_TMPDIR/nul.out" "$BATS_TEST_TMPDIR/nul.want" || { od -c "$BATS_TEST_TMPDIR/nul.out"; return 1; }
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

# BSD sed aborts on a substitution that matches the empty string at the end of
# a line holding a NUL byte, in a UTF-8 locale; the key-block stage has none.
# Run under every sed found, so BSD sed is covered on macOS too. A PEM, PGP or
# SSH2 footer at the start of a line closes its block inside another open one.
@test "key blocks: a NUL byte, and footers inside an open block, under every sed" {
  local cand path dir k=0 out loc
  for cand in sed gsed /usr/bin/sed /bin/sed; do
    path="$(command -v "$cand" 2>/dev/null)" || continue
    k=$((k + 1)); dir="$BATS_TEST_TMPDIR/sed-$k"; mkdir -p "$dir"; ln -s "$path" "$dir/sed"
    for loc in C en_US.UTF-8; do
      out="$(printf 'x\0y %s\nFAKEKEYBODY1\n%s\nafter ghp_FAKEFAKEFAKEFAKEFAKEFAKE\0 %s\n' "$B" "$E" "$E" \
        | LC_ALL="$loc" PATH="$dir:$PATH" redact_secrets | tr -d '\0')"
      [ "$out" = "$M
after ***REDACTED-GH-TOKEN*** $E" ] || { echo "$path $loc: $out"; return 1; }
      out="$(printf '%s\n' "$B" "$S2B" "${D}BEGIN PGP PRIVATE KEY BLOCK${D}" \
        FAKEKEYBODY1 "$S2E" "${D}END PGP PRIVATE KEY BLOCK${D}" "$E" after \
        | LC_ALL="$loc" PATH="$dir:$PATH" redact_private_key_blocks)"
      [ "$out" = "$M
after" ] || { echo "$path $loc: $out"; return 1; }
    done
  done
}

@test "key blocks: a block closed on the last line by a footer line starting with O prints its marker" {
  out="$(printf '%s\n' before "$B" FAKEKEYBODY1 "OK $E" | redact_private_key_blocks)"
  [ "$out" = "before
$M" ]
}

@test "a key removed in a diff (every line starts with '-') still closes, and the text after it is kept" {
  out="$(printf '%s\n' '@@ -1,4 +0,0 @@' "-$B" -FAKEKEYBODY1 "-$E" ' context after' | redact_secrets)"
  [ "$out" = "@@ -1,4 +0,0 @@
$M
 context after" ]
  # A token run on into the dash still keeps the block open.
  out="$(printf '%s\n' "$B" FAKEKEYBODY1 "sk-FAKEFAKEFAKEFAKEFAKEFAKE-$E" FAKEKEYBODY2 "$E" after | redact_private_key_blocks)"
  [ "$out" = "$M
after" ]
}

@test "redact_secrets and redact_for_markdown do not depend on IFS" {
  out="$(IFS=: ; printf '%s\n' "x ghp_FAKEFAKEFAKEFAKEFAKEFAKE y" | redact_secrets)"
  [ "$out" = "x ***REDACTED-GH-TOKEN*** y" ]
  out="$(IFS= ; printf '%s\n' "x ghp_FAKEFAKEFAKEFAKEFAKEFAKE y" | redact_for_markdown)"
  [ "$out" = "x ***REDACTED-GH-TOKEN*** y" ]
}

# 20k-case harness (MQ15): a comment opened before a key header and closed on a
# line the key-block pass drops would show the first part of a token it split.
@test "redact_for_markdown: a comment whose close is in a dropped key block fails closed" {
  out="$(printf '%s\n' 'x Bearer FAKEFAKEFAKE<!--' "-->FAKEFAKEFAKE2 $B" FAKEKEYBODY1 "$E" after | redact_for_markdown)"
  [ "$out" = "$M" ]
  out="$(printf '%s\n' 'x ghp_FAKEFAKE<!--' "$B" '-->FAKEFAKEFAKEFAKEFAKE' "$E" after | redact_for_markdown)"
  [ "$out" = "$M" ]
  # The other way round: the comment opens on a key line and closes after it.
  out="$(printf '%s\n' "$B <!--" FAKEKEYBODY1 "$E" "-->FAKEFAKEFAKEFAKE2 after" | redact_for_markdown)"
  [ "$out" = "$M" ]
  out="$(printf '%s\n' "$B K $E ghp_FAKEFAKEFAK<!--" "$E" "-->FAKEFAKEFAKEFAKE3 after" | redact_for_markdown)"
  [ "$out" = "$M" ]
  # The comment's close is on a dropped line and a later close on a kept line
  # ends it (security read): nothing is left open, but the pairing changed.
  out="$(printf '%s\n' 'x Bearer FAKEFAKEFAKE<!--' "-->FAKEFAKEFAKE2 ${B}K${E}" "$E" 'y -->tail' | redact_for_markdown)"
  [ "$out" = "$M" ]
  # An open comment with no key header in the text is still shown escaped.
  out="$(printf '%s\n' 'x <!-- open' | redact_for_markdown)"
  [ "$out" = "x &lt;!-- open" ]
}

@test "redact_for_markdown: a failed count fails the run with no output" {
  # The first two wc calls (the '<!--' counts) succeed; the '-->' counts after
  # them fail. wc runs in a subshell, so count in a file.
  : > "$BATS_TEST_TMPDIR/wc-calls"
  wc() {
    echo x >> "$BATS_TEST_TMPDIR/wc-calls"
    (( $(command wc -l < "$BATS_TEST_TMPDIR/wc-calls") > 2 )) && return 1
    command wc "$@"
  }
  run redact_for_markdown < <(printf '%s\n' 'x Bearer FAKEFAKEFAKE<!--' "-->FAKEFAKEFAKE2 ${B}K${E}" "$E" 'y -->tail')
  [ "$status" -ne 0 ]
  [ -z "$output" ]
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

# The same for the `<!--` counts and for the counts on the raw input, which run
# only when the input holds a key header (security read of the #3199 merge).
@test "redact_for_markdown: a grep error on any delimiter count fails closed, with and without pipefail" {
  in1="ghp_FAKE<!-- sk-FAKEFAKEFAKEFAKEFAKEFAKE-->TAILTAILTAILTAILTAIL22 end"
  in2="x <!-- c --> y ${B}K${E}"
  local delim f po inp
  for inp in "$in1" "$in2"; do
    out="$(printf '%s\n' "$inp" | redact_for_markdown)"
    [ -n "$out" ]
  done
  for delim in '<!--' '-->'; do
    for f in blocks tokens in; do
      inp="$in1"; [ "$f" = in ] && inp="$in2"
      for po in +o -o; do
        out="$(set "$po" pipefail
          FAIL_ON="$f" FAIL_DELIM="$delim"
          grep() { case " $* " in *" -- $FAIL_DELIM "*"/$FAIL_ON "*) return 2 ;; esac; command grep "$@"; }
          printf '%s\n' "$inp" | redact_for_markdown)" && rc=0 || rc=$?
        [ "$rc" -ne 0 ] || { echo "$delim $f $po: rc 0"; return 1; }
        [ -z "$out" ] || { echo "$delim $f $po: $out"; return 1; }
      done
    done
  done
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

@test "redact_for_markdown: a Bearer prefix left before a Bearer marker after comment removal is dropped" {
  out="$(printf '%s\n' 'Bearer FAKEFIRST<!-- c -->Bearer FAKEFAKEFAKEFAKEFAKEFAKE1' | redact_for_markdown)"
  [[ "$out" != *FAKEFIRST* ]]
  [[ "$out" == *"Bearer ***REDACTED***"* ]]
}

# Escalation on #3200 (IC_kwDOR9SdIs8AAAAB7iZ71A): the full pass before the
# strip took `sk-...-bearer` as a key, so the Bearer rule no longer saw its
# introducer once the comment was gone, and the value showed; main's order
# (strip, then one redact_secrets) keeps the kebab word and masks the value.
# The same when the strip glues a GitHub token to `sk`: main's GitHub rule
# takes the `sk`, so its sk- rule never starts. Whatever a comment split,
# glued or hid, no value main's order masks shows.
@test "redact_for_markdown: never weaker than strip then redact_secrets (kebab word, comment split, earlier rule)" {
  local v='FAKEVALUEabcdefghij0123456789' inp out ref
  for inp in \
    "ta<!--x-->sk-list-manager-for-everything-bearer $v end" \
    "ta<!--x-->sk-list-manager-for-everything-bea<!--y-->rer $v end" \
    "x ta<!---->sk-list-manager-for-everything-bearer $v end" \
    "ghr_FAKEFAKEFAKEFAKEFAKE1<!--x-->sk-FAKEFAKEFAKEFAKEFAKE-bearer $v end" \
    "ghr_FAKEFAKEFAKEFAKE<!--x-->FAKEsk-FAKEFAKEFAKEFAKEFAKE-bearer $v end" \
    "github_pat_FAKEFAKEFAKEFAKE<!--x-->FAKEsk-FAKEFAKEFAKEFAKEFAKE-bearer $v end" \
    "ri<!--
-->sk-fake-words-here-for-a-test-bearer $v end"; do
    ref="$(printf '%s\n' "$inp" | redact_private_key_blocks | redact_strip_html_comments | redact_secrets)"
    [[ "$ref" != *"$v"* ]] || { echo "case no longer masked by main's order: $inp"; return 1; }
    out="$(printf '%s\n' "$inp" | redact_for_markdown)" || { echo "rc $? on: $inp"; return 1; }
    [[ "$out" != *FAKEVALUE* ]] || { echo "$inp -> $out"; return 1; }
  done
  # A value main's order masks once and shows once: it may show once, not twice
  # (a caller that cuts the text could keep the copy main masked).
  inp="task-list-manager-for-everything-bearer $v x y $v"
  ref="$(printf '%s\n' "$inp" | redact_private_key_blocks | redact_strip_html_comments | redact_secrets)"
  [ "$ref" = "task-list-manager-for-everything-Bearer ***REDACTED*** x y $v" ]
  out="$(printf '%s\n' "ta<!---->sk-list-manager-for-everything-bearer $v x y $v" | redact_for_markdown)"
  [ "$(grep -o FAKEVALUE <<<"$out" | wc -l | tr -d ' ')" -le 1 ] || { echo "$out"; return 1; }
  # The guard does not touch text main's order leaves the same.
  out="$(printf '%s\n' 'task-list <!-- c --> done, sk-FAKEFAKEFAKEFAKEFAKEFAKE1 x' | redact_for_markdown)"
  [ "$out" = "task-list  done, ***REDACTED-API-KEY*** x" ]
}

@test "redact_for_markdown: a failed main-order pass or compare fails closed with no output" {
  local inp='ta<!--x-->sk-list-manager-for-everything-bearer FAKEVALUEabcdefghij0123456789 end'
  # The third strip call is the main-order pass's. The second runs in a
  # pipeline (a subshell), so count in a file.
  : > "$BATS_TEST_TMPDIR/strip-calls"
  eval "real_$(declare -f redact_strip_html_comments)"
  redact_strip_html_comments() {
    echo x >> "$BATS_TEST_TMPDIR/strip-calls"
    if (( $(command wc -l < "$BATS_TEST_TMPDIR/strip-calls") > 2 )); then cat > /dev/null; printf 'PARTIAL\n'; return 1; fi
    real_redact_strip_html_comments
  }
  run redact_for_markdown <<<"plain text"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  source "$BATS_TEST_DIRNAME/../scripts/lib/redact.sh"
  # The compare itself (the only awk with a `seen` table).
  awk() { case "$*" in *seen*) cat > /dev/null 2>&1; return 2 ;; esac; command awk "$@"; }
  for x in "plain text" "$inp"; do
    run redact_for_markdown <<<"$x"
    [ "$status" -ne 0 ]
    [ -z "$output" ]
  done
}

@test "an SSH2 PUBLIC KEY footer inside an SSH2 private-key block does not close it" {
  local f pub="---- END SSH2 PUBLIC KEY ----"
  for f in redact_secrets redact_private_key_blocks redact_for_markdown; do
    out="$(printf '%s\n' before "$S2B" FAKEKEYBODY1 "$pub" FAKEKEYBODY2 "$S2E" after | "$f")"
    [ "$out" = "before
$M
after" ] || { echo "$f: $out"; return 1; }
    out="$(printf '%s\n' before "$S2B" FAKEKEYBODY1 "$pub" FAKEKEYBODY2 | "$f")"
    no_key_material "$out" || { echo "$f: $out"; return 1; }
  done
}

# A run cancelled mid-way (the input still being read) leaves no temp file with
# the unredacted input, and the caller's own traps still run.
@test "redact_for_markdown: INT or TERM removes the temp files; the caller's traps are kept" {
  command -v perl >/dev/null || skip "perl runs the caller in its own process group"
  local sig pid i tmp="$BATS_TEST_TMPDIR/rfm" fifo="$BATS_TEST_TMPDIR/fifo" log="$BATS_TEST_TMPDIR/log"
  for sig in INT TERM; do
    mkdir -p "$tmp"; rm -f "$fifo" "$log"; mkfifo "$fifo"
    perl -e '$SIG{INT} = "DEFAULT"; $SIG{TERM} = "DEFAULT"; setpgrp(0, 0); exec @ARGV' bash -c '
      source "$1"; R=$3 L=$4
      mktemp() { command mktemp -d "$R/rfm.XXXXXX"; }
      # To the log by name: a trap can run while the call has stdout on /dev/null.
      trap "echo CALLER-EXIT >> \"\$L\"" EXIT
      trap "echo CALLER-INT >> \"\$L\"; exit 9" INT
      redact_for_markdown < "$2" > /dev/null
      echo NOT-REACHED >> "$L"' _ "$BATS_TEST_DIRNAME/../scripts/lib/redact.sh" "$fifo" "$tmp" "$log" > /dev/null 2>&1 &
    pid=$!
    exec 7> "$fifo"  # not fd 3: bats writes its report there
    printf '%s\n' 'input ghp_FAKEFAKEFAKEFAKEFAKEFAKE' >&7
    for i in $(seq 100); do [ -n "$(find "$tmp" -type f)" ] && break; sleep 0.1; done
    [ -n "$(find "$tmp" -type f)" ] || { echo "$sig: no temp file seen"; return 1; }
    kill -"$sig" -- -"$pid"
    exec 7>&-
    wait "$pid" || true
    # A caller killed by TERM does not wait for the function's subshell.
    for i in $(seq 100); do [ -z "$(find "$tmp" -mindepth 1)" ] && break; sleep 0.1; done
    [ -z "$(find "$tmp" -mindepth 1)" ] || { echo "$sig: left $(find "$tmp" -mindepth 1)"; return 1; }
    grep -q CALLER-EXIT "$log" || { echo "$sig: $(cat "$log")"; return 1; }
    [ "$sig" = TERM ] || grep -q CALLER-INT "$log" || { echo "$sig: $(cat "$log")"; return 1; }
    if grep -q NOT-REACHED "$log"; then echo "$sig: $(cat "$log")"; return 1; fi
  done
  # A normal call leaves the caller's traps as they were (in a child shell:
  # bats has its own EXIT trap).
  run bash -c 'source "$1"; trap "echo mine" EXIT INT TERM; b="$(trap -p)"
    out="$(printf "%s\n" x | redact_for_markdown)"
    [ "$out" = x ] && [ "$(trap -p)" = "$b" ] && echo SAME' _ "$BATS_TEST_DIRNAME/../scripts/lib/redact.sh"
  [ "$output" = "SAME
mine" ]
}

# The same with the signal sent to the function's subshell only, and with a
# caller that ignores the signal (security read of the #3200 fixes).
@test "redact_for_markdown: a signal to the function alone cleans up; a signal the caller ignores stays ignored" {
  command -v pgrep >/dev/null || skip "pgrep finds the function's subshell"
  command -v perl >/dev/null || skip "perl starts the caller with INT not ignored"
  local sig ign pid sub i tmp="$BATS_TEST_TMPDIR/rfm" fifo="$BATS_TEST_TMPDIR/fifo" log="$BATS_TEST_TMPDIR/log"
  for ign in no yes; do
    for sig in INT TERM; do
      mkdir -p "$tmp"; rm -f "$fifo" "$log"; mkfifo "$fifo"
      # perl: a job started with & has INT ignored, so it is reset first.
      perl -e '$SIG{INT} = "DEFAULT"; $SIG{TERM} = "DEFAULT"; exec @ARGV' bash -c '
        source "$1"; R=$3 L=$4
        mktemp() { command mktemp -d "$R/rfm.XXXXXX"; }
        [ "$5" = yes ] && trap "" "$6"
        out="$(redact_for_markdown < "$2")"; st=$?
        echo "status=$st out=$out" >> "$L"' _ "$BATS_TEST_DIRNAME/../scripts/lib/redact.sh" "$fifo" "$tmp" "$log" "$ign" "$sig" \
        > /dev/null 2>&1 &
      pid=$!
      exec 7> "$fifo"  # not fd 3: bats writes its report there
      printf '%s\n' 'input ghp_FAKEFAKEFAKEFAKEFAKEFAKE' >&7
      for i in $(seq 100); do [ -n "$(find "$tmp" -type f)" ] && break; sleep 0.1; done
      [ -n "$(find "$tmp" -type f)" ] || { echo "$ign $sig: no temp file seen"; return 1; }
      # The caller's child is the command substitution; its child is the function's subshell.
      sub="$(pgrep -P "$(pgrep -P "$pid" | head -1)" | head -1)"
      [ -n "$sub" ] || { echo "$ign $sig: no subshell found"; return 1; }
      kill -"$sig" "$sub"
      sleep 0.3
      exec 7>&-
      wait "$pid" || true
      for i in $(seq 100); do [ -z "$(find "$tmp" -mindepth 1)" ] && break; sleep 0.1; done
      [ -z "$(find "$tmp" -mindepth 1)" ] || { echo "$ign $sig: left $(find "$tmp" -mindepth 1)"; return 1; }
      if [ "$ign" = yes ]; then
        [ "$(cat "$log")" = "status=0 out=input ***REDACTED-GH-TOKEN***" ] || { echo "$ign $sig: $(cat "$log")"; return 1; }
      else
        want=130; [ "$sig" = TERM ] && want=143
        [ "$(cat "$log")" = "status=$want out=" ] || { echo "$ign $sig: $(cat "$log")"; return 1; }
      fi
    done
  done
}
