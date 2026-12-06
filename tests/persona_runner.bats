#!/usr/bin/env bats
# Unit tests for the persona runtime core (scripts/lib/persona-runner.sh).
# Standard: combsmith/.github standards/persona-standards.md §4.1.
#
# The runner is a SEPARATE trust boundary from the router: a repository_dispatch
# can be sent by anything with a token, so payload re-validation and the
# write-side recursion marker get the most coverage here.

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
LIB="$SCRIPT_DIR/scripts/lib/persona-runner.sh"

setup() {
  # shellcheck source=/dev/null
  source "$LIB"
  ROOT="$(mktemp -d "$BATS_TEST_TMPDIR/root.XXXXXX")"
}

# --- the recursion marker (shared with the router) -------------------------

@test "pr_agent_marker matches the router's marker prefix exactly" {
  run pr_agent_marker qa-lead
  [ "$output" = "<!-- persona:qa-lead -->" ]
}

@test "pr_comment_has_marker accepts a body whose first line is the marker" {
  run pr_comment_has_marker qa-lead "$(printf '<!-- persona:qa-lead -->\n## advisory\nbody')"
  [ "$status" -eq 0 ]
}

@test "pr_comment_has_marker accepts a body with CRLF line endings" {
  run pr_comment_has_marker qa-lead "$(printf '<!-- persona:qa-lead -->\r\n## advisory\r\nbody')"
  [ "$status" -eq 0 ]
}

@test "pr_comment_has_marker rejects a body missing the marker" {
  run pr_comment_has_marker qa-lead "$(printf '## advisory\nno marker')"
  [ "$status" -ne 0 ]
}

@test "pr_comment_has_marker rejects the marker on a later line (must be first)" {
  run pr_comment_has_marker qa-lead "$(printf 'preamble\n<!-- persona:qa-lead -->')"
  [ "$status" -ne 0 ]
}

@test "pr_comment_has_marker rejects the wrong persona's marker" {
  run pr_comment_has_marker qa-lead "$(printf '<!-- persona:dev-lead -->\nbody')"
  [ "$status" -ne 0 ]
}

# --- payload re-validation (this runner is its own trust boundary) ---------

@test "pr_valid_persona_id accepts a kebab-case slug" {
  run pr_valid_persona_id qa-lead
  [ "$status" -eq 0 ]
}

@test "pr_valid_persona_id accepts a single-token slug" {
  run pr_valid_persona_id murat
  [ "$status" -eq 0 ]
}

@test "pr_valid_persona_id rejects an empty id" {
  run pr_valid_persona_id ""
  [ "$status" -ne 0 ]
}

@test "pr_valid_persona_id rejects a path-traversal id" {
  run pr_valid_persona_id "../../etc/passwd"
  [ "$status" -ne 0 ]
}

@test "pr_valid_persona_id rejects uppercase, spaces, and slashes" {
  run pr_valid_persona_id "QA Lead"
  [ "$status" -ne 0 ]
  run pr_valid_persona_id "qa/lead"
  [ "$status" -ne 0 ]
}

@test "pr_valid_persona_id rejects leading, trailing, and doubled hyphens" {
  run pr_valid_persona_id "-qa"
  [ "$status" -ne 0 ]
  run pr_valid_persona_id "qa-"
  [ "$status" -ne 0 ]
  run pr_valid_persona_id "qa--lead"
  [ "$status" -ne 0 ]
}

# --- advisory prompt resolution (convention-driven) ------------------------

@test "pr_advisory_prompt_path follows the prompts/<id>/advisory.md convention" {
  run pr_advisory_prompt_path qa-lead
  [ "$output" = "prompts/qa-lead/advisory.md" ]
}

@test "pr_require_advisory returns the path when the prompt exists" {
  mkdir -p "$ROOT/prompts/qa-lead"
  echo "prompt" > "$ROOT/prompts/qa-lead/advisory.md"
  run pr_require_advisory qa-lead "$ROOT"
  [ "$status" -eq 0 ]
  [ "$output" = "prompts/qa-lead/advisory.md" ]
}

@test "pr_require_advisory fails (rc 3) with a diagnostic when the prompt is absent" {
  # A persona can declare an address before its runtime exists; the runner must
  # say so, not crash or invoke an empty prompt.
  run pr_require_advisory scrum-master "$ROOT"
  [ "$status" -eq 3 ]
  [[ "$output" == *"no runtime wired yet"* ]]
}

@test "pr_require_advisory fails (rc 2) on a malformed id BEFORE touching the fs" {
  # Guards the path interpolation: a bad id must never reach the filesystem read.
  run pr_require_advisory "../../etc" "$ROOT"
  [ "$status" -eq 2 ]
  [[ "$output" == *"malformed persona id"* ]]
}

# --- marker enforced MECHANICALLY, not just prompt-requested ----------------
# The agent prints between sentinels and cannot post (no write token). The
# workflow extracts, guarantees the marker, and posts. These pin that path.

@test "pr_comment_has_marker accepts a CRLF body (GitHub uses \\r\\n)" {
  run pr_comment_has_marker qa-lead "$(printf '<!-- persona:qa-lead -->\r\n## advisory\r\nbody')"
  [ "$status" -eq 0 ]
}

@test "pr_extract_advisory pulls only the text between the sentinels" {
  raw="$(printf 'chatter before\n===PERSONA-ADVISORY-BEGIN===\n<!-- persona:qa-lead -->\nrisk: low\n===PERSONA-ADVISORY-END===\ntrailing noise')"
  run pr_extract_advisory "$raw"
  [ "${lines[0]}" = "<!-- persona:qa-lead -->" ]
  [ "${lines[1]}" = "risk: low" ]
  [ "${#lines[@]}" -eq 2 ]
}

@test "pr_extract_advisory yields nothing when the sentinels are absent" {
  run pr_extract_advisory "the agent rambled but emitted no sentinels"
  [ -z "$output" ]
}

@test "pr_ensure_marker leaves an already-marked body unchanged" {
  body="$(printf '<!-- persona:qa-lead -->\n## advisory')"
  run pr_ensure_marker qa-lead "$body"
  [ "$output" = "$body" ]
}

@test "pr_ensure_marker PREPENDS the marker when the agent forgot it" {
  run pr_ensure_marker qa-lead "$(printf '## advisory\nno marker here')"
  [ "${lines[0]}" = "<!-- persona:qa-lead -->" ]
  [ "${lines[1]}" = "## advisory" ]
}

@test "pr_ensure_marker output always satisfies pr_comment_has_marker" {
  # The invariant the workflow relies on: whatever the agent produced, the posted
  # body starts with the marker.
  ensured="$(pr_ensure_marker qa-lead 'agent forgot the marker entirely')"
  run pr_comment_has_marker qa-lead "$ensured"
  [ "$status" -eq 0 ]
}

# --- post-failure preservation (#1775) --------------------------------------
# A failed post must not take the advisory with it: preserve the redacted,
# marker-complete body as an artifact-bound file AND a truncated summary mirror,
# name the auth-vs-authz cause, and still fail. All offline, no network.

@test "pr_artifact_name slugs owner/repo deterministically" {
  run pr_artifact_name qa-lead combsmith/.github-private 1723
  [ "$output" = "persona-advisory-qa-lead-combsmith-.github-private-1723" ]
}

@test "pr_artifact_name strips characters an artifact name cannot carry" {
  # A hostile/odd source_repo must not smuggle a slash or space into the name.
  run pr_artifact_name dev-lead "a b/c:d" 9
  [ "$output" = "persona-advisory-dev-lead-a-b-c-d-9" ]
}

@test "pr_summary_mirror passes a short body through untruncated with no notice" {
  body="$(printf '<!-- persona:qa-lead -->\nrisk: low\ntwo short lines')"
  run pr_summary_mirror "$body" persona-advisory-qa-lead-repo-1
  [ "$output" = "$body" ]
  [[ "$output" != *"Truncated"* ]]
}

@test "pr_summary_mirror truncates an oversized body and names the artifact" {
  # 10 KB of body against the default 8 KB budget must truncate and point at the
  # artifact that holds the untruncated copy.
  big="$(head -c 10240 /dev/zero | tr '\0' 'x')"
  run pr_summary_mirror "$big" persona-advisory-qa-lead-repo-1
  [ "$status" -eq 0 ]
  [[ "$output" == *'Truncated at 8 KB'* ]]
  [[ "$output" == *'persona-advisory-qa-lead-repo-1'* ]]
  # The mirrored copy is smaller than the original (budget + a short notice).
  [ "${#output}" -lt 10240 ]
}

