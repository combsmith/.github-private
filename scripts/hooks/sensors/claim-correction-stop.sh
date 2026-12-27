#!/usr/bin/env bash
# claim-correction-stop.sh — the claim-correction Stop hook for dev-lead
# fix-reviews sessions (#2819, epic #2812, ADR-0021 option B).
#
# WHAT IT DOES
#   A fix-reviews session that ends by claiming a fix while its branch has no
#   change gets sent back ONCE, in the same session, to make the change. That is a
#   cheap in-context second attempt instead of a cold re-dispatch after the engine
#   gate reports not-applied.
#
#   It blocks the stop ({"decision":"block","reason":…} on stdout) only when all hold:
#     - stop_hook_active is not true (this is not already a continuation), and
#       this session has not been blocked before (heartbeat), so it blocks at most
#       once per session. The cost cap is one extra continuation per session;
#       Claude Code's own cap (CLAUDE_CODE_STOP_HOOK_BLOCK_CAP, 8) is never reached.
#     - the last assistant message claims a fix (ccs_is_claim: a short, explicit
#       phrase list matched as fixed strings, so no backtracking regex);
#     - the working tree plus commits since the pre-pass head show no
#       non-whitespace change (ccs_diff_state). That is the same
#       `git diff -w --numstat` test finalize_review_application uses (#2263), on
#       the working tree instead of HEAD, plus untracked files with content.
#   Anything uncertain (no base SHA, a failed diff, unreadable input) allows the
#   stop. Every other case allows it too.
#
# WHAT IT IS NOT
#   A helper, never the verdict (software-factory decision 0041). The hook pushes
#   the model toward producing a diff, so a trivial or off-target edit could
#   satisfy it. finalize_review_application in dev-lead-fix-reviews.sh and
#   scripts/lib/review-change-evidence.sh stay the only judge of status=applied;
#   this script never reads or changes that logic.
#
# HEARTBEAT
#   `onFailure` does nothing on Stop, so a broken hook would be silent. Every
#   invocation appends one JSON line to $CLAIM_CORRECTION_HEARTBEAT (an EXIT trap
#   covers the error paths). The harness warns when Claude ran but no line
#   arrived, and counts blocks per run from it (scripts/lib/claim-correction.sh).
#
# ENVIRONMENT (set by dev-lead-fix-reviews.sh build_and_run, fix-reviews only)
#   CLAIM_CORRECTION_HEARTBEAT  file to append the heartbeat line to
#   CLAIM_CORRECTION_BASE_SHA   the pre-pass head (RESOLUTION_BASE_SHA)
#   The hooks file (config/claude-hooks.json) only runs this script when
#   CLAIM_CORRECTION_HOOK_SCRIPT is set, so other Claude hops are untouched.
#
# INPUT (stdin, Claude Code's Stop hook input)
#   session_id, stop_hook_active, cwd, last_assistant_message, transcript_path.
#   When last_assistant_message is absent the last assistant text in the
#   transcript is used.
#
# Testing: tests/dev-lead/unit/test_claim_correction_stop.bats (ADR-0004: the
# ccs_* helpers are sourced and tested directly; main runs only when executed).

set -euo pipefail

# The phrases that make a message a fix claim. Lower case; matched as fixed
# strings against the lower-cased message with curly apostrophes made straight.
# Keep this list short and explicit, and test every entry in bats.
CCS_CLAIM_PHRASES=(
  "fixed in"
  "i've fixed"
  "i have fixed"
  "has been fixed"
  "have been fixed"
  "applied the fix"
  "fix applied"
  "i've applied"
  "i have applied"
  "i've addressed"
  "i have addressed"
  "addressed the review"
  "review comments addressed"
  "committed the fix"
  "dev-lead:addressed"
)

