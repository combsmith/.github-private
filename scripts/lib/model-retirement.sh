# shellcheck shell=bash
# scripts/lib/model-retirement.sh — the decisions of the retirement watcher (#2130,
# epic #2113; rules in ADR-0022, ADR-0023 and config/model-rollout-policy.yml).
#
# Every function is PURE (ADR-0004): arguments, files named in them and stdin in,
# stdout and exit status out; no network. scripts/model-detection.sh and
# scripts/model-fallback-pr.sh do the I/O. Tests: tests/test_model_retirement.bats.
#
# A model is RETIRING when the provider no longer lists it as active, or gives it a
# deprecation or retirement date (md_normalize_<provider> sets `retiring` and `retires`).
# A model without an entry in the retirement source is NOT WATCHED: an error, never "safe".
#   - A retiring CURRENT model (first of a chain) needs its successor onboarded: the
#     newest active model of the same line. Without one, a person has to choose.
#   - A retiring FALLBACK (second of a chain) is replaced by a pull request; which model
#     replaces it is decided by mc_select_chains (#2948), nowhere else.
#
# The watcher writes what it did into the hidden marker of the issue, as `retirement`:
#   {models, tasks, deadline, pause}   deadline = YYYY-MM-DD, null = none given yet
# That is how the next daily run knows there is nothing left to say.

_MR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/model-detection.sh
source "$_MR_DIR/model-detection.sh"
# shellcheck source=scripts/lib/model-chain.sh
source "$_MR_DIR/model-chain.sh"

# The marker kind of an issue about a retiring model with no successor. It is not an
# onboarding record, so it does not count as a rollout in flight.
# shellcheck disable=SC2034  # read by scripts/model-detection.sh
MR_KIND="model-retirement"

