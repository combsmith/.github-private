#!/usr/bin/env bash
# ci-withheld.sh — a verdict withheld only because CI had not finished (#2945).
#
# Such a verdict asks for no change, so no commit follows it. Recorded as an ordinary
# fix-request it was final at the commit, and the PR was never reviewed again. It is
# recorded as its own decision instead:
#
#   <!-- pr-review-agent v1 sha=<SHA> --> <!-- decision=ci-withheld risk=<RISK> red=<base64> -->
#
# `red` is a base64 JSON array: the checks that were already failing when that review
# passed the CI gate. The commit is reviewed again once every external check has
# finished and none fails that is not in `red`. A new failure keeps the approval
# withheld, even for a check the ruleset does not require.
#
# Source lib/ci-status.sh first. Used by post-pr-review.sh (writer), review-one-pr.sh
# and sweep-stuck-reviews.sh (readers).

# ci_withheld_marker <risk> <red_json> — the companion marker comment. A malformed
# <red_json> records no known failure, so any failing check holds the re-review.
ci_withheld_marker() {
  local red
  red=$(jq -r 'if type == "array" then (map(strings) | tojson | @base64) else error("not an array") end' \
    <<< "${2:-}" 2>/dev/null) || red=""
  [[ -n "$red" ]] || red="W10="
  printf '<!-- decision=ci-withheld risk=%s red=%s -->' "$1" "$red"
}

# ci_withheld_red <marker_body> <sha> — print the `red` array when <marker_body>
# STARTS with a ci-withheld marker for <sha>; non-zero otherwise. Anchored to the
# start so a fix-request that quotes the marker, or a superseded one, never matches.
ci_withheld_red() {
  local re="^<!-- pr-review-agent v1 sha=${2} --> <!-- decision=ci-withheld risk=[A-Z]+ red=([A-Za-z0-9+/=]+) -->"
  [[ -n "${2:-}" && "${1:-}" =~ $re ]] || return 1
  jq -Rce '@base64d | fromjson | if type == "array" then . else error("not an array") end' \
    <<< "${BASH_REMATCH[1]}" 2>/dev/null
}