@test "pr_post_failure_message distinguishes authentication (401)" {
  run pr_post_failure_message "gh: Bad credentials (HTTP 401)" don-petry GH_PAT_DON_PETRY
  [[ "$output" == *"401"* ]]
  [[ "$output" == *"authentication"* ]]
  [[ "$output" == *"don-petry"* ]]
  [[ "$output" == *"GH_PAT_DON_PETRY"* ]]
}

@test "pr_post_failure_message distinguishes authorization (403)" {
  # A 403 with a valid token is NOT a missing secret — the message must say so.
  run pr_post_failure_message "gh: Resource not accessible (HTTP 403)" don-petry GH_PAT_DON_PETRY
  [[ "$output" == *"403"* ]]
  [[ "$output" == *"authorization"* ]]
  [[ "$output" == *"valid"* ]]                    # says the token IS valid...
  [[ "$output" == *"not a missing secret"* ]]     # ...so it is not a missing-secret case
  [[ "$output" == *"don-petry"* ]]
  [[ "$output" == *"GH_PAT_DON_PETRY"* ]]
}

@test "pr_post_failure_message stays diagnostic when no HTTP status is present" {
  run pr_post_failure_message "some non-HTTP failure" don-petry GH_PAT_DON_PETRY
  [ "$status" -eq 0 ]
  [[ "$output" == *"don-petry"* ]]
  [[ "$output" == *"GH_PAT_DON_PETRY"* ]]
}

@test "pr_post_advisory_or_preserve: a failing post preserves the body and exits non-zero" {
  # Stub gh to fail with a 403 like the #1734 loss.
  stub="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$stub"
  cat > "$stub/gh" <<'STUB'
#!/usr/bin/env bash
echo "gh: Resource not accessible by integration (HTTP 403)" >&2
exit 1
STUB
  chmod +x "$stub/gh"
  PATH="$stub:$PATH"

  body_file="$BATS_TEST_TMPDIR/body.md"
  summary_file="$BATS_TEST_TMPDIR/summary.md"
  body="$(printf '<!-- persona:qa-lead -->\n## advisory\nrisk assessment')"

  run env PATH="$stub:$PATH" bash -c '
    source "'"$LIB"'"
    pr_post_advisory_or_preserve qa-lead combsmith/.github-private 1723 \
      don-petry GH_PAT_DON_PETRY "'"$body"'" "'"$body_file"'" "'"$summary_file"'"
  '
  [ "$status" -eq 1 ]                              # AC #2: still a failure
  [ -f "$body_file" ]                              # AC #1: artifact copy preserved
  run cat "$body_file"
  [ "${lines[0]}" = "<!-- persona:qa-lead -->" ]   # marker included, re-postable
  [[ "$output" == *"risk assessment"* ]]
  run cat "$summary_file"
  [[ "$output" == *"403"* ]]                       # AC #3: cause named in summary
  [[ "$output" == *"authorization"* ]]
}

@test "pr_post_advisory_or_preserve: redacts secrets from the preserved copy" {
  stub="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$stub"
  cat > "$stub/gh" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
  chmod +x "$stub/gh"

  body_file="$BATS_TEST_TMPDIR/body.md"
  summary_file="$BATS_TEST_TMPDIR/summary.md"
  # Build a fake token at runtime so the literal never sits in this source file.
  fake="ghp_$(printf 'abcdefghij1234567890ABCDEFGHIJ')"
  body="$(printf '<!-- persona:qa-lead -->\ntoken leaked: %s\n' "$fake")"

  run env PATH="$stub:$PATH" bash -c '
    source "'"$LIB"'"
    pr_post_advisory_or_preserve qa-lead repo/x 5 acct CRED "'"$body"'" "'"$body_file"'" "'"$summary_file"'"
  '
  [ "$status" -eq 1 ]
  run cat "$body_file"
  [[ "$output" == *"***REDACTED-GH-TOKEN***"* ]]   # AC #4
  [[ "$output" != *"$fake"* ]]
}

@test "pr_post_advisory_or_preserve: a successful post writes no artifact file" {
  stub="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$stub"
  cat > "$stub/gh" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  chmod +x "$stub/gh"

  body_file="$BATS_TEST_TMPDIR/body.md"
  summary_file="$BATS_TEST_TMPDIR/summary.md"

  run env PATH="$stub:$PATH" bash -c '
    source "'"$LIB"'"
    pr_post_advisory_or_preserve qa-lead repo/x 5 acct CRED "body" "'"$body_file"'" "'"$summary_file"'"
  '
  [ "$status" -eq 0 ]                              # AC #5: success unchanged
  [ ! -f "$body_file" ]                            # no artifact copy on success
}

@test "pr_post_advisory_or_preserve: a successful post publishes a redacted body" {
  stub="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$stub"
  posted="$BATS_TEST_TMPDIR/posted.txt"
  # Record the body gh was asked to publish so we can assert it was scrubbed.
  cat > "$stub/gh" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in body=*) printf '%s' "\${a#body=}" > "$posted" ;; esac
done
exit 0
STUB
  chmod +x "$stub/gh"

  body_file="$BATS_TEST_TMPDIR/body.md"
  summary_file="$BATS_TEST_TMPDIR/summary.md"
  fake="ghp_$(printf 'abcdefghij1234567890ABCDEFGHIJ')"
  body="$(printf '<!-- persona:qa-lead -->\ntoken leaked: %s\n' "$fake")"

  run env PATH="$stub:$PATH" bash -c '
    source "'"$LIB"'"
    pr_post_advisory_or_preserve qa-lead repo/x 5 acct CRED "'"$body"'" "'"$body_file"'" "'"$summary_file"'"
  '
  [ "$status" -eq 0 ]
  run cat "$posted"
  [[ "$output" == *"***REDACTED-GH-TOKEN***"* ]]   # secrets scrubbed before publishing
  [[ "$output" != *"$fake"* ]]
  [[ "$output" == *"<!-- persona:qa-lead -->"* ]]  # marker survives redaction
}

# --- posting-identity read (#2196) ------------------------------------------
# On a failed `gh api user` call gh prints the API error BODY on stdout, so the
# old inline read took '{' for a login and reported a wrong identity — and the
# advisory was lost because the body was written only after the check. The
# helper is tri-state (login / unreadable / not configured); the post step
# retries unreadable, fails closed at once on a readable mismatch, and stages
# the body before either.

# _login_stub <fails> — a gh stub whose `api user` prints an error body and
# exits non-zero for the first <fails> calls, then prints <login> (default
# don-petry). Calls are counted in $BATS_TEST_TMPDIR/user-calls; a comment
# post is recorded to $BATS_TEST_TMPDIR/posted.txt. Every call's arguments are
# appended, one call per line, to $BATS_TEST_TMPDIR/gh.log.
#
# The item-kind query (#2100) is answered from $BATS_TEST_TMPDIR/kind.json and
# exits with $BATS_TEST_TMPDIR/kind.rc (default: an Issue, the way GitHub
# answers it — a NOT_FOUND error on the null `discussion` field, and gh exit 1).
# addDiscussionComment exits with $BATS_TEST_TMPDIR/mutation.rc (default 0).
# The discussion-only id lookup (#2697) answers from $BATS_TEST_TMPDIR/discid.json
# (default: D_kwDOAbc123) and exits with $BATS_TEST_TMPDIR/discid.rc (default 0).
_login_stub() {
  stub="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$stub"
  cat > "$stub/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" | tr '\n' ' ' >> "$BATS_TEST_TMPDIR/gh.log"
echo >> "$BATS_TEST_TMPDIR/gh.log"
if [ "\$2" = "graphql" ]; then
  case "\$*" in
    *addDiscussionComment*)
      for a in "\$@"; do
        case "\$a" in body=*) printf '%s' "\${a#body=}" > "$BATS_TEST_TMPDIR/posted.txt" ;; esac
      done
      rc=\$(cat "$BATS_TEST_TMPDIR/mutation.rc" 2>/dev/null || echo 0)
      if [ "\$rc" -ne 0 ]; then
        echo '{"data":{"addDiscussionComment":null},"errors":[{"type":"FORBIDDEN","message":"Resource not accessible by personal access token"}]}'
        echo "gh: Resource not accessible by personal access token" >&2
        exit "\$rc"
      fi
      echo '{"data":{"addDiscussionComment":{"comment":{"url":"https://github.com/o/r/discussions/1#discussioncomment-9"}}}}'
      exit 0
      ;;
    *issueOrPullRequest*)
      if [ -f "$BATS_TEST_TMPDIR/kind.json" ]; then
        cat "$BATS_TEST_TMPDIR/kind.json"
      else
        printf '%s\n' '$(_kind_json Issue)'
      fi
      exit "\$(cat "$BATS_TEST_TMPDIR/kind.rc" 2>/dev/null || echo 1)"
      ;;
    *"discussion(number"*)
      # The discussion-only node-id lookup (#2697: item_kind=discussion skips
      # the kind probe but still needs the Discussion's id to reply to).
      if [ -f "$BATS_TEST_TMPDIR/discid.json" ]; then
        cat "$BATS_TEST_TMPDIR/discid.json"
      else
        echo '{"data":{"repository":{"discussion":{"id":"D_kwDOAbc123"}}}}'
      fi
      exit "\$(cat "$BATS_TEST_TMPDIR/discid.rc" 2>/dev/null || echo 0)"
      ;;
  esac
