#!/usr/bin/env bash
set -euo pipefail
# scripts/model-gates.sh — run the held-out A/B and the shadow window for every started
# onboarding record, within its spend cap (#2127, epic #2113, stages "Prove" and "Shadow").
#
#   model-gates.sh          take every record as far as it can go now
#   model-gates.sh policy   print `kill_switch=<repository variable>` from the policy file
#
# A step that needs time (an A/B run, a shadow window) is started and read on a later
# run. The state is the comments this script leaves on the onboarding issue; every
# decision is in scripts/lib/model-gates.sh. This script calls no model: it dispatches
# model-ab.yml and sets the variables that turn shadow triage on in pr-review.
#
# Off unless the repository variable MODEL_ONBOARDING_GATES is `true`: once on, it spends
# money on each open record. Label a record model-onboarding:paused to leave it out.
# Switching it off, or setting the kill switch, also ends a shadow window it started: the
# next run does that, and starts nothing.
#
# Every run first ends a shadow that this pipeline started and that no open onboarding
# record accounts for: its issue was closed, or its start was never recorded (#3062). The
# variable TRIAGE_SHADOW_OWNER, written before the shadow is on, says who started it. A
# shadow without a matching one was started by a person and is left alone.
#
# Environment:
#   GH_TOKEN             issues: write and actions: write. The Actions token: only its
#                        comments are read back as state
#   MODEL_GATES_PAT      a PAT that may write repository variables, which the Actions
#                        token cannot. It also reads the artifacts of a shadow window
#   GITHUB_REPOSITORY    owner/repo
#   GATES_SWITCH_VALUE   value of MODEL_ONBOARDING_GATES
#   KILL_SWITCH_VALUE    value of the kill-switch variable; `true` stops everything here
#   SHADOW_MODEL_VALUE   value of TRIAGE_SHADOW_MODEL: is there a shadow to end when off?
#   SHADOW_OWNER_VALUE   value of TRIAGE_SHADOW_OWNER: or one whose spend is not recorded yet?
#   AGENTS_PAUSED        `true`: the fleet is paused, and model-ab.yml would not run.
#                        A shadow that nothing accounts for is still ended
#   DEFAULT_BRANCH       default: main
#   MODEL_ROLLOUT_POLICY, MODEL_GATES_NOW   overrides, for tests
#
# Exit 0, or 1 when any record could not be handled. A failed read is never a verdict.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Also brings token_report.sh: artifact collection, trust stamps and pricing.
# shellcheck source=scripts/triage_shadow_report.sh
source "$ROOT/scripts/triage_shadow_report.sh"
# shellcheck source=scripts/lib/model-gates.sh
source "$ROOT/scripts/lib/model-gates.sh"
# shellcheck source=scripts/lib/model-provider.sh
source "$ROOT/scripts/lib/model-provider.sh"

POLICY="${MODEL_ROLLOUT_POLICY:-$ROOT/config/model-rollout-policy.yml}"
NOW="${MODEL_GATES_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
TODAY="${NOW:0:10}"
AB_WORKFLOW="model-ab.yml"
QUOTA_CAPS="${GEMINI_QUOTA_CAPS:-$ROOT/scripts/lib/gemini-quota-caps.tsv}"
# A dispatched run is listed within seconds; after this it is taken not to exist.
AB_APPEAR_SECONDS=7200
# Artifacts are deleted after 30 days, so evidence cannot be older.
RETENTION_DAYS=30
MAX_STEPS=8

error() { printf '::error::model-gates: %s\n' "$*" >&2; }
die() { error "$*"; exit 1; }

# say <text> — to the log and the step summary.
say() {
  printf '%s\n' "$*"
  [[ -z "${GITHUB_STEP_SUMMARY:-}" ]] || printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"
}

epoch() { date -u -d "$1" +%s; }

# run_url — this workflow run, for the audit trail; empty outside Actions.
run_url() {
  [[ -z "${GITHUB_RUN_ID:-}" ]] || printf '%s/%s/actions/runs/%s' "${GITHUB_SERVER_URL:-https://github.com}" "$REPO" "$GITHUB_RUN_ID"
}

# post_event <event json> <text file> — appends one step to the issue and to $D/events.json.
post_event() {
  local event
  # an A/B result already names the incumbent its run was dispatched with
  event="$(jq -c --arg i "$INCUMBENT" '{incumbent: $i} + .' <<<"$1")" || return 1
  { mg_event_marker "$event"; printf '\n'; cat "$2"; } > "$D/comment.md" || return 1
  gh issue comment "$ISSUE" -R "$REPO" --body-file "$D/comment.md" >/dev/null \
    || { error "could not write the result of a step to #$ISSUE"; return 1; }
  jq -c --argjson e "$event" '. + [$e]' "$D/events.json" > "$D/events.new" && mv "$D/events.new" "$D/events.json"
}

