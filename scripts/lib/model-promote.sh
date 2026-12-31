# shellcheck shell=bash
# scripts/lib/model-promote.sh — the decisions of the promotion step of model onboarding
# (#2128, epic #2113; rules in ADR-0022, ADR-0023 and config/model-rollout-policy.yml).
#
# Every function is PURE (ADR-0004): arguments, files named in them and stdin in, stdout
# and exit status out; no network. scripts/model-promote.sh does the I/O.
# Tests: tests/test_model_promote.bats.
#
# A STAGE result is {stage, status, trigger, reason}. status: pass | fail | insufficient.
# trigger, on a fail, is one of pause_triggers in the policy file.
#
# Events this step adds to the ones in scripts/lib/model-gates.sh:
#   {step: "stage", stage, status, trigger, reason, at, baseline?}   baseline: on "cost"
#   {step: "decision", decision, reason}         written only when it changed
#   {step: "promotion-pr", pr, url, at}
#   {step: "promotion-merged", pr, sha, at}
#   {step: "ring", agent, channel, at}           a channel now holds the change
#   {step: "canary", agent, channel, status, at}
#   {step: "pause", trigger, merged, at}
#   {step: "resumed", at}                        the first run after a pause that followed the
#                                                merge was lifted, when a `next` lacks the change
#   {step: "promoted", at}
# None of them has a `result`, `spend_usd` or top-level `pause` key: mg_next reads those.

_MO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/model-gates.sh
source "$_MO_DIR/model-gates.sh"

# The fewest calls a figure is computed from, as in scripts/canary_report.sh.
MO_MIN_CALLS=5

# ── Part 1: the decision ─────────────────────────────────────────────────────

