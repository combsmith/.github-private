# shellcheck shell=bash
# scripts/lib/redact.sh — the single credential-redaction helper.
#
# Extracted so every caller reuses one definition rather than re-implementing it
# (the drift .github-private#1775 AC #4 exists to prevent). Sourced by
# scripts/dev-lead-fix-reviews.sh, scripts/lib/persona-runner.sh, engine.sh and
# every script that posts model-written text to GitHub (#2830: post-pr-review.sh,
# aw.sh, aw-dependency-advisory.sh, decision-brief/post-discussion.sh,
# initiative-planner/lib/mutations.sh, dev-lead-fix-issue.sh).
# tests/test_github_post_redaction_audit.bats fails on a new posting script until
# it is classified as redacting or exempt. Defines a function only; runs nothing
# at source time and does not call `set`.

# redact_secrets: scrub common credential token formats from stdin → stdout.
# Defense-in-depth before publishing agent/model output to a PR comment, run
# artifact, or job summary — the text can include curl/gh invocations whose
# stderr leaks tokens, or echoed environment variables. Patterns cover GitHub,
# OpenAI/Anthropic, AWS, Google OAuth, generic bearer tokens, and private-key
# blocks (PEM, PGP, SSH2).
#
# Private-key blocks go first (redact_private_key_blocks), on the raw text, so a
# token rule never touches a header or footer: a token rule whose class holds
# '-' (sk-, ya29., Bearer, AIza) run on into a header ate its dashes and let the
# key body through (#2953). A block still open at the end of the input leaves
# one marker line in its place (#2963), so a caller that needs to know the text
# was cut short appends an end line and checks that it is still the last line.
# The token rules then run on the lines that are left, in their old order.
#
# The sk- rule has no word boundary, so it also catches a key run on from an
# escape or another token: `\nsk-`, `\tsk-`, `%0Ask-`, `KEY=sk-`. A whole
# kebab-case word is kept out of it (#2964), decided on the whole token: a
# run of the key rule's bytes ([A-Za-z0-9_-]) that
#   - starts the line or follows a byte other than those, `\` or a backtick
#     (so `\nsk-...` and `` `nsk-... `` are not words);
#   - is all lowercase ASCII letters in two or more hyphen-separated parts
#     (no digit, no capital, no `_`, no doubled or end hyphen);
#   - does not itself start with `sk-`.
# Any other token gets the sk- rule unchanged. The word is judged on the
# line as it came, before any token rule runs: the GitHub token and PAT rules
# run before the sk- rule (as they always have) and can leave a lowercase
# kebab-looking prefix, as `tokensk-<letters>ghp_...` would. Such a word has
# no `_`, capital or digit, so those two rules never change it or the bytes
# either side of it. It takes one pass per line (linear, no loop): the first
# three lines put a newline (a byte sed never has in a line) before each such
# word: after a separator, at the start of the line (on its own: `(^|...)` in
# one pattern is quadratic under GNU sed in a UTF-8 locale), and right after a
# word already marked, whose separator the first line used up; the sk- line
# then skips a marked word whole or turns a key into a newline; the next two
# lines drop the marks and turn each newline left into the key marker. A
# replacement writes the newline as a backslash and a real newline (POSIX).
redact_secrets() {
  local lo='abcdefghijklmnopqrstuvwxyz'
  local word="(([abcdefghijklmnopqrtuvwxyz][$lo]*|s|s[abcdefghijlmnopqrstuvwxyz][$lo]*|sk[$lo]+)(-[$lo]+)+)"
  local before="[^-A-Za-z0-9_\\\`]" after="([^-A-Za-z0-9_]|\$)"
  redact_private_key_blocks --marker-at-end | sed -E \
    -e "s/($before)$word$after/\\1\\
\\2\\5/g" \
    -e "s/^$word$after/\\
\\1\\4/" \
    -e "s/(\\n[$lo-]+$before)$word$after/\\1\\
\\2\\5/g" \
    -e 's/(gh[opsu]|ghr)_[A-Za-z0-9_]{20,}/***REDACTED-GH-TOKEN***/g' \
    -e 's/github_pat_[A-Za-z0-9_]{20,}/***REDACTED-GH-PAT***/g' \
    -e "s/(\\n[$lo][$lo-]*)|sk-(ant-)?[A-Za-z0-9_-]{20,}/\\1\\
/g" \
    -e "s/\\n([$lo][$lo-]*)\\n/\\1/g" \
    -e 's/\n/***REDACTED-API-KEY***/g' \
    -e 's/AKIA[A-Z0-9]{16}/***REDACTED-AWS-KEY***/g' \
    -e 's/AIza[A-Za-z0-9_-]{35}/***REDACTED-GOOGLE-KEY***/g' \
    -e 's|ya29\.[A-Za-z0-9_-]+|***REDACTED-GOOGLE-OAUTH***|g' \
    -e 's/[Bb]earer [A-Za-z0-9._-]{20,}/Bearer ***REDACTED***/g'
  local st=("${PIPESTATUS[@]}")
  (( st[0] == 0 && st[1] == 0 ))
}