# ccs_is_claim <text> — 0 when the text contains a claim phrase.
# A negated phrase ("not fixed in", "haven't applied", "has not been fixed") is not
# a claim: it is removed before matching. The summary format the fix-reviews prompt
# requires ("Addressed N threads/findings", N > 0) is a claim too; N = 0 is not.
ccs_is_claim() {
  local text="${1:-}" p
  local -a args=()
  [[ -n "$text" ]] || return 1
  text="${text//’/\'}"
  text="${text,,}"
  # Negations ("not fixed", "haven't applied", "no fix applied") and historical
  # references ("was fixed in #123", "already fixed in") are not claims.
  text="$(printf '%s' "$text" | sed -E \
    -e "s/(no|not|never|cannot|n't) +(yet +)?(been +|be +)?(fixed|applied|addressed|committed)/ /g" \
    -e "s/no +fix +(was +|been +)?(applied|made)/ /g" \
    -e "s/(was|were|already|previously|originally) +(fixed|applied|addressed|committed) +in/ /g")"
  for p in "${CCS_CLAIM_PHRASES[@]}"; do args+=(-e "$p"); done
  # A summary entry is deferred only in the form the fix-reviews prompt requires
  # (prompts/dev-lead/fix-reviews.md, Output Format):
  #   - Thread <id>: deferred — <reason> [replied + deferred ref=#<n>]
  #   - Thread <id>: skipped|outdated — ...      - Finding <n>: not valid|invalid — ...
  # with optional bold ("- **Thread 1:** deferred") and an optional "(nit)" after the
  # id. The disposition must be a status, not the start of prose: it ends the line
  # or is followed by a separator ("—", "-", ":", "(", ",", ...) or a linking word
  # ("to", "by", "as", "per", "until", "pending", "for", "because"), so
  # "- Thread X: invalid JSON is now rejected" is a fix. "not valid" and "invalid"
  # are Finding dispositions only.
  # Every other non-blank line that is not a summary header ("Addressed N ...",
  # "Review comments addressed", "pr-review fix request:", "Test verification:",
  # "Files changed:") counts as a fix entry, bulleted or not, a wrapped reason line
  # included. This fails closed on purpose: a misread deferral blocks the stop once,
  # while a misread fix would let an unbacked claim through unchecked (#2943,
  # PR #2950).
  local lead='^[[:space:]]*([-*]|[0-9]+[.)])[[:space:]]+\**'
  local label='[[:space:]]+[^[:space:]:*()]+([[:space:]]*\([^)]*\))?[[:space:]]*\**[[:space:]]*:[[:space:]]*\**[[:space:]]*'
  local follow='\**([[:space:]]*([—:(,;[]|[.-]([[:space:]]|$)|$)|[[:space:]]+(to|by|as|per|until|pending|for|because)([[:space:]]|$))'
  local deferred_re="${lead}(thread${label}(deferred|skipped|outdated)|finding${label}(deferred|skipped|not valid|invalid))${follow}"
  # A header is the whole line ("Addressed 2 threads:", "Review comments addressed:"),
  # so fix text after it on the same line still counts as an entry. The meta lines
  # ("pr-review fix request:", "Test verification:", "Files changed:") and HTML
  # comments are headers whatever follows.
  local header_re='^[[:space:]]*((addressed +[0-9]+ +(review +)?(threads?|findings?)|review comments addressed|dev-lead:addressed)[[:space:]]*:?[[:space:]]*$|pr-review fix request:|test verification:|files changed:|<!--)'
  # A first-person fix claim ("I have fixed", "fixed in", ...) is a claim whatever
  # the list below it says. Only the summary forms ("Review comments addressed",
  # "dev-lead:addressed", "Addressed N threads") go on to the deferral count.
  # A here-string, not a pipe: grep -q exits on the first match, and under
  # pipefail the writer's SIGPIPE would turn that match into a failure.
  local -a direct=()
  for p in "${CCS_CLAIM_PHRASES[@]}"; do
    case "$p" in "review comments addressed"|"dev-lead:addressed") ;; *) direct+=(-e "$p") ;; esac
  done
  # Checked over the whole text, deferred entries included: a fix phrase on a
  # deferred line ("- Thread X: deferred; I have fixed it in run.sh") is a claim.
  # A deferral reason that cites an upstream fix in those words then blocks once,
  # which is the fail-closed direction.
  if grep -qF "${direct[@]}" <<< "$text"; then return 0; fi
  if ! grep -qF "${args[@]}" <<< "$text"; then
    grep -qE '(^|[^0-9a-z])addressed +[1-9][0-9]* +(review +)?(thread|finding)' <<< "$text" || return 1
  fi
  # A summary whose entries are all deferred makes no fix claim: deferral needs no
  # fix and is valid on no-commit passes.
  local entries deferred
  entries="$(grep -vE '^[[:space:]]*$' <<< "$text" | grep -cvE "$header_re" || true)"
  deferred="$(grep -cE "$deferred_re" <<< "$text" || true)"
  if [[ "$entries" -gt 0 && "$entries" -eq "$deferred" ]]; then return 1; fi
  return 0
}

