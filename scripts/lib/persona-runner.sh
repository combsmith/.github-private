# shellcheck shell=bash
# scripts/lib/persona-runner.sh — Persona runtime core (dispatch side)
#
# The other half of the mention framework. The router
# (combsmith/.github scripts/lib/persona-mention.sh) resolves an
# `@combsmith/<role>` mention and fires a `persona-mention`
# repository_dispatch at this repo; this library backs the workflow that
# receives it and runs the addressed persona's advisory prompt.
#
# ONE runner serves EVERY persona — it is manifest/convention driven, not one
# workflow per persona (§4.1: per-agent workflows are the drift the framework
# exists to prevent). It resolves the persona's advisory prompt by convention
# (prompts/<id>/advisory.md) exactly as the router resolves the manifest by
# convention (personas/<id>/persona.yml).
#
# ----------------------------------------------------------------------------
# Caller contract
# ----------------------------------------------------------------------------
# `set -euo pipefail`-safe, sourced by a parent (# shellcheck
# source=scripts/lib/persona-runner.sh). Does NOT call `set` itself and runs
# nothing at source time.
#
# ----------------------------------------------------------------------------
# The recursion marker is shared with the router, on purpose
# ----------------------------------------------------------------------------
# Every comment a persona posts MUST begin with '<!-- persona:<id> -->'. The
# router's pm_is_agent_comment skips any comment carrying '<!-- persona:', so a
# persona's own advisory cannot re-summon it (or any persona named in the
# thread). This is axis 2 of the router's guard, closed from the writing side.
# .github-private#860 burned 1,481 acks in 4.5h without it.
PR_MARKER_PREFIX='<!-- persona:'

# Reuse the one credential-redaction helper rather than defining a second
# (#1775 AC #4). Sourced relative to this file so it resolves whether the
# workflow sources us from the repo root or a test sources us by absolute path.
# shellcheck source=scripts/lib/redact.sh
source "$(dirname "${BASH_SOURCE[0]}")/redact.sh"

# pr_agent_marker <persona-id> — the exact first line every advisory must carry.
pr_agent_marker() {
  printf '%s%s -->' "$PR_MARKER_PREFIX" "$1"
}

# pr_valid_persona_id <id> — 0 if id is a well-formed persona slug (kebab-case).
# The dispatch payload is attacker-influenced only through the mention body,
# which the router already constrained to this shape — but this runner is a
# separate trust boundary (a repository_dispatch can be sent by anything with a
# token), so it re-validates rather than trusting the payload. A bad id must
# never reach a path interpolation.
pr_valid_persona_id() {
  case "$1" in
    "" ) return 1 ;;
    *[!a-z0-9-]* ) return 1 ;;   # only lower kebab
    -* | *- ) return 1 ;;        # no leading/trailing hyphen
    *--* ) return 1 ;;           # no doubled hyphen
    * ) return 0 ;;
  esac
}

# pr_advisory_prompt_path <persona-id> — repo-relative path to the persona's
# advisory prompt. Convention, mirroring the router's manifest-by-convention.
pr_advisory_prompt_path() {
  printf 'prompts/%s/advisory.md' "$1"
}

# pr_require_advisory <persona-id> <repo-root> — echo the prompt path if it
# exists, else fail with a diagnostic. A missing prompt is a real answer
# ("this persona has no runtime wired yet"), not a crash: a persona can enable
# the mention surface and declare an address before its advisory prompt exists,
# and the runner must say so rather than invoke an empty prompt.
pr_require_advisory() {
  local id="$1" root="${2:-.}" path
  if ! pr_valid_persona_id "$id"; then
    echo "persona-runner: refusing malformed persona id '$id'" >&2
    return 2
  fi
  path="$(pr_advisory_prompt_path "$id")"
  if [[ ! -f "$root/$path" ]]; then
    echo "persona-runner: no advisory prompt at $path — persona '$id' has no runtime wired yet" >&2
    return 3
  fi
  printf '%s\n' "$path"
}

