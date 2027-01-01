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
# OpenAI/Anthropic, AWS, Google OAuth, generic bearer tokens, and PEM private
# keys.
redact_secrets() {
  # The PEM range (-----BEGIN ... -----END ...) uses sed's c\ range-change
  # so the *entire* multiline block is replaced — header line alone leaves
  # the key body lines intact and still leakable.
  #
  # The range closes only on a footer with no further '-' after it, so a footer
  # line that also opens a second key keeps the range open (fail closed).
  #
  # A header with no footer after it drops everything to the end of the input,
  # with no marker. That is deliberate: it never lets key material through,
  # whatever the line endings or layout. So a caller that appends a marker or
  # key after model text must redact the model text BEFORE appending it, as
  # initiative-planner/apply-plan.sh does (#2830). Do not narrow these rules:
  # tests/test_redact.bats holds the cases from the #2953 security reads.
  #
  # A key header is fenced off from the token rules first (#2953 review). A
  # token rule whose class holds '-' (sk-, ya29., Bearer, AIza) run on into a
  # header ate its leading dashes, so the header no longer matched and the key
  # body passed through. The first line puts a newline (a byte sed never has
  # in a line, and in no token class) before each header, so a token stops
  # there; the last line removes it. Only the header is fenced: a token run on
  # into a footer still breaks it and keeps the range open, as before (fail
  # closed). The rules otherwise run in their old order, so the output differs
  # from before only where a token touched a header. The one-line block takes
  # any token-class run glued to its header with it, as the token rule did
  # when it counted the header's dashes. A replacement writes the newline as a
  # backslash and a real newline (POSIX); `\n` in a pattern is POSIX.
  #
  # The one-line rule matches complete blocks only: each body may not hold five
  # dashes in a row, so a match never starts at a header that has no footer
  # before the next header. That start is left for the range rule to open
  # (#2953). Complete blocks on one line, and the text between them, still
  # become one marker.
  sed -E \
    -e 's/-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----/\
&/g' \
    -e 's/(gh[opsu]|ghr)_[A-Za-z0-9_]{20,}/***REDACTED-GH-TOKEN***/g' \
    -e 's/github_pat_[A-Za-z0-9_]{20,}/***REDACTED-GH-PAT***/g' \
    -e 's/sk-(ant-)?[A-Za-z0-9_-]{20,}/***REDACTED-API-KEY***/g' \
    -e 's/AKIA[A-Z0-9]{16}/***REDACTED-AWS-KEY***/g' \
    -e 's/AIza[A-Za-z0-9_-]{35}/***REDACTED-GOOGLE-KEY***/g' \
    -e 's|ya29\.[A-Za-z0-9_-]+|***REDACTED-GOOGLE-OAUTH***|g' \
    -e 's/[Bb]earer [A-Za-z0-9._-]{20,}/Bearer ***REDACTED***/g' \
    -e 's/([Bb]earer )?[A-Za-z0-9._-]*\n(-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----([^-]|-{1,4}[^-])*-----END [A-Z ]*PRIVATE KEY( BLOCK)?-----)(([^-]|-{1,4}[^-])*-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----([^-]|-{1,4}[^-])*-----END [A-Z ]*PRIVATE KEY( BLOCK)?-----)*/***REDACTED-PRIVATE-KEY***/g' \
    -e '/-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----/,/-----END [A-Z ]*PRIVATE KEY( BLOCK)?-----[^-]*$/c\
***REDACTED-PRIVATE-KEY***' \
    -e 's/\n//g'
}

# redact_private_key_blocks: redact private-key blocks only (no token rules),
# stdin → stdout. The first pass of redact_for_markdown (#2953).
# Uses the same newline-fence approach as redact_secrets to prevent token
# fragments glued to block headers from being split across the redaction.
redact_private_key_blocks() {
  sed -E \
    -e 's/-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----/\
&/g' \
    -e 's/([Bb]earer )?[A-Za-z0-9._-]*\n(-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----([^-]|-{1,4}[^-])*-----END [A-Z ]*PRIVATE KEY( BLOCK)?-----)(([^-]|-{1,4}[^-])*-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----([^-]|-{1,4}[^-])*-----END [A-Z ]*PRIVATE KEY( BLOCK)?-----)*/***REDACTED-PRIVATE-KEY***/g' \
    -e '/-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----/,/-----END [A-Z ]*PRIVATE KEY( BLOCK)?-----[^-]*$/c\
***REDACTED-PRIVATE-KEY***' \
    -e 's/\n//g'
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
# Two inputs fail closed (the whole text becomes one marker), since that order
# would miss them:
#   - a key header that only forms when a comment is removed (a comment inside
#     the header or its dashes): the full pass could eat its dashes before the
#     strip joined it. Seen as a header left in the key-block output with
#     comments stripped.
#   - a token run on into a comment's closing `-->`: the full pass eats its
#     dashes, the comment then covers other text, and a token it split is not
#     joined. Seen as fewer `-->` after the full pass than before it.
# Temp files, not variables, carry the text, so NUL bytes are not dropped
# (dropping them could glue two tokens). Any failed stage returns 1 with no
# output.
redact_for_markdown() {
  local d rc=0 n1 n2 hdr
  d="$(mktemp -d)" || return 1
  if redact_private_key_blocks > "$d/blocks" \
    && redact_strip_html_comments < "$d/blocks" > "$d/stripped" \
    && redact_secrets < "$d/blocks" > "$d/tokens"; then
    hdr=0
    LC_ALL=C grep -aEq -- '-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----' "$d/stripped" || hdr=$?
    # grep exits 1 on no match; only an error (2) fails. No pipeline, so the
    # error is seen with or without pipefail.
    LC_ALL=C grep -ao -- '-->' "$d/blocks" > "$d/n1" || (( $? == 1 )) || rc=1
    LC_ALL=C grep -ao -- '-->' "$d/tokens" > "$d/n2" || (( $? == 1 )) || rc=1
    n1="$(wc -l < "$d/n1")" || rc=1
    n2="$(wc -l < "$d/n2")" || rc=1
    if (( rc != 0 || hdr > 1 )); then
      rc=1
    elif (( hdr == 0 || n2 < n1 )); then
      printf '%s\n' '***REDACTED-PRIVATE-KEY***'
    else
      # Into a file first, so a failed stage prints nothing.
      redact_strip_html_comments < "$d/tokens" | redact_secrets \
        | sed -E -e 's/(\*\*\*REDACTED[A-Z-]*\*\*\*)[A-Za-z0-9._-]+/\1/g' \
          -e 's/[A-Za-z0-9._-]+(\*\*\*REDACTED[A-Z-]*\*\*\*)/\1/g' > "$d/out"
      local st=("${PIPESTATUS[@]}")
      if (( st[0] == 0 && st[1] == 0 && st[2] == 0 )); then
        cat "$d/out" || rc=1
      else
        rc=1
      fi
    fi
  else
    rc=1
  fi
  rm -f "$d/blocks" "$d/stripped" "$d/tokens" "$d/n1" "$d/n2" "$d/out"
  rmdir "$d" 2>/dev/null || true
  return "$rc"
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