# ccs_diff_state <base_sha> — run in the session's working tree. Echoes:
#   empty    no non-whitespace change since <base_sha>, committed or not
#   changed  some non-whitespace change
#   unknown  no base, an unknown base, or git failed (the hook then allows)
ccs_diff_state() {
  local base="${1:-}" numstat rc=0 f
  if [[ -z "$base" ]] || ! git rev-parse --verify --quiet "${base}^{commit}" >/dev/null 2>&1; then
    echo unknown
    return 0
  fi
  # Same test as finalize_review_application (#2263): --numstat, not --name-only,
  # because --name-only lists a file even when -w leaves nothing to show.
  numstat="$(git diff -w --numstat "$base" -- 2>/dev/null)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    echo unknown
    return 0
  fi
  if [[ -n "$numstat" ]]; then
    echo changed
    return 0
  fi
  # git diff does not see untracked files. One with any non-whitespace byte is a
  # change; a whitespace-only one is not, as above.
  # The pathspec ':/' keeps the scan repository-wide when cwd is a subdirectory
  # (paths print relative to cwd, so -f below still resolves them).
  # Run the scan to a temp file, not a process substitution, so a git failure is seen
  # and fails open (unknown) instead of reading as "no untracked files".
  local untracked_list
  untracked_list="$(mktemp 2>/dev/null)" || { echo unknown; return 0; }
  if ! git ls-files -z --others --exclude-standard -- ':/' >"$untracked_list" 2>/dev/null; then
    rm -f "$untracked_list"
    echo unknown
    return 0
  fi
  local found=empty
  local grc hb="${CLAIM_CORRECTION_HEARTBEAT:-}" inv="${ENGINE_INVOCATION_LOG_FILE:-}" sidecar_inv=""
  # The harness writes invocations.tsv next to the heartbeat when
  # ENGINE_INVOCATION_LOG_FILE is unset (dev-lead-fix-reviews.sh build_and_run).
  [[ -z "$inv" && -n "$hb" ]] && sidecar_inv="$(dirname -- "$hb")/invocations.tsv"
  # shellcheck disable=SC2094
  while IFS= read -r -d '' f; do
    # The scan file itself can sit in the worktree (TMPDIR inside it): not evidence.
    # The heartbeat file, if in the worktree, is also not evidence; nor is the
    # harness's engine invocation log (#2943). Its .gemini-called marker is skipped
    # only when ENGINE_INVOCATION_LOG_FILE names the log; the unset (sidecar) case
    # is tracked in #2820.
    if [[ "$f" -ef "$untracked_list" ]]; then continue; fi
    if [[ -n "$hb" ]] && [[ ! -L "$f" ]] && [[ "$f" -ef "$hb" ]]; then continue; fi
    if [[ -n "$sidecar_inv" ]] && [[ ! -L "$f" ]] && [[ "$f" -ef "$sidecar_inv" ]]; then continue; fi
    if [[ -n "$inv" ]] && [[ ! -L "$f" ]] && { [[ "$f" -ef "$inv" ]] || [[ "$f" -ef "${inv}.gemini-called" ]]; }; then continue; fi
    # A symlink first: -f follows it, so a link to a whitespace-only file would read
    # as empty. Git records the link text, so judge that (#2943).
    if [[ -L "$f" ]]; then
      # Capture first: in a pipeline an empty readlink makes grep exit 1 and masks
      # a readlink failure (pipefail reports grep's status).
      local target
      if ! target="$(readlink -- "$f" 2>/dev/null)"; then
        found=unknown
        break
      fi
      if [[ "$target" == *[![:space:]]* ]]; then
        found=changed
        break
      fi
    elif [[ -f "$f" ]]; then
      grc=0
      grep -q '[^[:space:]]' -- "$f" 2>/dev/null || grc=$?
      if [[ "$grc" -eq 0 ]]; then
        found=changed
        break
      elif [[ "$grc" -gt 1 ]]; then
        # a read error is not "no content": fail open
        found=unknown
        break
      fi
    fi
  done <"$untracked_list"
  rm -f "$untracked_list"
  echo "$found"
}

