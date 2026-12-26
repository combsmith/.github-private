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
  # Any other token gets the sk- rule unchanged. The word is judged on the
  # input as it came, before any rule runs: the GitHub token and PAT rules
  # below run before the sk- rule (as they always have) and can leave a
  # lowercase kebab-looking prefix, as `tokensk-<letters>ghp_...` would. Such
  # a word has no `_`, capital or digit, so those two rules never change it or
  # the bytes either side of it. It takes one pass per line (linear, no loop):
  # the first three lines put a newline (a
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
  # The PEM range (-----BEGIN ... -----END ...) deletes the *entire* multiline
  # block — header line alone leaves the key body lines intact and still
  # leakable. The range is sed's own, so the lines it deletes are always those
  # between a header and the next footer line after it, or to the end of the
  # input when no footer follows. The hold space says whether the previous
  # line was in a still-open range: if so this line is not the header, and a
  # footer on it ends the block, which becomes one marker line. A block still
  # open at the last line also prints the marker (#2963): without it a header
  # with no footer after it dropped the rest of the input with no trace.
  sed -E \
    -e "s/($before)$word$after/\\1\\
\\2\\5/g" \
    -e "s/^$word$after/\\
\\1\\4/" \
    -e "s/(\\n[$lo-]+$before)$word$after/\\1\\
\\2\\5/g" \
    -e 's/(gh[opsu]|ghr)_[A-Za-z0-9_]{20,}/***REDACTED-GH-TOKEN***/g' \
    -e 's/github_pat_[A-Za-z0-9_]{20,}/***REDACTED-GH-PAT***/g' \
    -e "s/(\\n[$lo-]+)|sk-(ant-)?[A-Za-z0-9_-]{20,}/\\1\\
/g" \
    -e "s/\\n([$lo-]+)\\n/\\1/g" \
    -e 's/\n/***REDACTED-API-KEY***/g' \
    -e 's/AKIA[A-Z0-9]{16}/***REDACTED-AWS-KEY***/g' \
    -e 's/AIza[A-Za-z0-9_-]{35}/***REDACTED-GOOGLE-KEY***/g' \
    -e 's|ya29\.[A-Za-z0-9_-]+|***REDACTED-GOOGLE-OAUTH***|g' \
    -e 's/[Bb]earer [A-Za-z0-9._-]{20,}/Bearer ***REDACTED***/g' \
    -e '/-----BEGIN [A-Z ]*PRIVATE KEY-----/,/-----END [A-Z ]*PRIVATE KEY-----/{' \
    -e 'x' \
    -e '/^in$/{' \
    -e 'x' \
    -e '/-----END [A-Z ]*PRIVATE KEY-----/{' \
    -e 'x' -e 's/.*//' -e 'x' \
    -e 'c\
***REDACTED-PRIVATE-KEY***' \
    -e '}' \
    -e '$c\
***REDACTED-PRIVATE-KEY***' \
    -e 'd' \
    -e '}' \
    -e 's/.*/in/' \
    -e 'x' \
    -e '$c\
***REDACTED-PRIVATE-KEY***' \
    -e 'd' \
    -e '}'
}