# pr_comment_has_marker <persona-id> <body> — 0 if the body's FIRST line is the
# persona's marker.
#
# CRLF: GitHub API/webhook bodies often use '\r\n', and `read` keeps the '\r',
# so the raw first line would be '<!-- persona:qa-lead -->\r' and never match.
# Strip it.
pr_comment_has_marker() {
  local id="$1" body="$2" first marker
  marker="$(pr_agent_marker "$id")"
  IFS= read -r first <<<"$body"
  first="${first%$'\r'}"
  [[ "$first" = "$marker" ]]
}

# pr_extract_advisory <agent-stdout> — emit the advisory body the agent placed
# between the sentinels, or nothing.
#
# The agent does NOT post its own comment (it has no token that can write to the
# source repo — see the reusable). It PRINTS the body between two sentinels, and
# the workflow posts it. That is what makes the marker MECHANICALLY enforced
# rather than merely prompt-requested: an agent that forgets the marker cannot
# post an unmarked comment, because it cannot post at all. Prompt-only
# enforcement is how #860 happened (1,481 acks in 4.5h).
PR_ADVISORY_BEGIN='===PERSONA-ADVISORY-BEGIN==='
PR_ADVISORY_END='===PERSONA-ADVISORY-END==='
pr_extract_advisory() {
  printf '%s' "$1" | awk -v b="$PR_ADVISORY_BEGIN" -v e="$PR_ADVISORY_END" '
    $0 == b { grab = 1; next }
    $0 == e { grab = 0 }
    grab    { print }
  '
}

# pr_ensure_marker <persona-id> <body> — echo the body guaranteed to start with
# the persona marker: unchanged if it already leads with it, otherwise the
# marker is prepended. The workflow calls this on the extracted advisory before
# posting, so the recursion guard holds even if the agent omitted the marker.
pr_ensure_marker() {
  local id="$1" body="$2" marker
  marker="$(pr_agent_marker "$id")"
  if pr_comment_has_marker "$id" "$body"; then
    printf '%s' "$body"
  else
    printf '%s\n%s' "$marker" "$body"
  fi
}

# ----------------------------------------------------------------------------
# Handoff from the agent job to the post job
# ----------------------------------------------------------------------------
# The two jobs run on separate runners and share one artifact holding one file.
# The post job reads that file as data only: it never sources or runs anything
# from the artifact, and takes the target repo and item from the workflow inputs.

# The file's name. Mirrored by the upload step's `path:` in the reusable.
PR_HANDOFF_FILE='advisory.txt'
# GitHub caps a comment at 65,536 characters, at most 4 bytes each.
PR_HANDOFF_MAX_BYTES=262144

# pr_write_handoff <agent_out_file> <handoff_file> — write only the advisory
# between the sentinels, redacted, with the sentinels pr_extract_advisory expects.
# Everything else the agent printed stays out of the artifact, which is readable
# by anyone on a public repository. No advisory writes an empty block, which
# pr_run_post reports as nothing to post.
pr_write_handoff() {
  local agent_out="$1" handoff="$2" body
  body="$(pr_extract_advisory "$(cat "$agent_out")")"
  mkdir -p "$(dirname "$handoff")"
  {
    printf '%s\n' "$PR_ADVISORY_BEGIN"
    if [[ -n "$body" ]]; then
      printf '%s\n' "$body" | redact_secrets
    fi
    printf '%s\n' "$PR_ADVISORY_END"
  } > "$handoff"
}

# pr_validate_handoff <handoff_dir> — 0 only if the directory holds exactly one
# entry: a regular file named $PR_HANDOFF_FILE, no larger than
# $PR_HANDOFF_MAX_BYTES. Fails closed, and never prints the artifact's content.
pr_validate_handoff() {
  local dir="$1" file="$1/$PR_HANDOFF_FILE" count size
  if [[ -L "$dir" ]] || [[ ! -d "$dir" ]]; then
    echo "::error::advisory handoff: '${dir}' is not a directory — nothing posted" >&2
    return 1
  fi
  count="$(find "$dir" -mindepth 1 | wc -l)"
  if [ "$count" -ne 1 ]; then
    echo "::error::advisory handoff: expected one file, found ${count// /} entries — nothing posted" >&2
    return 1
  fi
  if [[ -L "$file" ]] || [[ ! -f "$file" ]]; then
    echo "::error::advisory handoff: ${PR_HANDOFF_FILE} is not a regular file — nothing posted" >&2
    return 1
  fi
  size="$(wc -c < "$file")"
  if [ "$size" -gt "$PR_HANDOFF_MAX_BYTES" ]; then
    echo "::error::advisory handoff: ${size// /} bytes is over the ${PR_HANDOFF_MAX_BYTES}-byte cap — nothing posted" >&2
    return 1
  fi
}

