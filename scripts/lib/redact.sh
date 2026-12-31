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
# private-key blocks only, then strip HTML comments, then the full
# redact_secrets. A key header hidden in a comment is still caught, and a token
# a comment split is whole when the token rules see it (a first full pass would
# redact only its first part and leave the rest after the mark).
redact_for_markdown() {
  redact_private_key_blocks | redact_strip_html_comments | redact_secrets
}

# redact_strip_html_comments: remove every HTML comment from stdin → stdout in
# one linear pass (from `<!--` to the first `-->` after it, across lines), then
# escape each remaining `<!` as `&lt;!` (#2953). GitHub hides a comment when it
# renders, so a token split by one reads whole to a person. Callers run
# redact_secrets, then this, then redact_secrets again: the first pass sees a
# key header that a comment would otherwise hide, the second a token the
# comment had split. An unterminated `<!--` stays as visible, escaped text.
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