# ci_withheld_latest_marker <snapshot_json> <bot_login> — body of the newest review
# or comment by <bot_login> that carries a v1 marker; empty when there is none. The
# author filter matters: anyone can paste a marker.
ci_withheld_latest_marker() {
  jq -r --arg bot "$2" '
    ((.reviews  // [] | map({when: .submittedAt, body, login: .author?.login})) +
     (.comments // [] | map({when: .createdAt,   body, login: .author?.login})))
    | map(select(.login == $bot and ((.body // "") | test("<!-- pr-review-agent v1 sha=[a-f0-9]+"))))
    | sort_by(.when) | last | .body // ""
  ' <<< "$1" 2>/dev/null || true
}

# ci_withheld_latest_when <snapshot_json> <bot_login> — timestamp of the newest v1
# marker by <bot_login> (same selection as ci_withheld_latest_marker); empty if none.
ci_withheld_latest_when() {
  jq -r --arg bot "$2" '
    ((.reviews  // [] | map({when: .submittedAt, body, login: .author?.login})) +
     (.comments // [] | map({when: .createdAt,   body, login: .author?.login})))
    | map(select(.login == $bot and ((.body // "") | test("<!-- pr-review-agent v1 sha=[a-f0-9]+"))))
    | sort_by(.when) | last | .when // ""
  ' <<< "$1" 2>/dev/null || true
}

# ci_withheld_state <rollup_json> <red_json> — one of:
#   ready           every external check finished (or has been pending longer than
#                   CI_PENDING_MAX_AGE_SEC, the bound the CI gate uses), with no
#                   failure outside <red_json>
#   pending         at least one is still running within that bound
#   failed: <names> a check failed that was not failing at the withheld review
#   unreadable      the rollup could not be read (never treated as ready)
# <red_json> holds names keyed as `ci_external_checks ... keyed` writes them; an
# entry from an older marker (plain name) still matches its check. A CANCELLED check
# counts as finished and non-failing, as in compute_ci_status.
ci_withheld_state() {
  local running failing new max_age="${CI_PENDING_MAX_AGE_SEC:-1800}"
  case "$max_age" in ''|*[!0-9]*) max_age=1800 ;; esac
  running=$(ci_external_checks "${1:-}" pending) \
    && failing=$(ci_external_checks "${1:-}" failing keyed) \
    && new=$(jq -rn --argjson f "$failing" --argjson r "${2:-[]}" '
         [ $f[] | select(. as $k | ($r | index($k)) == null
                         and ($r | index($k | sub(" \\[[^]]*\\]$"; ""))) == null) ] | join(", ")' 2>/dev/null) \
    || { echo "unreadable"; return 0; }
  if [[ "$running" != "[]" && "$(ci_pending_age_exceeded "${1:-}" "$max_age")" != "true" ]]; then
    echo "pending"
  elif [[ -n "$new" ]]; then
    echo "failed: ${new// \[\]/}"
  else
    echo "ready"
  fi
}

# ci_withheld_claim_valid <verdict_file> <rollup_json> [gate_at_iso] [pending_at_gate_json]
#   0 when the verdict says it was withheld only for unfinished CI
#   (`ci_pending_only: true`) AND the checks bear that out. The flag is model text
#   written after reading an untrusted diff, so it is never enough alone:
#     - the decision is a LOW/MEDIUM escalate that tier 4 did not turn into an
#       approve/request_changes, or a human escalation (a guard such as audit-high);
#     - `findings` is an array of objects, all `info` severity, with at least one of
#       category `ci-pending`; a missing or malformed array, any other severity, or a
#       missing one, means the review asks for a change;
#     - an external check is running now, or finished after <gate_at_iso>. A commit
#       status (StatusContext) has no completedAt, so a check that was running at the
#       gate (<pending_at_gate_json>, a JSON array of names) and no longer is counts too.
#   Otherwise the verdict stays an ordinary, final fix-request.
ci_withheld_claim_valid() {
  local verdict="$1" rollup="${2:-}" gate_at="${3:-}" pending_at_gate="${4:-[]}" running agent_roles
  jq -e '
    .ci_pending_only == true and .decision == "escalate"
    and (.risk == "LOW" or .risk == "MEDIUM")
    and ((.adjudication // {}) as $a
         | (($a.decision // "") == "" or $a.decision == "escalate")
           and (($a.guard // "") == ""))
    and ((.findings | type) == "array")
    and (.findings | all(type == "object" and ((.severity // "") | tostring | ascii_downcase) == "info"))
    and (.findings | any(.category == "ci-pending"))
  ' "$verdict" >/dev/null 2>&1 || return 1
  running=$(ci_external_checks "$rollup" pending) || return 1
  [[ "$running" = "[]" ]] || return 0
  # Nothing is running now: any check recorded as running at the gate has finished.
  jq -e 'type == "array" and length > 0' <<< "$pending_at_gate" >/dev/null 2>&1 && return 0
  [[ -n "$gate_at" ]] || return 1
  agent_roles="$(_ci_status_agent_roles_json)"
  # A StatusContext has no completedAt; a terminal one created after the gate counts.
  jq -e --argjson agent_roles "$agent_roles" --arg gate "$gate_at" "
    $_CI_STATUS_JQ_IS_OWN_CHECK
    $_CI_STATUS_JQ_IS_AGENT_CHECK
    any(.[]; ((is_own_check or is_agent_check) | not) and
      (((.completedAt // \"\") > \$gate) or
       ((.state // \"\") as \$st | (\$st == \"SUCCESS\" or \$st == \"FAILURE\" or \$st == \"ERROR\")
        and (((.startedAt // .createdAt // \"\")) > \$gate))))
  " <<< "$rollup" >/dev/null 2>&1
}