fi
if [ "\$2" = "user" ]; then
  n=\$(( \$(cat "$BATS_TEST_TMPDIR/user-calls" 2>/dev/null || echo 0) + 1 ))
  echo "\$n" > "$BATS_TEST_TMPDIR/user-calls"
  if [ "\$n" -le "$1" ]; then
    printf '{\n  "message": "Server Error",\n  "status": "502"\n}\n'
    echo "gh: Server Error (HTTP 502)" >&2
    exit 1
  fi
  echo "${2:-don-petry}"
  exit 0
fi
for a in "\$@"; do
  case "\$a" in body=*) printf '%s' "\${a#body=}" > "$BATS_TEST_TMPDIR/posted.txt" ;; esac
done
exit 0
STUB
  chmod +x "$stub/gh"
}

# _kind_json <Issue|PullRequest|Discussion|none> — the item-kind query's body
# as GitHub returns it: the field that resolved carries the item, the other is
# null with a NOT_FOUND error naming its path.
_kind_json() {
  local nf_iop='{"type":"NOT_FOUND","path":["repository","issueOrPullRequest"],"message":"Could not resolve to an issue or pull request with the number of 2188."}'
  local nf_disc='{"type":"NOT_FOUND","path":["repository","discussion"],"message":"Could not resolve to a Discussion with the number of 2188."}'
  case "$1" in
    Issue|PullRequest)
      printf '{"data":{"repository":{"issueOrPullRequest":{"__typename":"%s"},"discussion":null}},"errors":[%s]}' "$1" "$nf_disc" ;;
    Discussion)
      printf '{"data":{"repository":{"issueOrPullRequest":null,"discussion":{"id":"D_kwDOAbc123"}}},"errors":[%s]}' "$nf_iop" ;;
    none)
      printf '{"data":{"repository":{"issueOrPullRequest":null,"discussion":null}},"errors":[%s,%s]}' "$nf_iop" "$nf_disc" ;;
  esac
}

# _run_post [item_kind] [reply_to_node_id] — run pr_run_post in a clean shell
# against the stub. The two optional arguments are the router's #1657 payload
# fields (#2697); with neither, the call is the #2100 eight-argument form.
_run_post() {
  raw="$BATS_TEST_TMPDIR/agent-out.txt"
  printf 'chatter\n===PERSONA-ADVISORY-BEGIN===\n## advisory\nrisk: low\n===PERSONA-ADVISORY-END===\n' > "$raw"
  body_file="$BATS_TEST_TMPDIR/body.md"
  summary_file="$BATS_TEST_TMPDIR/summary.md"
  run env PATH="$stub:$PATH" GH_TOKEN=fake PR_LOGIN_RETRY_DELAY=0 bash -c '
    set -euo pipefail
    source "'"$LIB"'"
    pr_run_post qa-lead combsmith/.github-private 2188 \
      don-petry GH_PAT_DON_PETRY "'"$raw"'" "'"$body_file"'" "'"$summary_file"'" "$@"
  ' _ "$@"
}

@test "pr_valid_login accepts ordinary GitHub logins" {
  run pr_valid_login don-petry
  [ "$status" -eq 0 ]
  run pr_valid_login Octocat42
  [ "$status" -eq 0 ]
}

@test "pr_valid_login rejects a '{'-prefixed (JSON error body) value" {
  run pr_valid_login '{'
  [ "$status" -ne 0 ]
  run pr_valid_login '{"message":"Server Error"}'
  [ "$status" -ne 0 ]
}

@test "pr_valid_login rejects multi-line output and empty output" {
  run pr_valid_login "$(printf 'don-petry\nextra')"
  [ "$status" -ne 0 ]
  run pr_valid_login ""
  [ "$status" -ne 0 ]
}

@test "pr_read_posting_login: a readable login returns rc 0 and the login" {
  _login_stub 0
  run env PATH="$stub:$PATH" GH_TOKEN=fake bash -c 'source "'"$LIB"'"; pr_read_posting_login'
  [ "$status" -eq 0 ]
  [ "$output" = "don-petry" ]
}

@test "pr_read_posting_login: a failed call is UNREADABLE (rc 1), not a login" {
  _login_stub 9
  run env PATH="$stub:$PATH" GH_TOKEN=fake bash -c 'source "'"$LIB"'"; pr_read_posting_login'
  [ "$status" -eq 1 ]
  [[ "$output" == *"HTTP 502"* ]]                  # says why
}

@test "pr_read_posting_login: a token straddling the 300-char cut is redacted before truncation" {
  stub="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$stub"
  pad="$(printf 'x%.0s' $(seq 1 259))"
  cat > "$stub/gh" <<STUB
#!/usr/bin/env bash
echo "${pad} ghp_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" >&2
exit 1
STUB
  chmod +x "$stub/gh"
  run env PATH="$stub:$PATH" GH_TOKEN=fake bash -c 'source "'"$LIB"'"; pr_read_posting_login'
  [ "$status" -eq 1 ]
  [[ "$output" != *"ghp_"* ]]
}

@test "pr_read_posting_login: exit-0 output that is not a login is UNREADABLE" {
  _login_stub 0 '{'
  run env PATH="$stub:$PATH" GH_TOKEN=fake bash -c 'source "'"$LIB"'"; pr_read_posting_login'
  [ "$status" -eq 1 ]
}

@test "pr_read_posting_login: no token configured returns rc 2 without calling gh" {
  _login_stub 0
  run env PATH="$stub:$PATH" GH_TOKEN= bash -c 'source "'"$LIB"'"; pr_read_posting_login'
  [ "$status" -eq 2 ]
  [ ! -f "$BATS_TEST_TMPDIR/user-calls" ]
}

@test "pr_run_post: unreadable then readable identity -> retries and posts" {
  _login_stub 1
  _run_post
  [ "$status" -eq 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/user-calls")" -eq 2 ]
  run cat "$BATS_TEST_TMPDIR/posted.txt"
  [ "${lines[0]}" = "<!-- persona:qa-lead -->" ]
  [[ "$output" == *"risk: low"* ]]
}

@test "pr_run_post: unreadable three times -> fails with the unreadable message, body preserved" {
  _login_stub 9
  _run_post
  [ "$status" -ne 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/user-calls")" -eq 3 ]
  [[ "$output" == *"could not read the posting identity"* ]]
  [[ "$output" == *"HTTP 502"* ]]
  [[ "$output" != *"authenticates as"* ]]          # never names an error body as the account
  [ ! -f "$BATS_TEST_TMPDIR/posted.txt" ]          # never posts unverified
  [ -f "$body_file" ]                              # AC #4: the artifact step has a file
  run cat "$body_file"
  [ "${lines[0]}" = "<!-- persona:qa-lead -->" ]
  [[ "$output" == *"risk: low"* ]]
}

@test "pr_run_post: a readable mismatch fails at once with the mismatch message" {
  _login_stub 0 someone-else
  _run_post
  [ "$status" -ne 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/user-calls")" -eq 1 ]   # no retry on a definite answer
  [[ "$output" == *"authenticates as 'someone-else'"* ]]
  [[ "$output" == *"not the manifest identity 'don-petry'"* ]]
  [ ! -f "$BATS_TEST_TMPDIR/posted.txt" ]
  [ -f "$body_file" ]
}

