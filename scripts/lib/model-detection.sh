# shellcheck shell=bash
# scripts/lib/model-detection.sh — the decisions of the daily model detection job
# (#2125, epic #2113; rules in ADR-0022 and config/model-rollout-policy.yml).
#
# Every function is PURE (ADR-0004): arguments, files named in them and stdin in,
# stdout and exit status out; no network and no environment. scripts/model-detection.sh
# does the I/O. Tests: tests/test_model_detection.bats.
#
# A provider's model list is first normalised to one shape, so the rest does not
# know which API it came from:
#   [{id, line, lifecycle, released, retiring, retires}]
# released = epoch seconds, null = unknown. retiring = deprecated, retired, or given a
# date for either; retires = the retirement date (YYYY-MM-DD), null = none given.
# watched = false: the provider's retirement source has no entry for the model, so nothing
# is known about its retirement (#2131). Left out when it is watched.
# Each provider has its own md_normalize_<provider> and a fetch function.
#
# "Current model" of a task: the first model of tasks.<task>.<provider> in
# config/ai-engines.json. Of a line: the newest current model among its tasks.

MD_LABEL="model-onboarding"
MD_ID_RE='^[A-Za-z0-9][A-Za-z0-9._:/@-]*$'

# md_is_model_id <text> — true for the id shape config/ai-engines.json accepts.
md_is_model_id() {
  [[ "${1:-}" =~ $MD_ID_RE ]]
}