# ----------------------------------------------------------------------------
# Post-failure preservation (#1775)
# ----------------------------------------------------------------------------
# The advisory is produced once, at a cost, and is correct. Before #1775 a
# failing `gh api` post (a 403 on 2026-09-08, #1734) destroyed it: it lived only
# in $RUNNER_TEMP and the failed step's log. These helpers preserve the redacted,
# marker-complete body on failure — as an untruncated artifact-bound file AND a
# truncated job-summary mirror — while still failing the run (a green run would
# be worse than the loss). The read/write split is untouched: only the post step
# calls these.

# pr_artifact_name <persona> <source_repo> <item_number> — a deterministic
# artifact name so the right advisory is findable when several runs have failed.
# source_repo is owner/repo; any character an artifact name cannot carry (slash,
# space, and the reserved set) collapses to '-'.
pr_artifact_name() {
  local persona="$1" source_repo="$2" item_number="$3" slug
  slug="$(printf '%s' "$source_repo" | tr -c 'A-Za-z0-9._-' '-')"
  printf 'persona-advisory-%s-%s-%s' "$persona" "$slug" "$item_number"
}

# pr_summary_mirror <body> <artifact_name> [budget_bytes] — emit the body for
# the job summary. The summary is a convenience copy and may be truncated; the
# artifact holds the untruncated copy of record. A body within budget passes
# through verbatim; an oversized body is cut to the budget and gains an explicit
# notice naming the artifact that holds the full text. Default budget 8 KB (the
# summary cap is 1 MB, but the failure notice must stay readable).
PR_SUMMARY_BUDGET_BYTES=8192
pr_summary_mirror() {
  local body="$1" artifact="$2" budget="${3:-$PR_SUMMARY_BUDGET_BYTES}" size
  size="$(printf '%s' "$body" | wc -c)"
  if [ "$size" -le "$budget" ]; then
    printf '%s' "$body"
  else
    printf '%s' "${body:0:budget}"
    printf '\n\n_Truncated at 8 KB — full advisory in the "%s" run artifact._' "$artifact"
  fi
}

# pr_post_failure_message <gh_stderr> <account> <credential> — a diagnostic that
# names the account and credential in play and distinguishes authentication
# (401 — the token is missing/expired/malformed) from authorization (403 — the
# token is valid but the account lacks permission; NOT a missing secret), so the
# next occurrence is diagnosable from the run alone (#1775 AC #3).
pr_post_failure_message() {
  local err="$1" account="$2" credential="$3" code kind
  if [[ "$err" =~ [Hh][Tt][Tt][Pp][[:space:]]+([0-9]{3}) ]]; then
    code="${BASH_REMATCH[1]}"
  else
    code=""
  fi
  case "$code" in
    401) kind="authentication failed (HTTP 401) — the token in '${credential}' is missing, expired, or malformed" ;;
    403) kind="authorization failed (HTTP 403) — the token is valid but '${account}' lacks permission to comment (a valid token is not a missing secret)" ;;
    "")  kind="post failed (no HTTP status in the error)" ;;
    *)   kind="post failed (HTTP ${code})" ;;
  esac
  printf 'posting as %s (credential %s): %s' "$account" "$credential" "$kind"
}

# pr_preserve_failed_post <persona> <source_repo> <item_number> <diag>
#     <redacted_body> <body_file> <summary_file>
# The failure half of every post path: write the REDACTED body to <body_file>
# (the untruncated, byte-for-byte re-postable artifact copy), mirror a truncated
# copy plus a naming notice into <summary_file>, and emit <diag> as an
# ::error::. The caller returns non-zero so the run still fails.
pr_preserve_failed_post() {
  local persona="$1" source_repo="$2" item_number="$3" diag="$4"
  local redacted="$5" body_file="$6" summary_file="$7" artifact
  artifact="$(pr_artifact_name "$persona" "$source_repo" "$item_number")"
  printf '%s' "$redacted" > "$body_file"
  {
    printf '### Persona advisory not posted — preserved for retry\n\n'
    printf '**%s#%s** — %s\n\n' "$source_repo" "$item_number" "$diag"
    pr_summary_mirror "$redacted" "$artifact"
    printf '\n'
  } >> "$summary_file"
  printf '::error::%s\n' "$diag" >&2
}