@test "pr_run_post: no token configured fails closed and still preserves the body" {
  _login_stub 0
  raw="$BATS_TEST_TMPDIR/agent-out.txt"
  printf '===PERSONA-ADVISORY-BEGIN===\nrisk: low\n===PERSONA-ADVISORY-END===\n' > "$raw"
  body_file="$BATS_TEST_TMPDIR/body.md"
  run env PATH="$stub:$PATH" GH_TOKEN= PR_LOGIN_RETRY_DELAY=0 bash -c '
    source "'"$LIB"'"
    pr_run_post qa-lead repo/x 5 don-petry GH_PAT_DON_PETRY "'"$raw"'" "'"$body_file"'" /dev/null
  '
  [ "$status" -ne 0 ]
  [[ "$output" == *"no PAT available"* ]]
  [ -f "$body_file" ]
}

@test "pr_run_post: an empty advisory posts nothing and succeeds" {
  _login_stub 0
  raw="$BATS_TEST_TMPDIR/agent-out.txt"
  printf 'no sentinels here\n' > "$raw"
  run env PATH="$stub:$PATH" GH_TOKEN=fake bash -c '
    source "'"$LIB"'"
    pr_run_post qa-lead repo/x 5 don-petry CRED "'"$raw"'" "'"$BATS_TEST_TMPDIR/body.md"'" /dev/null
  '
  [ "$status" -eq 0 ]
  [ ! -f "$BATS_TEST_TMPDIR/posted.txt" ]
}

# --- item kind: issue, pull request or discussion (#2100) --------------------
# The router sends the Discussion number as ITEM_NUMBER and no item kind, so
# the runner must find out what the number is before it posts. Posting a
# discussion's number to issues/<n>/comments 404s and loses the advisory.

@test "pr_resolve_item_kind: an issue, a pull request and a discussion" {
  _login_stub 0
  _kind_json Issue > "$BATS_TEST_TMPDIR/kind.json"
  run env PATH="$stub:$PATH" bash -c 'source "'"$LIB"'"; pr_resolve_item_kind o/r 2188'
  [ "$status" -eq 0 ]
  [ "$output" = "issue" ]
  _kind_json PullRequest > "$BATS_TEST_TMPDIR/kind.json"
  run env PATH="$stub:$PATH" bash -c 'source "'"$LIB"'"; pr_resolve_item_kind o/r 2188'
  [ "$status" -eq 0 ]
  [ "$output" = "pull_request" ]
  _kind_json Discussion > "$BATS_TEST_TMPDIR/kind.json"
  run env PATH="$stub:$PATH" bash -c 'source "'"$LIB"'"; pr_resolve_item_kind o/r 2188'
  [ "$status" -eq 0 ]
  [ "$output" = "discussion D_kwDOAbc123" ]
  grep -q -- "owner=o" "$BATS_TEST_TMPDIR/gh.log"
  grep -q -- "name=r" "$BATS_TEST_TMPDIR/gh.log"
  grep -q -- "number=2188" "$BATS_TEST_TMPDIR/gh.log"
}

@test "pr_resolve_item_kind: both null reports unknown" {
  _login_stub 0
  _kind_json none > "$BATS_TEST_TMPDIR/kind.json"
  run env PATH="$stub:$PATH" bash -c 'source "'"$LIB"'"; pr_resolve_item_kind o/r 2188'
  [ "$status" -eq 0 ]
  [ "$output" = "unknown" ]
}

@test "pr_resolve_item_kind: an API error is an error, never 'not a discussion'" {
  _login_stub 0
  # A rate-limit error with no data.
  echo '{"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded"}]}' > "$BATS_TEST_TMPDIR/kind.json"
  run env PATH="$stub:$PATH" bash -c 'source "'"$LIB"'"; pr_resolve_item_kind o/r 2188'
  [ "$status" -ne 0 ]
  [[ "$output" != "issue" && "$output" != "unknown" && "$output" != discussion* ]]
  # A non-JSON 502 page.
  echo '<html>502 Bad Gateway</html>' > "$BATS_TEST_TMPDIR/kind.json"
  run env PATH="$stub:$PATH" bash -c 'source "'"$LIB"'"; pr_resolve_item_kind o/r 2188'
  [ "$status" -ne 0 ]
  # Data present, but an error other than the null field's NOT_FOUND.
  printf '{"data":{"repository":{"issueOrPullRequest":null,"discussion":null}},"errors":[{"type":"FORBIDDEN","path":["repository","discussion"],"message":"no"}]}' > "$BATS_TEST_TMPDIR/kind.json"
  run env PATH="$stub:$PATH" bash -c 'source "'"$LIB"'"; pr_resolve_item_kind o/r 2188'
  [ "$status" -ne 0 ]
  # The repository itself did not resolve.
  printf '{"data":{"repository":null},"errors":[{"type":"NOT_FOUND","path":["repository"],"message":"Could not resolve to a Repository"}]}' > "$BATS_TEST_TMPDIR/kind.json"
  run env PATH="$stub:$PATH" bash -c 'source "'"$LIB"'"; pr_resolve_item_kind o/r 2188'
  [ "$status" -ne 0 ]
}

@test "pr_resolve_item_kind: refuses an empty or non-numeric number without calling gh" {
  _login_stub 0
  for n in "" "abc" "0" "12;rm"; do
    run env PATH="$stub:$PATH" bash -c 'source "'"$LIB"'"; pr_resolve_item_kind o/r "$1"' _ "$n"
    [ "$status" -ne 0 ]
  done
  [ ! -f "$BATS_TEST_TMPDIR/gh.log" ]
}

@test "pr_run_post: an issue posts to the issues endpoint" {
  _login_stub 0
  _kind_json Issue > "$BATS_TEST_TMPDIR/kind.json"
  _run_post
  [ "$status" -eq 0 ]
  grep -q "repos/combsmith/.github-private/issues/2188/comments" "$BATS_TEST_TMPDIR/gh.log"
  ! grep -q "addDiscussionComment" "$BATS_TEST_TMPDIR/gh.log" || false
  run cat "$BATS_TEST_TMPDIR/posted.txt"
  [ "${lines[0]}" = "<!-- persona:qa-lead -->" ]
}

@test "pr_run_post: a pull request posts to the issues endpoint" {
  _login_stub 0
  _kind_json PullRequest > "$BATS_TEST_TMPDIR/kind.json"
  _run_post
  [ "$status" -eq 0 ]
  grep -q "repos/combsmith/.github-private/issues/2188/comments" "$BATS_TEST_TMPDIR/gh.log"
  ! grep -q "addDiscussionComment" "$BATS_TEST_TMPDIR/gh.log" || false
}

@test "pr_run_post: a discussion posts with addDiscussionComment, never the issues endpoint" {
  _login_stub 0
  _kind_json Discussion > "$BATS_TEST_TMPDIR/kind.json"
  _run_post
  [ "$status" -eq 0 ]
  grep -q "addDiscussionComment" "$BATS_TEST_TMPDIR/gh.log"
  grep -q "discussionId=D_kwDOAbc123" "$BATS_TEST_TMPDIR/gh.log"
  ! grep -q "issues/2188/comments" "$BATS_TEST_TMPDIR/gh.log" || false
  [[ "$output" == *"discussion"* ]]
  run cat "$BATS_TEST_TMPDIR/posted.txt"
  [ "${lines[0]}" = "<!-- persona:qa-lead -->" ]   # marker enforced on this path too
  [[ "$output" == *"risk: low"* ]]
}

@test "pr_run_post: a discussion post publishes a redacted body" {
  _login_stub 0
  _kind_json Discussion > "$BATS_TEST_TMPDIR/kind.json"
  fake="ghp_$(printf 'abcdefghij1234567890ABCDEFGHIJ')"
  raw="$BATS_TEST_TMPDIR/agent-out.txt"
  printf '===PERSONA-ADVISORY-BEGIN===\ntoken %s\n===PERSONA-ADVISORY-END===\n' "$fake" > "$raw"
  run env PATH="$stub:$PATH" GH_TOKEN=fake bash -c '
    source "'"$LIB"'"
    pr_run_post qa-lead o/r 2188 don-petry CRED "'"$raw"'" "'"$BATS_TEST_TMPDIR/body.md"'" /dev/null
  '
  [ "$status" -eq 0 ]
  run cat "$BATS_TEST_TMPDIR/posted.txt"
  [[ "$output" == *"***REDACTED-GH-TOKEN***"* ]]
  [[ "$output" != *"$fake"* ]]
}