# spend_line [more usd] — the total so far, events plus <more>, against the cap.
spend_line() {
  local total
  total="$(jq -r --argjson more "${1:-0}" '([.[].spend_usd // 0] | add // 0) + $more' "$D/events.json")" || return 1
  if [[ "$CAP" = null ]]; then
    printf 'Spent so far: %s; no cap applies.\n' "$(_fmt_usd "$total")"
  else
    printf 'Spent so far: %s of %s.\n' "$(_fmt_usd "$total")" "$(_fmt_usd "$CAP")"
  fi
}

# ── A/B ──────────────────────────────────────────────────────────────────────

ab_runs() {
  gh api "repos/$REPO/actions/workflows/$AB_WORKFLOW/runs?event=workflow_dispatch&per_page=100" > "$D/runs.json" \
    || { error "could not list the A/B runs"; return 1; }
}

# ab_dispatch <effort> <sets json> — returns 0 done, 1 failed, 2 wait. The comment comes
# first: a run that is not on record could be paid for twice.
ab_dispatch() {
  local effort="$1" sets n request event
  ab_runs || return 1
  # model-ab.yml runs one at a time, and a newer pending run replaces an older one.
  if [[ "$DISPATCHED" = true ]] || jq -e 'any(.workflow_runs[]; .status != "completed")' "$D/runs.json" >/dev/null; then
    say "- \`$MODEL\` (#$ISSUE): waits, another A/B is running"
    return 2
  fi
  sets="$(jq -r 'join(" ")' <<<"$2")" || return 1
  n="$(jq '[.[] | select(.step == "ab-dispatch")] | length + 1' "$D/events.json")" || return 1
  request="onboarding-$ISSUE-$n"
  event="$(jq -nc --arg r "$request" --arg e "$effort" --argjson s "$2" --arg at "$NOW" \
    '{step: "ab-dispatch", request: $r, effort: $e, sets: $s, at: $at}')" || return 1
  printf '**Held-out A/B started.** `%s` against `%s` on `%s`, effort: %s. Request `%s`.\n' \
    "$MODEL" "$INCUMBENT" "$sets" "${effort:-CLI default}" "$request" > "$D/text.md"
  post_event "$event" "$D/text.md" || return 1
  DISPATCHED=true
  local -a for_provider=()
  [[ "$PROVIDER" = claude ]] || for_provider=(-f provider="$PROVIDER")
  # One attempt per dispatch: this pipeline does the retries, within the cap.
  gh workflow run "$AB_WORKFLOW" -R "$REPO" --ref "$BRANCH" -f candidate="$MODEL" -f incumbent="$INCUMBENT" \
    -f candidate_effort="$effort" -f incumbent_effort="$effort" -f sets="$sets" -f runs=1 \
    -f toolless_persona_sets=true -f request_id="$request" ${for_provider[@]+"${for_provider[@]}"} >/dev/null \
    || { error "could not dispatch the A/B of $MODEL (#$ISSUE)"; return 1; }
  say "- \`$MODEL\` (#$ISSUE): started the A/B on $sets"
}

