#!/usr/bin/env bats
# #2830: `aw.sh safe-output apply` posts the issue-triage comment the model wrote
# on a public issue. The comment must pass through redact_secrets first. `gh` is
# stubbed; it records the posted --body-file content.
#
# The fake token is the shape redact_secrets matches; it is not a credential.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$BIN"
  export POSTED="$BATS_TEST_TMPDIR/posted.txt"
  : >"$POSTED"
  export GH_CALLS="$BATS_TEST_TMPDIR/gh_calls.txt"
  : >"$GH_CALLS"
  cat >"$BIN/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$GH_CALLS"
if [ "$1 $2" = "issue comment" ]; then
  prev=""
  for a in "$@"; do
    [ "$prev" = "--body-file" ] && cat "$a" >"$POSTED"
    prev="$a"
  done
fi
exit 0
SH
  chmod +x "$BIN/gh"
  export PATH="$BIN:$PATH"
  RESULT="$BATS_TEST_TMPDIR/result.json"
}

@test "#2830: a secret in the triage comment is redacted in the posted issue comment" {
  jq -n '{labels:["bug"], comment:"Thanks! Your log leaked ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE1234, please rotate it."}' >"$RESULT"
  cd "$ROOT"
  ISSUE_NUMBER=7 GITHUB_REPOSITORY=example/repo run bash scripts/aw.sh safe-output apply issue-triage "$RESULT"
  echo "$output" >&2; cat "$POSTED" >&2
  [ "$status" -eq 0 ]
  grep -qF 'Thanks! Your log leaked ***REDACTED-GH-TOKEN***, please rotate it.' "$POSTED"
  ! grep -qF 'ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE1234' "$POSTED" || false
}

@test "#2830: a triage comment with no secret is posted unchanged" {
  jq -n '{labels:["bug"], comment:"Thanks for the report."}' >"$RESULT"
  cd "$ROOT"
  ISSUE_NUMBER=7 GITHUB_REPOSITORY=example/repo run bash scripts/aw.sh safe-output apply issue-triage "$RESULT"
  [ "$status" -eq 0 ]
  [ "$(cat "$POSTED")" = "Thanks for the report." ]
}

@test "#2830: a comment that redacts to nothing is rejected before any label is applied" {
  # A key header with no footer drops the whole comment; built in two parts so
  # this file holds no key header.
  local hdr="-----BEGIN RSA PRIVATE"" KEY-----"
  jq -n --arg c "${hdr}
FAKEKEYBODY" '{labels:["bug"], comment:$c}' >"$RESULT"
  cd "$ROOT"
  ISSUE_NUMBER=7 GITHUB_REPOSITORY=example/repo run bash scripts/aw.sh safe-output apply issue-triage "$RESULT"
  echo "$output" >&2; cat "$GH_CALLS" >&2
  [ "$status" -ne 0 ]
  [[ "$output" == *"redaction removed the whole comment"* ]]
  [ ! -s "$GH_CALLS" ]
  [ ! -s "$POSTED" ]
}

# Escalation on #3200: with a `<!--` or `-->` in it, a footerless key header
# comes back as one marker (the whole text, fail closed) rather than as nothing;
# that is the whole comment gone as well.
@test "a comment that redacts to one key marker is rejected before any label is applied" {
  local hdr="-----BEGIN RSA PRIVATE"" KEY-----" c
  for c in "${hdr}
FAKEKEYBODY <!-- note -->
more" "note <!-- x --> ${hdr}
FAKEKEYBODY"; do
    : > "$GH_CALLS"; : > "$POSTED"
    jq -n --arg c "$c" '{labels:["bug"], comment:$c}' >"$RESULT"
    cd "$ROOT"
    ISSUE_NUMBER=7 GITHUB_REPOSITORY=example/repo run bash scripts/aw.sh safe-output apply issue-triage "$RESULT"
    echo "$output" >&2; cat "$GH_CALLS" >&2
    [ "$status" -ne 0 ]
    [[ "$output" == *"redaction removed the whole comment"* ]]
    [ ! -s "$GH_CALLS" ]
    [ ! -s "$POSTED" ]
  done
}

@test "#2953 review: a whitespace-only comment is not blamed on redaction; labels apply, nothing is posted" {
  jq -n '{labels:["bug"], comment:"  \n\t "}' >"$RESULT"
  cd "$ROOT"
  ISSUE_NUMBER=7 GITHUB_REPOSITORY=example/repo run bash scripts/aw.sh safe-output apply issue-triage "$RESULT"
  echo "$output" >&2; cat "$GH_CALLS" >&2
  [ "$status" -eq 0 ]
  [[ "$output" != *"redaction removed"* ]]
  ! grep -q '^issue comment' "$GH_CALLS" || false
  [ ! -s "$POSTED" ]
}

@test "#2953: a token split by an HTML comment is redacted, on one line and over two" {
  jq -n '{labels:["bug"], comment:"leak ghp_FAKEFAKEFAKEFAKE<!--x-->FAKEFAKEFAKEFAKE1234 end"}' >"$RESULT"
  cd "$ROOT"
  ISSUE_NUMBER=7 GITHUB_REPOSITORY=example/repo run bash scripts/aw.sh safe-output apply issue-triage "$RESULT"
  [ "$status" -eq 0 ]
  grep -qF '***REDACTED-GH-TOKEN***' "$POSTED"
  ! grep -qF 'ghp_FAKE' "$POSTED" || false
  : >"$POSTED"
  jq -n '{labels:["bug"], comment:"leak ghp_FAKEFAKEFAKEFAKE<!--x\ny-->FAKEFAKEFAKEFAKE1234 end"}' >"$RESULT"
  ISSUE_NUMBER=7 GITHUB_REPOSITORY=example/repo run bash scripts/aw.sh safe-output apply issue-triage "$RESULT"
  [ "$status" -eq 0 ]
  grep -qF '***REDACTED-GH-TOKEN***' "$POSTED"
  ! grep -qF 'ghp_FAKE' "$POSTED" || false
}

@test "#2953: no part of a token whose first part is already long enough to match is posted" {
  jq -n '{labels:["bug"], comment:"leak ghp_FAKEFAKEFAKEFAKEFAKEFAKE<!-- x -->TAILTAILTAIL1234 end"}' >"$RESULT"
  cd "$ROOT"
  ISSUE_NUMBER=7 GITHUB_REPOSITORY=example/repo run bash scripts/aw.sh safe-output apply issue-triage "$RESULT"
  [ "$status" -eq 0 ]
  ! grep -qF 'TAILTAIL' "$POSTED" || false
  ! grep -qF 'ghp_FAKE' "$POSTED" || false
}