# The Discussion reply: top-level (#2100), or threaded under the summoning
# comment (#2697) when the router sends reply_to_node_id — the summoning
# comment's node id, or its parent's when it is itself a reply, because
# replyToId accepts only a top-level comment (combsmith/.github#1657).
PR_ADD_DISCUSSION_COMMENT_MUTATION='mutation($discussionId:ID!,$body:String!){ addDiscussionComment(input:{discussionId:$discussionId,body:$body}){ comment { url } } }'
PR_ADD_DISCUSSION_REPLY_MUTATION='mutation($discussionId:ID!,$replyToId:ID!,$body:String!){ addDiscussionComment(input:{discussionId:$discussionId,replyToId:$replyToId,body:$body}){ comment { url } } }'

# pr_valid_node_id <value> — 0 if value looks like a GraphQL global node id
# (one token of base64url-ish characters). Router payload values pass through
# here before they reach a query variable.
pr_valid_node_id() {
  [[ "$1" =~ ^[A-Za-z0-9_=-]{1,200}$ ]]
}

# pr_post_advisory_or_preserve <persona> <source_repo> <item_number> <account>
#     <credential> <marked_body> <body_file> <summary_file> [discussion_id]
#     [reply_to_id]
# Post the marker-complete body. With no <discussion_id> it goes to
# issues/<n>/comments (issues and PRs). With a <discussion_id> (the
# Discussion's GraphQL node id) it goes through addDiscussionComment, and a
# reply that carries no comment counts as a failure. A <reply_to_id> threads
# the reply under that top-level comment (#2697); empty posts top-level. On
# success: print a confirmation and return 0 — nothing is preserved (AC #5).
# On failure: write the REDACTED body to <body_file> (the untruncated,
# byte-for-byte re-postable artifact copy, AC #1/#4), mirror a truncated copy
# plus a naming notice into <summary_file> (AC #1), emit the auth-vs-authz
# diagnostic (AC #3), and return the post's non-zero status so the run still
# fails (AC #2).
pr_post_advisory_or_preserve() {
  local persona="$1" source_repo="$2" item_number="$3" account="$4" credential="$5"
  local body="$6" body_file="$7" summary_file="$8" discussion_id="${9:-}"
  local reply_to_id="${10:-}"
  local redacted err rc=0
  # Redact BEFORE posting, not only on the failure path: a successful post
  # publishes the body to a PR comment, so credential-like text in agent output
  # must be scrubbed there too (redact.sh is defense-in-depth before publishing).
  redacted="$(printf '%s' "$body" | redact_secrets)"
  if [[ -z "$discussion_id" ]]; then
    err="$(gh api "repos/${source_repo}/issues/${item_number}/comments" -f body="$redacted" 2>&1 >/dev/null)" || rc=$?
    if [ "$rc" -eq 0 ]; then
      printf 'Posted %s advisory on %s#%s.\n' "$persona" "$source_repo" "$item_number"
      return 0
    fi
  else
    local out="" errfile url=""
    local -a gql_args=(-f query="$PR_ADD_DISCUSSION_COMMENT_MUTATION" -f discussionId="$discussion_id")
    if [[ -n "$reply_to_id" ]]; then
      gql_args=(-f query="$PR_ADD_DISCUSSION_REPLY_MUTATION" -f discussionId="$discussion_id" -f replyToId="$reply_to_id")
    fi
    if errfile="$(mktemp)"; then
      out="$(gh api graphql "${gql_args[@]}" -f body="$redacted" 2>"$errfile")" || rc=$?
      err="$(cat "$errfile")"
      rm -f "$errfile"
    else
      # Still preserve below — a lost temp file must not lose the advisory.
      rc=1
      err="could not create a temporary file to post the discussion reply"
    fi
    url="$(printf '%s' "$out" | jq -r '.data.addDiscussionComment.comment.url // empty' 2>/dev/null || true)"
    if [ "$rc" -eq 0 ] && [[ -n "$url" ]]; then
      printf 'Posted %s advisory on %s discussion #%s%s (%s).\n' "$persona" "$source_repo" "$item_number" \
        "${reply_to_id:+, threaded under ${reply_to_id}}" "$url"
      return 0
    fi
    # GraphQL errors arrive in the body, not stderr: carry their messages.
    local gql_errors
    gql_errors="$(printf '%s' "$out" | jq -r '[.errors[]?.message] | join("; ")' 2>/dev/null || true)"
    err="${err:+$err }${gql_errors:+GraphQL: $gql_errors}"
    if [ "$rc" -eq 0 ]; then
      rc=1
      err="${err:-addDiscussionComment returned no comment}"
    fi
  fi

  local diag
  diag="$(pr_post_failure_message "$err" "$account" "$credential")"
  printf '%s\n' "$err" >&2
  pr_preserve_failed_post "$persona" "$source_repo" "$item_number" "$diag" \
    "$redacted" "$body_file" "$summary_file"
  return "$rc"
}