# ab_check <action json> — reads the dispatched run. Returns 0 done, 1 failed, 2 wait.
ab_check() {
  local a="$1" request run id="" conclusion=missing url="" names result spend=0 evidence="" event counts note="" why="" trigger=infra_failure_after_retries
  request="$(jq -r .request <<<"$a")"
  ab_runs || return 1
  run="$(jq -c --arg r " [$request]" '[.workflow_runs[] | select((.display_title // "") | endswith($r))][0] // empty' "$D/runs.json")" || return 1
  if [[ -z "$run" ]]; then
    if (( $(epoch "$NOW") - $(epoch "$(jq -r .at <<<"$a")") < AB_APPEAR_SECONDS )); then
      say "- \`$MODEL\` (#$ISSUE): waits for its A/B to appear"
      return 2
    fi
  elif [[ "$(jq -r .status <<<"$run")" != completed ]]; then
    say "- \`$MODEL\` (#$ISSUE): waits, its A/B is running"
    return 2
  else
    id="$(jq -r .id <<<"$run")"; conclusion="$(jq -r '.conclusion // "unknown"' <<<"$run")"; url="$(jq -r '.html_url // ""' <<<"$run")"
    names="$(gh api "repos/$REPO/actions/runs/$id/artifacts?per_page=100")" \
      && names="$(jq -r '.artifacts[] | select(.expired | not) | .name' <<<"$names")" \
      || { error "could not list the evidence of A/B run $id"; return 1; }
    rm -rf "$D/evidence" "$D/tokens"; mkdir "$D/evidence" "$D/tokens"
    if grep -qxF "model-ab-evidence-$id" <<<"$names"; then
      gh run download "$id" -R "$REPO" -n "model-ab-evidence-$id" -D "$D/evidence" >/dev/null \
        || { error "could not read the evidence of A/B run $id"; return 1; }
      evidence="$D/evidence/model-ab-evidence.json"
    fi
    if grep -qxF "model-ab-tokens-$id" <<<"$names"; then
      gh run download "$id" -R "$REPO" -n "model-ab-tokens-$id" -D "$D/tokens" >/dev/null \
        || { error "could not read the token log of A/B run $id"; return 1; }
      # Every arm and the judge: the A/B runs only for this rollout.
      if ! spend="$(mg_spend "$D/tokens")"; then
        spend=0; why="its token log could not be priced"
        ! cat "$D"/tokens/*.jsonl | jq empty 2>/dev/null || trigger=price_missing_from_source
      fi
    elif [[ -n "$evidence" ]] && ! jq -e 'any(.sets[]?; .candidate_scored or .incumbent_scored) | not' "$evidence" >/dev/null 2>&1; then
      # The two uploads fail independently, and a scored arm did make paid calls. Waiting
      # would not help: the log will not appear later.
      # Evidence that cannot be read counts as scored: nothing shows that it was free.
      why="it left no token log"
    elif [[ -z "$evidence" && ( "$conclusion" == cancelled || "$conclusion" == timed_out ) ]]; then
      # A cancelled or timed-out run may have executed paid arms before it could upload
      # anything. Nothing affirmative shows that the model-calling job never ran.
      why="it was $conclusion and left neither evidence nor a token log"
    else
      note=" This run left no token log, so its spend is not included."
    fi
  fi

  # the incumbent of the dispatch: a retirement can change the one of the record meanwhile
  jq -c --arg c "$MODEL" --argjson r "$ROUTING" \
    '{candidate: $c, incumbent, effort, sets, routing: ($r and (.sets | index("triage") != null))}' <<<"$a" > "$D/want.json" || return 1
  result="$(mg_ab_result "$conclusion" "$D/want.json" "$evidence")" || return 1
  event="$(jq -c --argjson r "$result" --argjson spend "$spend" --arg url "$url" \
    '{step: "ab-result", incumbent, request, effort, sets, result: $r.result, reason: $r.reason, spend_usd: $spend, run_url: (if $url == "" then null else $url end)}' <<<"$a")" || return 1
  if [[ -n "$why" ]]; then
    # The verdict stands, so a pass is not paid for twice, but nothing more is started.
    event="$(jq -c --arg why "$why" --arg t "$trigger" '. + {pause: $t, reason: "\(.reason); \($why), so what it spent is unknown and is not counted"}' <<<"$event")" || return 1
  fi
  # For the text only: a set that is gone must not keep a paid result from being recorded.
  counts="$(jq -r '.sets[]' <<<"$a" | while IFS= read -r s; do
    n="$(grep -c '[^[:space:]]' "$ROOT/evals/$s/holdout/cases.jsonl" 2>/dev/null)" || true
    jq -n --arg s "$s" --argjson n "${n:-null}" '{($s): $n}'
  done | jq -sc add)" || return 1
  mg_ab_text "$event" "$evidence" "$counts" "$(jq .quality_gate.holdout_cases_per_set "$P")" "$(spend_line "$spend")$note" > "$D/text.md" || return 1
  post_event "$event" "$D/text.md" || return 1
  say "- \`$MODEL\` (#$ISSUE): A/B $(jq -r .result <<<"$result"). ${url:-No run was found.}"
}

# ── Shadow ───────────────────────────────────────────────────────────────────

pat_gh() { GH_TOKEN="$MODEL_GATES_PAT" gh "$@"; }

read_variables() {
  pat_gh variable list -R "$REPO" --json name,value > "$D/vars.json" || { error "could not read the repository variables"; return 1; }
}
variable() { jq -r --arg n "$1" '[.[] | select(.name == $n) | .value][0] // ""' "$D/vars.json"; }

# The two writes. This script may touch the shadow variables and no other: the fleet
# pause lives in the same place, and only the budget breaker writes that.
shadow_variable() { [[ "$1" == TRIAGE_SHADOW_* ]] || { error "refused to write the variable $1"; return 1; }; }

# set_variable <name> <value>
set_variable() {
  shadow_variable "$1" || return 1
  pat_gh variable set "$1" -R "$REPO" --body "$2" >/dev/null || { error "could not set the variable $1"; return 1; }
}

# delete_variable <name> — only when it is set; read_variables first.
delete_variable() {
  shadow_variable "$1" || return 1
  jq -e --arg n "$1" 'any(.[]; .name == $n)' "$D/vars.json" >/dev/null || return 0
  pat_gh variable delete "$1" -R "$REPO" >/dev/null || { error "could not delete the variable $1"; return 1; }
}

# shadow_off — stop the shadow when it is this candidate's.
shadow_off() {
  read_variables || return 1
  [[ "$(variable TRIAGE_SHADOW_MODEL)" = "$MODEL" ]] || return 0
  delete_variable TRIAGE_SHADOW_MODEL
}

# owner_clear — forget who started the shadow, when that was this record. Only after its end
# is on the issue: until then it is what a later run finds the window by.
owner_clear() {
  local owner
  owner="$(mg_owner "$(variable TRIAGE_SHADOW_OWNER)")" || return 0
  [[ "$(jq -r .issue <<<"$owner")" != "$ISSUE" ]] || delete_variable TRIAGE_SHADOW_OWNER
}

# shadow_start <effort> — returns 0 done, 1 failed, 2 wait.
shadow_start() {
  local effort="$1" other end event owner
  if [[ "$SWEPT" != true ]]; then
    say "- \`$MODEL\` (#$ISSUE): waits, an earlier shadow could not be ended"
    return 2
  fi
  read_variables || return 1
  other="$(variable TRIAGE_SHADOW_MODEL)"; end="$(variable TRIAGE_SHADOW_END_DATE)"
  # Also when it is this model: the pipeline's own was ended before, so a person runs it.
  if [[ -n "$other" && ! "$end" < "$TODAY" ]]; then
    say "- \`$MODEL\` (#$ISSUE): waits, \`$other\` is in shadow until $end"
    return 2
  fi
  # The owner record is how a later run finds a window whose issue was closed, so it stays
  # until the spend of that window is on its issue.
  if owner="$(mg_owner "$(variable TRIAGE_SHADOW_OWNER)")" && [[ "$(jq -r .issue <<<"$owner")" != "$ISSUE" ]]; then
    say "- \`$MODEL\` (#$ISSUE): waits, the spend of the shadow of \`$(jq -r .model <<<"$owner")\` is not on #$(jq -r .issue <<<"$owner") yet"
    return 2
  fi
  end="$(date -u -d "$TODAY +$(jq .shadow.window_cap_days "$P") days" +%Y-%m-%d)" || return 1
  owner="$(jq -nc --argjson n "$ISSUE" --arg m "$MODEL" --arg i "$INCUMBENT" --arg end "$end" --arg at "$NOW" \
    '{issue: $n, model: $m, incumbent: $i, end: $end, at: $at}')" || return 1
  # The model goes first and comes last, so no run sees half of the settings. The owner
  # is there before it: this job can be killed before the event below is posted.
  delete_variable TRIAGE_SHADOW_MODEL || return 1
  set_variable TRIAGE_SHADOW_OWNER "$owner" || return 1
  if [[ -n "$effort" ]]; then
    set_variable TRIAGE_SHADOW_EFFORT "$effort" || return 1
  else
    delete_variable TRIAGE_SHADOW_EFFORT || return 1
  fi
  set_variable TRIAGE_SHADOW_END_DATE "$end" || return 1
  set_variable TRIAGE_SHADOW_MODEL "$MODEL" || return 1
  event="$(jq -nc --arg e "$effort" --arg end "$end" --arg at "$NOW" '{step: "shadow-start", effort: $e, end: $end, at: $at}')" || return 1
  printf '**Shadow triage started.** `%s` runs next to the incumbent on pull requests in this repository through %s, effort: %s. It decides nothing.\n\nTo stop it now, delete the variable `TRIAGE_SHADOW_MODEL`. To stop it for good, also add the label `%s` to this issue.\n' \
    "$MODEL" "$end" "${effort:-CLI default}" "$MPP_PAUSED_LABEL" > "$D/text.md"
  if ! post_event "$event" "$D/text.md"; then
    # no event means no open window: do not leave paid shadow calls running unjournaled.
    # The owner stays, so the next run records what was spent until here.
    { read_variables && delete_variable TRIAGE_SHADOW_MODEL; } || error "could not roll back the shadow of $MODEL"
    return 1
  fi
  say "- \`$MODEL\` (#$ISSUE): shadow started, through $end"
}

# shadow_collect <since> [incumbent] — this repository's trusted records from <since> on, in
# $D/shadow, and whether every read worked, in COMPLETE.
shadow_collect() {
  local since="$1" inc="${2:-$INCUMBENT}" days f stats
  rm -rf "$D/raw" "$D/shadow" "$D/stats"; mkdir "$D/shadow"
  days=$(( ($(epoch "$TODAY") - $(epoch "${since:0:10}")) / 86400 + 1 ))
  [[ "$days" -le "$RETENTION_DAYS" ]] || days="$RETENTION_DAYS"
  # shadow triage runs only where its variables are set, which is here
  GH_TOKEN="$MODEL_GATES_PAT" COLLECT_ATTEMPTS=3 LOOKBACK_DAYS="$days" COLLECT_REPOS="$REPO:$BRANCH" COLLECT_STATS_FILE="$D/stats" \
    collect_org_jsonl "$D/raw" >/dev/null || { error "could not collect the shadow records"; return 1; }
  for f in "$D"/raw/*.jsonl; do
    [[ -e "$f" ]] || continue
    # only comparisons against the window's incumbent are its evidence
    jq -c --arg since "$since" --arg inc "$inc" "$_TRUSTED_RECORD_JQ"' select(trusted and (.ts | type) == "string" and .ts >= $since)
      | select(.kind != "triage_shadow" or .incumbent_model == $inc)' "$f" > "$D/shadow/${f##*/}" || return 1
  done
  stats="$(cat "$D/stats" 2>/dev/null || true)"
  COMPLETE="$(awk 'NF == 5 { ok = ($2 + $3 + $4 + $5 == 0) } END { print ok ? "true" : "false" }' <<<"$stats")"
}

