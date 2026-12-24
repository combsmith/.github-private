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
  # Token formats, one sed pass. The `sk-` rule needs a non-alphanumeric (or line
  # start) before it, so words like "risk-based-..." or "task-..." are left alone.
  #
  # PEM private keys are handled by the awk pass after it (#2830). A header and
  # everything up to and including the next footer, on the same line or a
  # later one, become one marker; text before the header and after the footer
  # is kept. When no footer follows anywhere in the input, the marker replaces
  # only the key material: the run of base64 characters and `\n` escapes right
  # after the header on its line, then the base64, blank and Proc-Type/DEK-Info
  # lines after it. The first line that is not key material is kept, and so is
  # everything after it. (The old sed `c\` range deleted everything to end of
  # input when the footer was missing, which cut off the idempotency and
  # reconcile keys callers append after model text.) The awk pass reads the
  # whole input first, so it can look ahead for a footer.
  sed -E \
    -e 's/(gh[opsu]|ghr)_[A-Za-z0-9_]{20,}/***REDACTED-GH-TOKEN***/g' \
    -e 's/github_pat_[A-Za-z0-9_]{20,}/***REDACTED-GH-PAT***/g' \
    -e 's/(^|[^A-Za-z0-9])sk-(ant-)?[A-Za-z0-9_-]{20,}/\1***REDACTED-API-KEY***/g' \
    -e 's/AKIA[A-Z0-9]{16}/***REDACTED-AWS-KEY***/g' \
    -e 's/AIza[A-Za-z0-9_-]{35}/***REDACTED-GOOGLE-KEY***/g' \
    -e 's|ya29\.[A-Za-z0-9_-]+|***REDACTED-GOOGLE-OAUTH***|g' \
    -e 's/[Bb]earer [A-Za-z0-9._-]{20,}/Bearer ***REDACTED***/g' |
  awk '
    { L[++n] = $0 }
    END {
      M = "***REDACTED-PRIVATE-KEY***"
      B = "-----BEGIN [A-Z ]*PRIVATE KEY-----"
      E = "-----END [A-Z ]*PRIVATE KEY-----"
      i = 1
      while (i <= n) {
        line = L[i]; out = ""
        while (match(line, B)) {
          out = out substr(line, 1, RSTART - 1) M
          line = substr(line, RSTART + RLENGTH)
          if (match(line, E)) { line = substr(line, RSTART + RLENGTH); continue }
          for (j = i + 1; j <= n; j++) if (match(L[j], E)) break
          if (j <= n) { line = substr(L[j], RSTART + RLENGTH); i = j; continue }
          # No footer anywhere: drop only the key material.
          match(line, /^([A-Za-z0-9+\/=]|\\[nr])*/)
          line = substr(line, RLENGTH + 1)
          if (line == "") {
            while (i < n && (L[i + 1] ~ /^[ \t]*[A-Za-z0-9+\/=]*[ \t]*$/ || L[i + 1] ~ /^(Proc-Type|DEK-Info): /)) i++
          }
        }
        print out line
        i++
      }
    }'
}
