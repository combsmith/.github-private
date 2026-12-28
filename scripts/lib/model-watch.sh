# shellcheck shell=bash
# scripts/lib/model-watch.sh — the decisions of the watch after a promotion and of its
# rollback (#2129, epic #2113; rules in ADR-0022, ADR-0025 and
# config/model-rollout-policy.yml).
#
# Every function is PURE (ADR-0004): arguments, files named in them and stdin in, stdout
# and exit status out; no network. scripts/model-watch.sh does the I/O.
# Tests: tests/test_model_watch.bats.
#
# Events this step adds to the ones in scripts/lib/model-promote.sh:
#   {step: "watch", verdict, reason, at}         one comment, edited at every evaluation
#   {step: "rollback-pr", pr, url, at}           the pull request that restores the chains
#   {step: "channel-rollback", moves: [{agent, channel, to}], at}
#   {step: "rollback-stopped", reason, at}       a person has to do (a part of) it
#   {step: "rolled-back", at}                    main and every channel are back
# As there, none of them has a `result`, `spend_usd` or top-level `pause` key.

_MW_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/model-promote.sh
source "$_MW_DIR/model-promote.sh"

# Scheduled runs start late by different amounts, so an evaluation is due this much early.
MW_SLACK_SECONDS=3600
# A single refused call is above any small percentage of a small sample. It never decides.
MW_MIN_REFUSED=2

# ── Part 1: the verdict ──────────────────────────────────────────────────────