# ccs_cited_files <text> <dir> — the file paths the message names (whether or not
# they exist: a claimed new file that was never created is the point), one per
# line, first-seen order, at most 10. A path is a name with an extension, or a
# slash-separated path without one (scripts/Makefile). An ellipsis ("...", "…")
# is not part of a path. ERE without backreferences (grep's DFA), so no
# backtracking.
ccs_cited_files() {
  local text="${1:-}" tok n=0  # $2 (a dir) is accepted and ignored
  local -A seen=()
  while IFS= read -r tok; do
    [[ -n "$tok" ]] || continue
    [[ "$tok" == *..* ]] && continue
    # a version string (v1.2.3, 2.0.1) is not a file
    [[ "$tok" =~ ^[vV]?[0-9]+(\.[0-9]+)+$ ]] && continue
    [[ -n "${seen[$tok]:-}" ]] && continue
    seen[$tok]=1
    printf '%s\n' "$tok"
    n=$((n + 1))
    if [[ "$n" -ge 10 ]]; then break; fi
  done < <(printf '%s\n' "$text" | sed -E -e 's/…/ /g' -e 's/\.{3,}/ /g' \
    | grep -oE '\.?[A-Za-z0-9_][A-Za-z0-9_./-]*(\.[A-Za-z0-9]+|/[A-Za-z0-9_./-]*[A-Za-z0-9_])' || true)
}

# ccs_decide <stop_hook_active> <already_blocked> <claim> <diff_state> — pure.
ccs_decide() {
  if [[ "$1" != "true" ]] && [[ "$2" != "true" ]] && [[ "$3" = "true" ]] && [[ "$4" = "empty" ]]; then
    echo block
  else
    echo allow
  fi
}

# ccs_last_message <input_json> — last_assistant_message, else the last assistant
# text in the transcript.
ccs_last_message() {
  local input="$1" msg transcript
  msg="$(printf '%s' "$input" | jq -r '.last_assistant_message // empty' 2>/dev/null)" || msg=""
  if [[ -z "$msg" ]]; then
    transcript="$(printf '%s' "$input" | jq -r '.transcript_path // empty' 2>/dev/null)" || transcript=""
    if [[ -n "$transcript" ]] && [[ -r "$transcript" ]]; then
      msg="$(jq -rs '
        [ .[] | select(type == "object" and .type == "assistant")
          | (.message.content // "")
          | if type == "string" then . else ([ .[]? | select(.type == "text") | .text ] | join("\n")) end
          | select(length > 0) ]
        | last // ""' "$transcript" 2>/dev/null)" || msg=""
    fi
  fi
  printf '%s' "$msg"
}

# ccs_already_blocked <heartbeat> <session_id> — echoes whether the heartbeat
# records a block for this session:
#   true       a block is recorded
#   false      no block (or no heartbeat yet)
#   uncertain  the heartbeat cannot be read, or a line in it does not parse (that
#              line could be this session's block record). main treats this as
#              blocked: when uncertain, allow, so the hook never blocks twice (#2943).
ccs_already_blocked() {
  local hb="${1:-}" sid="${2:-}" result
  if [[ -z "$hb" ]] || [[ ! -e "$hb" ]] || { [[ -f "$hb" ]] && [[ ! -s "$hb" ]]; }; then
    echo false
    return 0
  fi
  # Each line is parsed on its own (-R + fromjson), so one bad line is seen as
  # such instead of failing the whole read.
  result="$(jq -Rrn --arg s "$sid" '
    [inputs | select(test("[^[:space:]]")) | (try (fromjson | if type == "object" then . else error("non-object") end) catch {"__ccs_unparsable": true})] as $r
    | if any($r[]; type == "object" and .session_id == $s and .decision == "block") then "true"
      elif any($r[]; type == "object" and .__ccs_unparsable == true) then "uncertain"
      else "false" end' "$hb" 2>/dev/null)" || result=""
  case "$result" in
    true|false) echo "$result" ;;
    *) echo uncertain ;;
  esac
}

# State the EXIT trap writes to the heartbeat.
_ccs_sid="" _ccs_active="false" _ccs_claim="false" _ccs_diff="unknown" _ccs_decision="error" _ccs_beat_done=0

