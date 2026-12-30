#!/usr/bin/env bats
# Tests for the daily model detection job (#2125, epic #2113):
#   scripts/lib/model-detection.sh  the pure functions
#   scripts/model-detection.sh      the I/O around them, with `curl` and `gh` stubbed
#   .github/workflows/model-detection.yml  the wiring the script depends on
#
# The model list and the engine config are fixtures, so a real chain edit never
# changes a result here.
#
# Run with: bats tests/test_model_detection.bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  SCRIPT="$ROOT/scripts/model-detection.sh"
  WORKFLOW="$ROOT/.github/workflows/model-detection.yml"
  # shellcheck source=scripts/lib/model-detection.sh
  source "$ROOT/scripts/lib/model-detection.sh"

  T="$BATS_TEST_TMPDIR"
  cat > "$T/config.json" <<'JSON'
{
  "models": {
    "claude-haiku-4-5-20251001": {}, "claude-sonnet-5-5": {}, "claude-sonnet-5": {},
    "claude-opus-5-5": {}, "claude-opus-4-8": {}, "claude-fable-5-2": {}, "gemini-x": {}
  },
  "tasks": {
    "triage": {"claude": ["claude-haiku-4-5-20251001", "claude-sonnet-5-5"], "gemini": ["gemini-x"]},
    "deep":   {"claude": ["claude-opus-5-5", "claude-opus-4-8"]},
    "audit":  {"claude": ["claude-opus-5-5", "claude-opus-4-8"]},
    "action": {"claude": ["claude-sonnet-5-5", "claude-sonnet-5"]},
    "single": {"claude": ["claude-opus-5-5"]},
    "duck":   {"claude": ["claude-sonnet-5-5"]},
    "fable":  {"claude": ["claude-fable-5-2"]}
  }
}
JSON
  # What the API lists when nothing is new: every configured model, plus older active
  # models that are not in the catalog (Opus 4.5, Sonnet 4.6).
  : > "$T/rows"
  _model claude-fable-5-2 fable 2026-11-20T00:00:00Z
  _model claude-sonnet-5-5 sonnet 2026-09-28T00:00:00Z
  _model claude-opus-5-5 opus 2026-09-21T00:00:00Z
  _model claude-opus-4-8 opus 2026-05-01T00:00:00Z
  _model claude-sonnet-5 sonnet 2026-06-01T00:00:00Z
  _model claude-sonnet-4-6 sonnet 2026-02-01T00:00:00Z
  _model claude-opus-4-5-20251101 opus 2025-11-24T00:00:00Z
  _model claude-haiku-4-5-20251001 haiku 2025-10-15T00:00:00Z
  echo '[]' > "$T/issues.json"
}

# _model <id> <line|null> <created_at> [lifecycle] — add a model to the API fixture.
_model() {
  jq -cn --arg id "$1" --arg line "$2" --arg at "$3" --arg lc "${4:-active}" \
    '{type: "model", id: $id, line: (if $line == "null" then null else $line end),
      created_at: $at, lifecycle: $lc, deprecated_at: null, retires_at: null, capabilities: {}}' >> "$T/rows"
}

# _drop <id> — remove a model from the API fixture.
_drop() {
  jq -c --arg id "$1" 'select(.id != $id)' "$T/rows" > "$T/rows.new"
  mv "$T/rows.new" "$T/rows"
}

# _record <number> <state> <model> <tasks json> — add an onboarding issue.
_record() {
  local body
  body="$(md_record_marker "$(jq -cn --arg m "$3" --argjson t "$4" \
    '{provider: "claude", model: $m, line: "opus", tasks: $t, incumbent: "x", state: "started"}')")"
  jq --argjson n "$1" --arg s "$2" --arg b "Edited by hand. $body" \
    '. + [{number: $n, state: $s, body: $b}]' "$T/issues.json" > "$T/issues.new"
  mv "$T/issues.new" "$T/issues.json"
}

_page() { jq -s '{data: ., has_more: false, last_id: (last.id // null)}' "$T/rows"; }

# _detect — normalise the fixture and run the diff.
_detect() {
  _page | md_normalize_anthropic > "$T/models.json"
  md_detect claude "$T/config.json" "$T/models.json"
}

# _decide [max] — diff, then apply the records.
_decide() {
  _detect > "$T/detected.json"
  md_records < "$T/issues.json" > "$T/records.json"
  md_decide "${1:-1}" "$T/detected.json" "$T/records.json"
}