# shadow_spend <since> — USD of the candidate's shadow calls in $D/shadow from <since> on.
# A model that already serves live traffic has other records there; the rollout did not
# cause those. A re-judged window starts later than its evidence, so nothing counts twice.
shadow_spend() {
  local f
  rm -rf "$D/window"; mkdir "$D/window" || return 1
  for f in "$D"/shadow/*.jsonl; do
    [[ -e "$f" ]] || continue
    jq -c --arg since "$1" 'select(.ts >= $since)' "$f" > "$D/window/${f##*/}" || return 1
  done
  mg_spend "$D/window" "$MODEL" triage-shadow
}

# shadow_end <event json> <numbers json|null> — switch the shadow off and record why.
shadow_end() {
  shadow_off || return 1
  shadow_record "$1" "$2"
}

# shadow_record <event json> <numbers json|null> — write the end of a window that is off.
shadow_record() {
  mg_shadow_text "$1" "$2" "$(spend_line "$(jq .spend_usd <<<"$1")")" > "$D/text.md" || return 1
  post_event "$1" "$D/text.md" || return 1
  LIVE=0
  say "- \`$MODEL\` (#$ISSUE): shadow $(jq -r .result <<<"$1")"
  owner_clear
}

shadow_event() { # <result> <reason>
  jq -nc --arg r "$1" --arg why "$2" --argjson s "$LIVE" --arg url "$(run_url)" \
    '{step: "shadow-result", result: $r, reason: $why, spend_usd: $s, run_url: (if $url == "" then null else $url end)}'
}