# mr_retiring <provider> <config.json> <models.json>
# Prints {retiring, unlisted, errors}: each retiring model of the provider's chains as
#   {model, line, released, retired, deadline, current: [tasks], fallback: [tasks]}
# A fallback the provider does not list is an error: it was not checked. (A current
# model that is not listed is already an error of md_detect.)
# unlisted: every model of the chains the provider does not list. None may be chosen as a
# replacement, because nothing shows that it is still active. The same goes for a model that
# is not watched, which is an error for a current model too (#2131).
mr_retiring() {
  jq -n --arg p "$1" --slurpfile cfg "$2" --slurpfile api "$3" '
    ($api[0] | INDEX(.id)) as $by_id
    | [$cfg[0].tasks | to_entries[] | .key as $task | (.value[$p] // []) | to_entries[]
       | {task: $task, model: .value, current: (.key == 0)}] as $uses
    | {
        retiring: [
          $uses | group_by(.model)[] | . as $u | $by_id[.[0].model] | select(.retiring)
          | {model: .id, line, released, retired: (.lifecycle == "retired"), deadline: .retires,
             current: [$u[] | select(.current) | .task], fallback: [$u[] | select(.current | not) | .task]}
        ],
        unlisted: [$uses[].model | select($by_id[.] == null or $by_id[.].watched == false)] | unique,
        errors: [
          $uses | map(select(.current | not)) | group_by(.model)[] | select($by_id[.[0].model] == null)
          | "\(.[0].model), the fallback of \(map(.task) | join(", ")), is not in the provider model list, so its retirement cannot be checked"
        ] + [
          $uses | group_by(.model)[] | select($by_id[.[0].model].watched == false)
          | "\(.[0].model), used by \(map(.task) | join(", ")), has no entry in the provider retirement source, so it is not watched"
        ]
      }'
}

# mr_plan <provider> <today> <min lead days> <retiring.json> <models.json> <detected.json>
# Adds what the retiring current models need to the document md_detect printed:
#   candidates  the successor of each, one entry per successor. A model that was detected
#               anyway keeps its entry, and gains the tasks of the retiring model.
#   orphans     each retiring current model without a successor.
# Both carry `retirement`, with `pause` set when a person has to look: there is no
# successor, or fewer than <min lead days> are left and the retiring model still runs
# (it is first in its chain, so the rollout has not been promoted), or the tasks run
# different models today, because a record is measured against one incumbent only.
mr_plan() {
  jq -n --arg p "$1" --arg today "$2" --argjson min "$3" \
    --slurpfile r "$4" --slurpfile api "$5" --slurpfile d "$6" '
    def day: . + "T00:00:00Z" | fromdateiso8601 / 86400;
    def union($more): . + ($more - .);
    def retirement:
      {models: map(.model), tasks: ([.[].current[]] | unique), deadline: (map(.deadline | values) | min),
       pause: (if any(.[]; .retired or (.deadline != null and (.deadline | day) - ($today | day) < $min))
               then "retirement_deadline_too_close"
               elif length > 1 then "retirement_several_incumbents" else null end)};
    $api[0] as $models | $d[0] as $detected
    | [$r[0].retiring[] | select(.current != [])
       | . as $old
       | . + {successor: ([$models[] | select(.line != null and .line == $old.line and .released != null)
                           | select(.lifecycle == "active" and (.retiring | not) and .released > ($old.released // 0))]
                          | max_by([.released, .id]) | .id? // null)}] as $all
    | [$all | map(select(.successor)) | group_by(.successor)[]
       | {provider: $p, model: .[0].successor, line: .[0].line, incumbent: .[0].model, forced: false,
          retirement: retirement} | .tasks = .retirement.tasks] as $needed
    | $detected
    | .candidates |= (map(. as $c | ([$needed[] | select(.model == $c.model)] | first) as $n
                          | if $n then .tasks |= union($n.tasks) | .incumbent //= $n.incumbent
                                       | .retirement = $n.retirement
                                       | if .incumbent != $n.incumbent then .retirement.pause //= "retirement_several_incumbents" else . end
                              else . end)
                      + [$needed[] | select(.model as $m | any($detected.candidates[]; .model == $m) | not)])
    | .orphans = [$all[] | select(.successor | not)
                  | {provider: $p, model, line, tasks: .current, incumbent: null,
                     retirement: ([.] | retirement | .pause = "retirement_without_successor")}]'
}

# mr_decide <max in flight> <decided.json> <records.json> <orphan records.json>
# After md_decide. Gives every orphan an `action` (start or exists, with `issue`), and
# every entry whose issue exists but does not say all of this yet a `link`:
#   {patch, reopen, behind, had_no_task, unpaused}   patch = what changes in the marker
# unpaused: the reason to pause is gone, as when the provider moves the date.
# There is no link when the issue already carries the models, the deadline, the tasks
# and the pause, so a person who resumes or closes it is not overruled the next day. A
# pause that ends is reported on an open issue, and is no reason to reopen a closed one.
# An open record keeps its tasks and gains the retiring ones. A closed one is reopened
# for the retiring tasks only: whatever else it was for is settled.
mr_decide() {
  jq -n --argjson max "$1" --slurpfile d "$2" --slurpfile r "$3" --slurpfile o "$4" '
    def link($records):
      . as $c
      | if .retirement == null or .action != "exists" then . else
          ([$records[] | select(.number == $c.issue)] | first) as $rec
          # an open record keeps its incumbent, which need not be the model of the new tasks
          | (if $rec.state == "open" and $rec.incumbent != null and $c.incumbent != null and $rec.incumbent != $c.incumbent
             then .retirement.pause //= "retirement_several_incumbents" else . end)
          | ($rec.retirement // {}) as $was | .retirement as $now
          | ($rec.tasks // []) as $had
          | ($now.tasks - $had) as $new
          | if ($now.models - ($was.models // [])) == [] and $was.deadline == $now.deadline
               and ($now.pause == $was.pause or ($now.pause == null and $rec.state != "open")) and $new == []
            then . else
              ($rec.state != "open") as $closed
              | (if $closed then $now.tasks else $new end) as $added
              | .link = {
                  reopen: $closed,
                  had_no_task: ($had == []),
                  unpaused: ($was.pause != null and $now.pause == null),
                  behind: [$added[] as $t
                           | [$records[] | select(.state == "open" and .provider == $c.provider and .number != $c.issue)
                              | select((.tasks // []) | index($t))]
                           | select(length >= $max) | .[].number] | unique,
                  patch: ({retirement: $now, tasks: (if $closed then $now.tasks else $had + $new end)}
                          + (if $c.incumbent != null and ($closed or $rec.incumbent == null)
                             then {incumbent: $now.models[0]} else {} end))
                }
            end
        end;
    $d[0]
    | .candidates |= map(link($r[0]))
    | .orphans = (.orphans // [])   # a forced run has no plan
    | .orphans |= map(. as $c
        | ([$o[0][] | select(.model == $c.model and .provider == $c.provider)] | sort_by(.state != "open", .number) | first) as $same
        | (if $same then . + {action: "exists", issue: $same.number} else . + {action: "start"} end)
        # an orphan is no rollout, so it never queues
        | link($o[0]) | if .link then .link.behind = [] else . end)'
}

# mr_text <entry json> <min lead days> — what the issue says about the retirement.
mr_text() {
  jq -r --arg min "$2" --arg label "$MD_LABEL:paused" '
    def code: "`\(.)`";
    def list: map(code) | join(", ");
    .retirement as $r
    | (if $r.pause == "retirement_without_successor" then
         "**Paused: no successor.** The provider lists no newer active model in the \(.line // "unnamed") line (trigger \($r.pause | code)). A person chooses what the task moves to. If a newer model of the line appears, the daily job starts its onboarding by itself. Close this issue once no chain starts with the model."
       elif $r.pause == "retirement_several_incumbents" then
         "**Paused: the tasks run different models today.** The quality gates measure the new model against one of them only, the incumbent of this issue (trigger \($r.pause | code)). If that comparison is enough for every task, remove the label \($label | code) to let the rollout go on."
       elif $r.pause then
         "**Paused: the deadline is too close.** The policy wants at least \($min) days between now and the retirement, and the successor has not been promoted (trigger \($r.pause | code)). To let the rollout go on anyway, remove the label \($label | code)."
       else empty end),
      (if $r.pause then "" else empty end),
      (if $r.deadline then "**Deadline: \($r.deadline).** " else "**Deadline: none given yet.** " end)
        + "The provider is retiring \($r.models | list), the current model of \($r.tasks | list)."
        + (if $r.deadline then " Those tasks must run another model before that date." else " The date is added here when the provider announces it." end),
      (if .link.unpaused then
         "", "The retirement no longer pauses this rollout. The label \($label | code) stays, because something else may have paused it too. If nothing did, remove it."
       else empty end),
      (if (.link.behind // []) != [] then
         "", "**Queued** behind \(.link.behind | map("#\(.)") | join(", ")), which is open for the same task."
       else empty end)' <<<"$1"
}

# mr_summary <entry json> — what the run summary adds to a candidate's line.
mr_summary() {
  jq -r '.retirement // empty
    | "; replaces \(.models | map("`\(.)`") | join(", ")), deadline \(.deadline // "not given yet")"
      + (if .pause then ", paused: \(.pause)" else "" end)' <<<"$1"
}

# mr_issue_title <orphan json>
mr_issue_title() {
  jq -r '"Model retirement: \(.model) has no successor"' <<<"$1"
}

# mr_patch_body <marker kind> <patch json>   (stdin: an issue body)
# Prints the body with the patch merged into its marker; everything else is kept.
mr_patch_body() {
  jq -Rsrj --arg kind "$1" --argjson patch "$2" '
    "<!-- \($kind)-record: (?<json>\\{[^\\n]*?\\}) -->" as $re
    | (capture($re).json | fromjson + $patch) as $new
    | sub($re; "<!-- \($kind)-record: \($new | tojson) -->")'
}

# mr_fallbacks <provider> <config.json> <retiring.json>
# retiring.json: [{model, deadline}], every retiring model of the provider's chains, and
# [{model, unlisted: true}], those the provider does not list: not replaced, never chosen.
# Prints one entry per retiring fallback still in the config:
#   {model, deadline, chains: {<task>: [current, new fallback]}, stops: [{task, stop, considered?}]}
# mc_select_chains chooses, on a copy of the config in which every retiring model has a
# retirement date, so none of them is chosen. Each task is asked alone: no current
# model changes here, so the other tasks' current models are all candidates.
mr_fallbacks() {
  local work rc=0
  work="$(mktemp)" || return 1
  _mr_fallbacks "$1" "$2" "$3" "$work" || rc=1
  rm -f "$work"
  return "$rc"
}

# _mr_fallbacks <provider> <config.json> <retiring.json> <scratch file>
_mr_fallbacks() {
  local p="$1" entries entry uses task current out rc all='[]'
  jq --slurpfile r "$3" '
    reduce $r[0][] as $m (.; if .models[$m.model] then .models[$m.model].retirement_date = ($m.deadline // "not scheduled") else . end)' \
    "$2" > "$4" || return 1
  entries="$(jq -c --arg p "$p" --slurpfile c "$2" '
    .[] | select(.unlisted | not) | .model as $m | select(any($c[0].tasks[]; .[$p][1]? == $m)) | {model, deadline, chains: {}, stops: []}' "$3")" || return 1
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    uses="$(jq -r --arg p "$p" --argjson e "$entry" '
      .tasks | to_entries[] | select(.value[$p][1]? == $e.model) | [.key, .value[$p][0]] | @tsv' "$2")" || return 1
    while IFS=$'\t' read -r task current; do
      rc=0
      out="$(mc_select_chains "$4" "$current" "$task")" || rc=$?
      [[ "$rc" -le 1 ]] || return 1
      entry="$(jq -c --argjson o "$out" --arg t "$task" '
        if $o.chains then .chains += $o.chains else .stops += [$o | {task: $t, stop, considered}] end' <<<"$entry")" || return 1
    done <<<"$uses"
    all="$(jq -c --argjson e "$entry" '. + [$e]' <<<"$all")" || return 1
  done <<<"$entries"
  printf '%s\n' "$all"
}

# mr_edit_config <provider> <config.json> <entry of mr_fallbacks, json>
# Prints the config with the entry's chains, and the model's retirement date when it has
# one. Only those lines change. When the file is not laid out one chain and one model
# field per line, the whole file is printed again by jq: same content, a larger diff.
mr_edit_config() {
  local want got
  want="$(jq -S --arg p "$1" --argjson e "$3" '
    reduce ($e.chains | to_entries[]) as $c (.; .tasks[$c.key][$p] = $c.value)
    | if $e.deadline then .models[$e.model].retirement_date = $e.deadline else . end' "$2")" || return 1
  got="$(jq -Rrs --arg p "$1" --argjson e "$3" '
    reduce (split("\n")[]) as $l ({out: [], top: "", key: ""};
      (if $l | test("^  \"[^\"]+\": \\{$") then .top = ($l | split("\"")[1]) | .key = ""
       elif $l | test("^    \"[^\"]+\": \\{$") then .key = ($l | split("\"")[1]) else . end)
      | if .top == "tasks" and $e.chains[.key] and ($l | test("^      \"\($p)\": \\[[^\\]]*\\],?$")) then
          .out += ["      \"\($p)\": [\($e.chains[.key] | map(tojson) | join(", "))]" + (if $l | endswith(",") then "," else "" end)]
        elif .top == "models" and .key == $e.model and $e.deadline and ($l | test("^      \"retirement_date\": ")) then .
        elif .top == "models" and .key == $e.model and $e.deadline and ($l | test("^      \"status\": \"[a-z]+\",$")) then
          .out += [$l, "      \"retirement_date\": \($e.deadline | tojson),"]
        else .out += [$l] end)
    | .out | join("\n") | rtrimstr("\n")' "$2")" || return 1
  if [[ "$(jq -S . <<<"$got" 2>/dev/null)" = "$want" ]]; then
    printf '%s\n' "$got"
  else
    jq --argjson want "$want" --arg p "$1" --argjson e "$3" '
      reduce ($e.chains | keys[]) as $t (.; .tasks[$t][$p] = $want.tasks[$t][$p])
      | if $e.deadline then .models[$e.model].retirement_date = $e.deadline else . end' "$2"
  fi
}