# ── Diff ─────────────────────────────────────────────────────────────────────

@test "diff: configured and older active models are not new" {
  run _detect
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.candidates, .errors]' <<<"$output")" = '[[],[]]' ]
}

@test "diff: a newer model of a line targets every task that runs the line's current model" {
  _model claude-opus-5-6 opus 2026-12-21T00:00:00Z
  run _detect
  [ "$(jq -c '.candidates | map([.model, .line, .tasks, .incumbent])' <<<"$output")" = \
    '[["claude-opus-5-6","opus",["deep","audit","single"],"claude-opus-5-5"]]' ]
}

@test "diff: two new models in one line onboard only the newest" {
  _model claude-opus-5-6 opus 2026-12-21T00:00:00Z
  _model claude-opus-5-7 opus 2026-12-24T00:00:00Z
  run _detect
  [ "$(jq -c '.candidates | map(.model)' <<<"$output")" = '["claude-opus-5-7"]' ]
}

@test "diff: new models in two lines are both onboarded" {
  _model claude-opus-5-6 opus 2026-12-21T00:00:00Z
  _model claude-sonnet-5-6 sonnet 2026-12-10T00:00:00Z
  run _detect
  [ "$(jq -c '.candidates | map(.model) | sort' <<<"$output")" = '["claude-opus-5-6","claude-sonnet-5-6"]' ]
}

@test "diff: the line comes from the API field, not the id" {
  _model claude-opus-9 sonnet 2026-12-21T00:00:00Z
  run _detect
  [ "$(jq -c '.candidates | map([.line, .tasks])' <<<"$output")" = '[["sonnet",["action","duck"]]]' ]
}

@test "diff: a newer model that is not active is ignored" {
  _model claude-opus-5-6 opus 2026-12-21T00:00:00Z deprecated
  run _detect
  [ "$(jq -c .candidates <<<"$output")" = '[]' ]
}

@test "diff: when tasks of a line differ, only the ones on its newest head are targeted" {
  jq '.tasks.audit.claude = ["claude-opus-4-8"]' "$T/config.json" > "$T/c" && mv "$T/c" "$T/config.json"
  _model claude-opus-5-6 opus 2026-12-21T00:00:00Z
  run _detect
  [ "$(jq -c '.candidates[0].tasks' <<<"$output")" = '["deep","single"]' ]
}

@test "diff: a line with no task gives its newest model once, with no task or incumbent" {
  _model claude-mythos-1 mythos 2026-08-01T00:00:00Z
  _model claude-mythos-2 mythos 2026-12-01T00:00:00Z
  run _detect
  [ "$(jq -c '.candidates | map([.model, .tasks, .incumbent])' <<<"$output")" = '[["claude-mythos-2",[],null]]' ]
}

@test "diff: a chain head the API does not list is an error, and other lines still work" {
  _drop claude-haiku-4-5-20251001
  _model claude-haiku-5-5 haiku 2026-10-07T00:00:00Z
  _model claude-opus-5-6 opus 2026-12-21T00:00:00Z
  run _detect
  # haiku must not be mistaken for a line with no task here
  [ "$(jq -c '.candidates | map(.model)' <<<"$output")" = '["claude-opus-5-6"]' ]
  [[ "$(jq -r '.errors[]' <<<"$output")" == *"claude-haiku-4-5-20251001"*"triage"* ]]
}

@test "diff: a head with an unknown (epoch) release date is an error, not an endless list of new models" {
  _drop claude-opus-5-5
  _model claude-opus-5-5 opus 1970-01-01T00:00:00Z
  run _detect
  [ "$(jq -c .candidates <<<"$output")" = '[]' ]
  [[ "$(jq -r '.errors[]' <<<"$output")" == *"claude-opus-5-5"* ]]
}

@test "diff: an active model with no line, or no known date, is noted and not onboarded" {
  _model claude-odd null 2026-12-21T00:00:00Z
  _model claude-undated opus 1970-01-01T00:00:00Z
  run _detect
  [ "$(jq -c .candidates <<<"$output")" = '[]' ]
  [ "$(jq '.notes | length' <<<"$output")" -eq 2 ]
}