# mw_refusal_stage <policy.json> <baseline.json> <candidate.json> <complete> <streams json>
# The refusal stage, in the shape of mo_canary_stages. Any recorded outcome other than `ok`
# counts, so an engine that starts to record errors is judged on them as well. Today only
# triage and deep calls record one, and a call that failed leaves no record at all.
# status `unmeasured`: no call of these streams recorded an outcome.
# The bars are refusal.* of the policy. The one relative to the previous default applies
# only when that had refusals: twice nothing is not a tolerance.
mw_refusal_stage() {
  jq -c --slurpfile b "$2" --slurpfile c "$3" --argjson complete "$4" --argjson streams "$5" \
    --argjson min "$MO_MIN_CALLS" --argjson few "$MW_MIN_REFUSED" '
    . as $p
    | def pct: "\(. * 1000 | round / 10)%";
      def st($x; $why): {stage: "refusal", status: $x, reason: $why, trigger: (if $x == "fail" then "refusal_or_error_rate_spike" else null end)};
    [$streams[] as $k | $b[0][$k] as $old | ($c[0][$k] // {}) as $new
     | select($old != null and $old.n >= $min and (($old.outcomes // 0) > 0 or ($new.outcomes // 0) > 0))
     | {key: $k, n: ($new.outcomes // 0), refused: ($new.refused // 0), need: ([$old.n, $p.rings.min_calls] | min),
        old: (if ($old.outcomes // 0) >= $min then $old.refused / $old.outcomes else null end)}
     | . + {rate: (if .n > 0 then .refused / .n else 0 end)}] as $all
    | [$all[] | select(.n >= .need and .refused >= $few)
       | select(.rate * 100 > $p.refusal.pause_above_absolute_pct
                or ((.old // 0) > 0 and .rate > .old * $p.refusal.pause_above_incumbent_multiplier))
       | "\(.key) refused \(.refused) of \(.n) calls (\(.rate | pct)), the previous default \(if .old == null then "was not measured" else .old | pct end)"] as $bad
    | [$all[] | select(.n < .need) | "\(.key) needs \(.need) calls"] as $thin
    | if $complete | not then st("insufficient"; "some token records could not be read")
      elif $all == [] then st("unmeasured"; "no call of these tasks records whether it was refused")
      elif $bad != [] then st("fail"; ($bad | join(", ")))
      elif $thin != [] then st("insufficient"; ($thin | join(", ")))
      else st("pass"; "within tolerance on " + ($all | map(.key) | join(", "))) end' "$1"
}

# mw_evaluate <policy.json> <baseline.json> <candidate.json> <incumbent rates>
#             <candidate rates> <complete> <streams json> [accepted triggers json]
# Judges the promoted model's real calls against the previous default's records, on the
# same bars as the ring canary plus the refusal rate. Prints {verdict, trigger, reason, stages}:
#   regression    a measure is beyond tolerance; trigger is one of pause_triggers
#   ok            every measure that exists is within tolerance
#   insufficient  otherwise. It never causes a rollback
# A trigger a person accepted, by lifting its pause, passes: that decision holds. The others count.
mw_evaluate() {
  local stages refusal decision accepted="${8:-[]}"
  stages="$(mo_canary_stages "${@:1:7}")" && refusal="$(mw_refusal_stage "$1" "$2" "$3" "$6" "$7")" || return 1
  stages="$(jq -c --argjson r "$refusal" --argjson ok "$accepted" '. + [$r]
    | map(if .status == "fail" and (.trigger | IN($ok[])) then . + {status: "pass", trigger: null, reason: "\(.reason). A person kept the model with this"} else . end)' <<<"$stages")" || return 1
  decision="$(jq -c '{required: [.[] | select(.status != "unmeasured") | .stage], stages: .}' <<<"$stages" | mo_decide)" || return 1
  jq -c --argjson s "$stages" '{verdict: {PROMOTE: "ok", PAUSE: "regression", WAIT: "insufficient"}[.decision], trigger, reason, stages: $s}
    | if .verdict == null then error("no verdict") else . end' <<<"$decision"
}

# ── Part 2: the next step ────────────────────────────────────────────────────

# mw_next   (stdin: {events: mo_rollout_events, paused, runs, now, interval_hours, days_after_stable})
# runs: does main still run the model on one of its tasks? Prints {action, reason, from?, since?, latest?}.
#   rollback  the record is paused for a regression after its merge, and that is not undone yet
#   evaluate  the interval has passed. `from` is the merge or a lifted pause: no call from
#             before it counts. `latest` is where the last interval (plus the slack) begins,
#             never before `from`. `since` is the same, or the previous evaluation (`from` when
#             there is none) if that is older, so no span of calls goes unjudged. The last interval is judged on its own,
#             so healthy history cannot hide a regression; everything since `from` counts when
#             there are too few calls. After the end of the watch one last evaluation is due when
#             the previous one predates it; it carries `until`, the end, which bounds the calls
#             `accepted`: the triggers of regressions after the merge whose pause a person lifted
#             before the rollback was done. The model was kept with those
#   wait      not due yet
#   none      nothing to watch
# A step of the pipeline after a pause shows that a person lifted that pause: the same old
# regression must not start a rollback when the label is put on again for another reason.
mw_next() {
  jq -c --argjson slack "$MW_SLACK_SECONDS" '
    . as $s | (.now | fromdateiso8601) as $now
    | def last_index(f): [$s.events | to_entries[] | select(.value | f) | .key] | last;
      def act($a; $why): {action: $a, reason: $why};
      def regression: IN("cost_beyond_tolerance", "latency_beyond_tolerance", "spike_cap_breach", "refusal_or_error_rate_spike");
    last_index(.step == "promotion-merged") as $m
    | last_index(.step == "pause") as $p
    | (if $p != null and $m != null and $p > $m then .events[$p] else null end) as $pause
    | (if $pause then .events[$p + 1:] else [] end) as $after
    | (last_index(.step == "promoted") as $d | if $d != null and $d > $m then .events[$d].at else null end) as $stable
    | ([.events[([$m, $p] | map(numbers) | max // 0):][] | select(.step == "watch") | .at] | last) as $seen
    | (if $stable != null then ($stable | fromdateiso8601) + .days_after_stable * 86400 else null end) as $end
    | ($end != null and $now >= $end) as $over
    # A finished rollback clears the list: its pause was lifted for newer models, not for this one.
    | (reduce .events[($m // -1) + 1:][] as $e ([];
        if $e.step == "rolled-back" then []
        elif $e.step == "pause" and $e.merged == true and ($e.trigger | regression) then . + [$e.trigger]
        else . end) | unique) as $accepted
    | if $m == null then act("none"; "nothing is merged")
      elif .paused then
        if $pause.merged == true
           and ($pause.trigger | regression)
           and (any($after[]; .step | IN("rolled-back", "watch", "canary", "decision")) | not)
        then act("rollback"; $pause.trigger)
        else act("none"; "it is paused") end
      elif .runs | not then act("none"; "no target task runs it any more")
      elif $over and $seen != null and ($seen | fromdateiso8601) >= $end then act("none"; "the watch is over")
      elif ($over | not) and $seen != null and $now < ($seen | fromdateiso8601) + .interval_hours * 3600 - $slack then act("wait"; "evaluated at \($seen)")
      else ([.events[$m].merged_at, $pause.at] | map(strings) | max) as $from
        # The window starts at the previous evaluation, or at `from` when there is none, if
        # that is older than one interval,
        # so a late run leaves no span of calls unjudged.
        | ([$seen // $from, ($now - .interval_hours * 3600 - $slack | todate)] | map(strings) | min) as $lo
        | act("evaluate"; (if $over then "final evaluation of the last interval" else "due" end))
          + {$from, $accepted, since: ([$from, $lo] | map(strings) | max),
             latest: ([$from, (([$now, $end] | map(numbers) | min) - .interval_hours * 3600 - $slack | todate)] | map(strings) | max)}
          + (if $over then {until: ($end | todate)} else {} end) end'
}

# mw_tasks_running <config.json> <provider> <tasks json> <model> — those of the tasks whose
# current model it is.
mw_tasks_running() {
  jq -c --arg p "$2" --argjson t "$3" --arg m "$4" '[$t[] as $k | select(.tasks[$k][$p][0] == $m) | $k]' "$1"
}

# ── Part 3: the rollback ─────────────────────────────────────────────────────

# mw_restore <config.json> <config before the promotion> <provider> <tasks json> <model>
#            <retirement json> <today>
# Prints {chains, stop}: the earlier pair of every task that still runs the model. A task
# another change has moved on is left alone. stop is why a person has to do it: a model of
# those pairs is gone or no longer offered, so restoring it would break its tasks.
mw_restore() {
  jq -nc --slurpfile now "$1" --slurpfile old "$2" --arg p "$3" --argjson t "$4" --arg m "$5" --argjson r "$6" --arg today "$7" '
    [$t[] | select($now[0].tasks[.][$p][0] == $m) | {key: ., value: $old[0].tasks[.][$p]}] as $c
    | ([$c[].value[]?] | unique) as $models
    | [$models[] | . as $id | $now[0].models[$id] as $e
       | ([$e.retirement_date, (if ($r.models // []) | index($id) then $r.deadline else null end)]
          | map(strings | select(test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$"))) | min) as $end
       | select($e == null or $e.status == "retired" or ($end != null and $end <= $today))] as $gone
    | {chains: ($c | from_entries),
       stop: (if any($c[]; (.value | type) != "array" or .value == [] or .value[0] == $m) then "the chains from before the promotion are not in the file as it was then"
              elif $gone != [] then "\($gone | map("`\(.)`") | join(", ")) of the previous chains is no longer available"
              else null end)}'
}

# mw_unavailable <current config.json> <destination config.json> <provider> <tasks json>
#                <retirement json> <today>
# Prints the models of the destination's chains on those tasks that the current catalog marks
# retired, no longer offers, or retires by today: moving a channel there would break its tasks.
mw_unavailable() {
  jq -nc --slurpfile now "$1" --slurpfile dest "$2" --arg p "$3" --argjson t "$4" --argjson r "$5" --arg today "$6" '
    # An empty provider means every provider of each task.
    [$t[] as $k | $dest[0].tasks[$k] | (if $p == "" then (.claude, .gemini, .copilot) else .[$p]? end) | arrays | .[]?] | unique as $models
    | [$models[] | . as $id | $now[0].models[$id] as $e
       | ([$e.retirement_date, (if ($r.models // []) | index($id) then $r.deadline else null end)]
          | map(strings | select(test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$"))) | min) as $end
       | select($e == null or $e.status == "retired" or ($end != null and $end <= $today))]'
}

# mw_releases <agent> <channel tag>   (stdin: git/matching-refs) — the agent's releases
# (vX.Y.Z) of the major that channel is on, newest first, one per line.
mw_releases() {
  jq -r --arg a "$1" --arg tag "$2" '
    ($tag | ltrimstr("\($a)/") | capture("^v(?<v>[0-9]+)-").v) as $major
    | [.[].ref | ltrimstr("refs/tags/") | select(startswith("\($a)/v")) | ltrimstr("\($a)/")
       | select(test("^v[0-9]+\\.[0-9]+\\.[0-9]+$") and startswith("v\($major)."))]
    | sort_by(ltrimstr("v") | split(".") | map(tonumber)) | reverse[]'
}

# ── Comment texts ────────────────────────────────────────────────────────────

# mw_watch_text <model> <incumbent> <mw_evaluate result> <candidate.json> <now> <end|"">
mw_watch_text() {
  jq -nr --arg m "$1" --arg i "$2" --argjson r "$3" --slurpfile n "$4" --arg now "$5" --arg end "$6" '
    "**Watch after the promotion: \({ok: "within tolerance", insufficient: "INSUFFICIENT"}[$r.verdict]).** Real calls of `\($m)` against those of `\($i)` before the change, as of \($now). This comment is brought up to date at every evaluation.", "",
    "| Check | Result | Detail |", "|---|---|---|",
    ($r.stages[] | "| \(.stage) | \(.status) | \(.reason) |"), "",
    "Calls so far: " + ($n[0] | to_entries | map("`\(.key)` \(.value.n)") | join(", ")) + ".",
    (if $end == "" then "The watch goes on until some days after the last channel (`post_promotion_watch` in the policy file)." else "The watch ends on \($end)." end)'
}

# mw_family_text <issue> <model> <trigger> — on another started rollout of the same tasks.
mw_family_text() {
  printf '**Paused: #%s is being rolled back.** `%s` regressed after its promotion (trigger `%s`), and this rollout has a task in common with it. What was measured against `%s` is no evidence once the previous model is back.\n\nTo resume: decide on #%s first. Then remove the label `%s` here, or close this issue.\n' \
    "$1" "$2" "$3" "$2" "$1" "$MPP_PAUSED_LABEL"
}

# mw_pr_body <model> <issue> <promotion pr> <chains json> <reason>
# The sections are the ones PR triage requires: without them it escalates to a human.
mw_pr_body() {
  jq -nr --arg m "$1" --arg n "$2" --arg pr "$3" --argjson chains "$4" --arg why "$5" '
    "## Summary", "", "Puts the chains from before #\($pr) back, in place of `\($m)`. Refs #\($n).", "",
    "| Task | Current | Fallback |", "|---|---|---|",
    ($chains | to_entries[] | "| `\(.key)` | `\(.value[0])` | \(if .value[1] then "`\(.value[1])`" else "none (one-model task)" end) |"), "",
    "## Problem", "", "`\($m)` regressed on real traffic after its promotion: \($why).", "",
    "## Risk", "", "Low: both models of every pair ran here before the promotion. The catalog entry of `\($m)` stays, so its past calls keep their price and it is not detected as new again.", "",
    "## Test plan", "", "The pipeline ran `scripts/validate-ai-engines.py` on the result. CI runs it again, with `scripts/check-model-pins.sh` and the bats suites.", "",
    "## Rollback", "", "To keep `\($m)` instead, close this pull request and remove the label `model-onboarding:paused` from #\($n).", "",
    "## Monitoring", "", "The pipeline follows #\($n) until no channel runs `\($m)` on these tasks."'
}

# mw_moves_table <moves json> — [{agent, channel, to}] as a table.
mw_moves_table() {
  jq -r '"| Agent | Channel | Release |", "|---|---|---|", (.[] | "| `\(.agent)` | `\(.channel)` | `\(.to)` |")' <<<"$1"
}