# md_switch_on <value> — is the kill switch set? `true`, like AGENTS_PAUSED.
md_switch_on() {
  [[ "$(printf '%s' "${1:-}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')" = true ]]
}

# md_normalize_anthropic   (stdin: the pages of GET /v1/models, concatenated)
# Fails on a page with no data array, on an empty list, and on an id or line that
# could not be written safely into an issue. The API sends an epoch created_at
# when the release date is unknown; that becomes null. A retirement date that cannot
# be read fails too: it must not pass for "no retirement".
md_normalize_anthropic() {
  jq -s --arg id_re "$MD_ID_RE" '
    def released:
      if type != "string" then null else
        sub("\\.[0-9]+"; "") | sub("(?<z>[+-]00:?00)$"; "Z")
        | (capture("(?<sign>[+-])(?<h>[0-9]{2}):(?<m>[0-9]{2})$") // null) as $off
        | (if $off then sub("[+-][0-9]{2}:[0-9]{2}$"; "Z") else . end
           | try fromdateiso8601 catch null) as $t
        | if $t == null then null
          else ($t - (if $off then (if $off.sign == "-" then -1 else 1 end)
                                    * (($off.h | tonumber) * 3600 + ($off.m | tonumber) * 60) else 0 end))
               | if . > 0 then . else null end
          end
      end;
    if length == 0 or any(.[]; type != "object" or (.data | type) != "array") then
      error("not a model list") else . end
    | [.[].data[]
       | if (.id | type) != "string" or (.id | test($id_re) and (contains("\n") | not) | not) then error("unusable model id") else . end
       | if .line != null and ((.line | type) != "string" or (.line | test("^[a-z][a-z0-9_-]*$") and (contains("\n") | not) | not))
         then error("unusable line for \(.id)") else . end
       | (.retires_at | released) as $retires
       | if .retires_at != null and $retires == null then error("unusable retires_at for \(.id)") else . end
       | {id, line, lifecycle: (.lifecycle // "active"), released: (.created_at | released),
          retiring: ((.lifecycle // "active") != "active" or .deprecated_at != null or .retires_at != null),
          retires: ($retires | if . then strftime("%Y-%m-%d") else null end)}]
    | if length == 0 then error("the model list is empty") else unique_by(.id) end
  '
}

# md_lifecycle_gemini   (stdin: Google's deprecations page, Markdown with HTML tables)
# Prints [{id, released, state, shutdown}]: released and shutdown in epoch seconds, state =
#   none        "No shutdown date announced"
#   date        a shutdown date. The page calls it the earliest possible one; it is the
#               date to be ready for, so it is used as the deadline
#   rerouted    "N/A": the id answers, but another model does the work
#   unreadable  anything else
# A model can be in two sections; the row with a shutdown date wins. Fails when no table
# has the expected columns, so a changed page is never read as "nothing is retiring".
md_lifecycle_gemini() {
  jq -Rs '
    def at($f): try (strptime($f) | mktime) catch null;
    def date: if test("^[A-Z][a-z]+ [0-9]{1,2}, [0-9]{4}$") then at("%B %d, %Y")
              elif test("^[A-Z][a-z]+ [0-9]{4}$") then "1 " + . | at("%d %B %Y") else null end;
    [scan("<tr>([\\s\\S]*?)</tr>")[0]
     | [scan("<t[hd]>([\\s\\S]*?)</t[hd]>")[0] | gsub("\\s+"; " ") | gsub("^ | $"; "")]]
    | reduce .[] as $c ({on: false, tables: 0, rows: []};
        if any($c[1:3][]; test(" date$")) then
          .on = ($c[:3] == ["Model", "Release date", "Shutdown date"]) | .tables += (if .on then 1 else 0 end)
        elif .on and ($c | length) >= 3 then
          (($c[0] | capture("`(?<id>[^`]+)`").id) // null) as $id
          | ($c[2] | date) as $shutdown
          | if $id == null then . else
              .rows += [{id: $id, released: ($c[1] | date), shutdown: $shutdown,
                         state: (if $shutdown then "date" elif $c[2] == "No shutdown date announced" then "none"
                                 elif $c[2] == "N/A" then "rerouted" else "unreadable" end)}] end
        else . end)
    | if .tables == 0 or .rows == [] then error("the page has no table of models and shutdown dates") else .rows end
    | group_by(.id) | map(sort_by(.state as $s | ["date", "unreadable", "rerouted", "none"] | index($s)) | .[0])
  '
}

# md_normalize_gemini <lifecycle.json> <today> <configured ids, json>
#   (stdin: the pages of GET /v1beta/models, concatenated)
# The list says which models are offered; md_lifecycle_gemini has the dates. The line is the
# word after the version: gemini-3.8-flash is `flash`, gemini-4-carbon is `carbon`. Models
# for speech, images and the like, and the moving `-latest` names, are left out. Any other
# name without a clear line is kept, so that detection notes it. A configured model is
# always kept, also when it was shut down and is no longer listed.
md_normalize_gemini() {
  jq -s --arg id_re "$MD_ID_RE" --slurpfile page "$1" --arg today "$2" --argjson keep "$3" '
    ($today + "T00:00:00Z" | fromdateiso8601) as $now
    | ($page[0] | INDEX(.id)) as $dates
    | def line: if startswith("gemini-") | not then null else
          ltrimstr("gemini-") | sub("^[0-9]+(\\.[0-9]+)*(-|$)"; "") | sub("(^|-)preview(-[0-9-]+)?$"; "")
          | if test("^([a-z]+|flash-lite)$") then . else null end end;
      def writes_text: startswith("gemini-") and (endswith("-latest") or endswith("-customtools") | not)
        and (split("-") | any(.[]; IN("audio", "banana", "computer", "decision", "embedding", "image", "live", "omni",
                                      "robotics", "transcribe", "translate", "tts")) | not);
      def wanted: IN($keep[]) or writes_text;
      def row: . as $id | $dates[$id] as $d
        | if $d.state == "unreadable" then error("unusable shutdown date for \($id)") else . end
        | {id: $id, line: line, released: $d.released, retiring: ($d != null and $d.state != "none"),
           retires: ($d.shutdown | if . then strftime("%Y-%m-%d") else null end),
           lifecycle: (if $d == null or $d.state == "none" then "active"
                       elif $d.shutdown != null and $d.shutdown <= $now then "retired" else "deprecated" end)}
          + (if $d == null then {watched: false} else {} end);
    if length == 0 or any(.[]; type != "object" or (.models | type) != "array") then error("not a model list") else . end
    | [.[].models[]
       | if (.name | type) != "string" then error("unusable model id") else . end
       | (.name | ltrimstr("models/")) as $id
       | if ($id | test($id_re) and (contains("\n") | not) | not) then error("unusable model id") else . end
       | {id: $id, writes: ((.supportedGenerationMethods // []) | index("generateContent") != null)}] as $offered
    | if $offered == [] then error("the model list is empty") else . end
    | ([$offered[] | select(.writes or (.id | IN($keep[]))) | .id | select(wanted)]
       + [$page[0][] | select(.state == "date" and .shutdown <= $now) | .id | select(IN($keep[]))])
    | unique | map(row)'
}

# Shared jq: the tasks of provider $p with their current model as the API lists it.
# shellcheck disable=SC2016  # a jq program
_MD_JQ='
  def newest: max_by([.released, .id]);
  ($cfg[0]) as $c | ($api[0]) as $models
  | ($models | INDEX(.id)) as $by_id
  | [$c.tasks | to_entries[] | select(.value[$p] != null)
     | {task: .key, head: .value[$p][0]} | . + {api: $by_id[.head]}] as $heads
  | (if ($heads | length) == 0 then error("no task has a \($p) chain") else . end)
  | ([$heads[] | select(.api.line != null and .api.released != null)]) as $known
  | ($heads - $known) as $unresolved
  | def current($line): [$known[].api | select(.line == $line)] | newest;
    def tasks_on($id): [$heads[] | select(.head == $id) | .task];
'

# md_detect <provider> <config.json> <models.json>
# Prints {candidates, notes, errors}. A candidate is
#   {provider, model, line, tasks, incumbent, forced}
# at most one per line: active, not retiring (#2130), not in the catalog, released
# after the line's current model. A line with no task here is compared with its newest configured
# model, if any; its candidate has no tasks and a null incumbent.
# A chain head the API does not describe is an error: its line cannot be compared,
# and must not be reported as "nothing new" or taken for a line with no task.
md_detect() {
  jq -n --arg p "$1" --slurpfile cfg "$2" --slurpfile api "$3" "$_MD_JQ"'
    def task_line:
      . as $task | [$known[] | select(.task == $task) | .api.line] | first // null;
    def might_affect_line($line):
      . as $head | [$heads[] | select(.head == $head.head) | .task] as $tasks
      | if ($tasks[] | select((task_line // null) as $tl | $tl == $line or $tl == null) | length) > 0 then true else false end;
    [$models[] | select(.lifecycle == "active" and (.retiring | not)) | select(.id as $id | $c.models | has($id) | not)] as $new
    | {
        candidates: [
          $new | map(select(.line != null and .released != null)) | group_by(.line)[]
          | .[0].line as $line | current($line) as $cur
          | select(([$unresolved[].api.line | select(. == $line)] | length) == 0)
          | select($cur != null or ([$unresolved[] | select(.api.line == null) | select(might_affect_line($line))] | length) == 0)
          | (if $cur != null then $cur.released
             else ([$models[] | select(.line == $line and .released != null)
                    | select(.id as $id | $c.models | has($id)) | .released] | max // 0) end) as $since
          | map(select(.released > $since)) | select(length > 0) | newest
          | {provider: $p, model: .id, line: $line,
             tasks: (if $cur then tasks_on($cur.id) else [] end),
             incumbent: ($cur.id // null), forced: false}
        ],
        notes: [
          $new[] | select(.line == null or .released == null)
          | "`\(.id)` is active and not configured, but the API gives it no "
            + (if .line == null then "line" else "release date" end) + ", so it was not compared."
        ],
        errors: [
          $unresolved | group_by(.head)[]
          | "\(.[0].head), the current model of \(map(.task) | join(", ")), is "
            + (if .[0].api == null then "not in the provider model list"
               else "listed without a line or a release date" end)
            + ", so new models of its line cannot be detected"
        ]
      }'
}

# md_forced <provider> <config.json> <models.json> <model> [incumbent]
# Same output as md_detect, for the one model a maintainer named: the "is it new"
# rules do not apply. The tasks are those the incumbent (default: the current model
# of the model's line) runs; when the model has already replaced the incumbent,
# they are the ones the model itself runs (the acceptance re-run, #2132).
md_forced() {
  jq -n --arg p "$1" --slurpfile cfg "$2" --slurpfile api "$3" --arg m "$4" --arg inc "${5:-}" "$_MD_JQ"'
    def refuse($why): {candidates: [], notes: [], errors: [$why]};
    $by_id[$m] as $model
    | if $model == null or $model.lifecycle == "retired" then
        refuse("\($m) is not a model the provider offers")
      elif $inc != "" and $by_id[$inc] == null then
        refuse("the incumbent \($inc) is not in the provider model list")
      elif $inc == $m then
        refuse("\($m) cannot be its own incumbent")
      else
        current($model.line) as $cur
        | (if $inc != "" then $inc else ($cur.id // null) end) as $incumbent
        | (if $incumbent == null then []
           else tasks_on($incumbent) | if length == 0 then tasks_on($m) else . end end) as $tasks
        | if $incumbent == $m then
            refuse("\($m) is already the current model of its line; name the incumbent to compare it with")
          elif $incumbent == null
             and ([$unresolved[] | select(.api.line == null or .api.line == $model.line)] | length) > 0 then
            refuse("the current model of the line of \($m) could not be determined; name the incumbent")
          elif $incumbent != null and ($tasks | length) == 0 then
            refuse("the incumbent \($incumbent) is not the current model of any task")
          else
            {candidates: [{provider: $p, model: $m, line: $model.line, tasks: $tasks,
                           incumbent: $incumbent, forced: true}], notes: [], errors: []}
          end
      end'
}

# md_record_marker <candidate json> — the hidden line that makes an issue the
# record of one model. The model id in it is the key. `retirement` is there when a
# retiring model waits for this one (scripts/lib/model-retirement.sh). The kind is
# model-onboarding unless a second argument names another.
md_record_marker() {
  printf '<!-- %s-record: %s -->\n' "${2:-$MD_LABEL}" \
    "$(jq -c '{provider, model, line, tasks, incumbent} + (if .retirement then {retirement} else {} end)' <<<"$1")"
}

# md_records [marker kind]   (stdin: a JSON array of REST issues, any state)
# Prints the onboarding records among them: [{number, state, provider, model, tasks, …}],
# or the records of another marker kind (see md_record_marker).
# An issue without a marker is not a record. A marker that cannot be read fails
# the call and names the issue: skipping it would open a second record.
md_records() {
  jq -c --arg label "${1:-$MD_LABEL}" '
    [.[] | select(.pull_request == null)
     | {number, state: (.state | ascii_downcase)} as $issue
     | (.body // "") | select(contains("<!-- \($label)-record:"))
     | ((try (capture("<!-- \($label)-record: (?<json>\\{[^\\n]*?\\}) -->") | .json | fromjson)
         catch null) // null)
     | if type == "object" and (.model | type) == "string" and (.provider | type) == "string"
       then . + $issue
       else error("issue #\($issue.number) has a damaged \($label)-record marker; repair it")
       end]'
}

# md_decide <max in flight> <detected.json> <records.json>
# Prints the detected document with an `action` on every candidate:
#   exists      a record for the model exists, open or closed (`issue`)
#   queue       a task already has <max> open records (`behind`: their numbers)
#   needs-task  no task runs the line: the maintainer chooses one
#   start       otherwise
# The policy counts rollouts per (family, tier). A tier has one chain per
# provider, so two open records on one task are always the same slot.
md_decide() {
  jq -n --argjson max "$1" --slurpfile d "$2" --slurpfile r "$3" '
    $r[0] as $records | $d[0]
    | .candidates |= map(
        . as $c
        | ([$records[] | select(.model == $c.model and .provider == $c.provider)]
           | sort_by(.state != "open", .number) | first) as $same
        | [$records[] | select(.state == "open" and .provider == $c.provider)] as $open
        | [$c.tasks[] as $t | [$open[] | select((.tasks // []) | index($t))]
           | select(length >= $max) | .[].number] as $behind
        | . + (if $same then {action: "exists", issue: $same.number}
               elif ($c.tasks | length) == 0 then {action: "needs-task"}
               elif ($behind | length) > 0 then {action: "queue", behind: ($behind | unique)}
               else {action: "start"} end))'
}

# md_labels <action> — the labels of a new record, one per line.
md_labels() {
  printf '%s\n' "$MD_LABEL"
  case "$1" in
    queue)      printf '%s:queued\n' "$MD_LABEL" ;;
    needs-task) printf '%s:needs-task\n' "$MD_LABEL" ;;
  esac
}

# md_issue_title <candidate json>
md_issue_title() {
  jq -r '"Model onboarding: \(.model)"' <<<"$1"
}

# md_issue_body <decided candidate json> <detected at> <override var> <override value>
md_issue_body() {
  local override
  # The value goes into inline code on a public issue: one line, no backticks.
  override="$(printf '%s' "${4:-}" | tr '\n\r' '  ' | tr -d '`' | tr -s ' ')"
  jq -r --arg at "$2" --arg var "$3" --arg override "$override" '
    def code: "`\(.)`";
    (if .action == "queue" then
       "**Queued.** " + (.behind | map("#\(.)") | join(", ")) + " is already open for the same task, and only so many rollouts may be in flight per family and tier (`config/model-rollout-policy.yml`). This one has not started."
     elif .action == "needs-task" then
       "**Paused: choose a task.** No task here runs the \(.line // "unnamed") line. A maintainer decides whether one should, and which. Close this issue if none should."
     elif .retirement.pause then "**Detected.** The rollout waits for a person."
     else "**Detected.** The rollout can start." end),
    "",
    "| | |", "|---|---|",
    "| Model | \(.model | code) |",
    "| Provider | \(.provider) |",
    "| Line | \(.line // "none given by the provider") |",
    "| Target tasks | \(if (.tasks | length) > 0 then (.tasks | map(code) | join(", ")) else "none yet" end) |",
    "| Incumbent | \(if .incumbent then (.incumbent | code) else "none" end) |",
    (if .retirement then "| Deadline | \(.retirement.deadline // "none given yet") |" else empty end),
    "| Detected at | \($at) |",
    "| Started by | \(if .forced then "a maintainer (forced onboarding)" else "daily detection" end) |",
    (if ($override | gsub(" "; "")) != "" then
       "",
       "**Override in force.** The variable \($var | code) is set to \($override | code). It wins over `config/ai-engines.json` for the tasks it names, so a change to the file has no effect on them until it is removed."
     else empty end),
    "",
    "This issue is the audit trail of the rollout: later stages add their results here. The rules are in ADR-0022. Keep the hidden line below; it is how the daily job knows this model already has a record."
  ' <<<"$1" || return 1
  printf '\n%s\n' "$(md_record_marker "$1")"
}

# md_summary_line <decided candidate json> [issue number] — one summary bullet.
md_summary_line() {
  jq -r --arg n "${2:-}" '
    "- `\(.model)` (\(.line // "no line")): "
    + (if .action == "exists" then "already recorded in #\(.issue)"
       elif .action == "queue" then "opened #\($n), queued behind " + (.behind | map("#\(.)") | join(", "))
       elif .action == "needs-task" then "opened #\($n), paused: no task runs this line"
       else "opened #\($n) for " + (.tasks | join(", ")) + ", incumbent `\(.incumbent)`" end)
  ' <<<"$1"
}