@test "diff: a line is skipped when any of its heads is unresolved, even if another head is known" {
  jq '.tasks.audit.claude = ["claude-opus-undated"]' "$T/config.json" > "$T/c" && mv "$T/c" "$T/config.json"
  _model claude-opus-undated opus 1970-01-01T00:00:00Z
  _model claude-opus-5-6 opus 2026-12-21T00:00:00Z
  run _detect
  [ "$(jq -c .candidates <<<"$output")" = '[]' ]
  [[ "$(jq -r '.errors[]' <<<"$output")" == *"claude-opus-undated"* ]]
}

@test "diff: an unresolved head of another line does not hide a new model of a line with no task" {
  jq '.tasks.audit.claude = ["claude-haiku-undated"]' "$T/config.json" > "$T/c" && mv "$T/c" "$T/config.json"
  _model claude-haiku-undated haiku 1970-01-01T00:00:00Z
  _model claude-mythos-1 mythos 2026-12-21T00:00:00Z
  run _detect
  [ "$(jq -r '.candidates[].model' <<<"$output")" = claude-mythos-1 ]
  [[ "$(jq -r '.errors[]' <<<"$output")" == *"claude-haiku-undated"* ]]
}

@test "normalise: a nonzero RFC3339 offset is the same instant as Z" {
  run md_normalize_anthropic <<<'{"data":[{"id":"a","line":"opus","created_at":"2026-12-21T01:00:00+01:00"},{"id":"b","line":"opus","created_at":"2026-12-20T19:00:00-05:00"},{"id":"c","line":"opus","created_at":"2026-12-21T00:00:00Z"}]}'
  [ "$status" -eq 0 ]
  [ "$(jq -c 'map(.released) | unique | length' <<<"$output")" -eq 1 ]
  [ "$(jq '.[0].released' <<<"$output")" -eq 1797811200 ]
}

@test "normalise: fractional seconds are read, and a malformed list fails" {
  run md_normalize_anthropic <<<'{"data":[{"id":"m","line":"opus","created_at":"2026-12-21T01:02:03.456Z"}]}'
  [ "$status" -eq 0 ]
  [ "$(jq '.[0].released' <<<"$output")" -eq 1797814923 ]
  for bad in '{"error":"x"}' '{"data":[]}' '{"data":[{"id":"a --> b"}]}' '{"data":[{"id":"m\n"}]}' '{"data":[{"id":"m","line":"<x>"}]}' '{"data":[{"id":"m","line":"opus\n"}]}' 'nope' ''; do
    run md_normalize_anthropic <<<"$bad"
    [ "$status" -ne 0 ] || { echo "accepted: $bad"; return 1; }
  done
}

# ── Forced onboarding ────────────────────────────────────────────────────────

_forced() {
  _page | md_normalize_anthropic > "$T/models.json"
  md_forced claude "$T/config.json" "$T/models.json" "$1" "${2:-}"
}

@test "forced: an older model is accepted against its line's current model" {
  run _forced claude-opus-4-5-20251101
  [ "$(jq -c '.candidates | map([.tasks, .incumbent, .forced])' <<<"$output")" = \
    '[[["deep","audit","single"],"claude-opus-5-5",true]]' ]
}

@test "forced: an incumbent already replaced by the model targets the model's own tasks (#2132)" {
  _model claude-haiku-5-5 haiku 2026-10-07T00:00:00Z
  jq '.tasks.triage.claude[0] = "claude-haiku-5-5"' "$T/config.json" > "$T/c" && mv "$T/c" "$T/config.json"
  run _forced claude-haiku-5-5 claude-haiku-4-5-20251001
  [ "$(jq -c '.candidates | map([.tasks, .incumbent])' <<<"$output")" = \
    '[[["triage"],"claude-haiku-4-5-20251001"]]' ]
}

@test "forced: refuses an unlisted model, an idle incumbent, and the current model with no incumbent" {
  local args
  for args in "claude-nope" "claude-opus-4-5-20251101 claude-opus-4-8" "claude-opus-5-5" "claude-opus-5-5 claude-opus-5-5"; do
    # shellcheck disable=SC2086  # two words on purpose
    run _forced $args
    [ "$(jq -c '[(.candidates | length), (.errors | length)]' <<<"$output")" = '[0,1]' ] \
      || { echo "$args: $output"; return 1; }
  done
}

@test "forced: an unresolved head of another line does not block a model of a line with no task" {
  jq '.tasks.audit.claude = ["claude-haiku-undated"]' "$T/config.json" > "$T/c" && mv "$T/c" "$T/config.json"
  _model claude-haiku-undated haiku 1970-01-01T00:00:00Z
  _model claude-mythos-1 mythos 2026-12-21T00:00:00Z
  run _forced claude-mythos-1
  [ "$(jq -c '[(.candidates | map([.model, .tasks, .incumbent])), .errors]' <<<"$output")" = \
    '[[["claude-mythos-1",[],null]],[]]' ]
}