@test "pr_run_post: a failing discussion post preserves the advisory and exits non-zero" {
  _login_stub 0
  _kind_json Discussion > "$BATS_TEST_TMPDIR/kind.json"
  echo 1 > "$BATS_TEST_TMPDIR/mutation.rc"
  _run_post
  [ "$status" -ne 0 ]
  ! grep -q "issues/2188/comments" "$BATS_TEST_TMPDIR/gh.log" || false
  run cat "$body_file"
  [ "${lines[0]}" = "<!-- persona:qa-lead -->" ]
  [[ "$output" == *"risk: low"* ]]
  run cat "$summary_file"
  [[ "$output" == *"preserved for retry"* ]]
  [[ "$output" == *"risk: low"* ]]
}

@test "pr_run_post: a GraphQL error on the kind query preserves the advisory and exits non-zero" {
  _login_stub 0
  echo '{"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded"}]}' > "$BATS_TEST_TMPDIR/kind.json"
  _run_post
  [ "$status" -ne 0 ]
  [ ! -f "$BATS_TEST_TMPDIR/posted.txt" ]
  ! grep -q "issues/2188/comments" "$BATS_TEST_TMPDIR/gh.log" || false
  ! grep -q "addDiscussionComment" "$BATS_TEST_TMPDIR/gh.log" || false
  [[ "$output" == *"::error::"* ]]
  run cat "$body_file"
  [ "${lines[0]}" = "<!-- persona:qa-lead -->" ]
  [[ "$output" == *"risk: low"* ]]
  run cat "$summary_file"
  [[ "$output" == *"preserved for retry"* ]]
  [[ "$output" == *"risk: low"* ]]
}

@test "pr_run_post: no issue, pull request or discussion preserves the advisory and exits non-zero" {
  _login_stub 0
  _kind_json none > "$BATS_TEST_TMPDIR/kind.json"
  _run_post
  [ "$status" -ne 0 ]
  [ ! -f "$BATS_TEST_TMPDIR/posted.txt" ]
  ! grep -q "issues/2188/comments" "$BATS_TEST_TMPDIR/gh.log" || false
  ! grep -q "addDiscussionComment" "$BATS_TEST_TMPDIR/gh.log" || false
  run cat "$body_file"
  [[ "$output" == *"risk: low"* ]]
  run cat "$summary_file"
  [[ "$output" == *"preserved for retry"* ]]
}

# --- threaded Discussion replies and the router's item_kind (#2697) ----------
# The router (combsmith/.github#1657) now sends item_kind, comment_node_id and
# reply_to_node_id. A discussion reply threads under reply_to_node_id; a known
# item_kind replaces the #2100 kind probe, which stays as the fallback.

@test "pr_run_post: a discussion with reply_to_node_id posts a threaded reply (replyToId)" {
  _login_stub 0
  _run_post discussion DC_kwDOReply42
  [ "$status" -eq 0 ]
  grep -q "addDiscussionComment" "$BATS_TEST_TMPDIR/gh.log"
  grep -q "replyToId=DC_kwDOReply42" "$BATS_TEST_TMPDIR/gh.log"
  grep -q "discussionId=D_kwDOAbc123" "$BATS_TEST_TMPDIR/gh.log"
  grep -q 'replyToId:\$replyToId' "$BATS_TEST_TMPDIR/gh.log"
  ! grep -q "issues/2188/comments" "$BATS_TEST_TMPDIR/gh.log" || false
  run cat "$BATS_TEST_TMPDIR/posted.txt"
  [ "${lines[0]}" = "<!-- persona:qa-lead -->" ]   # marker enforced on the threaded path
  [[ "$output" == *"risk: low"* ]]
}

@test "pr_run_post: a discussion with an empty reply_to_node_id posts top-level" {
  _login_stub 0
  _run_post discussion ""
  [ "$status" -eq 0 ]
  grep -q "addDiscussionComment" "$BATS_TEST_TMPDIR/gh.log"
  grep -q "discussionId=D_kwDOAbc123" "$BATS_TEST_TMPDIR/gh.log"
  ! grep -q "replyToId" "$BATS_TEST_TMPDIR/gh.log" || false
}

@test "pr_run_post: a probed discussion (no item_kind) still threads under reply_to_node_id" {
  _login_stub 0
  _kind_json Discussion > "$BATS_TEST_TMPDIR/kind.json"
  _run_post "" DC_kwDOReply42
  [ "$status" -eq 0 ]
  grep -q "issueOrPullRequest" "$BATS_TEST_TMPDIR/gh.log"   # fallback probe ran
  grep -q "replyToId=DC_kwDOReply42" "$BATS_TEST_TMPDIR/gh.log"
}

@test "pr_run_post: a malformed reply_to_node_id is ignored and the reply goes top-level" {
  _login_stub 0
  _run_post discussion 'DC_x"){ evil }'
  [ "$status" -eq 0 ]
  grep -q "addDiscussionComment" "$BATS_TEST_TMPDIR/gh.log"
  ! grep -q "replyToId" "$BATS_TEST_TMPDIR/gh.log" || false
  [[ "$output" == *"::warning::"* ]]
}

@test "pr_run_post: item_kind=issue or pull_request skips the kind probe and posts to the issues endpoint" {
  for k in issue pull_request; do
    rm -f "$BATS_TEST_TMPDIR/gh.log" "$BATS_TEST_TMPDIR/posted.txt"
    _login_stub 0
    # Would answer "Discussion" if probed — proves the probe is not consulted.
    _kind_json Discussion > "$BATS_TEST_TMPDIR/kind.json"
    _run_post "$k" DC_kwDOReply42
    [ "$status" -eq 0 ]
    ! grep -q "issueOrPullRequest" "$BATS_TEST_TMPDIR/gh.log" || false
    ! grep -q "graphql" "$BATS_TEST_TMPDIR/gh.log" || false
    grep -q "repos/combsmith/.github-private/issues/2188/comments" "$BATS_TEST_TMPDIR/gh.log"
  done
}

@test "pr_run_post: item_kind=discussion skips the kind probe" {
  _login_stub 0
  # Would answer "Issue" if probed — proves the probe is not consulted.
  _kind_json Issue > "$BATS_TEST_TMPDIR/kind.json"
  _run_post discussion DC_kwDOReply42
  [ "$status" -eq 0 ]
  ! grep -q "issueOrPullRequest" "$BATS_TEST_TMPDIR/gh.log" || false
  grep -q "addDiscussionComment" "$BATS_TEST_TMPDIR/gh.log"
}

@test "pr_run_post: an unrecognised item_kind falls back to the kind probe" {
  _login_stub 0
  _kind_json PullRequest > "$BATS_TEST_TMPDIR/kind.json"
  _run_post wiki ""
  [ "$status" -eq 0 ]
  grep -q "issueOrPullRequest" "$BATS_TEST_TMPDIR/gh.log"
  grep -q "issues/2188/comments" "$BATS_TEST_TMPDIR/gh.log"
}

@test "pr_run_post: item_kind=discussion whose id cannot be read preserves the advisory and fails" {
  _login_stub 0
  echo '{"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded"}]}' > "$BATS_TEST_TMPDIR/discid.json"
  echo 1 > "$BATS_TEST_TMPDIR/discid.rc"
  _run_post discussion DC_kwDOReply42
  [ "$status" -ne 0 ]
  [ ! -f "$BATS_TEST_TMPDIR/posted.txt" ]
  ! grep -q "addDiscussionComment" "$BATS_TEST_TMPDIR/gh.log" || false
  ! grep -q "issues/2188/comments" "$BATS_TEST_TMPDIR/gh.log" || false
  [[ "$output" == *"::error::"* ]]
  run cat "$body_file"
  [[ "$output" == *"risk: low"* ]]
  run cat "$summary_file"
  [[ "$output" == *"preserved for retry"* ]]
}