# redact_private_key_blocks: redact private-key blocks only (no token rules),
# stdin → stdout. The first stage of redact_secrets and of redact_for_markdown.
#
# Whole lines, fail closed: every line from one holding a key header through
# the next later line that closes it becomes one marker. A header with no such
# footer drops everything to the end of the input, with no marker. A complete
# block on one line does not close itself either, so the lines after it are
# dropped up to the next footer line, as before #2953. So a caller that
# appends a marker or key after model text must redact the model text BEFORE
# appending it, as initiative-planner/apply-plan.sh does (#2830). Do not narrow these rules:
# tests/test_redact.bats holds the cases from the #2953 security reads.
#
# Three kinds, each tracked on its own, so a footer of one kind never closes
# another kind's block: PEM (-----BEGIN ... PRIVATE KEY-----), PGP
# (... PRIVATE KEY BLOCK-----) and SSH2 / RFC 4716 (---- BEGIN SSH2 ... ----,
# any SSH2 block). An SSH2 block whose header holds PRIVATE is also tracked
# on its own, so only an SSH2 footer holding PRIVATE closes it: a PUBLIC KEY
# footer inside it keeps it open. A footer closes its block only when
#   - it is on a later line than the header, and that line holds no header
#     and no text a token rule matches (on such a line a newline is put
#     before every `END ` that follows a '-' or '- ', so no footer on it
#     matches; it is taken out again on a line that is kept);
#   - no '-' follows it on its line (a footer that runs on into more dashes or
#     a second key keeps the block open);
#   - it is not glued to a token-class character on its left: a token rule run
#     on into it would have broken it in the old order, which kept the block
#     open; this keeps it open whatever the order. One '-' may come first, at
#     the start of the line or after a byte outside that class (a removed line
#     in a diff): no token rule reaches it there;
#   - (PEM) each word before PRIVATE KEY is under 20 letters, so no AKIA rule
#     could have matched inside it (belt and braces: such a word already
#     matches the token rule above).
# A line in a block is prefixed with a newline (a byte no line holds), and then
# with a newline and 'O' while its block stays open after it (so the byte
# before the line's own text is always a newline, never the 'O', and newline,
# 'O', newline is only ever that mark). Each run of
# such lines prints one marker where it ends: before the next kept line, or at
# the end of the input if every block is closed by then. A block still open at
# the end prints none, as GNU sed's c\ did (with --marker-at-end, which
# redact_secrets passes, it prints one, #2963). The hold space holds a newline
# while a run is going on, nothing otherwise. A replacement writes the newline as a
# backslash and a real newline (POSIX); `\n` in a pattern is POSIX. No
# substitution matches the empty string at the end of a line: BSD sed aborts on
# one when the line holds a NUL byte in a UTF-8 locale.
redact_private_key_blocks() {
  # --marker-at-end: a block still open at the end prints the marker too.
  local open_end='/\nO\n/d'
  [[ "${1:-}" == --marker-at-end ]] && open_end='$!d'
  sed -E \
    -e '/-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----|-{4,} ?BEGIN SSH2 [A-Z ]*-{4,}/s/-( ?)END /-\1\
END /g' \
    -e '/(gh[opsu]|ghr)_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-(ant-)?[A-Za-z0-9_-]{20,}|AKIA[A-Z0-9]{16}|AIza[A-Za-z0-9_-]{35}|ya29\.[A-Za-z0-9_-]|[Bb]earer [A-Za-z0-9._-]{20,}/s/-( ?)END /-\1\
END /g' \
    -e '/-----BEGIN [A-Z ]*PRIVATE KEY-----/,/(^|[^A-Za-z0-9._-])-?-----END ([A-Z]{0,19} )*PRIVATE KEY-----[^-]*$/{' \
    -e 's/^/\
/' -e '/(^|[^A-Za-z0-9._-])-?-----END ([A-Z]{0,19} )*PRIVATE KEY-----[^-]*$/!s/^/\
O/' -e '}' \
    -e '/-----BEGIN [A-Z ]*PRIVATE KEY BLOCK-----/,/(^|[^A-Za-z0-9._-])-?-----END [A-Z ]*PRIVATE KEY BLOCK-----[^-]*$/{' \
    -e 's/^/\
/' -e '/(^|[^A-Za-z0-9._-])-?-----END [A-Z ]*PRIVATE KEY BLOCK-----[^-]*$/!s/^/\
O/' -e '}' \
    -e '/-{4,} ?BEGIN SSH2 [A-Z ]*-{4,}/,/(^|[^A-Za-z0-9._-])-{4,} ?END SSH2 [A-Z ]*-{4,}[^-]*$/{' \
    -e 's/^/\
/' -e '/(^|[^A-Za-z0-9._-])-{4,} ?END SSH2 [A-Z ]*-{4,}[^-]*$/!s/^/\
O/' -e '}' \
    -e '/-{4,} ?BEGIN SSH2 [A-Z ]*PRIVATE[A-Z ]*-{4,}/,/(^|[^A-Za-z0-9._-])-{4,} ?END SSH2 [A-Z ]*PRIVATE[A-Z ]*-{4,}[^-]*$/{' \
    -e 's/^/\
/' -e '/(^|[^A-Za-z0-9._-])-{4,} ?END SSH2 [A-Z ]*PRIVATE[A-Z ]*-{4,}[^-]*$/!s/^/\
O/' -e '}' \
    -e '/^\n/!{' -e 's/\nEND /END /g' -e 'x' -e '/^\n$/i\
***REDACTED-PRIVATE-KEY***' -e 's/^\n$//' -e 'x' -e 'b' -e '}' \
    -e '$!{' -e 'x' -e 's/^$/\
/' -e 'x' -e 'd' -e '}' \
    -e "$open_end" \
    -e 'c\
***REDACTED-PRIVATE-KEY***'
}