# ── Records and queueing ─────────────────────────────────────────────────────

@test "records: an existing record, open or closed, is found and not duplicated" {
  _model claude-opus-5-6 opus 2026-12-21T00:00:00Z
  local state
  for state in open closed; do
    echo '[]' > "$T/issues.json"
    _record 41 "$state" claude-opus-5-6 '["deep"]'
    run _decide
    [ "$(jq -c '.candidates | map([.action, .issue])' <<<"$output")" = '[["exists",41]]' ]
  done
}

@test "records: the key is the whole model id" {
  _model claude-opus-5-6 opus 2026-12-21T00:00:00Z
  _record 41 closed claude-opus-5-60 '["deep"]'
  run _decide
  [ "$(jq -r '.candidates[0].action' <<<"$output")" = start ]
}

@test "records: pull requests and issues without a marker are not records" {
  run md_records <<<'[{"number":1,"state":"open","body":null},{"number":2,"state":"open","body":"no marker"},{"number":3,"state":"open","pull_request":{},"body":"<!-- model-onboarding-record: {oops -->"}]'
  [ "$status" -eq 0 ]
  [ "$output" = '[]' ]
}

@test "records: a damaged marker, open or closed, fails and names the issue" {
  local marker body
  for marker in '{oops' '{oops}' '{"model":"m"}' '{"provider":"anthropic","model":7}'; do
    body="<!-- model-onboarding-record: $marker -->"
    run md_records <<<"$(jq -n --arg b "$body" '[{number:41,state:"closed",body:$b}]')"
    [ "$status" -ne 0 ]
    [[ "$output" == *"issue #41 has a damaged"* ]]
  done
}

@test "queue: an open record on a shared task queues the newer model behind it" {
  _model claude-opus-5-7 opus 2026-12-24T00:00:00Z
  _record 41 open claude-opus-5-6 '["deep","audit"]'
  run _decide
  [ "$(jq -c '.candidates | map([.action, .behind])' <<<"$output")" = '[["queue",[41]]]' ]
}

@test "queue: a closed record, or one on other tasks, does not queue" {
  _model claude-opus-5-7 opus 2026-12-24T00:00:00Z
  _record 41 closed claude-opus-5-6 '["deep"]'
  _record 42 open claude-haiku-5-5 '["triage"]'
  run _decide
  [ "$(jq -r '.candidates[0].action' <<<"$output")" = start ]
}

@test "queue: the limit is the policy's, counted per task" {
  _model claude-opus-5-7 opus 2026-12-24T00:00:00Z
  _record 41 open claude-opus-5-5x '["deep"]'
  _record 42 open claude-opus-5-6 '["audit"]'
  run _decide 2
  [ "$(jq -r '.candidates[0].action' <<<"$output")" = start ]
}

@test "queue: a model with no task waits for the maintainer to choose one" {
  _model claude-mythos-1 mythos 2026-08-01T00:00:00Z
  _record 41 open claude-opus-5-6 '["deep"]'
  run _decide
  [ "$(jq -r '.candidates[0].action' <<<"$output")" = needs-task ]
}

# ── The script, with curl and gh stubbed ─────────────────────────────────────

# _stubs — curl serves $T/page<N>.json (page 1 unless after_id is set) with the
# status in $T/http; gh logs its calls, lists $T/issues.json and saves issue bodies.
_stubs() {
  mkdir -p "$T/bin"
  export T CURL_LOG="$T/curl.log" GH_LOG="$T/gh.log"
  : > "$CURL_LOG"; : > "$GH_LOG"
  echo 200 > "$T/http"
  _page > "$T/page1.json"
  cat > "$T/bin/curl" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$CURL_LOG"
out="" page=1
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    -H) case "$2" in @*) cat "${2#@}" >> "$T/headers" ;; esac; shift ;;
    *after_id=*) page=2 ;;
  esac
  shift
