# shellcheck shell=bash
# scripts/lib/redact.sh — the single credential-redaction helper.
#
# Extracted so every caller reuses one definition rather than re-implementing it
# (the drift .github-private#1775 AC #4 exists to prevent). Sourced by
# scripts/dev-lead-fix-reviews.sh and scripts/lib/persona-runner.sh. Defines a
# function only; runs nothing at source time and does not call `set`.

# redact_secrets: scrub common credential token formats from stdin → stdout.
# Defense-in-depth before publishing agent/model output to a PR comment, run
# artifact, or job summary — the text can include curl/gh invocations whose
# stderr leaks tokens, or echoed environment variables. Patterns cover GitHub,
# OpenAI/Anthropic, AWS, Google OAuth, generic bearer tokens, and PEM private
# keys.
redact_secrets() {
  # The sk- rule has no word boundary, so it also catches a key run on from an
  # escape or another token: `\nsk-`, `\tsk-`, `%0Ask-`, `KEY=sk-`. A whole
  # kebab-case word is kept out of it (#2964), decided on the whole token: a
  # run of the key rule's bytes ([A-Za-z0-9_-]) that
  #   - starts the line or follows a byte other than those, `\` or a backtick
  #     (so `\nsk-...` and `` `nsk-... `` are not words);
  #   - is all lowercase ASCII letters in two or more hyphen-separated parts
  #     (no digit, no capital, no `_`, no doubled or end hyphen);
  #   - does not itself start with `sk-`.
  # Any other token gets the sk- rule unchanged. It takes one pass per line
  # (linear, no loop): the three lines before the sk- rule put a newline (a
  # byte sed never has in a line) before each such word: after a separator,
  # at the start of the line (on its own: `(^|...)` in one pattern is
  # quadratic under GNU sed in a UTF-8 locale), and right after a word already
  # marked, whose separator the first line used up; the sk- line then skips a marked
  # word whole or turns a key into a newline; the two lines after it drop the
  # marks and turn each newline left into the key marker. A replacement writes
  # the newline as a backslash and a real newline (POSIX); `\n` there is a GNU
  # extension that older BSD sed reads as a plain `n`. `\n` in a pattern is POSIX.
  local lo='abcdefghijklmnopqrstuvwxyz'
  local word="(([abcdefghijklmnopqrtuvwxyz][$lo]*|s|s[abcdefghijlmnopqrstuvwxyz][$lo]*|sk[$lo]+)(-[$lo]+)+)"
  local before="[^-A-Za-z0-9_\\\`]" after="([^-A-Za-z0-9_]|\$)"
  # The PEM range (-----BEGIN ... -----END ...) uses sed's c\ range-change
  # so the *entire* multiline block is replaced — header line alone leaves
  # the key body lines intact and still leakable.
  sed -E \
    -e 's/(gh[opsu]|ghr)_[A-Za-z0-9_]{20,}/***REDACTED-GH-TOKEN***/g' \
    -e 's/github_pat_[A-Za-z0-9_]{20,}/***REDACTED-GH-PAT***/g' \
    -e "s/($before)$word$after/\\1\\
\\2\\5/g" \
    -e "s/^$word$after/\\
\\1\\4/" \
    -e "s/(\\n[$lo-]+$before)$word$after/\\1\\
\\2\\5/g" \
    -e "s/(\\n[$lo-]+)|sk-(ant-)?[A-Za-z0-9_-]{20,}/\\1\\
/g" \
    -e "s/\\n([$lo-]+)\\n/\\1/g" \
    -e 's/\n/***REDACTED-API-KEY***/g' \
    -e 's/AKIA[A-Z0-9]{16}/***REDACTED-AWS-KEY***/g' \
    -e 's/AIza[A-Za-z0-9_-]{35}/***REDACTED-GOOGLE-KEY***/g' \
    -e 's|ya29\.[A-Za-z0-9_-]+|***REDACTED-GOOGLE-OAUTH***|g' \
    -e 's/[Bb]earer [A-Za-z0-9._-]{20,}/Bearer ***REDACTED***/g' \
    -e '/-----BEGIN [A-Z ]*PRIVATE KEY-----/,/-----END [A-Z ]*PRIVATE KEY-----/c\
***REDACTED-PRIVATE-KEY***'
}