# shadow_unsure <trigger> <why> — end a window whose spend is not known in full. An
# unknown spend must not let the shadow run on, and a switched-off shadow must not wait
# for its end date: the event pauses the rollout, and lifting the pause starts a new window.
shadow_unsure() {
  local event
  event="$(shadow_event stopped "$2, so the spend below is a minimum")" || return 1
  # A person already paused this record: lifting that is enough.
  [[ "$PAUSED" = true && -z "$OFF" ]] || event="$(jq -c --arg t "$1" '. + {pause: $t}' <<<"$event")" || return 1
  shadow_end "$event" null
}

# shadow_evaluate <action json>
shadow_evaluate() {
  local result spend
  # The window's evidence can start before its last restart; its spend cannot.
  if ! shadow_collect "$(jq -r .since <<<"$1")" || [[ "$COMPLETE" != true ]]; then
    shadow_unsure infra_failure_after_retries "some shadow records could not be read"
    return
  fi
  # Records that arrived since advance's first read count toward the spend too.
  # LIVE keeps the first read's amount when this fails: the event needs a number.
  if ! spend="$(shadow_spend "$open")"; then
    shadow_unsure price_missing_from_source "the final shadow records could not all be priced"
    return
  fi
  LIVE="$spend"
  shadow_summary "$D/shadow" true | jq '.input.complete = true' > "$D/summary.json" || { error "the shadow records could not be read"; return 1; }
  result="$(mg_shadow_result "$P" "$D/summary.json" "$MODEL" "$(jq -r .effort <<<"$1")" "$INCUMBENT")" || return 1
  shadow_end "$(shadow_event "$(jq -r .result <<<"$result")" "$(jq -r .reason <<<"$result")")" "$(jq -c .numbers <<<"$result")"
}