done
cp "$T/page$page.json" "$out"
cat "$T/http"
SH
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
case "$1 $2" in
  "api "*) [ ! -e "$T/gh-list-fails" ] || exit 1; jq -c '[.]' "$T/issues.json" ;;
  "issue create")
    [ ! -e "$T/gh-create-fails" ] || exit 1
    while [ $# -gt 0 ]; do [ "$1" != --body-file ] || cat "$2" >> "$T/bodies"; shift; done
    echo "https://github.com/o/r/issues/77" ;;
esac
SH
  chmod +x "$T/bin/curl" "$T/bin/gh"
  export PATH="$T/bin:$PATH" AI_ENGINES_CONFIG="$T/config.json" GITHUB_REPOSITORY=o/r \
    GITHUB_STEP_SUMMARY="$T/summary.md" ANTHROPIC_API_KEY=sk-test-key KILL_SWITCH_VALUE="" \
    MODEL_ID="" INCUMBENT="" AI_MODELS_CLAUDE=""
}

@test "script: opens one labelled record and names the model, tasks and incumbent" {
  _model claude-opus-5-6 opus 2026-12-21T00:00:00Z
  _stubs
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^issue create' "$GH_LOG")" -eq 1 ]
  grep -q '^issue create .*--label model-onboarding ' "$GH_LOG"
  grep -q 'claude-opus-5-5' "$T/bodies"
  # the body it wrote is read back as the record of that model
  jq -Rs '[{number: 77, state: "open", body: .}]' "$T/bodies" > "$T/issues.json"
  run bash -c 'source "$1"; md_records < "$2"' _ "$ROOT/scripts/lib/model-detection.sh" "$T/issues.json"
  [ "$(jq -c 'map([.model, .line, .tasks, .state])' <<<"$output")" = \
    '[["claude-opus-5-6","opus",["deep","audit","single"],"open"]]' ]
  # and a second run opens nothing
  : > "$GH_LOG"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  ! grep -q '^issue create' "$GH_LOG" || false
  grep -q '#77' "$T/summary.md"
}

@test "script: a queued record and a no-task record carry their own label" {
  _model claude-opus-5-7 opus 2026-12-24T00:00:00Z
  _model claude-mythos-1 mythos 2026-08-01T00:00:00Z
  _record 41 open claude-opus-5-6 '["deep"]'
  _stubs
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -q '^issue create .*--label model-onboarding:queued' "$GH_LOG"
  grep -q '^issue create .*--label model-onboarding:needs-task' "$GH_LOG"
  grep -q 'Queued.*#41' "$T/bodies"
}

@test "script: nothing new says so and opens nothing" {
  _stubs
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qi 'no new models' "$T/summary.md"
  ! grep -q '^issue create' "$GH_LOG" || false
}

@test "script: the kill switch stops it before any call, forced or not" {
  _model claude-opus-5-6 opus 2026-12-21T00:00:00Z
  _stubs
  KILL_SWITCH_VALUE=true MODEL_ID=claude-opus-5-6 run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$CURL_LOG" ]
  [ ! -s "$GH_LOG" ]
  grep -q 'MODEL_ROLLOUT_PAUSED' "$T/summary.md"
}

@test "script: the kill-switch name comes from the policy file" {
  _stubs
  sed 's/MODEL_ROLLOUT_PAUSED/OTHER_SWITCH/' "$ROOT/config/model-rollout-policy.yml" > "$T/policy.yml"
  MODEL_ROLLOUT_POLICY="$T/policy.yml" run bash "$SCRIPT" policy
  [ "$output" = "kill_switch=OTHER_SWITCH" ]
  echo 'version: 1' > "$T/policy.yml"
  MODEL_ROLLOUT_POLICY="$T/policy.yml" run bash "$SCRIPT" policy
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"* ]]
}

@test "script: a refused call fails, names the secret and never says 'no new models'" {
  _stubs
  local code
  for code in 401 403; do
    echo "$code" > "$T/http"
    echo '{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}' > "$T/page1.json"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error::"*"ANTHROPIC_API_KEY"* ]]
    [[ "${output,,}" != *"no new models"* ]] || false
  done
  ! grep -qi 'no new models' "$T/summary.md" || false
  ! grep -q '^issue create' "$GH_LOG" || false
}

@test "script: a missing key fails the same way, without a call" {
  _stubs
  ANTHROPIC_API_KEY="" run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"ANTHROPIC_API_KEY"* ]]
  [ ! -s "$CURL_LOG" ]
}

