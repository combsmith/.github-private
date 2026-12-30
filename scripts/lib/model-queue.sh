# shellcheck shell=bash
# scripts/lib/model-queue.sh — which queued onboarding records start (#2128 AC 7 to 9,
# epic #2113; the in-flight limit is concurrency in config/model-rollout-policy.yml).
#
# Every function is PURE (ADR-0004): arguments, files named in them and stdin in, stdout
# and exit status out; no network. scripts/model-promote.sh does the I/O.
# Tests: tests/test_model_promote.bats.

_MQU_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/model-price-pr.sh
source "$_MQU_DIR/model-price-pr.sh"

# mqu_records   (stdin: a JSON array of REST issues, any state)
# md_records, with {queued, paused} from the labels.
mqu_records() {
  local issues records
  issues="$(cat)"
  records="$(md_records <<<"$issues")" || return 1
  jq -c --argjson r "$records" --arg l "$MD_LABEL" --arg paused "$MPP_PAUSED_LABEL" '
    (map({key: (.number | tostring), value: [.labels[]?.name]}) | from_entries) as $labels
    | $r | map($labels[.number | tostring] as $n
        | . + {queued: (($n | index("\($l):queued")) != null), paused: (($n | index($paused)) != null)})' <<<"$issues"
}

# mqu_recheck <config.json> <models.json> <record json>
# Works the record out again from today's config and model list, with md_detect. Prints
# {number, action, reason, released, record}. action:
#   start       still newer than its line's current model; record holds today's facts
#   needs-task  the same, but no task runs the line any more
#   superseded  not offered any more, on its way out itself, or no longer newer
#   error       the comparison could not be made: the record must stay queued
# A record that replaces a retiring model (#2130) keeps the tasks that model still runs,
# whatever line they are on, and starts for them even when it is not newer in its own line.
mqu_recheck() {
  local m p model line detected
  p="$(jq -r .provider <<<"$3")"; m="$(jq -r .model <<<"$3")"
  model="$(jq -c --arg m "$m" '[.[] | select(.id == $m)][0]' "$2")" || return 1
  line="$(jq -r '.line // ""' <<<"$model")"
  if [[ "$(jq -r 'if .retiring then "retiring" else .lifecycle // "gone" end' <<<"$model")" != active ]]; then
    detected='{"candidates":[],"errors":[],"gone":true}'
  elif [[ -z "$line" || "$(jq -r .released <<<"$model")" = null ]]; then
    detected='{"candidates":[],"errors":["the provider gives no line or release date for the model"]}'
  else
    # md_detect prints the newest model of a line that is not catalogued. Show it this one
    # alone: other uncatalogued models of the line go, and this one leaves the catalog.
    detected="$(md_detect "$p" <(jq --arg m "$m" 'del(.models[$m])' "$1") \
      <(jq --arg m "$m" --arg line "$line" --slurpfile c "$1" \
        '[.[] | select(.id == $m or .line != $line or (.id as $id | $c[0].models | has($id)))]' "$2"))" || return 1
  fi
  jq -nc --argjson d "$detected" --argjson old "$3" --argjson model "$model" --slurpfile cfg "$1" '
    ([$d.candidates[] | select(.model == $old.model)][0]) as $c
    | [$old.retirement.tasks[]? | . as $t | $cfg[0].tasks[$t][$old.provider][0] | select(IN($old.retirement.models[])) | {task: $t, model: .}] as $waiting
    | {number: $old.number, released: $model.released}
      + if ($d.gone | not) and $waiting != [] then
          {action: "start", reason: null,
           record: {provider: $old.provider, model: $old.model, line: $old.line,
                    tasks: (($c.tasks // []) + (($waiting | map(.task)) - ($c.tasks // []))),
                    incumbent: ($c.incumbent // $waiting[0].model), retirement: $old.retirement}}
        elif $c != null then
          {action: (if $c.tasks == [] then "needs-task" else "start" end), reason: null,
           record: ($c | {provider, model, line, tasks, incumbent})}
        elif $d.gone then {action: "superseded", reason: "the provider no longer offers it as an active model, or is retiring it", record: null}
        elif $d.errors != [] then {action: "error", reason: ($d.errors | join("; ")), record: null}
        else {action: "superseded", reason: "it is not newer than the current model of its line", record: null} end'
}

# mqu_plan <max in flight>   (stdin: {records: mqu_records output, rechecked: [mqu_recheck output]})
# Prints what to do with each rechecked record: [{number, do, reason, record}].
#   start | needs-task | supersede | stay | error
# In one line only the newest can go on, and when one of the line could not be rechecked
# nothing of it does. A record is held back by an open STARTED record on one of its tasks
# (a paused one is started too), and by a paused record, open or closed, on one of them.
# Records that are still queued hold nothing back. Older issues go first.
mqu_plan() {
  jq -c --argjson max "$1" '
    .records as $all | .rechecked as $re
    | def meta($n): $all[] | select(.number == $n);
      def same_line($a): [$re[] | select(meta(.number) as $x | meta($a) as $y | $x.provider == $y.provider and $x.line == $y.line)];
    reduce ($re | sort_by(.number)[]) as $r ({out: [], started: [$all[] | select(.state == "open" and (.queued | not))]};
      (meta($r.number)) as $rec
      | same_line($r.number) as $peers
      | ([$peers[] | select(.action == "start" or .action == "needs-task")] | max_by([.released, .record.model])) as $newest
      | . as $s
      | ([$r.record.tasks[]? as $t | [$s.started[] | select(.provider == $rec.provider and ((.tasks // []) | index($t)))]
          | select(length >= $max) | .[].number] | unique) as $behind
      | ([$all[] | select(.paused and .number != $r.number and .provider == $rec.provider)
          | select(any((.tasks // [])[]; IN($r.record.tasks[]?))) | .number] | unique) as $stopped
      | def refs: map("#\(.)") | join(", ");
        (if $r.action == "error" then {do: "error", reason: $r.reason}
         elif $r.action == "superseded" then {do: "supersede", reason: $r.reason}
         elif any($peers[]; .action == "error") then {do: "stay", reason: "another queued model of its line could not be checked"}
         elif $newest.number != $r.number then {do: "supersede", reason: "#\($newest.number) is a newer model of the same line"}
         elif $rec.paused then {do: "stay", reason: "it is paused"}
         elif $r.action == "needs-task" then {do: "needs-task", reason: "no task runs its line any more"}
         elif $stopped != [] then {do: "stay", reason: "\($stopped | refs) on the same task waits for a human"}
         elif $behind != [] then {do: "stay", reason: "\($behind | refs) is still in flight on the same task"}
         else {do: "start", reason: null} end) as $do
      | .out += [{number: $r.number, record: $r.record} + $do]
      | if $do.do == "start" then .started += [$r.record + {number: $r.number}] else . end)
    | .out'
}

# mqu_body <record json> <start|needs-task>   (stdin: the issue body)
# The body with its first line, the table and the hidden marker brought up to date.
# Everything else stays. Fails when the result does not hold exactly that record.
mqu_body() {
  local out marker got want
  marker="$(md_record_marker "$1")" || return 1
  out="$(jq -Rrs --argjson r "$1" --arg act "$2" --arg marker "$marker" --arg l "$MD_LABEL" '
    def code: "`\(.)`";
    gsub("\r"; "") | rtrimstr("\n") | split("\n")
    | map(if startswith("**Queued.**") then
            (if $act == "start" then "**Started after waiting.** Its tasks and incumbent were worked out again."
             else "**Paused: choose a task.** No task here runs the \($r.line) line any more. A maintainer decides whether one should, and which. Close this issue if none should." end)
          elif startswith("| Line |") then "| Line | \($r.line) |"
          elif startswith("| Target tasks |") then "| Target tasks | \(if $r.tasks == [] then "none yet" else ($r.tasks | map(code) | join(", ")) end) |"
          elif startswith("| Incumbent |") then "| Incumbent | \(if $r.incumbent then ($r.incumbent | code) else "none" end) |"
          elif startswith("<!-- \($l)-record:") then $marker
          else . end)
    | join("\n")')" || return 1
  got="$(jq -n --arg b "$out" '[{number: 1, state: "open", body: $b}]' | md_records | jq -cS '.[0] | del(.number, .state)')" || return 1
  want="$(jq -cS '{provider, model, line, tasks, incumbent} + (if .retirement then {retirement} else {} end)' <<<"$1")"
  [[ "$got" = "$want" ]] || { echo "mqu_body: the issue has no marker to update" >&2; return 1; }
  printf '%s\n' "$out"
}
