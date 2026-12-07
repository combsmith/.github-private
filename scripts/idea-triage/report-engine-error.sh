#!/usr/bin/env bash
# report-engine-error.sh — name the engine's own error after a failed triage run.
#
# claude-code-action runs with show_full_output off, so when the engine returns
# `is_error: true` the log says only "Claude result reported subtype success
# with is_error:true" and the real cause (a 429 usage limit, a 404 model, a 401
# credential) is lost (#2733). The action still writes every message it saw to
# its execution file. This reads the last `result` message from that file and,
# when it is an error, prints one ::error:: with the engine's `result` text (or
# its `errors[]`), `api_error_status`, turns and duration.
#
# It reports and never fails the job by itself: the engine step has already
# failed it. Exit status is 0 on every path.
#
# Usage: report-engine-error.sh [execution-file]
# Env:
#   EXECUTION_FILE  path to claude-execution-output.json (used when no argument
#                   is given; the workflow passes the action's execution_file
#                   output, falling back to $RUNNER_TEMP/claude-execution-output.json)
#   MAX_TEXT        cap on the engine text, in characters (default 500)
set -uo pipefail

file="${1:-${EXECUTION_FILE:-}}"
max="${MAX_TEXT:-500}"
[[ "$max" =~ ^[0-9]+$ ]] || max=500
title="idea-triage engine error"

if [[ -z "$file" || ! -f "$file" || ! -s "$file" ]]; then
  printf '::error title=%s::the engine step failed and left no execution file (%s), so its own error text is unavailable.\n' "$title" "${file:-unset}"
  exit 0
fi

# One jq pass: pick the last result message, build the message, then apply the
# workflow-command escapes (% first, then CR and LF) so a multi-line engine
# text stays inside a single ::error:: command. Emits nothing for a non-error
# result, and NO_RESULT when the file holds no result message at all.
msg="$(jq -r --argjson max "$max" '
  def esc: gsub("%"; "%25") | gsub("\r"; "%0D") | gsub("\n"; "%0A");
  ([ .[]? | select(type == "object" and .type == "result") ] | last) as $r
  | if $r == null then "NO_RESULT"
    elif ($r.is_error != true) then empty
    else
      ( ($r.result // "") | tostring ) as $res
      | ( if ($res | length) > 0 then $res
          elif (($r.errors | type) == "array") and ($r.errors | length) > 0 then ($r.errors | map(tostring) | join("; "))
          elif (($r.errors | type) == "string") and ($r.errors | length) > 0 then $r.errors
          elif (($r.errors | type) == "object") and ($r.errors | length) > 0 then ($r.errors | tostring)
          else "(the engine gave no error text)" end ) as $text
      | ( if ($text | length) > $max then ($text[0:$max] + "…") else $text end ) as $text
      | ( [ ( if $r.api_error_status != null then "api_error_status=\($r.api_error_status)" else empty end ),
            "subtype=\($r.subtype // "?")",
            "num_turns=\($r.num_turns // "?")",
            "duration_ms=\($r.duration_ms // "?")" ] | join(", ") ) as $meta
      | ( if $r.api_error_status == 429 and ($text | test("(usage|weekly|monthly|plan|session|rate) limit"; "i"))
          then " The engine reports a usage or rate limit; check account usage at https://claude.com/settings/account."
          else "" end ) as $hint
      | ("Claude engine returned is_error: \($text) (\($meta)).\($hint)" | esc)
    end
' "$file" 2>/dev/null)"
rc=$?

if [[ $rc -ne 0 ]]; then
  printf '::error title=%s::the engine step failed and its execution file (%s) is not valid JSON, so its own error text is unavailable.\n' "$title" "$file"
elif [[ "$msg" == "NO_RESULT" ]]; then
  printf '::error title=%s::the engine step failed and its execution file (%s) holds no result message; the engine stopped before it answered.\n' "$title" "$file"
elif [[ -n "$msg" ]]; then
  printf '::error title=%s::%s\n' "$title" "$msg"
fi
exit 0