# redact_for_markdown: the order for text GitHub renders as markdown (#2953):
# private-key blocks only, then the full redact_secrets, then strip HTML
# comments, then redact_secrets again, then drop any token-class run glued to a
# marker, on either side (a comment can split a token so the full pass masks
# only its suffix, leaving the first part just before the marker). The first
# pass catches every whole key header.
#
# The full pass before the strip keeps this at least as strict as
# redact_secrets on the key-block output: the strip only removes text, and the
# steps after it only redact. Without it, a comment between two tokens glued
# them once removed, and the first token's rule ran on into the second token's
# keyword (`bearer`, `_ya29`) and left its value. A token a comment split is
# caught by the second pass when its first part is below its rule's length,
# and by the last step when the first part was already redacted and its rest
# now follows the marker.
#
# Three inputs fail closed (the whole text becomes one marker), since that order
# would miss them:
#   - a key header that only forms when a comment is removed (a comment inside
#     the header or its dashes): the full pass could eat its dashes before the
#     strip joined it. Seen as a header left in the key-block output with
#     comments stripped.
#   - a token run on into a comment's closing `-->`: the full pass eats its
#     dashes, the comment then covers other text, and a token it split is not
#     joined. Seen as fewer `-->`, or a different count of `<!--`, after the
#     full pass than before it.
#   - a comment whose `<!--` or `-->` was on a line the key-block pass
#     dropped: the comments then pair up differently, and the part of a token
#     a comment split, or text one hid, would show. Seen as fewer `<!--` or
#     `-->` in the key-block output than in the input, when the input held a
#     key header.
# The output is also never weaker than main's order (the strip, then one
# redact_secrets): a token-class word it leaves on a line more often than
# main's order does there makes the whole text one marker (see the check).
# Temp files, not variables, carry the text, so NUL bytes are not dropped
# (dropping them could glue two tokens). Any failed stage returns 1 with no
# output, and a failed write of the output returns 1. Every failing step is
# checked, so a caller's errexit cannot stop the function before its cleanup.
# The body runs in a subshell, so its traps never replace a caller's: on EXIT,
# INT or TERM they remove the temp files (they hold the unredacted input), and
# a signal is then raised again, so the caller sees the run killed by it. A
# signal the caller ignores is left ignored.
redact_for_markdown() (
  local d rc=0 n1 n2 n1_open n2_open hdr open_cut kh weaker f
  d="$(mktemp -d)" || return 1
  trap '_redact_rm_temp "$d" 2>/dev/null' EXIT
  # A signal the caller ignores stays ignored (`trap -p` shows it as '').
  [[ "$(trap -p INT)" == "trap -- '' SIGINT" ]] \
    || trap '_redact_rm_temp "$d" 2>/dev/null; trap - INT; kill -INT "${BASHPID:-}" 2>/dev/null; exit 130' INT
  [[ "$(trap -p TERM)" == "trap -- '' SIGTERM" ]] \
    || trap '_redact_rm_temp "$d" 2>/dev/null; trap - TERM; kill -TERM "${BASHPID:-}" 2>/dev/null; exit 143' TERM
  if cat > "$d/in" \
    && redact_private_key_blocks < "$d/in" > "$d/blocks" \
    && redact_strip_html_comments < "$d/blocks" > "$d/stripped" \
    && redact_secrets < "$d/blocks" > "$d/tokens"; then
    hdr=0
    LC_ALL=C grep -aEq -- '-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----|-{4,} ?BEGIN SSH2 [A-Z ]*-{4,}' "$d/stripped" || hdr=$?
    # grep exits 1 on no match; only an error (2) fails. No pipeline, so the
    # error is seen with or without pipefail.
    LC_ALL=C grep -ao -- '<!--' "$d/blocks" > "$d/n1-open" || (( $? == 1 )) || rc=1
    LC_ALL=C grep -ao -- '<!--' "$d/tokens" > "$d/n2-open" || (( $? == 1 )) || rc=1
    LC_ALL=C grep -ao -- '-->' "$d/blocks" > "$d/n1" || (( $? == 1 )) || rc=1
    LC_ALL=C grep -ao -- '-->' "$d/tokens" > "$d/n2" || (( $? == 1 )) || rc=1
    n1_open="$(wc -l < "$d/n1-open")" || rc=1
    n2_open="$(wc -l < "$d/n2-open")" || rc=1
    n1="$(wc -l < "$d/n1")" || rc=1
    n2="$(wc -l < "$d/n2")" || rc=1
    # When the input held a key header, the key-block pass dropped lines. If
    # one of them held a `<!--` or `-->`, the comments pair up differently from
    # the text as written, and a token a comment split (or text one hid) can
    # show cut off from the rest. Kept lines come out byte for byte and a marker
    # holds neither string, so a count that differs means a dropped line held
    # one. grep exits 1 on no match; 2 is an error.
    open_cut=1 kh=0
    LC_ALL=C grep -aEq -- '-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----|-{4,} ?BEGIN SSH2 [A-Z ]*-{4,}' "$d/in" || kh=$?
    if (( kh == 0 )); then
      local oi ob ci cb
      for f in in blocks; do
        LC_ALL=C grep -ao -- '<!--' "$d/$f" > "$d/o-$f" || (( $? == 1 )) || rc=1
        LC_ALL=C grep -ao -- '-->' "$d/$f" > "$d/c-$f" || (( $? == 1 )) || rc=1
      done
      oi="$(wc -l < "$d/o-in")" || rc=1
      ob="$(wc -l < "$d/o-blocks")" || rc=1
      ci="$(wc -l < "$d/c-in")" || rc=1
      cb="$(wc -l < "$d/c-blocks")" || rc=1
      if (( rc == 0 )) && [[ "$oi" != "$ob" || "$ci" != "$cb" ]]; then
        open_cut=0
      fi
    elif (( kh > 1 )); then
      open_cut=2
    fi
    if (( rc != 0 || hdr > 1 || open_cut > 1 )); then
      rc=1
    elif (( hdr == 0 || open_cut == 0 || n2_open != n1_open || n2 < n1 )); then
      printf '%s\n' '***REDACTED-PRIVATE-KEY***' || rc=1
    else
      # Into a file first, so a failed stage prints nothing. The `&& ... ||`
      # keeps a caller's errexit from leaving here before the check and the
      # cleanup; PIPESTATUS is still the pipeline's on either branch.
      local st
      redact_strip_html_comments < "$d/tokens" | redact_secrets \
        | sed -E -e 's/(\*\*\*REDACTED[A-Z-]*\*\*\*)[A-Za-z0-9._-]+/\1/g' \
          -e 's/[Bb]earer [A-Za-z0-9._-]*(Bearer \*\*\*REDACTED\*\*\*)/\1/g' \
          -e 's/[A-Za-z0-9._-]+(\*\*\*REDACTED[A-Z-]*\*\*\*)/\1/g' > "$d/out" \
        && st=("${PIPESTATUS[@]}") || st=("${PIPESTATUS[@]}")
      if (( st[0] == 0 && st[1] == 0 && st[2] == 0 )); then
        # Never weaker than main's order (strip, then one redact_secrets): the
        # full pass before the strip can mask a token whose text, once the
        # comment is gone, a later rule needed as context (`ta<!--x-->sk-...-
        # bearer VALUE`: main keeps the kebab word and masks VALUE after
        # `bearer`; the full pass masks the sk- key and VALUE shows). So main's
        # order runs too, and every token-class word left on a line of the
        # output must be a word left on the same line of main's output, as
        # many times over (a value main masks once and shows once must not
        # show twice); otherwise the whole text becomes one marker. Both outputs have the
        # same lines: the passes before the strip change no newline and no
        # comment delimiter (checked above). NUL bytes are mapped first, as
        # not every awk reads them.
        redact_strip_html_comments < "$d/blocks" | redact_secrets > "$d/main" \
          && st=("${PIPESTATUS[@]}") || st=("${PIPESTATUS[@]}")
        if (( st[0] == 0 && st[1] == 0 )) \
          && LC_ALL=C tr '\000' '\001' < "$d/main" > "$d/main-c" \
          && LC_ALL=C tr '\000' '\001' < "$d/out" > "$d/out-c"; then
          weaker=0
          LC_ALL=C awk '
            {
              gsub(/[Bb]earer \*\*\*REDACTED\*\*\*/, " ")
              gsub(/\*\*\*REDACTED[A-Z-]*\*\*\*/, " ")
              gsub(/[^-A-Za-z0-9._]+/, " ")
              n = split($0, w, " ")
            }
            FNR == NR { for (i = 1; i <= n; i++) seen[FNR, w[i]]++; nm = FNR; next }
            { for (i = 1; i <= n; i++) if (--seen[FNR, w[i]] < 0) exit 1; no = FNR }
            END { if (no != nm) exit 1 }' "$d/main-c" "$d/out-c" || weaker=$?
          if (( weaker == 0 )); then
            cat "$d/out" || rc=1
          elif (( weaker == 1 )); then
            printf '%s\n' '***REDACTED-PRIVATE-KEY***' || rc=1
          else
            rc=1
          fi
        else
          rc=1
        fi
      else
        rc=1
      fi
    fi
  else
    rc=1
  fi
  _redact_rm_temp "$d" || rc=1
  trap - EXIT INT TERM
  return "$rc"
)