# mo_decide   (stdin: {required: [stage name], stages: [stage result]})
# Prints {decision: PROMOTE|PAUSE|WAIT, trigger, reason}.
#   PAUSE    any stage failed, required or not, whatever the others say
#   PROMOTE  every required stage passed
#   WAIT     otherwise: a stage that is missing, insufficient or unknown never passes
mo_decide() {
  jq -c '
    .stages as $stages | .required as $required
    | [$stages[] | select(.status == "fail")] as $bad
    | [$required[] as $r | select(any($stages[]; .stage == $r and .status == "pass") | not) | $r] as $open
    | [$required[] as $r | select(any($stages[]; .stage == $r and .status != "pass")) | $r] as $unsure
    | if $bad != [] then
        {decision: "PAUSE", trigger: ($bad[0].trigger // error("a failed stage names no trigger")),
         reason: ($bad | map("\(.stage): \(.reason)") | join("; "))}
      elif ($required | length) == 0 then {decision: "WAIT", trigger: null, reason: "no stage was asked for"}
      elif ($open + $unsure) != [] then
        {decision: "WAIT", trigger: null,
         reason: ([($open + $unsure) | unique[] as $o
                   | "\($o): " + ([$stages[] | select(.stage == $o and .status != "pass") | .reason] | first // "no result yet")] | join("; "))}
      else {decision: "PROMOTE", trigger: null, reason: "every stage passed"} end'
}

# mo_required <routing: true|false> — the stages before the pull request.
mo_required() {
  jq -nc --argjson r "$1" '["pricing", "preflight", "quality"] + (if $r then ["shadow"] else [] end) + ["cost"]'
}

# mo_stage <stage> <status> <reason> [trigger] — one stage result.
mo_stage() {
  jq -nc --arg s "$1" --arg st "$2" --arg r "$3" --arg t "${4:-}" \
    '{stage: $s, status: $st, reason: $r, trigger: (if $t == "" then null else $t end)}'
}

# mo_rollout_events <incumbent> <tasks json>   (stdin: the events of a record)
# The events with everything that belongs to another rollout of the same record turned
# into {step: "earlier", was, spend_usd}. A retirement (#2130) can reopen a finished record
# for other tasks or against another incumbent: its old pull request, merge and channel
# results say nothing about the new one. As in mg_next, a gate result counts for every
# rollout against the same incumbent, and what was spent is never forgotten. Pauses stay:
# they mark what no longer counts.
mo_rollout_events() {
  jq -c --arg i "$1" --argjson t "$2" '
    ([to_entries[] | select(.value.step == "promoted" and (.value.incumbent != $i or ($t - (.value.tasks // [])) != [])) | .key] | last // -1) as $finished
    | to_entries | map(.key as $k | .value
        | if .step == "pause" then .
          elif .incumbent != $i or ($k <= $finished and (.step | test("^(ab-|shadow-|gates-)") | not))
          then {step: "earlier", was: .step, spend_usd} else . end)'
}

# mo_gates_passed <events.json> <tasks json> — did the gates pass for all of these tasks?
mo_gates_passed() {
  jq -e --argjson t "$2" 'any(.[]; .step == "gates-passed" and ($t - (.tasks // [])) == [])' "$1" >/dev/null
}

# mo_gate_stages <events.json> <tasks json> [incumbent] — the quality and shadow stages, from what
# model-gates.sh recorded. As in mg_next, a result from before the last pause no longer
# counts against the model, and only `gates-passed` for all of these tasks says that
# everything asked for has passed. <incumbent> is given for a provider without a shadow
# (#2131): there a lifted "shadow" pause against it is a person's acceptance of the A/B alone.
mo_gate_stages() {
  jq -c --argjson t "$2" --arg i "${3:-}" '
    ([to_entries[] | select(.value.step == "pause") | .key] | last // -1) as $p
    | .[$p + 1:] as $new
    | any(.[]; .step == "gates-passed" and ($t - (.tasks // [])) == []) as $done
    | ([$new[] | select(.step == "ab-result")] | last) as $ab
    | ([.[] | select(.step == "shadow-result")] | last) as $sh
    | ([$new[] | select(.step == "shadow-result")] | last) as $newsh
    | ($i != "" and any(.[]; .step == "pause" and .about == "shadow" and .incumbent == $i)) as $accepted
    | [ (if $ab.result == "regression" then {status: "fail", trigger: "holdout_regression", reason: $ab.reason}
         elif $done then {status: "pass", trigger: null, reason: "the held-out A/B passed"}
         else {status: "insufficient", trigger: null, reason: "the quality gates have not finished"} end + {stage: "quality"}),
        (if $newsh.result == "regression" then {status: "fail", trigger: "shadow_regression", reason: $newsh.reason}
         elif $newsh.result == "refusal" then {status: "fail", trigger: "refusal_or_error_rate_spike", reason: $newsh.reason}
         elif $done and $sh.result == "pass" then {status: "pass", trigger: null, reason: $sh.reason}
         elif $done and $accepted then {status: "pass", trigger: null, reason: "a person accepted the held-out A/B without a shadow, which this provider does not have"}
         else {status: "insufficient", trigger: null, reason: "no passing shadow window"} end + {stage: "shadow"}) ]' "$1"
}

# mo_preflight_stage <model> <report.json|""> — the preflight stage, from the artifact of
# scripts/model-preflight.sh.
mo_preflight_stage() {
  local report=null
  [[ -z "${2:-}" ]] || report="$(jq -c 'select(type == "object")' "$2" 2>/dev/null)" || report=null
  jq -nc --arg m "$1" --argjson r "${report:-null}" '
    def s($st; $why; $t): {stage: "preflight", status: $st, trigger: $t, reason: $why};
    if $r == null then s("insufficient"; "no preflight report was found"; null)
    elif $r.candidate != $m then s("insufficient"; "the preflight report is for another model"; null)
    else $r.checks as $c
      | [$c.liveness, $c.headroom, $c.effort[]?, $c.triage | .status] as $probes
      | ($c.compatibility.mismatches // []) as $mm
      | if any($mm[]; .name == "data_retention") then
          s("fail"; ([$mm[] | select(.name == "data_retention") | .detail] | first); "data_retention_not_acceptable")
        elif $c.compatibility.status == "MISMATCH" then
          s("fail"; ($mm | map(.detail) | join(", ")); "compatibility_mismatch")
        elif any($probes[]; . == "FAIL" or . == "REFUSAL") or $r.overall == "fail" then
          s("fail"; "a liveness, effort or triage probe failed"; "liveness_or_probe_failure")
        elif $r.overall == "pass" then s("pass"; "every probe passed"; null)
        else s("insufficient"; "the probes were inconclusive; a manual run of model-ab.yml for this model probes it again"; null) end
    end'
}

# ── Real traffic: cost and latency ───────────────────────────────────────────

# mo_traffic <policy.json> <tasks json> [agent] — the "<agent>/<token tier>" streams that
# run those tasks, or only that agent's.
mo_traffic() {
  jq -c --argjson t "$2" --arg a "${3:-}" '
    .rings.traffic_by_task as $by
    | if ($t | length) == 0 or any($t[]; $by[.] == null) then error("a target task has no traffic stream") else . end
    | [$t[] | $by[.][]] | unique | map(select($a == "" or startswith($a + "/")))' "$1"
}

# mo_agents <streams json> — the agents behind them.
mo_agents() { jq -c 'map(split("/")[0]) | unique' <<<"$1"; }

# mo_stats <model> <streams json> <since> <until>   (stdin: canary_annotate rows)
# Prints {<stream>: {n, tokens: {in, cr, cw, out}, large, timed, p50, p95, outcomes, refused,
# days: [{n, timed, tokens, p50}]}}, with every stream present. Percentiles are nearest-rank.
# outcomes: calls that recorded one; refused: those of them that were not `ok` (#2129).
mo_stats() {
  jq -Rnc --arg m "$1" --argjson streams "$2" --arg since "$3" --arg until "$4" '
    def pct($q): sort | if length == 0 then null else .[((length * $q | ceil) - 1)] end;
    def sums: {in: (map(.in) | add // 0), cr: (map(.cr) | add // 0), cw: (map(.cw) | add // 0), out: (map(.out) | add // 0)};
    def core: [.[] | .ms | numbers] as $ms | {n: length, tokens: sums, timed: ($ms | length), p50: ($ms | pct(0.5))};
    [inputs | split("\t") | select(.[3] == $m and .[0] >= $since and .[0] < $until)
     | {day: .[0][:10], key: "\(.[1])/\(.[2])", in: (.[4] | tonumber), cr: (.[5] | tonumber), cw: (.[6] | tonumber),
        out: (.[7] | tonumber), ms: (if .[9] == "" then null else (.[9] | tonumber) end), large: ((.[13] | tonumber) > 0), outcome: (.[16] // "")}] as $rows
    | [$streams[] as $k | [$rows[] | select(.key == $k)]
       | {key: $k, value: (core + {large: (map(select(.large)) | length), outcomes: (map(select(.outcome != "")) | length),
                                   refused: (map(select(.outcome | IN("", "ok") | not)) | length), p95: ([.[].ms | numbers] | pct(0.95)),
                                   days: (group_by(.day) | map(core))})}]
    | from_entries'
}

# Shared jq. Rates are "input cache_read cache_write output", the base price in USD per
# MTok, so the higher price of a large prompt never decides (large_prompts.gate). The record
# itself still counts: it sums a whole run, so leaving it out would drop the long runs.
# shellcheck disable=SC2016  # a jq program
_MO_JQ='
  def rates: split(" ") | map(tonumber) | if length == 4 then . else error("a model has no price") end;
  # what the model that made the calls costs: a retirement can replace several models at once
  def paid($inc): if .rates then (.rates | rates) else $inc end;
  def usd($r): (.tokens.in * $r[0] + .tokens.cr * $r[1] + .tokens.cw * $r[2] + .tokens.out * $r[3]) / 1000000 / .n;
  def rise($new; $old): if $old > 0 then ($new / $old - 1) * 100 elif $new > 0 then 1e9 else 0 end;
  def show: "\(. * 10 | round / 10)%";
  def st($s; $x; $why; $t): {stage: $s, status: $x, reason: $why, trigger: (if $x == "fail" then $t else null end)};
'

# mo_cost_stage <policy.json> <baseline.json> <incumbent rates> <candidate rates> <complete>
# The cost evidence before promotion: the incumbent's own calls, priced under both models.
mo_cost_stage() {
  jq -c --slurpfile b "$2" --arg inc "$3" --arg cand "$4" --argjson complete "$5" --argjson min "$MO_MIN_CALLS" "$_MO_JQ"'
    .cost.max_increase_pct as $max | ($inc | rates) as $i | ($cand | rates) as $c
    | [$b[0] | to_entries[] | select(.value.n >= $min) | {key, up: (.value as $v | rise($v | usd($c); $v | usd(paid($i))))}] as $all
    | [$all[] | select(.up > $max + 1e-9)] as $bad
    | if $complete | not then st("cost"; "insufficient"; "some token records could not be read"; null)
      elif $all == [] then st("cost"; "insufficient"; "the incumbent has too few recorded calls to price"; null)
      elif $bad != [] then
        st("cost"; "fail"; ($bad | map("\(.key) would cost \(.up | show) more per call") | join(", ")) + ", the policy accepts \($max)%"; "cost_beyond_tolerance")
      else st("cost"; "pass"; ($all | map("\(.key) \(.up | show)") | join(", ")) + " per call against the incumbent"; null) end' "$1"
}

# mo_canary_stages <policy.json> <baseline.json> <candidate.json> <incumbent rates>
#                  <candidate rates> <complete> <streams json>
# Judges the candidate'\''s real calls so far. Prints the stages cost, latency and spike.
# A stream needs as many calls as the incumbent made in the baseline window, but no more
# than rings.min_calls. One where the incumbent made fewer than MO_MIN_CALLS is not judged.
# spike: a single day at more than rings.spike_cap_multiplier times the incumbent, which
# needs only MO_MIN_CALLS that day, so it stops a bad model before the sample is full.
mo_canary_stages() {
  jq -c --slurpfile b "$2" --slurpfile c "$3" --arg inc "$4" --arg cand "$5" --argjson complete "$6" \
    --argjson streams "$7" --argjson min "$MO_MIN_CALLS" "$_MO_JQ"'
    . as $p | ($inc | rates) as $i | ($cand | rates) as $r
    | [$streams[] as $k | $b[0][$k] as $old | $c[0][$k] as $new | select($old != null and $old.n >= $min)
       | {key: $k, old: $old, new: ($new // {n: 0, timed: 0, days: []}), need: ([$old.n, $p.rings.min_calls] | min)}
       | . + {cost: (.old | usd(paid($i)))}] as $all
    | def judge($s; $t; f; g):
        [$all[] | select(f | not)] as $thin
        | [$all[] | select(f) | . as $x | g | select(.up > .max + 1e-9) | "\($x.key) \(.what) is \(.up | show) up, the policy accepts \(.max)%"] as $bad
        | if $complete | not then st($s; "insufficient"; "some token records could not be read"; null)
          elif $bad != [] then st($s; "fail"; ($bad | join(", ")); $t)
          elif $all == [] then st($s; "insufficient"; "the incumbent left no traffic to compare with"; null)
          elif $thin != [] then st($s; "insufficient"; ($thin | map("\(.key) needs \(.need) calls") | join(", ")); null)
          else st($s; "pass"; "within tolerance on " + ($all | map(.key) | join(", ")); null) end;
      [ judge("cost"; "cost_beyond_tolerance"; .new.n >= .need;
          {what: "cost per call", up: rise(.new | usd($r); .cost), max: $p.cost.max_increase_pct}),
        judge("latency"; "latency_beyond_tolerance"; .new.timed >= .need and .old.timed >= $min;
          ({what: "p50 latency", up: rise(.new.p50; .old.p50), max: $p.latency.p50_max_increase_pct},
           {what: "p95 latency", up: rise(.new.p95; .old.p95), max: $p.latency.p95_max_increase_pct})),
        ($p.rings.spike_cap_multiplier as $x
         | [$all[] | . as $s | .new.days[]
            | select((.n >= $min and usd($r) > $s.cost * $x)
                     or (.timed >= $min and $s.old.timed >= $min and .p50 > $s.old.p50 * $x)) | $s.key] as $bad
         | if $complete | not then st("spike"; "insufficient"; "some token records could not be read"; null)
           elif $bad != [] then st("spike"; "fail"; "\($bad | unique | join(", ")) had a day above \($x) times the incumbent"; "spike_cap_breach")
           elif $all == [] then st("spike"; "insufficient"; "the incumbent left no traffic to compare with"; null)
           else st("spike"; "pass"; "no day above \($x) times the incumbent"; null) end) ]' "$1"
}

# ── Part 2: the chain change ─────────────────────────────────────────────────

# mo_rate_group <config.json> <model> [provider]   (stdin: the provider's rate-limits page, Markdown)
# Prints the model's rate_limit_group. Models in one table row share a limit, so it is
# the group of a catalogued model in the same row, or a new one named after this model.
# Fails when the model is in no row, in rows that disagree, or when the row's catalogued
# models do not have one group between them. Google limits every Gemini model on its own
# (#2131), so there the group is the model itself, as long as the page still says that.
mo_rate_group() {
  if [[ "${3:-claude}" = gemini ]]; then
    jq -Rrs --slurpfile cfg "$1" --arg m "$2" '
      if gsub("\\s+"; " ") | contains("Limits vary depending on the specific model being used") | not then
        error("the rate-limits page no longer says that each model has its own limit")
      elif any($cfg[0].models | to_entries[]; .key != $m and .value.rate_limit_group == $m) then
        error("the group \($m) is already used by another model")
      else $m end'
    return
  fi
  jq -Rrs --slurpfile cfg "$1" --arg m "$2" '
    def stem: sub("^claude-"; "") | sub("-[0-9]{8}$"; "");
    # does the row entry (sonnet-5-6, or opus-4-x for a whole major) name this stem?
    def names($s): . == $s or (endswith("-x") and (rtrimstr("x") as $pre | ($s | startswith($pre)) and ($s | ltrimstr($pre) | test("^[0-9]+$"))));
    ($cfg[0].models | to_entries | map(select(.value.provider == "claude") | {stem: (.key | stem), id: .key, group: .value.rate_limit_group})) as $known
    | ($m | stem) as $s
    | [split("\n")[] | gsub("^\\s+|\\s+$"; "") | select(test("^\\| Claude [A-Z]"))
       | split("|") | select(length == 6) | .[1]
       | gsub("<sup>[^<]*</sup>"; "") | split(" and |, "; null)
       | map(gsub("^\\s+|\\s+$"; "") | ltrimstr("Claude ") | ascii_downcase | gsub("[ .]"; "-")) | sort]
    | map(select(any(.[]; names($s)))) | unique
    | if length != 1 then error("\($m) is not in exactly one row of the rate-limits page") else .[0] end
    | . as $row
    | ([$known[] | select(.id != $m) | select(.stem as $k | any($row[]; names($k))) | .group] | unique) as $groups
    | if ($groups | length) == 1 and $groups[0] != null then $groups[0]
      elif ($groups | length) > 0 then error("the catalogued models that share a limit with \($m) do not have one group")
      else ($s | capture("^(?<f>[a-z]+)-(?<v>[0-9]+(-[0-9]+)*)$") | "\(.f)-\(.v | gsub("-"; "."))") as $new
        | if any($known[]; .id != $m and .group == $new) then error("the group \($new) is already used by a model with another limit") else $new end end'
}

# mo_catalog_entry <provider> <group> <issue> [status] — the catalog entry of a promoted
# model, active unless a status is given (mv_catalog_status).
mo_catalog_entry() {
  jq -nc --arg p "$1" --arg g "$2" --arg n "$3" --arg s "${4:-active}" \
    '{provider: $p, status: $s, rate_limit_group: $g, notes: ["Added by model onboarding (#\($n))."]}'
}

# mo_with_model <config.json> <model> <entry json> — the config with the model in the
# catalog. An entry that is already there is kept.
mo_with_model() {
  jq --arg m "$2" --argjson e "$3" '.models[$m] //= $e' "$1"
}

# mo_edit_config <config.json> <model> <provider> <entry json> <chains json>
# Prints the config text with the chains set and the model catalogued, every other line
# as it was: a reformatted file would hide the change from its reviewer. Fails unless the
# result parses to exactly that change.
mo_edit_config() {
  local out want got
  out="$(jq -Rrs --slurpfile cfg "$1" --arg m "$2" --arg p "$3" --argjson e "$4" --argjson chains "$5" '
    def list: "[" + (map(tojson) | join(", ")) + "]";
    ($cfg[0].models | has($m)) as $listed
    | rtrimstr("\n") | split("\n")
    | reduce .[] as $l ({task: null, out: []};
        ($l | capture("^    \"(?<t>[a-z]+)\": \\{$").t // null) as $t
        | (if $t != null then .task = $t elif ($l | test("^    \\}")) then .task = null else . end)
        | if ($l | test("^  \"models\": \\{$")) and ($listed | not) then
            .out += [$l, "    \($m | tojson): {",
                     "      \"provider\": \($e.provider | tojson),", "      \"status\": \($e.status | tojson),",
                     "      \"rate_limit_group\": \($e.rate_limit_group | tojson),", "      \"notes\": \($e.notes | list)", "    },"]
          elif .task != null and $chains[.task] != null and ($l | startswith("      \($p | tojson): [")) then
            .out += ["      \($p | tojson): \($chains[.task] | list)" + (if ($l | endswith(",")) then "," else "" end)]
          else .out += [$l] end)
    | .out | join("\n")' "$1")" || return 1
  want="$(mo_with_model "$1" "$2" "$4" | jq -cS --arg p "$3" --argjson chains "$5" \
    'reduce ($chains | to_entries[]) as $c (.; .tasks[$c.key][$p] = $c.value)')" || return 1
  got="$(jq -cS . <<<"$out")" || return 1
  [[ "$got" = "$want" ]] || { echo "mo_edit_config: the edited text is not the wanted change" >&2; return 1; }
  printf '%s\n' "$out"
}

# mo_current <config.json> <provider> <tasks json> <model> <incumbent> [retirement json]
# What the target tasks run now: `incumbent` (all of them, so the evidence applies),
# `model` (all of them already), or `other`. A task a retirement brought in may run any of
# the retiring models: such a record is paused until a person accepts the evidence against
# the one incumbent for every task (retirement_several_incumbents, #2130).
mo_current() {
  jq -r --arg p "$2" --argjson t "$3" --arg m "$4" --arg i "$5" --argjson r "${6:-{\}}" '
    [$t[] as $k | .tasks[$k][$p][0] | {model: ., ok: (. == $i or ((. as $h | ($r.models // []) | index($h)) != null and (($r.tasks // []) | index($k)) != null))}]
    | if all(.[]; .ok) then "incumbent" elif all(.[]; .model == $m) then "model" else "other" end' "$1"
}

# mo_running <config.json> <provider> <tasks json> <incumbent> — [{model, tasks}] of the
# models the tasks run now, the incumbent last.
mo_running() {
  jq -c --arg p "$2" --argjson t "$3" --arg i "$4" '
    [$t[] as $k | {task: $k, model: .tasks[$k][$p][0]}] | group_by(.model)
    | map({model: .[0].model, tasks: map(.task)}) | sort_by(.model == $i)' "$1"
}

# ── Part 3: the rings ────────────────────────────────────────────────────────

# mo_rings <canary-rings.json> <host repo> <agents json>
# Prints [{agent, channels (in order), confirm (channels a maintainer must confirm)}] and
# fails on an agent the registry does not describe for this repository.
mo_rings() {
  jq -c --arg host "$2" --argjson agents "$3" '
    .agents as $all
    | [$agents[] as $a | $all[$a] as $r
       | if $r == null or $r.host != $host or ($r.rings | length) == 0 then error("\($a) has no rings for \($host)") else . end
       | {agent: $a, channels: ($r.rings | sort_by(.order) | map(.channel)),
          confirm: [$r.gate.transitions // {} | to_entries[] | select(.value.require_confirmation == true) | .key | split("->")[1]]}]' "$1"
}

# mo_channel_tag <agent> <channel>   (stdin: git/matching-refs) — the channel's tag: the
# one of the highest major. Empty when there is none.
mo_channel_tag() {
  jq -r --arg a "$1" --arg c "$2" '
    [.[].ref | capture("^refs/tags/(?<tag>(?<a>.+)/v(?<v>[0-9]+)-(?<c>[a-z0-9]+))$") | select(.a == $a and .c == $c)]
    | max_by(.v | tonumber) | .tag // empty'
}

# mo_channel_tags <agent> <channel>   (stdin: git/matching-refs) — every tag of the channel,
# one per major, highest major first. Empty when there is none.
mo_channel_tags() {
  jq -r --arg a "$1" --arg c "$2" '
    [.[].ref | capture("^refs/tags/(?<tag>(?<a>.+)/v(?<v>[0-9]+)-(?<c>[a-z0-9]+))$") | select(.a == $a and .c == $c)]
    | sort_by(.v | tonumber) | reverse[] | .tag'
}

# mo_sweep_start   (stdin: the events of a record with a merged promotion)
# Prints {from, resume}. from: the time the sweeps for `next` count from: the merge, or the
# last `resumed` after it. resume: a pause followed that, so in a run of the record (which is
# then no longer paused) the count has to start again, with a new `resumed` (#3194).
mo_sweep_start() {
  jq -c '
    def last_index(f): [to_entries[] | select(.value | f) | .key] | last;
    .[last_index(.step == "promotion-merged"):]
    | last_index(.step == "resumed") as $r | last_index(.step == "pause") as $p
    | {from: (if $r != null then .[$r].at else .[0].merged_at end), resume: ($p != null and $p > ($r // 0))}'
}

# mo_watch   (stdin: {agents: [mo_rings entry + {on: [channels that hold the change]}], sweeps, max_sweeps, events})
# Prints {arrived: [{agent, channel}], judge: [{agent, channel}], lost: [agent], finished, reason}.
#   arrived  a channel that holds the change and has no `ring` event yet
#   judge    the furthest channel of each agent, until its canary has passed there
#   lost     agents whose `next` still lacks the change after max_sweeps sweeps (see mo_sweep_start)
#   finished every agent is on its last channel, and passed there
mo_watch() {
  jq -c '
    .events as $ev | .sweeps as $sweeps | .max_sweeps as $max
    | [.agents[] | . as $a | [.channels[] | select(IN($a.on[]))] as $on | . + {on: $on, at: ($on | last), end: ($a.channels | last)}
       | . as $s | . + {passed: (.at != null and any($ev[]; .step == "canary" and .agent == $s.agent and .channel == $s.at and .status == "pass"))}
       | . + {after: (if .at == null then .channels[0] else .channels[(.at as $x | .channels | index($x)) + 1] end)}] as $agents
    | {arrived: [$agents[] | .agent as $n | .on[] as $c | select(any($ev[]; .step == "ring" and .agent == $n and .channel == $c) | not) | {agent: $n, channel: $c}],
       judge: [$agents[] | select(.at != null and (.passed | not)) | {agent, channel: .at}],
       lost: [$agents[] | select(.at == null and $sweeps >= $max) | .agent],
       finished: ($agents != [] and all($agents[]; .at == .end and .passed)),
       reason: ([$agents[] | select((.at == .end and .passed) | not)
                 | if .at == null then "\(.agent) waits for its next release"
                   elif .at == .end then "\(.agent) is on \(.at), and its traffic there is not judged yet"
                   else "\(.agent) is on \(.at)" + (if (.after as $n | .confirm | index($n)) then ", and \(.after) needs a maintainer'\''s confirmation in the Release Manager" else ", next is \(.after)" end) end]
                | join("; "))}'
}

# ── Comment texts ────────────────────────────────────────────────────────────

# mo_stage_text <stage json>
mo_stage_text() {
  jq -r '"**Promotion check, \(.stage): \({pass: "pass", fail: "FAIL", insufficient: "INSUFFICIENT"}[.status]).** \(.reason)."' <<<"$1"
}

# mo_canary_text <agent> <channel> <model> <stages json> <candidate.json>
mo_canary_text() {
  jq -nr --arg a "$1" --arg c "$2" --arg m "$3" --argjson s "$4" --slurpfile n "$5" '
    "**Canary of `\($a)` on `\($c)`.** Real calls of `\($m)` against the incumbent'\''s before the change.", "",
    "| Check | Result | Detail |", "|---|---|---|",
    ($s[] | "| \(.stage) | \(.status) | \(.reason) |"), "",
    ($n[0] | to_entries[] | select(.key | startswith($a + "/"))
     | "`\(.key)`: \(.value.n) calls" + (if .value.large > 0 then ", \(.value.large) of them over the large-prompt threshold (judged at the base price)" else "" end) + ".")'
}

# mo_pause_text <trigger> <reason> <model> <merged pr|"">
mo_pause_text() {
  mg_pause_text "$1" "$2" "$3"
  [[ -z "$4" ]] || printf '\n**The change is already merged** (#%s). The watch after promotion (#2129) rolls back a regression in cost, latency, refusals or a spike, when the variable `MODEL_ONBOARDING_WATCH` is `true`: it opens a pull request that restores the previous chains, and has the channels rolled back. For any other trigger, or when it is off, a maintainer reverts #%s, and rolls the channels back with the Release Manager. To keep the model, close that pull request before you remove the label.\n' "$4" "$4"
}

# mo_pr_body <model> <incumbent> <issue> <chains json> <stages json>
# The sections are the ones PR triage requires: without them it escalates to a human.
mo_pr_body() {
  jq -nr --arg m "$1" --arg i "$2" --arg n "$3" --argjson chains "$4" --argjson s "$5" '
    "## Summary", "", "Makes `\($m)` the current model of " + ($chains | keys | map("`\(.)`") | join(", ")) + ", in place of `\($i)`. Refs #\($n).", "",
    "| Task | Current | Fallback |", "|---|---|---|",
    ($chains | to_entries[] | "| `\(.key)` | `\(.value[0])` | \(if .value[1] then "`\(.value[1])`" else "none (one-model task)" end) |"), "",
    "## Problem", "", "A newer model of this line passed every promotion check, recorded on #\($n):", "",
    ($s[] | select(.status == "pass") | "- **\(.stage):** \(.reason)"), "",
    "## Risk", "",
    "Medium: it changes which model the agents run. It reaches consumers ring by ring. The workflows that run from `main` get it on merge (accepted in ADR-0022). The ET baseline and the eval judge do not change.", "",
    "## Test plan", "", "The pipeline ran `scripts/validate-ai-engines.py` on the result. CI runs it again, with `scripts/check-model-pins.sh` and the bats suites.", "",
    "## Rollback", "", "Revert this pull request: the previous pair comes back.", "",
    "## Monitoring", "", "The pipeline compares cost and latency on real traffic at every ring, and pauses on #\($n) beyond the policy'\''s tolerances."'
}