@test "pr_resolve_discussion_id: returns the node id, and fails on a miss or a bad reply" {
  _login_stub 0
  run env PATH="$stub:$PATH" bash -c 'source "'"$LIB"'"; pr_resolve_discussion_id o/r 2188'
  [ "$status" -eq 0 ]
  [ "$output" = "D_kwDOAbc123" ]
  grep -q -- "number=2188" "$BATS_TEST_TMPDIR/gh.log"
  printf '{"data":{"repository":{"discussion":null}},"errors":[{"type":"NOT_FOUND","path":["repository","discussion"],"message":"no"}]}' > "$BATS_TEST_TMPDIR/discid.json"
  echo 1 > "$BATS_TEST_TMPDIR/discid.rc"
  run env PATH="$stub:$PATH" bash -c 'source "'"$LIB"'"; pr_resolve_discussion_id o/r 2188'
  [ "$status" -ne 0 ]
  echo '<html>502</html>' > "$BATS_TEST_TMPDIR/discid.json"
  run env PATH="$stub:$PATH" bash -c 'source "'"$LIB"'"; pr_resolve_discussion_id o/r 2188'
  [ "$status" -ne 0 ]
  rm -f "$BATS_TEST_TMPDIR/gh.log"
  run env PATH="$stub:$PATH" bash -c 'source "'"$LIB"'"; pr_resolve_discussion_id o/r abc'
  [ "$status" -ne 0 ]
  [ ! -f "$BATS_TEST_TMPDIR/gh.log" ]
}

# --- handoff from the agent job to the post job ------------------------------

@test "pr_write_handoff keeps only the advisory: chatter stays out and tokens are redacted" {
  raw="$BATS_TEST_TMPDIR/agent-out.txt"
  fake="ghp_$(printf 'abcdefghij1234567890ABCDEFGHIJ')"
  printf 'chatter %s\n===PERSONA-ADVISORY-BEGIN===\n## advisory\ntoken %s\n===PERSONA-ADVISORY-END===\nafter\n' "$fake" "$fake" > "$raw"
  handoff="$BATS_TEST_TMPDIR/out/dir/advisory.txt"
  run pr_write_handoff "$raw" "$handoff"
  [ "$status" -eq 0 ]
  run cat "$handoff"
  [ "${lines[0]}" = "===PERSONA-ADVISORY-BEGIN===" ]
  [ "${lines[1]}" = "## advisory" ]
  [ "${lines[2]}" = "token ***REDACTED-GH-TOKEN***" ]
  [ "${lines[3]}" = "===PERSONA-ADVISORY-END===" ]
  [ "${#lines[@]}" -eq 4 ]
  [[ "$output" != *"chatter"* ]]
  [[ "$output" != *"after"* ]]
  [[ "$output" != *"$fake"* ]]
}

@test "pr_write_handoff: no advisory writes an empty block that pr_run_post skips" {
  raw="$BATS_TEST_TMPDIR/agent-out.txt"
  printf 'no sentinels here\n' > "$raw"
  handoff="$BATS_TEST_TMPDIR/advisory.txt"
  pr_write_handoff "$raw" "$handoff"
  _login_stub 0
  run env PATH="$stub:$PATH" GH_TOKEN=fake bash -c '
    source "'"$LIB"'"
    pr_run_post qa-lead repo/x 5 don-petry CRED "'"$handoff"'" "'"$BATS_TEST_TMPDIR/body.md"'" /dev/null
  '
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing to post"* ]]
  [ ! -f "$BATS_TEST_TMPDIR/posted.txt" ]
}

@test "the handoff round-trips through pr_run_post: same advisory, marker guaranteed" {
  raw="$BATS_TEST_TMPDIR/agent-out.txt"
  printf 'chatter\n===PERSONA-ADVISORY-BEGIN===\n## advisory\nrisk: low\n===PERSONA-ADVISORY-END===\n' > "$raw"
  dir="$BATS_TEST_TMPDIR/handoff"
  pr_write_handoff "$raw" "$dir/$PR_HANDOFF_FILE"
  run pr_validate_handoff "$dir"
  [ "$status" -eq 0 ]
  _login_stub 0
  run env PATH="$stub:$PATH" GH_TOKEN=fake bash -c '
    source "'"$LIB"'"
    pr_run_post qa-lead repo/x 5 don-petry CRED "'"$dir/$PR_HANDOFF_FILE"'" "'"$BATS_TEST_TMPDIR/body.md"'" /dev/null
  '
  [ "$status" -eq 0 ]
  run cat "$BATS_TEST_TMPDIR/posted.txt"
  [ "${lines[0]}" = "<!-- persona:qa-lead -->" ]
  [ "${lines[1]}" = "## advisory" ]
  [ "${lines[2]}" = "risk: low" ]
}

@test "pr_run_post treats the handoff as data: shell syntax in it is posted, not run" {
  canary="$BATS_TEST_TMPDIR/canary"
  handoff="$BATS_TEST_TMPDIR/advisory.txt"
  {
    echo '===PERSONA-ADVISORY-BEGIN==='
    echo "\$(touch $canary) \`touch $canary\` ; touch $canary"
    echo '===PERSONA-ADVISORY-END==='
  } > "$handoff"
  _login_stub 0
  run env PATH="$stub:$PATH" GH_TOKEN=fake bash -c '
    set -euo pipefail
    source "'"$LIB"'"
    pr_run_post qa-lead repo/x 5 don-petry CRED "'"$handoff"'" "'"$BATS_TEST_TMPDIR/body.md"'" /dev/null
  '
  [ "$status" -eq 0 ]
  [ ! -e "$canary" ]
  run cat "$BATS_TEST_TMPDIR/posted.txt"
  [ "${lines[1]}" = "\$(touch $canary) \`touch $canary\` ; touch $canary" ]
}

@test "pr_validate_handoff accepts one regular file within the cap" {
  dir="$BATS_TEST_TMPDIR/handoff"
  mkdir -p "$dir"
  head -c "$PR_HANDOFF_MAX_BYTES" /dev/zero | tr '\0' 'x' > "$dir/$PR_HANDOFF_FILE"
  run pr_validate_handoff "$dir"
  [ "$status" -eq 0 ]
}

@test "pr_validate_handoff refuses a file over the cap" {
  dir="$BATS_TEST_TMPDIR/handoff"
  mkdir -p "$dir"
  head -c "$(( PR_HANDOFF_MAX_BYTES + 1 ))" /dev/zero | tr '\0' 'x' > "$dir/$PR_HANDOFF_FILE"
  run pr_validate_handoff "$dir"
  [ "$status" -ne 0 ]
  [[ "$output" == *"over the"* ]]
}

@test "pr_validate_handoff refuses a missing directory and a missing file" {
  run pr_validate_handoff "$BATS_TEST_TMPDIR/absent"
  [ "$status" -ne 0 ]
  dir="$BATS_TEST_TMPDIR/empty"
  mkdir -p "$dir"
  run pr_validate_handoff "$dir"
  [ "$status" -ne 0 ]
  [[ "$output" == *"found 0 entries"* ]]
}

@test "pr_validate_handoff refuses any extra entry, nested ones included" {
  dir="$BATS_TEST_TMPDIR/extra"
  mkdir -p "$dir"
  echo ok > "$dir/$PR_HANDOFF_FILE"
  echo extra > "$dir/other.sh"
  run pr_validate_handoff "$dir"
  [ "$status" -ne 0 ]
  dir="$BATS_TEST_TMPDIR/nested"
  mkdir -p "$dir/sub"
  echo ok > "$dir/$PR_HANDOFF_FILE"
  echo extra > "$dir/sub/inner"
  run pr_validate_handoff "$dir"
  [ "$status" -ne 0 ]
}

@test "pr_validate_handoff refuses a symlink, a wrong name and a symlinked directory" {
  target="$BATS_TEST_TMPDIR/target"
  echo secret > "$target"
  dir="$BATS_TEST_TMPDIR/symlink"
  mkdir -p "$dir"
  ln -s "$target" "$dir/$PR_HANDOFF_FILE"
  run pr_validate_handoff "$dir"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not a regular file"* ]]
  [[ "$output" != *"secret"* ]]
  dir="$BATS_TEST_TMPDIR/renamed"
  mkdir -p "$dir"
  echo ok > "$dir/renamed.txt"
  run pr_validate_handoff "$dir"
  [ "$status" -ne 0 ]
  dir="$BATS_TEST_TMPDIR/real"
  mkdir -p "$dir"
  echo ok > "$dir/$PR_HANDOFF_FILE"
  ln -s "$dir" "$BATS_TEST_TMPDIR/linked"
  run pr_validate_handoff "$BATS_TEST_TMPDIR/linked"
  [ "$status" -ne 0 ]
}