# ----------------------------------------------------------------------------
# Item kind: issue, pull request or discussion (#2100)
# ----------------------------------------------------------------------------
# The router sends a Discussion's number as ITEM_NUMBER and sends no item kind,
# so the number alone cannot say where to post. Issues, PRs and discussions
# share one number sequence per repository, so at most one of the two lookups
# below resolves.
PR_ITEM_KIND_QUERY='query($owner:String!,$name:String!,$number:Int!){ repository(owner:$owner,name:$name){ issueOrPullRequest(number:$number){ __typename } discussion(number:$number){ id } } }'

# pr_resolve_item_kind <source_repo> <item_number> — what the number is.
#   rc 0, stdout one of: issue | pull_request | discussion <node-id> | unknown
#        (unknown = both lookups are null: no such item).
#   rc 1, stdout a one-line, redacted reason: the kind could NOT be determined
#        (bad input, API error, unparseable reply). Never "not a discussion".
# GitHub answers a null lookup with a NOT_FOUND error on that field and gh then
# exits non-zero, so the exit status alone cannot tell an error from a miss.
# The reply is judged by its body instead: the repository must resolve, and the
# only tolerated errors are NOT_FOUND on a lookup field that is itself null.
pr_resolve_item_kind() {
  local source_repo="$1" item_number="$2"
  if [[ ! "$item_number" =~ ^[1-9][0-9]{0,9}$ ]]; then
    printf "item number '%s' is not a positive integer" "$item_number" | redact_secrets | cut -c1-300
    return 1
  fi
  if [[ ! "$source_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    printf "source repo '%s' is not owner/name" "$source_repo" | redact_secrets | cut -c1-300
    return 1
  fi

  local out err errfile rc=0 kind
  errfile="$(mktemp)" || {
    printf 'could not create a temporary file to read the item kind'
    return 1
  }
  out="$(gh api graphql -f owner="${source_repo%%/*}" -f name="${source_repo#*/}" \
    -F number="$item_number" -f query="$PR_ITEM_KIND_QUERY" 2>"$errfile")" || rc=$?
  err="$(cat "$errfile")"
  rm -f "$errfile"

  kind="$(printf '%s' "$out" | jq -r '
    if type != "object" or ((.data.repository? | type) != "object") then "error"
    else
      .data.repository as $r
      | def tolerated:
          .type == "NOT_FOUND"
          and ((.path // []) | length) == 2
          and .path[0] == "repository"
          and (.path[1] == "issueOrPullRequest" or .path[1] == "discussion")
          and $r[.path[1]] == null;
        if ([.errors[]? | select(tolerated | not)] | length) > 0 then "error"
        elif ($r.issueOrPullRequest | type) == "object" then
          if $r.issueOrPullRequest.__typename == "Issue" then "issue"
          elif $r.issueOrPullRequest.__typename == "PullRequest" then "pull_request"
          else "error" end
        elif ($r.discussion | type) == "object" then
          if (($r.discussion.id | type) == "string") and ($r.discussion.id | test("^[A-Za-z0-9_=-]+$"))
          then "discussion \($r.discussion.id)" else "error" end
        elif $r.issueOrPullRequest == null and $r.discussion == null then "unknown"
        else "error" end
    end' 2>/dev/null || true)"

  case "$kind" in
    issue | pull_request | unknown | "discussion "*)
      printf '%s' "$kind"
      return 0
      ;;
  esac
  local why
  why="$(printf '%s' "$out" | jq -r '[.errors[]?.message] | join("; ")' 2>/dev/null || true)"
  why="item-kind query failed (gh rc=${rc}): ${why:-${err:-$out}}"
  printf '%s' "$why" | tr '\r\n' '  ' | redact_secrets | cut -c1-300
  return 1
}

# When the router names the kind (item_kind=discussion, #2697) the probe above
# is skipped, but addDiscussionComment still needs the Discussion's node id,
# which the router does not send. This reads only that.
PR_DISCUSSION_ID_QUERY='query($owner:String!,$name:String!,$number:Int!){ repository(owner:$owner,name:$name){ discussion(number:$number){ id } } }'

# pr_resolve_discussion_id <source_repo> <discussion_number>
#   rc 0, stdout the Discussion's node id.
#   rc 1, stdout a one-line, redacted reason (bad input, no such Discussion,
#        API error, unparseable reply). The caller fails closed.
pr_resolve_discussion_id() {
  local source_repo="$1" item_number="$2"
  if [[ ! "$item_number" =~ ^[1-9][0-9]{0,9}$ ]]; then
    printf "item number '%s' is not a positive integer" "$item_number" | redact_secrets | cut -c1-300
    return 1
  fi
  if [[ ! "$source_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
    printf "source repo '%s' is not owner/name" "$source_repo" | redact_secrets | cut -c1-300
    return 1
  fi
  local out err errfile rc=0 id
  errfile="$(mktemp)" || {
    printf 'could not create a temporary file to read the discussion id'
    return 1
  }
  out="$(gh api graphql -f owner="${source_repo%%/*}" -f name="${source_repo#*/}" \
    -F number="$item_number" -f query="$PR_DISCUSSION_ID_QUERY" 2>"$errfile")" || rc=$?
  err="$(cat "$errfile")"
  rm -f "$errfile"
  id="$(printf '%s' "$out" | jq -r '.data.repository.discussion.id // empty | strings' 2>/dev/null || true)"
  if [ "$rc" -eq 0 ] && pr_valid_node_id "$id"; then
    printf '%s' "$id"
    return 0
  fi
  local why
  why="$(printf '%s' "$out" | jq -r '[.errors[]?.message] | join("; ")' 2>/dev/null || true)"
  why="discussion-id query failed (gh rc=${rc}): ${why:-${err:-$out}}"
  printf '%s' "$why" | tr '\r\n' '  ' | redact_secrets | cut -c1-300
  return 1
}

# ----------------------------------------------------------------------------
# Posting-identity read (#2196)
# ----------------------------------------------------------------------------
# On a failed `gh api user` call gh prints the API error BODY on stdout, so an
# inline `$(gh api user -q .login || true)` held '{' — and the post step reported
# the token as authenticating as '{' and discarded a paid-for advisory over a
# transient error. Reading the login is therefore tri-state, and both the
# authorization preflight and the post step use this one reader.

# pr_valid_login <value> — 0 if value is a syntactically valid GitHub login (one
# line; alphanumerics and hyphens, not leading with a hyphen; at most 39 chars;
# an optional [bot] suffix). A JSON error body, an HTML page, or multi-line
# output is never a login.
pr_valid_login() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}(\[bot\])?$ ]]
}

# pr_read_posting_login — read the login GH_TOKEN authenticates as.
#   rc 0: stdout is a valid login.
#   rc 1: UNREADABLE — the call failed or its output is not a login; stdout is a
#         one-line, redacted reason (it says why, it is never treated as a login).
#   rc 2: nothing configured — GH_TOKEN is empty; gh is not called.
pr_read_posting_login() {
  if [[ -z "${GH_TOKEN:-}" ]]; then
    return 2
  fi
  local out err errfile rc=0
  errfile="$(mktemp)" || {
    printf 'could not create a temporary file to read the posting identity'
    return 1
  }
  out="$(gh api user -q .login 2>"$errfile")" || rc=$?
  err="$(cat "$errfile")"
  rm -f "$errfile"
  if [ "$rc" -eq 0 ] && pr_valid_login "$out"; then
    printf '%s' "$out"
    return 0
  fi
  local why
  if [ "$rc" -ne 0 ]; then
    why="gh api user failed (rc=${rc}): ${err:-$out}"
  else
    why="gh api user returned a value that is not a GitHub login: ${out}"
  fi
  # Redact BEFORE truncating: a cut through a token leaves a prefix too short
  # for redact_secrets to match.
  printf '%s' "$why" | tr '\r\n' '  ' | redact_secrets | cut -c1-300
  return 1
}

# pr_verify_posting_identity <account> <credential> [attempts]
# Fail closed unless GH_TOKEN reads as <account>. A readable login that differs
# fails AT ONCE (a definite answer — the #1650 wrong-identity regression). An
# unreadable read is retried with linear backoff (PR_LOGIN_RETRY_DELAY seconds,
# default 5, times the attempt number) up to <attempts> (default 3) reads, then
# fails with a message that says the identity could not be read and why. No
# token fails at once. Posting under an unverified identity is never an outcome.
pr_verify_posting_identity() {
  local account="$1" credential="$2" attempts="${3:-3}"
  local delay="${PR_LOGIN_RETRY_DELAY:-5}" attempt=1 login rc
  while :; do
    rc=0
    login="$(pr_read_posting_login)" || rc=$?
    case "$rc" in
      0)
        if [[ "$login" = "$account" ]]; then
          return 0
        fi
        printf "::error::posting token authenticates as '%s', not the manifest identity '%s' (credential '%s') — refusing to post under the wrong identity\n" \
          "$login" "$account" "$credential" >&2
        return 1
        ;;
      2)
        printf "::error::no PAT available to post as '%s' (credential '%s') — is that secret set on this repo/org?\n" \
          "$account" "$credential" >&2
        return 1
        ;;
    esac
    if [ "$attempt" -ge "$attempts" ]; then
      printf "::error::could not read the posting identity for '%s' (credential '%s') after %s attempts: %s — refusing to post under an unverified identity\n" \
        "$account" "$credential" "$attempts" "$login" >&2
      return 1
    fi
    printf "::warning::posting identity unreadable (attempt %s/%s): %s — retrying\n" \
      "$attempt" "$attempts" "$login" >&2
    sleep "$(( delay * attempt ))"
    attempt=$(( attempt + 1 ))
  done
}