# _redact_rm_temp DIR: remove redact_for_markdown's temp files and DIR. Returns
# 1 if a file could not be removed (not for DIR itself). A fixed list, so the
# caller's IFS and glob options do not matter.
_redact_rm_temp() {
  local f rst=0
  for f in in blocks stripped tokens n1 n2 n1-open n2-open out main main-c out-c \
    o-in o-blocks c-in c-blocks; do
    rm -f -- "$1/$f" || rst=1
  done
  rmdir -- "$1" 2>/dev/null
  return "$rst"
}

# redact_strip_html_comments: remove every HTML comment from stdin → stdout in
# one linear pass (from `<!--` to the first `-->` after it, across lines), then
# escape each remaining `<!` as `&lt;!` (#2953). GitHub hides a comment when it
# renders, so a token split by one reads whole to a person. Callers use it
# through redact_for_markdown, which redacts before and after it. An
# unterminated `<!--` stays as visible, escaped text.
redact_strip_html_comments() {
  awk '
    { s = s (NR > 1 ? "\n" : "") $0 }
    END {
      out = ""
      while ((i = index(s, "<!--")) > 0) {
        rest = substr(s, i + 4)
        j = index(rest, "-->")
        if (j == 0) break
        out = out substr(s, 1, i - 1)
        s = substr(rest, j + 3)
      }
      s = out s
      out = ""
      while ((i = index(s, "<!")) > 0) {
        out = out substr(s, 1, i - 1) "&lt;!"
        s = substr(s, i + 2)
      }
      printf "%s\n", out s
    }'
}