# shadow_sweep — end the shadow this pipeline started when no open record accounts for it,
# and write its spend on its issue. An unknown spend is said there, and pauses the rollout
# if it goes on. Returns 1 when that could not be finished: the owner record then stays, and
# the next run takes it up again.
shadow_sweep() {
  local owner end at ours=false handled=false state=unrecorded why event="" trigger="" started=""
  rm -rf "$D"; mkdir "$D"
  read_variables || return 1
  owner="$(variable TRIAGE_SHADOW_OWNER)"
  [[ -n "$owner" ]] || return 0
  owner="$(mg_owner "$owner")" || { error "the variable TRIAGE_SHADOW_OWNER is damaged; delete it, and TRIAGE_SHADOW_MODEL too unless a person started that shadow"; return 1; }
  ISSUE="$(jq -r .issue <<<"$owner")"; MODEL="$(jq -r .model <<<"$owner")"; INCUMBENT="$(jq -r .incumbent <<<"$owner")"
  end="$(jq -r .end <<<"$owner")"; at="$(jq -r .at <<<"$owner")"
  # A person who starts a shadow sets the model and the end date, not the owner.
  [[ "$(variable TRIAGE_SHADOW_MODEL)" != "$MODEL" || "$(variable TRIAGE_SHADOW_END_DATE)" != "$end" ]] || ours=true

  if ! gh api "repos/$REPO/issues/$ISSUE" > "$D/issue.json" 2> "$D/issue.err"; then
    if ! grep -qE 'HTTP (404|410)' "$D/issue.err"; then
      error "could not read #$ISSUE, which started the shadow of $MODEL"
      return 1
    fi
    [[ "$ours" != true ]] || delete_variable TRIAGE_SHADOW_MODEL || return 1
    delete_variable TRIAGE_SHADOW_OWNER || return 1
    error "#$ISSUE is gone, so the shadow of $MODEL it started is ended; its spend is not known"
    return 1
  fi
  if mg_handles "$MODEL" < "$D/issue.json"; then handled=true; fi
  # Stop paying first: nothing that can fail below may keep the shadow of a closed issue on.
  if [[ "$handled" != true && "$ours" = true ]]; then delete_variable TRIAGE_SHADOW_MODEL || return 1; fi
  gh api --paginate --slurp "repos/$REPO/issues/$ISSUE/comments?per_page=100" | jq 'add // []' | mg_events > "$D/events.json" \
    || { error "could not read the steps on #$ISSUE, so the spend of its shadow is not recorded yet"; return 1; }
  state="$(mg_window_state "$at" "$D/events.json")" || return 1
  case "$state" in
    settled) delete_variable TRIAGE_SHADOW_OWNER; return ;;
    open)
      [[ "$handled" != true ]] || return 0  # advance ends it when it is due
      why="no open onboarding record accounts for this shadow any more" ;;
    *)
      why="the start of this shadow was never recorded"
      started="$at"
      if [[ "$handled" = true && "$ours" = true ]]; then delete_variable TRIAGE_SHADOW_MODEL || return 1; fi ;;
  esac

  # A record that cannot be read has no cap to show; its spend is recorded all the same.
  CAP="$(jq -s . "$D/issue.json" | md_records 2>/dev/null | jq -c '.[0].tasks // []')" || CAP='[]'
  CAP="$(mg_cap "$P" "${CAP:-[]}" 2>/dev/null)" || CAP=null
  LIVE=0
  if (( ($(epoch "$TODAY") - $(epoch "${at:0:10}")) / 86400 >= RETENTION_DAYS )); then
    trigger=infra_failure_after_retries; why="$why, and some of its records are no longer kept"
  elif ! shadow_collect "$at" || [[ "$COMPLETE" != true ]]; then
    trigger=infra_failure_after_retries; why="$why, and some of its records could not be read"
  fi
  if [[ -d "$D/shadow" ]] && ! LIVE="$(shadow_spend "$at")"; then
    LIVE=0; trigger=price_missing_from_source; why="$why, and its records could not all be priced"
  fi
  [[ -z "$trigger" ]] || why="$why, so its spend is not known and the amount below is a minimum"
  event="$(shadow_event stopped "$why")" || return 1
  event="$(jq -c --arg s "$started" --arg t "$trigger" \
    '. + (if $s == "" then {} else {started: $s} end) + (if $t == "" then {} else {pause: $t} end)' <<<"$event")" || return 1
  shadow_record "$event" null
}

# ── One record ───────────────────────────────────────────────────────────────

# pause <trigger> <reason> — the label first: without it the next run would read the
# comment as a pause that was lifted.
pause() {
  gh label create "$MPP_PAUSED_LABEL" -R "$REPO" --color b60205 \
    --description "The rollout waits for a human; the reason is in a comment" >/dev/null 2>&1 || true
  gh issue edit "$ISSUE" -R "$REPO" --add-label "$MPP_PAUSED_LABEL" >/dev/null || { error "could not label #$ISSUE as paused"; return 1; }
  mg_pause_text "$1" "$2" "$MODEL" > "$D/text.md"
  if ! post_event "$(jq -nc --arg t "$1" '{step: "pause", trigger: $t}')" "$D/text.md"; then
    gh issue edit "$ISSUE" -R "$REPO" --remove-label "$MPP_PAUSED_LABEL" >/dev/null || error "#$ISSUE is labelled as paused without a reason: $1"
    return 1
  fi
  say "- \`$MODEL\` (#$ISSUE): paused, $1"
}

# without_shadow — the shadow step of a provider that has none (#2131). It pauses once; a
# person who lifts that pause accepts the rollout without a shadow, and that goes on record
# as the result of the step. Returns 0 on record, 1 failed, 3 paused.
without_shadow() {
  if ! jq -e --arg i "$INCUMBENT" 'any(.[]; .step == "pause" and .trigger == "shadow_not_available" and .incumbent == $i)' "$D/events.json" >/dev/null; then
    pause shadow_not_available "shadow triage cannot run a $(mv_name "$PROVIDER") model, so the held-out A/B is the only evidence for triage" || return 1
    return 3
  fi
  printf '**No shadow window.** A person lifted the pause, so the rollout goes on without one. %s\n' "$(spend_line)" > "$D/text.md" || return 1
  post_event "$(shadow_event pass "no shadow was run; a person accepted the rollout without one")" "$D/text.md" || return 1
  say "- \`$MODEL\` (#$ISSUE): goes on without a shadow, as a person accepted"
}

