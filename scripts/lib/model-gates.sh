# shellcheck shell=bash
# scripts/lib/model-gates.sh — the decisions of the quality gate, shadow and spend steps
# of model onboarding (#2127, epic #2113; rules in ADR-0022 and
# config/model-rollout-policy.yml).
#
# Every function is PURE (ADR-0004): arguments, files named in them and stdin in,
# stdout and exit status out; no network. scripts/model-gates.sh does the I/O.
# Tests: tests/test_model_gates.bats.
#
# The state of a rollout is the list of "events" in its onboarding issue: comments the
# pipeline wrote, each starting with a hidden marker that holds one JSON object.
#   {step: "ab-dispatch", request, effort, sets, at}
#   {step: "ab-result", request, effort, sets, result, reason, spend_usd, run_url}
#        result: pass | regression | infra | not_run (the job was skipped: no attempt)
#   {step: "shadow-start", effort, end, at}
#   {step: "shadow-result", result, reason, spend_usd}
#        result: pass | insufficient | regression | refusal | stopped
#        started: only when the window's own shadow-start was never recorded; the time it
#        began, from its owner record (see mg_owner)
#   Either result can also hold pause: "<trigger>": its spend is not known in full, so
#   the rollout pauses with that trigger whatever the result is.
#   {step: "pause", trigger, about}
#        about: "shadow" when the provider has no shadow (#2131). Lifting that pause accepts
#        the held-out A/B without one
#   {step: "gates-passed", tasks}
# Every event also holds incumbent: the model the rollout was measured against then. A
# retirement can reopen a record against another one, and what was measured before that
# is no evidence for the new comparison.
# An effort of "" is the CLI default.

_MG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/model-price-pr.sh
source "$_MG_DIR/model-price-pr.sh"

MG_MARK="<!-- model-onboarding-step: "
# Only comments by this account are events: anyone can comment on a public issue.
MG_AUTHOR="github-actions[bot]"

# mg_plan <policy.json> <tasks json> [provider]
# Prints the A/Bs a rollout needs: [{effort, tasks, sets}], one per reasoning effort its
# tasks run at, each with the union of their held-out sets. engine.sh pins deep, audit
# and single to high; the rest run at the CLI default. Gemini gets no effort at all, so all
# its tasks share one A/B. Fails on a task without a set.
mg_plan() {
  jq -c --argjson tasks "$2" --arg p "${3:-claude}" '
    .quality_gate.sets_by_task as $sets
    | if ($tasks | length) == 0 or any($tasks[]; $sets[.] == null) then error("a target task has no held-out set") else . end
    | [$tasks[] | {task: ., effort: (if $p == "claude" and IN("deep", "audit", "single") then "high" else "" end)}]
    | group_by(.effort)
    | map({effort: .[0].effort, tasks: map(.task),
           sets: (reduce .[].task as $t ([]; . + ($sets[$t] - .)))})' "$1"
}

# mg_cap <policy.json> <tasks json> — the rollout's spend cap in USD: the smallest among
# its tasks. null when none of them has one.
mg_cap() {
  jq -c --argjson tasks "$2" '[.spend_cap_usd[$tasks[]] | numbers] | min' "$1"
}