# --- the reusable's job layout -----------------------------------------------
# What keeps the post job's inputs and credentials apart from the model's job.
# A contract on the workflow file, because Actions does not run these jobs here.
# Needs python3 + PyYAML.

WORKFLOW="$SCRIPT_DIR/.github/workflows/persona-runner-reusable.yml"

# _jobs <python-expression> — evaluate against the parsed `jobs` map, helpers
# included; exits 0 when the expression is truthy.
_jobs() {
  WF="$WORKFLOW" EXPR="$1" python3 - <<'PY'
import json, os, re, sys, yaml
jobs = yaml.safe_load(open(os.environ["WF"]))["jobs"]
def text(node):
    return json.dumps(node, ensure_ascii=False)
def steps(job):
    return jobs[job]["steps"]
def step(job, name_part):
    found = [s for s in steps(job) if name_part in s.get("name", "")]
    assert len(found) == 1, f"{name_part}: {len(found)} steps in {job}"
    return found[0]
def secrets_in(node):
    return sorted(set(re.findall(r"secrets\.([A-Za-z0-9_]+)", text(node))))
sys.exit(0 if eval(os.environ["EXPR"]) else 1)
PY
}

# _step_field <job> <step-name-part> <with|run> [key] — print one field of a step.
_step_field() {
  WF="$WORKFLOW" JOB="$1" NAME="$2" FIELD="$3" KEY="${4:-}" python3 - <<'PY'
import os, yaml
job = yaml.safe_load(open(os.environ["WF"]))["jobs"][os.environ["JOB"]]
found = [s for s in job["steps"] if os.environ["NAME"] in s.get("name", "")]
assert len(found) == 1
value = found[0][os.environ["FIELD"]]
print(value[os.environ["KEY"]] if os.environ["KEY"] else value)
PY
}

# _eval_token <job> <credential> <bot-secret> <owner-secret> — the value the
# job's posting-token expression yields. Actions `&&`/`||` keep Python's
# and/or truthiness for these string operands.
_eval_token() {
  WF="$WORKFLOW" JOB="$1" CRED="$2" BOT="$3" OWNER="$4" python3 - <<'PY'
import os, re, yaml
job = yaml.safe_load(open(os.environ["WF"]))["jobs"][os.environ["JOB"]]
found = [s["env"]["GH_TOKEN"] for s in job["steps"]
         if "secrets." in str(s.get("env", {}).get("GH_TOKEN", ""))]
assert len(found) == 1
e = found[0].strip()
assert e.startswith("${{") and e.endswith("}}")
e = re.sub(r"(steps\.identity|needs\.gate)\.outputs\.credential", "cred", e[3:-2])
e = e.replace("secrets.DON_PETRY_BOT_GH_PAT", "bot").replace("secrets.GH_PAT_DON_PETRY", "owner")
e = e.replace("&&", " and ").replace("||", " or ")
print(eval(e, {}, {"cred": os.environ["CRED"], "bot": os.environ["BOT"], "owner": os.environ["OWNER"]}))
PY
}

@test "workflow: the jobs are gate, run, post and the pause notice, in that dependency order" {
  _jobs "sorted(jobs) == ['fleet-paused', 'gate', 'post', 'run']"
  _jobs "jobs['run']['needs'] == 'gate'"
  _jobs "jobs['post']['needs'] == ['gate', 'run']"
}

@test "workflow: the model's job references only the engine credential" {
  _jobs "secrets_in(jobs['run']) == ['CLAUDE_CODE_OAUTH_TOKEN']"
}

@test "workflow: no job but the model's holds the engine credential or calls the CLI" {
  for job in gate post; do
    _jobs "'CLAUDE_CODE_OAUTH_TOKEN' not in text(jobs['$job'])"
    _jobs "'claude --print' not in text(jobs['$job']) and 'claude-code' not in text(jobs['$job'])"
  done
  _jobs "'claude --print' in step('run', 'Produce the advisory')['run']"
}

@test "workflow: every job checks out the workflow SHA, without persisted credentials, as its first step" {
  for job in gate run post; do
    _jobs "steps('$job')[0]['uses'].startswith('actions/checkout@')"
    _jobs "steps('$job')[0]['with']['ref'] == '\${{ github.workflow_sha }}'"
    _jobs "steps('$job')[0]['with']['persist-credentials'] is False"
  done
}

@test "workflow: PATs appear only in the single token value of the preflight and post steps" {
  for job in gate post; do
    _jobs "secrets_in(jobs['$job']) == ['DON_PETRY_BOT_GH_PAT', 'GH_PAT_DON_PETRY']"
    _jobs "len([s for s in steps('$job') if secrets_in(s)]) == 1"
    _jobs "[k for s in steps('$job') for k, v in s.get('env', {}).items() if 'secrets.' in v] == ['GH_TOKEN']"
    _jobs "'secrets.' not in text({k: v for k, v in jobs['$job'].items() if k != 'steps'})"
  done
  _jobs "secrets_in(step('gate', 'Authorization preflight'))"
  _jobs "secrets_in(step('post', 'Enforce marker'))"
}

@test "workflow: the posting token resolves to the manifest's PAT and never falls through" {
  for job in gate post; do
    [ "$(_eval_token "$job" DON_PETRY_BOT_GH_PAT bot-value owner-value)" = "bot-value" ]
    [ "$(_eval_token "$job" GH_PAT_DON_PETRY bot-value owner-value)" = "owner-value" ]
    [ "$(_eval_token "$job" DON_PETRY_BOT_GH_PAT '' owner-value)" = "" ]
    [ "$(_eval_token "$job" GH_PAT_DON_PETRY bot-value '')" = "" ]
    [ "$(_eval_token "$job" SOME_OTHER_PAT bot-value owner-value)" = "" ]
    [ "$(_eval_token "$job" '' bot-value owner-value)" = "" ]
  done
}

@test "workflow: the model's job exposes one output, used only by the post job's condition" {
  _jobs "list(jobs['run']['outputs']) == ['skip_post']"
  _jobs "'needs.run' not in text(steps('post'))"
  _jobs "'needs.run.outputs.skip_post == ' in jobs['post']['if']"
}

@test "workflow: the post target comes from inputs, identity from the gate job" {
  _jobs "step('post', 'Enforce marker')['env']['SOURCE_REPO'] == '\${{ inputs.source_repo }}'"
  _jobs "step('post', 'Enforce marker')['env']['ITEM_NUMBER'] == '\${{ inputs.item_number }}'"
  _jobs "step('post', 'Enforce marker')['env']['POSTING_ACCOUNT'] == '\${{ needs.gate.outputs.account }}'"
  _jobs "step('post', 'Enforce marker')['env']['POSTING_CREDENTIAL'] == '\${{ needs.gate.outputs.credential }}'"
}

@test "workflow: the post step validates the handoff, then parses it, and runs nothing from it" {
  _jobs "step('post', 'Download the advisory')['with']['path'] == '\${{ runner.temp }}/persona-handoff'"
  _jobs "step('post', 'Enforce marker')['env']['HANDOFF_DIR'] == '\${{ runner.temp }}/persona-handoff'"
  script="$(_step_field post 'Enforce marker' run)"
  [ "$(grep -cE '^[[:space:]]*(source|\.|bash|sh|eval)[[:space:]]' <<<"$script")" -eq 1 ]
  [[ "$script" == *'source scripts/lib/persona-runner.sh'* ]]
  [[ "$script" != *'cd "$HANDOFF_DIR'* ]]
  validate_line="$(grep -n 'pr_validate_handoff "\$HANDOFF_DIR"' <<<"$script" | cut -d: -f1)"
  post_line="$(grep -n '^pr_run_post' <<<"$script" | cut -d: -f1)"
  [ -n "$validate_line" ]
  [ -n "$post_line" ]
  [ "$validate_line" -lt "$post_line" ]
  [[ "$script" == *'"$HANDOFF_DIR/$PR_HANDOFF_FILE"'* ]]
}