# advance <record json> <paused: true|false> — take one record as far as it can go.
advance() {
  local record="$1" paused="$2" tasks plan open action kind rc step has=0 hint="" open_inc blocked
  PAUSED="$paused"; PROVIDER="$(jq -r .provider <<<"$record")"
  ISSUE="$(jq -r .number <<<"$record")"; MODEL="$(jq -r .model <<<"$record")"; INCUMBENT="$(jq -r '.incumbent // ""' <<<"$record")"
  tasks="$(jq -c '.tasks // []' <<<"$record")"
  if ! mv_in_pipeline "$PROVIDER" || ! md_is_model_id "$MODEL" || ! md_is_model_id "$INCUMBENT"; then
    error "the record in #$ISSUE has no usable Claude or Gemini model and incumbent"
    return 1
  fi
  mpp_has_row "$PRICING_TABLE" "$MODEL" "$TODAY" || has=$?
  [[ "$has" -le 1 ]] || { error "could not read the price table"; return 1; }

  rm -rf "$D"; mkdir "$D"
  # Only the comments tell a shadow of this pipeline from one set by hand, so without them none is stopped.
  [[ "$paused" != true ]] || hint="; if its shadow is running, delete the variable TRIAGE_SHADOW_MODEL to stop it now"
  gh api --paginate --slurp "repos/$REPO/issues/$ISSUE/comments?per_page=100" | jq 'add // []' | mg_events > "$D/events.json" \
    || { error "could not read the steps on #$ISSUE$hint"; return 1; }
  open="$(jq -r '[.[] | select(.step == "shadow-start" or .step == "shadow-result")] | last | select(.step == "shadow-start") | .at' "$D/events.json")" || return 1
  # Stop paying first: nothing that can fail below may keep a paused record's shadow on.
  # A missing price blocks new paid work, not the end of a shadow that is already running.
  if [[ ( "$paused" = true || "$has" -ne 0 ) && -n "$open" ]]; then shadow_off || return 1; fi
  if [[ "$has" -ne 0 && -z "$open" ]]; then
    [[ "$paused" = true ]] || say "- \`$MODEL\` (#$ISSUE): waits, it has no merged price yet"
    return 0
  fi
  CAP="$(mg_cap "$P" "$tasks")" || return 1
  ROUTING="$(jq --argjson t "$tasks" '.quality_gate.routing_tiers - (.quality_gate.routing_tiers - $t) != []' "$P")" || return 1
  if ! plan="$(mg_plan "$P" "$tasks" 2>/dev/null)"; then
    # Without a cap the record pauses before any set is needed.
    [[ "$CAP" = null ]] || { error "the policy names no held-out set for a target task of #$ISSUE"; return 1; }
    plan='[{"effort":"","tasks":[],"sets":[]}]'
  fi
  plan="$(mv_plan "$PROVIDER" <<<"$plan")" || return 1

  LIVE=0
  if [[ -n "$open" ]]; then
    COMPLETE=false
    open_inc="$(jq -r '[.[] | select(.step == "shadow-start")] | last | .incumbent // ""' "$D/events.json")" || return 1
    shadow_collect "$open" "$open_inc" || COMPLETE=false
    if ! LIVE="$(shadow_spend "$open")"; then LIVE=0; COMPLETE=false; fi
    if [[ "$has" -ne 0 ]]; then
      shadow_unsure price_missing_from_source "the model no longer has a merged price" || return 1
    elif [[ "$COMPLETE" != true ]]; then
      shadow_unsure infra_failure_after_retries "some shadow records could not be read or priced" || return 1
    fi
  fi

  for ((step = 0; step < MAX_STEPS; step++)); do
    action="$(jq -nc --arg incumbent "$INCUMBENT" --argjson paused "$paused" --argjson routing "$ROUTING" --argjson cap "$CAP" --argjson live "$LIVE" \
        --argjson plan "$plan" --arg today "$TODAY" --slurpfile events "$D/events.json" --slurpfile p "$P" \
        '{incumbent: $incumbent, paused: $paused, routing: $routing, cap: $cap, max_infra_retries: $p[0].quality_gate.max_infra_retries,
          max_insufficient_windows: $p[0].shadow.max_insufficient_windows,
          live_spend_usd: $live, today: $today, plan: $plan, events: $events[0]}' | mg_next)" \
      || { error "could not decide the next step of $MODEL (#$ISSUE)"; return 1; }
    kind="$(jq -r .action <<<"$action")"; rc=0
    case "$kind" in
      none) return 0 ;;
      shadow-wait) say "- \`$MODEL\` (#$ISSUE): in shadow. $(spend_line "$LIVE")"; return 0 ;;
      ab-dispatch)
        if [[ "$PROVIDER" = gemini ]]; then
          blocked="$(mv_without_quota "$QUOTA_CAPS" "$MODEL" "$INCUMBENT")" || { error "could not read the Gemini quota caps"; return 1; }
          if [[ -n "$blocked" ]]; then
            pause provider_quota_missing "\`scripts/lib/gemini-quota-caps.tsv\` lets no key call \`$blocked\`, so the A/B cannot run" || return 1
            return 0
          fi
        fi
        ab_dispatch "$(jq -r .effort <<<"$action")" "$(jq -c .sets <<<"$action")" || return $(( $? == 2 ? 0 : 1 )); return 0 ;;
      ab-check) ab_check "$action" || rc=$? ;;
      shadow-start)
        if ! mv_has_shadow "$PROVIDER"; then
          without_shadow || rc=$?
          [[ "$rc" -ne 3 ]] || return 0
          [[ "$rc" -eq 0 ]] || return 1
          continue
        fi
        shadow_start "$(jq -r .effort <<<"$action")" || return $(( $? == 2 ? 0 : 1 )); return 0 ;;
      shadow-evaluate) shadow_evaluate "$action" || rc=$? ;;
      shadow-stop) shadow_end "$(shadow_event stopped "$([[ "$paused" = true ]] && echo "${OFF:-the rollout is paused or queued}" || jq -r .reason <<<"$action")")" null || rc=$? ;;
      pause) pause "$(jq -r .trigger <<<"$action")" "$(jq -r .reason <<<"$action")" || return 1; return 0 ;;
      done)
        printf '**Quality gates passed.** %s\n\nThe next stage is promotion.\n' "$(spend_line)" > "$D/text.md"
        post_event "$(jq -nc --argjson t "$tasks" '{step: "gates-passed", tasks: $t}')" "$D/text.md" || return 1
        say "- \`$MODEL\` (#$ISSUE): every quality gate passed"
        return 0 ;;
      *) error "unknown step $kind"; return 1 ;;
    esac
    [[ "$rc" -eq 0 ]] || return $(( rc == 2 ? 0 : 1 ))
  done
  error "$MODEL (#$ISSUE) took more than $MAX_STEPS steps in one run"
  return 1
}