@test "script: every page is read, and the key is not on the command line" {
  _stubs
  jq -c 'select(.line != "haiku")' "$T/rows" | jq -s '{data: ., has_more: true, last_id: "claude-opus-4-5-20251101"}' > "$T/page1.json"
  { jq -c 'select(.line == "haiku")' "$T/rows"
    jq -cn '{id: "claude-haiku-5-5", line: "haiku", lifecycle: "active", created_at: "2026-10-07T00:00:00Z"}'
  } | jq -s '{data: ., has_more: false, last_id: "x"}' > "$T/page2.json"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -q 'after_id=claude-opus-4-5-20251101' "$CURL_LOG"
  grep -q '^issue create .*claude-haiku-5-5' "$GH_LOG"
  ! grep -q 'sk-test-key' "$CURL_LOG" || false
  grep -q 'sk-test-key' "$T/headers"
}

@test "script: a cursor that does not move fails instead of looping" {
  _stubs
  jq '.has_more = true' "$T/page1.json" > "$T/page2.json"
  cp "$T/page2.json" "$T/page1.json"
  run timeout 20 bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"* ]]
}

@test "script: a has_more that is not a boolean fails instead of ending the list" {
  _stubs
  jq 'del(.has_more)' "$T/page1.json" > "$T/p" && mv "$T/p" "$T/page1.json"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"has_more"* ]]
  ! grep -q '^issue create' "$GH_LOG" || false
}

@test "script: an unresolved head fails the run after the other lines are recorded" {
  _drop claude-haiku-4-5-20251001
  _model claude-opus-5-6 opus 2026-12-21T00:00:00Z
  _stubs
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"claude-haiku-4-5-20251001"* ]]
  grep -q '^issue create .*claude-opus-5-6' "$GH_LOG"
}

@test "script: if existing records cannot be read, or an issue cannot be opened, it fails" {
  _model claude-opus-5-6 opus 2026-12-21T00:00:00Z
  _stubs
  touch "$T/gh-list-fails"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  ! grep -q '^issue create' "$GH_LOG" || false
  rm "$T/gh-list-fails"; touch "$T/gh-create-fails"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"claude-opus-5-6"* ]]
}

@test "script: a damaged record stops it before any issue is opened, and is named" {
  _model claude-opus-5-6 opus 2026-12-24T00:00:00Z
  jq -n '[{number: 41, state: "open", body: "<!-- model-onboarding-record: {oops -->"}]' > "$T/issues.json"
  _stubs
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"issue #41 has a damaged"* ]]
  ! grep -q '^issue create' "$GH_LOG" || false
}

@test "script: a set AI_MODELS_CLAUDE is recorded on the issue, and only then" {
  _model claude-opus-5-6 opus 2026-12-21T00:00:00Z
  _stubs
  run bash "$SCRIPT"
  ! grep -q 'AI_MODELS_CLAUDE' "$T/bodies" || false
  AI_MODELS_CLAUDE=$'deep=claude-opus-4-8;\naudit=`x`' run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF 'deep=claude-opus-4-8; audit=x' "$T/bodies"
}

@test "script: forced onboarding opens the record; an incumbent alone is refused" {
  _stubs
  MODEL_ID=claude-opus-4-5-20251101 run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -q '^issue create .*claude-opus-4-5-20251101' "$GH_LOG"
  INCUMBENT=claude-opus-5-5 run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"model_id"* ]]
}

# ── Workflow wiring ──────────────────────────────────────────────────────────

@test "workflow: daily and manual, reads the switch by the policy's name, can write issues" {
  grep -qE "^    - cron: '[1-9][0-9]? [0-9]+ \* \* \*'" "$WORKFLOW"
  grep -q 'workflow_dispatch:' "$WORKFLOW"
  grep -qF 'KILL_SWITCH_VALUE: ${{ vars[steps.policy.outputs.kill_switch] }}' "$WORKFLOW"
  ! grep -q 'MODEL_ROLLOUT_PAUSED' "$WORKFLOW" || false
  grep -q 'issues: write' "$WORKFLOW"
  grep -qF 'ANTHROPIC_API_KEY: ${{ secrets.ANTHROPIC_API_KEY }}' "$WORKFLOW"
}

@test "script: models prints the normalised list, and fails when it cannot be read" {
  _stubs
  run bash "$SCRIPT" models
  [ "$status" -eq 0 ]
  [ "$(jq -c 'map(.id) | sort' <<<"$output")" = "$(jq -c '[.data[].id] | sort' "$T/page1.json")" ]
  [ ! -s "$GH_LOG" ]
  echo 500 > "$T/http"
  run bash "$SCRIPT" models
  [ "$status" -ne 0 ]
  [[ "$output" == *"::error::"* ]]
}