@test "workflow: the artifact carries the handoff file alone, briefly, under the name the post job reads" {
  _jobs "step('run', 'Upload the advisory')['with']['name'] == step('post', 'Download the advisory')['with']['name']"
  _jobs "step('run', 'Upload the advisory')['with']['retention-days'] == 1"
  [ "$(_step_field run 'Upload the advisory' with path)" = "\${{ runner.temp }}/persona-handoff/$PR_HANDOFF_FILE" ]
  _jobs "'pr_write_handoff \"\$_out\" \"\$RUNNER_TEMP/persona-handoff/\${PR_HANDOFF_FILE}\"' in step('run', 'Produce the advisory')['run']"
}

@test "workflow: the caller passes exactly the secrets the reusable declares" {
  WF="$WORKFLOW" CALLER="$SCRIPT_DIR/.github/workflows/persona-runner.yml" python3 - <<'PY'
import os, yaml
caller = yaml.safe_load(open(os.environ["CALLER"]))["jobs"]["run"]["secrets"]
# PyYAML reads the `on:` key as True.
declared = yaml.safe_load(open(os.environ["WF"]))[True]["workflow_call"]["secrets"]
assert isinstance(caller, dict), "secrets must be named, not inherited"
assert sorted(caller) == sorted(declared), (sorted(caller), sorted(declared))
PY
}

@test "workflow: a fleet pause skips the model's job and the writer" {
  for job in gate run post; do
    _jobs "jobs['$job']['if'].startswith(\"vars.AGENTS_PAUSED != 'true'\")"
  done
}

@test "workflow: the model's job has exactly nine steps" {
  _jobs "len(steps('run')) == 9"
}

@test "workflow: the gate's verdict guards every step of the model's job" {
  # The checkout, the CLI install and the model call carry exactly the verdict.
  for name in 'Checkout persona tooling' 'Install Claude Code' 'Produce the advisory'; do
    _jobs "step('run', '$name')['if'] == \"needs.gate.outputs.proceed == 'true'\""
  done
  _jobs "step('run', 'Upload the advisory')['if'] == \"steps.advise.outputs.skip_post == 'false'\""
  # Every other step, the advisory telemetry steps included (#2711), needs it too.
  _jobs "all(\"needs.gate.outputs.proceed == 'true'\" in s.get('if', '') for s in steps('run') if 'Upload the advisory' not in s.get('name', ''))"
}

@test "workflow: the model's job can read a Discussion (#2100)" {
  _jobs "jobs['run']['permissions'].get('discussions') == 'read'"
  # Read only: the model's job never gets a write scope.
  _jobs "all(v == 'read' for v in jobs['run']['permissions'].values())"
}

@test "workflow: the concurrency comment no longer claims item_number is empty for discussions" {
  ! grep -q "item_number is empty for discussions" "$WORKFLOW" || false
}

# #2716: comment_url is always empty for a Discussion, so without the node id
# every mention of one persona in one Discussion shares a group, and GitHub
# keeps only one pending run per group — a rapid second mention is dropped.
@test "workflow: the concurrency group is keyed per summoning comment, including comment_node_id (#2716)" {
  WF="$WORKFLOW" python3 - <<'PY2'
import os, yaml
group = yaml.safe_load(open(os.environ["WF"]))["concurrency"]["group"]
for k in ("persona", "source_repo", "item_number", "comment_url", "comment_node_id"):
    assert "${{ inputs.%s }}" % k in group, (k, group)
PY2
  _jobs "True"  # the file still parses
}

@test "workflow: the caller forwards item_kind, comment_node_id and reply_to_node_id (#2697)" {
  WF="$WORKFLOW" CALLER="$SCRIPT_DIR/.github/workflows/persona-runner.yml" python3 - <<'PY'
import os, yaml
caller = yaml.safe_load(open(os.environ["CALLER"]))["jobs"]["run"]["with"]
declared = yaml.safe_load(open(os.environ["WF"]))[True]["workflow_call"]["inputs"]
for k in ("item_kind", "comment_node_id", "reply_to_node_id"):
    assert caller[k] == "${{ github.event.client_payload.%s || '' }}" % k, (k, caller.get(k))
    assert declared[k]["required"] is False and declared[k]["default"] == "", k
    assert declared[k]["type"] == "string", k
# Every forwarded input is declared (no unexpected-input failure at call time).
assert set(caller) <= set(declared), sorted(set(caller) - set(declared))
PY
}

@test "workflow: the run and post steps expose the #2697 payload fields" {
  _jobs "step('run', 'Produce the advisory')['env']['ITEM_KIND'] == '\${{ inputs.item_kind }}'"
  _jobs "step('run', 'Produce the advisory')['env']['COMMENT_NODE_ID'] == '\${{ inputs.comment_node_id }}'"
  # #2716: the agent never posts, so it does not get the reply target.
  _jobs "'REPLY_TO_NODE_ID' not in step('run', 'Produce the advisory')['env']"
  _jobs "step('post', 'Enforce marker')['env']['ITEM_KIND'] == '\${{ inputs.item_kind }}'"
  _jobs "step('post', 'Enforce marker')['env']['REPLY_TO_NODE_ID'] == '\${{ inputs.reply_to_node_id }}'"
  script="$(_step_field post 'Enforce marker' run)"
  [[ "$script" == *'"$ITEM_KIND" "$REPLY_TO_NODE_ID"'* ]]
}

@test "prompts: every Discussion-reading advisory prompt reads the summoning comment by COMMENT_NODE_ID first (#2697)" {
  for p in business-analyst solution-architect qa-lead devops-lead security-lead sre-lead; do
    f="$SCRIPT_DIR/prompts/$p/advisory.md"
    grep -qF 'node(id:$id){ ... on DiscussionComment { body author { login } } }' "$f"
    grep -qF -- '-f id="$COMMENT_NODE_ID"' "$f"
    # The node read comes before the REQUESTED_BY fallback.
    node_line="$(grep -nF -- '-f id="$COMMENT_NODE_ID"' "$f" | head -n 1 | cut -d: -f1)"
    fallback_line="$(grep -nF 'by `REQUESTED_BY`' "$f" | tail -n 1 | cut -d: -f1)"
    [ -n "$node_line" ] && [ -n "$fallback_line" ]
    [ "$node_line" -lt "$fallback_line" ]
  done
}

# _node_read_block <prompt-file> — print the bash block that reads the
# summoning comment by COMMENT_NODE_ID.
_node_read_block() {
  F="$1" python3 - <<'PY2'
import os, re
text = open(os.environ["F"]).read()
blocks = re.findall(r"```bash\n(.*?)```", text, re.S)
found = [b for b in blocks if '-f id="$COMMENT_NODE_ID"' in b]
assert len(found) == 1, len(found)
print(found[0])
PY2
}

# #2716: the "yields nothing" fallback must be reachable. On a failed call gh
# skips --jq and prints the raw error body to stdout, so that stdout has to be
# discarded; a usable read must still print the comment.
@test "prompts: the COMMENT_NODE_ID read prints nothing on a failed call and the comment on success (#2716)" {
  stub="$BATS_TEST_TMPDIR/stubbin"
  mkdir -p "$stub"
  cat > "$stub/gh" <<'SH'
#!/usr/bin/env bash
if [ "${GH_STUB_MODE:-}" = fail ]; then
  echo '{"data":{"node":null},"errors":[{"type":"NOT_FOUND","message":"Could not resolve to a node"}]}'
  echo 'gh: Could not resolve to a node' >&2
  exit 1
fi
printf '[octocat]\nplease review the rollout\n'
SH
  chmod +x "$stub/gh"
  for p in business-analyst solution-architect qa-lead devops-lead security-lead sre-lead; do
    f="$SCRIPT_DIR/prompts/$p/advisory.md"
    block="$(_node_read_block "$f")"
    # Real results only: the jq filter drops a null node and an empty body.
    [[ "$block" == *'select(. != null and ((.body // "") != ""))'* ]]
    out="$(PATH="$stub:$PATH" GH_STUB_MODE=fail COMMENT_NODE_ID=DC_x bash -c "$block")"
    [ -z "$out" ] || { echo "$p printed on failure: $out"; false; }
    out="$(PATH="$stub:$PATH" COMMENT_NODE_ID=DC_x bash -c "$block")"
    [[ "$out" == *"please review the rollout"* ]] || { echo "$p lost the body: $out"; false; }
  done
}