run_gates() {
  local record rc=0 n=0 kind OFF="" SWEPT=true fleet_paused=false
  say "## Model quality gates"
  if [[ "${GATES_SWITCH_VALUE:-}" != true ]]; then
    OFF="the quality gates are switched off"
    say "Off: the repository variable \`MODEL_ONBOARDING_GATES\` is not \`true\`. Nothing is started."
  elif md_switch_on "${KILL_SWITCH_VALUE:-}"; then
    OFF="the rollout kill switch is set"
    say "Stopped: the rollout kill switch is set. Nothing is started."
  fi
  if [[ -z "$OFF" && "${AGENTS_PAUSED:-}" = true ]]; then
    fleet_paused=true
    say "Stopped: the agent fleet is paused. Nothing is started."
  fi
  # pr-review reads neither switch, so a shadow left on would keep spending with no cap.
  if [[ -n "$OFF" || "$fleet_paused" = true ]]; then
    [[ -n "${SHADOW_MODEL_VALUE:-}${SHADOW_OWNER_VALUE:-}" ]] || return 0
  fi
  REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
  : "${GH_TOKEN:?GH_TOKEN is not set}" "${MODEL_GATES_PAT:?MODEL_GATES_PAT is not set}"
  BRANCH="${DEFAULT_BRANCH:-main}"
  DISPATCHED=false
  WORK="$(mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT
  D="$WORK/record"; P="$WORK/policy.json"
  yq -o=json . "$POLICY" > "$P" || die "could not read $POLICY"
  shadow_sweep || { rc=1; SWEPT=false; }
  [[ "$fleet_paused" != true ]] || return "$rc"
  gh api --paginate --slurp "repos/$REPO/issues?labels=$MD_LABEL&state=open&per_page=100" | jq 'add // []' > "$WORK/issues.json" \
    || die "could not read the onboarding issues"
  # Held records (paused or queued) first: a shadow that must stop frees the slot for another one.
  for kind in held ready; do
    mg_records "$kind" < "$WORK/issues.json" > "$WORK/records.json" || die "could not read the onboarding issues"
    while IFS= read -r record; do
      n=$((n + 1))
      # off: every record is handled as a held one, which only ends its open shadow
      advance "$record" "$([[ "$kind" = held || -n "$OFF" ]] && echo true || echo false)" || rc=1
    done < <(jq -c 'sort_by(.number)[]' "$WORK/records.json")
  done
  [[ "$n" -gt 0 ]] || say "No started rollout."
  return "$rc"
}

# Only run when executed directly (not when sourced by tests).
[[ "${BASH_SOURCE[0]}" = "$0" ]] || return 0
case "${1:-}" in
  policy)
    switch="$(yq -r .kill_switch.repository_variable "$POLICY")" || die "could not read $POLICY"
    [[ "$switch" =~ ^[A-Z][A-Z0-9_]*$ ]] || die "$POLICY has no usable kill switch"
    printf 'kill_switch=%s\n' "$switch" ;;
  "") run_gates ;;
  *)  die "unknown argument: $1" ;;
esac