# pr_run_post <persona> <source_repo> <item_number> <account> <credential>
#     <agent_out_file> <body_file> <summary_file> [item_kind] [reply_to_node_id]
# The post step, in order: extract the advisory from the agent output (nothing
# between the sentinels → nothing to post, rc 0); guarantee the recursion
# marker; write the REDACTED body to <body_file> BEFORE any identity check, so
# the failure-only upload step preserves it on ANY post-step failure (#2196 —
# #1775 only covered a failing `gh api` post); verify the posting identity;
# work out the item's kind — the router's <item_kind> when it is one of
# issue | pull_request | discussion (#2697), else the pr_resolve_item_kind
# probe (#2100); both fail closed — then post via pr_post_advisory_or_preserve,
# threading a discussion reply under <reply_to_node_id> when it is set.
# Caller exports GH_TOKEN.
pr_run_post() {
  local persona="$1" source_repo="$2" item_number="$3" account="$4" credential="$5"
  local agent_out="$6" body_file="$7" summary_file="$8" body
  local item_kind="${9:-}" reply_to="${10:-}"
  body="$(pr_extract_advisory "$(cat "$agent_out")")"
  if [[ -z "${body//[[:space:]]/}" ]]; then
    echo "::warning::agent produced no advisory between the sentinels for ${source_repo}#${item_number} — nothing to post"
    return 0
  fi

  # Mechanically guarantee the recursion marker — the agent could not post
  # unmarked (no write token), and now cannot post unmarked via us either.
  # LOAD-BEARING under ADR-0008: personas now post as the owner account
  # don-petry, which the router's actor axis cannot exclude, so THIS marker
  # is the SOLE mechanical recursion guard for persona output. Enforcing it
  # here in the post step — the only writer — is what keeps it workflow-
  # enforced, not prompt-enforced (the #860 runaway failure mode). The
  # forgot-the-marker path is covered by tests/persona_runner.bats
  # ("pr_ensure_marker PREPENDS the marker when the agent forgot it"); keep
  # that coverage green — do not weaken this call.
  body="$(pr_ensure_marker "$persona" "$body")"
  printf '%s' "$body" | redact_secrets > "$body_file"

  pr_verify_posting_identity "$account" "$credential" || return 1

  # A reply_to id that is not a node id is dropped, not sent: the reply then
  # goes top-level, the outcome the router asks for when it has no id (#2697).
  if [[ -n "$reply_to" ]] && ! pr_valid_node_id "$reply_to"; then
    echo "::warning::ignoring malformed reply_to_node_id — posting the discussion reply top-level"
    reply_to=""
  fi

  # Work out where the number points before posting. The router names the
  # kind (item_kind, combsmith/.github#1657 → #2697); use it and skip the
  # probe. A payload without it — or with a value we do not know — falls back
  # to the #2100 probe: a Discussion's number posted to issues/<n>/comments
  # 404s. Fail closed: a kind that cannot be read, or a number that is nothing,
  # preserves the advisory and fails the run — it is never read as "not a
  # discussion".
  local kind krc=0 discussion_id=""
  case "$item_kind" in
    issue | pull_request) kind="$item_kind" ;;
    discussion)
      kind="$(pr_resolve_discussion_id "$source_repo" "$item_number")" || krc=$?
      if [ "$krc" -ne 0 ]; then
        pr_preserve_failed_post "$persona" "$source_repo" "$item_number" \
          "could not read the node id of discussion ${source_repo}#${item_number} (${kind}) — refusing to guess a post target" \
          "$(printf '%s' "$body" | redact_secrets)" "$body_file" "$summary_file"
        return 1
      fi
      kind="discussion ${kind}"
      ;;
    *)
      if [[ -n "$item_kind" ]]; then
        echo "::warning::unrecognised item_kind — falling back to the item-kind probe"
      fi
      kind="$(pr_resolve_item_kind "$source_repo" "$item_number")" || krc=$?
      ;;
  esac
  if [ "$krc" -ne 0 ]; then
    pr_preserve_failed_post "$persona" "$source_repo" "$item_number" \
      "could not tell whether ${source_repo}#${item_number} is an issue, pull request or discussion (${kind}) — refusing to guess a post target" \
      "$(printf '%s' "$body" | redact_secrets)" "$body_file" "$summary_file"
    return 1
  fi
  case "$kind" in
    issue | pull_request) ;;
    "discussion "*) discussion_id="${kind#discussion }" ;;
    *)
      pr_preserve_failed_post "$persona" "$source_repo" "$item_number" \
        "no issue, pull request or discussion #${item_number} exists in ${source_repo} — nothing to post to" \
        "$(printf '%s' "$body" | redact_secrets)" "$body_file" "$summary_file"
      return 1
      ;;
  esac

  # Post via the orchestrator so a failing post cannot take the advisory with
  # it: on failure it re-preserves the redacted, marker-complete body to
  # <body_file> and mirrors a truncated copy to the job summary, then returns
  # non-zero so the run STILL fails (#1775). Issue-comments endpoint serves PRs;
  # a discussion gets an addDiscussionComment reply, threaded under reply_to
  # when the router sent one (#2697), top-level otherwise. reply_to means
  # nothing on an issue or PR, so it is passed only with a discussion.
  [[ -n "$discussion_id" ]] || reply_to=""
  pr_post_advisory_or_preserve \
    "$persona" "$source_repo" "$item_number" \
    "$account" "$credential" \
    "$body" "$body_file" "$summary_file" "$discussion_id" "$reply_to"
}