# mg_ab_result <run conclusion> <expected.json> [evidence.json]
# Judges one finished model-ab.yml run. expected = {candidate, incumbent, effort, sets,
# routing}. Prints {result, reason}. model-ab.sh's verdict is its exit code: accept 0,
# regression 1, infra 2. A routing tier also needs the triage confusion counts, because
# model-ab.sh accepts on the score alone. More false approves than an incumbent that decided
# every case is a regression whatever else is missing: a skipped case can only add to them,
# and a retry must not get the chance to hide it.
mg_ab_result() {
  local evidence=null
  if [[ -n "${3:-}" ]]; then
    evidence="$(jq -c 'select(type == "object")' "$3" 2>/dev/null)" || evidence=""
  fi
  jq -nc --arg conclusion "$1" --slurpfile want "$2" --argjson e "${evidence:-null}" '
    def r($result; $reason): {result: $result, reason: $reason};
    def count: type == "number" and . >= 0;
    def eff: if . == "" then null else . end;
    $want[0] as $w
    | ([$e.sets[]? | select(.skill == "triage")][0] // {}) as $t
    | $t.candidate_confusion as $c | $t.incumbent_confusion as $i
    | ([$c.false_approves, $c.no_decision, $i.false_approves, $i.no_decision] | all(count)) as $counted
    | if $e == null then
        if $conclusion == "success" then r("not_run"; "the run was skipped and left no evidence")
        else r("infra"; "the run ended (\($conclusion)) with no readable evidence") end
      elif $e.candidate_model != $w.candidate or $e.incumbent_model != $w.incumbent
           or $e.candidate_effort != ($w.effort | eff) or $e.incumbent_effort != ($w.effort | eff)
           or ([$e.sets[]?.skill] | sort) != ($w.sets | sort) then
        r("infra"; "the evidence is not for the comparison that was asked for")
      elif $e.verdict == "regression" then r("regression"; "the candidate scored below the incumbent on a held-out set")
      elif $w.routing and $counted and $i.no_decision == 0 and $c.false_approves > $i.false_approves then
        r("regression"; "\($c.false_approves) false approve(s) against the incumbent\u0027s \($i.false_approves)")
      elif $e.verdict != "accept" then r("infra"; "at least one held-out set was not scored")
      elif $conclusion != "success" then r("infra"; "the A/B accepted, but its run ended \($conclusion)")
      elif $w.routing | not then r("pass"; "no regression on any held-out set")
      elif $counted | not then r("infra"; "the triage false-approve or no-decision counts are missing")
      # an incumbent that skipped cases has too low a count to be beaten or matched fairly
      elif $i.no_decision != 0 then r("infra"; "the incumbent gave no decision on \($i.no_decision) triage case(s)")
      elif $c.no_decision != 0 then r("infra"; "the candidate gave no decision on \($c.no_decision) triage case(s)")
      else r("pass"; "no regression on any held-out set, and \($c.false_approves) false approve(s) against the incumbent\u0027s \($i.false_approves)")
      end'
}

# mg_shadow_result <policy.json> <summary.json> <candidate> <effort> <incumbent>
# Judges a finished shadow window from the summary of triage_shadow_report.sh. Prints
# {result, reason, numbers}. Only runs at <effort> count.
#
# False approves: the deep review is the only label, and it sees only PRs the incumbent
# escalated. So the incumbent has none by construction, and the candidate may have none:
# one is an approve where the incumbent and the deep review both escalated.
mg_shadow_result() {
  jq -c --slurpfile p "$1" --arg m "$3" --arg effort "$4" --arg inc "$5" '
    $p[0] as $p
    | ([.candidates[] | select(.model == $m and (.effort // "") == $effort and .effort_unknown != true)][0]) as $c
    | ([$c.incumbents[]? | select(.model == $inc) | .refusals.rate][0]) as $irate
    | ([$c.disagreements[]? | select(.type == "candidate-approve" and .deep == null)] | length) as $unlabelled
    | {compared_prs: ($c.compared_prs // 0), min_prs: $p.shadow.min_prs,
       agreement_pct: (if $c.escalate_agreement.rate == null then null else $c.escalate_agreement.rate * 100 end),
       min_agreement_pct: $p.shadow.min_escalate_agreement_pct,
       false_approves: ($c.deep_agreement.candidate_approve_deep_escalate // 0),
       unlabelled_approves: $unlabelled,
       refusal_pct: (if $c.refusals.rate == null then null else $c.refusals.rate * 100 end),
       incumbent_refusal_pct: (if $irate == null then null else $irate * 100 end)} as $n
    | ($c.outcomes // {}) as $o
    | ([$o[]] | add // 0) as $calls
    | ($o["invalid-json"] // 0) as $invalid
    | ($calls - ($o.ok // 0) - ($o.refusal // 0) - $invalid) as $failed
    | def r($result; $reason): {result: $result, reason: $reason, numbers: $n};
      if .input.complete != true then r("insufficient"; "some records could not be read")
      elif ($c.shadow_prs // 0) < $n.min_prs then r("insufficient"; "only \($c.shadow_prs // 0) shadow PRs, \($n.min_prs) are needed")
      elif $n.refusal_pct != null and ($n.refusal_pct > $p.refusal.pause_above_absolute_pct
           or ($irate != null and $c.refusals.rate > $irate * $p.refusal.pause_above_incumbent_multiplier)) then
        r("refusal"; "the refusal rate is above the pause trigger")
      # unusable answers count against the candidate like refusals do
      elif $calls > 0 and $invalid * 100 > $calls * $p.refusal.pause_above_absolute_pct then
        r("refusal"; "\($invalid) of \($calls) calls returned invalid JSON, above the pause trigger")
      # failed calls (rate limit, timeout, error) say nothing of the model, so they have
      # their own, wider limit: judge later
      elif $calls > 0 and $failed * 100 > $calls * $p.shadow.max_failed_calls_pct then
        r("insufficient"; "\($failed) of \($calls) calls failed, too many to judge the candidate")
      elif $n.compared_prs < $n.min_prs then r("insufficient"; "only \($n.compared_prs) compared PRs, \($n.min_prs) are needed")
      elif $n.agreement_pct == null then r("insufficient"; "agreement was not measured")
      elif $n.agreement_pct + 1e-9 < $n.min_agreement_pct then r("regression"; "agreement on `escalate` is below the bar")
      elif $n.false_approves > 0 then
        r("regression"; "the candidate approved in \($n.false_approves) run(s) where the incumbent and the deep review both escalated")
      elif $unlabelled > 0 then
        r("insufficient"; "\($unlabelled) approve(s) against the incumbent have no deep-review result to judge them by")
      else r("pass"; "every shadow bar is met") end' "$2"
}

# mg_next   (stdin: {incumbent, paused, routing, cap, max_infra_retries, max_insufficient_windows,
#            live_spend_usd, today, plan, events})
# Prints the next action of one rollout. live_spend_usd is the spend of the open shadow
# window, which no event holds yet.
#   ab-dispatch {effort, sets} | ab-check {request, …} | shadow-start {effort}
#   shadow-wait | shadow-evaluate {since, …} | shadow-stop | pause {trigger, reason}
#   done | none
# A lifted pause restarts the step that failed: only events after the last pause count
# against the retry and window limits or as a regression. Passes and spend are never
# forgotten, but a result against another incumbent is no evidence, for or against.
mg_next() {
  jq -c '
    . as $s
    | def mine: .incumbent == $s.incumbent;
    ([.events | to_entries[] | select(.value.step == "pause") | .key] | last // -1) as $p
    | .events[$p + 1:] as $new
    | (([.events[].spend_usd // 0] | add // 0) + .live_spend_usd) as $spent
    | (.cap == null or $spent >= .cap) as $broke
    | ([.events[] | select(.step == "ab-dispatch")] | last) as $ab
    | ($ab != null and ([.events[] | select(.step == "ab-result" and .request == $ab.request)] == [])) as $pending
    | ([.events[] | select(.step == "shadow-start" or .step == "shadow-result")] | last
       | if .step == "shadow-start" then . else null end) as $open
    | ([.plan[] | . as $g
        | select(any($s.events[]; mine and .step == "ab-result" and .result == "pass" and .effort == $g.effort and ($g.sets - .sets) == []) | not)]
       | first) as $todo
    | ([$new[] | select(mine and (.result == "regression" or .result == "refusal"))] | last) as $bad
    | ([$new[] | select(.pause)] | last) as $unsure
    | [$new[] | select(mine and .step == "shadow-result" and .result == "insufficient")] as $short
    | (.has_shadow == false and any(.events[]; mine and .step == "pause" and .about == "shadow")) as $accepted
    | def budget: {action: "pause", trigger: "budget_exhausted",
        reason: (if $s.cap == null then "none of the target tasks has a spend cap in the policy" else "the spend cap is reached" end)};
      if .paused then {action: (if $open then "shadow-stop" else "none" end)}
      elif $open != null and ($open | mine | not) then {action: "shadow-stop", reason: "the incumbent of this rollout changed"}
      elif $pending then $ab + {action: "ab-check"}
      elif $bad != null then
        {action: "pause", reason: $bad.reason,
         trigger: (if $bad.result == "refusal" then "refusal_or_error_rate_spike"
                   elif $bad.step == "ab-result" then "holdout_regression" else "shadow_regression" end)}
      elif $unsure != null then {action: "pause", trigger: $unsure.pause, reason: $unsure.reason}
      elif $todo != null then
        if ([$new[] | select(mine and .step == "ab-result" and .result == "infra" and .effort == $todo.effort)] | length) > .max_infra_retries then
          {action: "pause", trigger: "infra_failure_after_retries", reason: "the A/B still has no verdict after \(.max_infra_retries) retries"}
        elif $broke then budget
        elif (.quota_block // "") != "" then
          {action: "pause", trigger: "provider_cannot_be_evaluated", about: "quota",
           reason: "the held-out A/B cannot run: \(.quota_block)"}
        else {action: "ab-dispatch", effort: $todo.effort, sets: $todo.sets} end
      elif .routing and .has_shadow == false and ($accepted | not) then
        {action: "pause", trigger: "provider_cannot_be_evaluated", about: "shadow",
         reason: "the held-out A/B passed, but shadow triage cannot run a model of this provider, and a target task decides how much review a pull request gets"}
      elif .routing and ($accepted | not) and (any(.events[]; mine and .step == "shadow-result" and .result == "pass") | not) then
        if $open and .today > $open.end then
          $open + {action: "shadow-evaluate",
                   since: ([$new[] | select(mine and .step == "shadow-start" and .effort == $open.effort) | .at] | first // $open.at)}
        elif $open == null and ($short | length) >= .max_insufficient_windows then
          {action: "pause", trigger: "shadow_inconclusive_after_windows",
           reason: "\($short | length) shadow window(s) ended without a verdict, the last because: \($short[-1].reason // "unknown")"}
        elif $broke then (if $open then {action: "shadow-stop", reason: "the spend cap is reached"} else budget end)
        elif $open then {action: "shadow-wait"}
        else {action: "shadow-start", effort: ([.plan[] | select(.tasks | index("triage"))][0].effort)} end
      elif any(.events[]; mine and .step == "gates-passed" and ([$s.plan[].tasks[]] - (.tasks // [])) == []) then {action: "none"}
      elif $broke then budget
      else {action: "done"} end'
}

# mg_records <ready|held>   (stdin: a JSON array of REST issues)
# The open onboarding records of that kind, as md_records prints them. ready: not queued,
# waiting for a task, or paused. held: paused or queued. A record that is queued while its
# shadow runs must have that shadow ended too, because nothing else enforces its spend cap.
mg_records() {
  case "$1" in
    ready)  mpp_ready ;;
    held)   jq --arg p "$MPP_PAUSED_LABEL" --arg q "$MD_LABEL:queued" '[.[] | select(.state == "open") | select(any(.labels[]?; .name == $p or .name == $q))]' | md_records ;;
    *)      return 1 ;;
  esac
}

# mg_handles <model>   (stdin: one REST issue)
# Is it an open onboarding record of that model, which every run handles? Only then does
# anything check the spend and the end of the model's shadow.
mg_handles() {
  local issues kind
  issues="$(jq -c --arg l "$MD_LABEL" '[select(any(.labels[]?; .name == $l))]')" || return 1
  for kind in held ready; do
    if mg_records "$kind" <<<"$issues" 2>/dev/null | jq -e --arg m "$1" 'any(.[]; .model == $m)' >/dev/null; then return 0; fi
  done
  return 1
}

# mg_owner <TRIAGE_SHADOW_OWNER value>
# The record of who started the shadow: {issue, model, incumbent, end, at}. The pipeline
# writes it before it sets TRIAGE_SHADOW_MODEL, so a shadow without one was started by a
# person. Fails when the value is not such a record.
mg_owner() {
  jq -ce 'select((.issue | type) == "number" and .issue > 0 and .issue == (.issue | floor)
    and ([.model, .incumbent] | all(type == "string"))
    and (.end | type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$"))
    and (.at | type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$")))' <<<"$1" 2>/dev/null
}

# mg_window_state <at> <events.json> — of the shadow window that began then:
#   open        its start is recorded, its end is not
#   settled     its end is recorded, with its spend
#   unrecorded  the issue does not know of it
mg_window_state() {
  jq -r --arg at "$1" '
    ([to_entries[] | select(.value.step == "shadow-start" and .value.at == $at) | .key] | last) as $start
    | if $start != null then (if any(.[$start + 1:][]; .step == "shadow-result") then "settled" else "open" end)
      elif any(.[]; .step == "shadow-result" and .started == $at) then "settled"
      else "unrecorded" end' "$2"
}

# mg_event_marker <event json> — the hidden first line of a comment.
mg_event_marker() {
  printf '%s%s -->\n' "$MG_MARK" "$(jq -c . <<<"$1")"
}

# mg_events   (stdin: a JSON array of REST comments, oldest first)
# The events among them. A marker that cannot be read fails the call: skipping it could
# repeat a paid run.
mg_events() {
  jq -c --arg mark "$MG_MARK" --arg author "$MG_AUTHOR" '
    [.[] | select(.user.login == $author) | .body // "" | select(startswith($mark))
     | split("\n")[0] | rtrimstr("\r") | ltrimstr($mark) | rtrimstr(" -->")
     | (try fromjson catch null)
     | if type == "object" and (.step | type) == "string" then . else error("a model-onboarding-step marker is damaged; repair it") end]'
}

# mg_spend <jsonl dir> [model] [tier] — USD of the model's token records, or of every record
# without one, as token_report.sh prices them (source it first). With a tier, only that
# tier's records: a model that already serves live traffic has others. Fails when a file is not
# valid JSONL or a counted record has no price: an unknown cost must never count as nothing.
mg_spend() {
  local f
  for f in "$1"/*.jsonl; do
    [[ ! -e "$f" ]] || jq empty "$f" 2>/dev/null || return 1
  done
  annotate_records "$1" | awk -F'\t' -v m="${2:-}" -v t="${3:-}" '
    (m == "" || $4 == m) && (t == "" || $3 == t) { if ($10 != 1) bad = 1; sum += $8 }
    END { if (bad) exit 1; printf "%.6f\n", sum }'
}

# ── Comment texts ────────────────────────────────────────────────────────────

# mg_ab_text <event json> <evidence.json|""> <case counts json> <usual cases> <spend line>
mg_ab_text() {
  local evidence=null
  [[ -z "$2" ]] || evidence="$(jq -c . "$2" 2>/dev/null)" || evidence=null
  jq -nr --argjson ev "$1" --argjson e "${evidence:-null}" --argjson files "$3" --argjson usual "$4" --arg spend "$5" '
    # The evidence says how many cases were scored: an A/B leaves some of a file out.
    ($files + ([$e.sets[]? | {(.skill): ((.candidate_cases // .incumbent_cases // empty) | length)}] | add // {})) as $n
    # A code span, so that text a model wrote cannot mention anyone or add markup.
    | def span: tostring | gsub("[`\\s]+"; " ") | "`\(.)`";
    def failed($arm): (.[$arm + "_cases"] // [])[] | select(.pass | not)
      | "- \($arm | sub("^c"; "C") | sub("^i"; "I")), \(.id | span), score \(.score): \(.why // "no reason on record" | span)";
    def word: {pass: "pass", regression: "regression", infra: "no verdict (infra)", not_run: "skipped"}[.];
    "**Held-out A/B: \($ev.result | word).** \($ev.reason).", "",
    "Run: \($ev.run_url // "none found"). Effort: \(if $ev.effort == "" then "CLI default" else $ev.effort end)."
      + (if $e.judge_model then " Judge: `\($e.judge_model)`." else "" end),
    (if ($e.sets | type) == "array" then "", "| Set | Cases | Candidate | Incumbent |", "|---|---:|---:|---:|",
      ($e.sets[] | "| `\(.skill)` | \($n[.skill] // "?") | \(.candidate_score // "not scored") | \(.incumbent_score // "not scored") |"),
      ($e.sets[] | [failed("candidate"), failed("incumbent")] as $f | select($f != [])
       | "", "Failed cases of `\(.skill)`, with the reason. The start of each answer is in the evidence of the run.", "", $f[]),
      ($e.sets[] | select(.skill == "triage")
       | "", "| Triage | False approves | False escalates | No decision |", "|---|---:|---:|---:|",
         (["Candidate", .candidate_confusion], ["Incumbent", .incumbent_confusion]
          | "| \(.[0]) | \(.[1].false_approves // "not scored") | \(.[1].false_escalates // "not scored") | \(.[1].no_decision // "not scored") |"))
      else empty end),
    (if $ev.result == "pass" then $ev.sets[] | select(($n[.] // 0) < $usual)
       | "", "`\(.)` has only \($n[.] // 0) cases, so this pass is weak evidence and the canary carries more." else empty end),
    "", $spend'
}

# mg_shadow_text <event json> <numbers json|null> <spend line>
mg_shadow_text() {
  jq -nr --argjson ev "$1" --argjson n "$2" --arg spend "$3" '
    def pct: if . == null then "not measured" else "\(. * 10 | round / 10)%" end;
    "**Shadow triage: \({pass: "pass", insufficient: "INSUFFICIENT", regression: "regression", refusal: "too many refusals", stopped: "stopped"}[$ev.result]).** \($ev.reason).",
    (if $n then "", "| Measure | Result | Bar |", "|---|---|---|",
       "| Compared PRs | \($n.compared_prs) | at least \($n.min_prs) |",
       "| Agreement on `escalate` | \($n.agreement_pct | pct) | at least \($n.min_agreement_pct)% |",
       "| False approves confirmed by deep review | \($n.false_approves) | 0, the incumbent\u0027s on the same PRs |",
       "| Refusal rate | \($n.refusal_pct | pct) | incumbent: \($n.incumbent_refusal_pct | pct) |"
     else empty end),
    (if $ev.run_url then "", "Evaluated in \($ev.run_url)." else empty end),
    "", $spend'
}

# mg_pause_text <trigger> <reason> <model> [about]
mg_pause_text() {
  local next then="The failed step then runs again; what it already spent still counts."
  case "$1${4:+:$4}" in
    provider_cannot_be_evaluated:quota)
      next="give the model a cap in \`scripts/lib/gemini-quota-caps.tsv\` (a maintainer decision, never a guess)" ;;
    provider_cannot_be_evaluated:shadow)
      next="decide whether the A/B is enough evidence on its own; if it is not, close this issue. If it is"
      then="Removing it accepts the rollout without a shadow, and the gates pass." ;;
    budget_exhausted) next="raise \`spend_cap_usd\` in \`config/model-rollout-policy.yml\`" ;;
    infra_failure_after_retries) next="fix what stopped the runs linked above" ;;
    shadow_inconclusive_after_windows) next="look at why the windows above had no verdict (with too few pull requests, more windows will not help: change \`shadow\` in \`config/model-rollout-policy.yml\`)" ;;
    *) next="look at the evidence above and decide whether the step should run again, or close this issue" ;;
  esac
  printf '**Paused: %s.** %s.\n\nModel `%s`, trigger `%s`. Nothing further is started for it.\n\nTo resume: %s, then remove the label `%s`. %s\n' \
    "${1//_/ }" "${2^}" "$3" "$1" "$next" "$MPP_PAUSED_LABEL" "$then"
}