_ccs_heartbeat() {
  local hb="${CLAIM_CORRECTION_HEARTBEAT:-}"
  [[ "$_ccs_beat_done" -eq 0 ]] || return 0
  _ccs_beat_done=1
  [[ -n "$hb" ]] || return 0
  jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg s "$_ccs_sid" \
    --argjson a "$([[ "$_ccs_active" = "true" ]] && echo true || echo false)" \
    --argjson c "$([[ "$_ccs_claim" = "true" ]] && echo true || echo false)" \
    --arg d "$_ccs_diff" --arg dec "$_ccs_decision" \
    '{ts:$ts, hook:"claim-correction-stop", session_id:$s, stop_hook_active:$a, claim:$c, diff:$d, decision:$dec}' \
    >> "$hb" 2>/dev/null \
    || printf '{"hook":"claim-correction-stop","session_id":"%s","decision":"%s"}\n' "$_ccs_sid" "$_ccs_decision" >> "$hb" 2>/dev/null \
    || true
}

# _ccs_heartbeat_strict — like _ccs_heartbeat, but reports a failed write. Used on
# the block path so the block is recorded before it is emitted.
_ccs_heartbeat_strict() {
  local hb="${CLAIM_CORRECTION_HEARTBEAT:-}"
  [[ -n "$hb" ]] || return 1
  jq -nc --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg s "$_ccs_sid" \
    --argjson a false --argjson c true \
    --arg d "$_ccs_diff" --arg dec "block" \
    '{ts:$ts, hook:"claim-correction-stop", session_id:$s, stop_hook_active:$a, claim:$c, diff:$d, decision:$dec}' \
    >> "$hb" 2>/dev/null || return 1
  _ccs_beat_done=1
}

# main — every path that ends on purpose sets _ccs_decision; an unexpected
# failure (set -e) leaves it at "error", which the heartbeat records and Claude
# Code treats as a non-blocking hook error, so the stop goes through.
main() {
  trap _ccs_heartbeat EXIT
  local input cwd msg reason files decision blocked_before="false" base="${CLAIM_CORRECTION_BASE_SHA:-}"
  input="$(cat)" || input=""
  _ccs_sid="$(printf '%s' "$input" | jq -r '.session_id // ""' 2>/dev/null)" || _ccs_sid=""
  _ccs_active="$(printf '%s' "$input" | jq -r '.stop_hook_active == true' 2>/dev/null)" || _ccs_active="false"

  msg="$(ccs_last_message "$input")"
  if ccs_is_claim "$msg"; then
    _ccs_claim="true"
  fi
  if [[ "$_ccs_active" = "true" ]] || [[ -z "$base" ]]; then
    _ccs_decision="allow"
    return 0
  fi
  cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)" || cwd=""
  if [[ -n "$cwd" ]] && ! cd -- "$cwd" 2>/dev/null; then
    _ccs_decision="allow"
    return 0
  fi

  if [[ "$_ccs_claim" = "true" ]]; then
    _ccs_diff="$(ccs_diff_state "$base")"
  fi
  # "uncertain" counts as blocked before: when uncertain, allow (#2943).
  if [[ "$(ccs_already_blocked "${CLAIM_CORRECTION_HEARTBEAT:-}" "$_ccs_sid")" != "false" ]]; then
    blocked_before="true"
  fi
  decision="$(ccs_decide "$_ccs_active" "$blocked_before" "$_ccs_claim" "$_ccs_diff")"
  if [[ "$decision" != "block" ]]; then
    _ccs_decision="allow"
    return 0
  fi

  files="$(ccs_cited_files "$msg" "$PWD" | paste -sd, - | sed 's/,/, /g')" || files=""
  reason="Your last message claims a fix"
  if [[ -n "$files" ]]; then
    reason+=" (it names: ${files})"
  fi
  reason+=", but the working tree and the commits since ${base:0:12} show no non-whitespace change. Make the change you described, commit it, and only then claim it. If no change is needed, say so plainly and do not claim a fix. This check runs once per session; the harness still verifies the pushed diff."
  # Persist the block record first: without it the once-per-session limit cannot
  # hold, so if the write fails the stop is allowed.
  _ccs_decision="block"
  if ! _ccs_heartbeat_strict; then
    _ccs_decision="allow"
    return 0
  fi
  jq -nc --arg r "$reason" '{decision:"block", reason:$r}'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
