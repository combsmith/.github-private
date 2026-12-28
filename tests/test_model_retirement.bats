#!/usr/bin/env bats
# Tests for the retirement watcher (#2130, epic #2113):
#   scripts/lib/model-retirement.sh  the pure functions
#   scripts/model-detection.sh       its part of the daily run, `curl` and `gh` stubbed
#   scripts/model-fallback-pr.sh     the pull request for a retiring fallback, `gh` stubbed
#   .github/workflows/model-detection.yml  the wiring between them
#
# The model list and the engine config are fixtures, and today is 2027-01-01.
#
# Run with: bats tests/test_model_retirement.bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  WORKFLOW="$ROOT/.github/workflows/model-detection.yml"
  # shellcheck source=scripts/lib/model-retirement.sh
  source "$ROOT/scripts/lib/model-retirement.sh"
  T="$BATS_TEST_TMPDIR"
  TODAY=2027-01-01
  cat > "$T/config.json" <<'JSON'
{
  "models": {
    "small-1": {
      "provider": "claude",
      "status": "active",
      "rate_limit_group": "small-1"
    },
    "mid-1": {
      "provider": "claude",
      "status": "active",
      "rate_limit_group": "mid-1"
    },
    "mid-2": {
      "provider": "claude",
      "status": "active",
      "rate_limit_group": "mid-2"
    },
    "big-1": {
      "provider": "claude",
      "status": "active",
      "rate_limit_group": "big-1"
    },
    "big-2": {
      "provider": "claude",
      "status": "active",
      "rate_limit_group": "big-2"
    }
  },
  "tasks": {
    "triage": {
      "claude": ["small-1", "mid-2"],
      "copilot": ["cop-1"]
    },
    "deep": {
      "claude": ["big-2", "big-1"]
    },
    "audit": {
      "claude": ["big-2", "big-1"]
    },
    "action": {
      "claude": ["mid-2", "mid-1"]
    },
    "duck": {
      "claude": ["mid-2"]
    }
  }
}
JSON
  : > "$T/rows"
  _model small-1 small 2026-01-01
  _model mid-1 mid 2026-02-01
  _model mid-2 mid 2026-06-01
  _model big-1 big 2026-03-01
  _model big-2 big 2026-07-01
  echo '[]' > "$T/issues.json"
}

# _model <id> <line|null> <released> — add an active model to the API fixture.
_model() {
  jq -cn --arg id "$1" --arg line "$2" --arg at "$3T00:00:00Z" \
    '{id: $id, line: (if $line == "null" then null else $line end), created_at: $at,
      lifecycle: "active", deprecated_at: null, retires_at: null}' >> "$T/rows"
}

# _retire <id> [retirement date] — the provider deprecates a model.
_retire() {
  jq -c --arg id "$1" --arg at "${2:-}" 'if .id == $id then .lifecycle = "deprecated" | .deprecated_at = "2026-12-30T00:00:00Z"
    | .retires_at = (if $at == "" then null else $at + "T17:00:00Z" end) else . end' "$T/rows" > "$T/rows.new"
  mv "$T/rows.new" "$T/rows"
}

_set() { jq "$1" "$T/config.json" > "$T/c" && mv "$T/c" "$T/config.json"; }

# _issue <number> <state> <kind> <marker json>
_issue() {
  jq --argjson n "$1" --arg s "$2" --arg b "Notes by hand."$'\n\n'"<!-- $3-record: $4 -->"$'\n\nMore notes.' \
    '. + [{number: $n, state: $s, body: $b}]' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
}

# _plan — the whole decision, from the fixtures to the document the script acts on.
_plan() {
  jq -s '{data: ., has_more: false}' "$T/rows" | md_normalize_anthropic > "$T/models.json" || return 1
  md_detect claude "$T/config.json" "$T/models.json" > "$T/detected.json" || return 1
  mr_retiring claude "$T/config.json" "$T/models.json" > "$T/retiring.json" || return 1
  mr_plan claude "$TODAY" 30 "$T/retiring.json" "$T/models.json" "$T/detected.json" > "$T/planned.json" || return 1
  md_records < "$T/issues.json" > "$T/records.json" || return 1
  md_records model-retirement < "$T/issues.json" > "$T/orphans.json" || return 1
  md_decide 1 "$T/planned.json" "$T/records.json" > "$T/matched.json" || return 1
  mr_decide 1 "$T/matched.json" "$T/records.json" "$T/orphans.json"
}

# _fallbacks — the replacements for the retiring fallbacks of the fixture.
_fallbacks() {
  _plan > /dev/null || return 1
  jq '[.retiring[] | {model, deadline}]' "$T/retiring.json" > "$T/list.json"
  mr_fallbacks claude "$T/config.json" "$T/list.json"
}

_get() { jq -c "$1" <<<"$output"; }

# ── Extraction ───────────────────────────────────────────────────────────────

@test "normalise: the retirement fields are read, and an unreadable date fails" {
  run md_normalize_anthropic <<<'{"data":[
    {"id":"a","lifecycle":"active","deprecated_at":null,"retires_at":null},
    {"id":"b","lifecycle":"deprecated","deprecated_at":"2026-12-01T00:00:00Z","retires_at":"2027-03-01T17:00:00.5Z"},
    {"id":"c","lifecycle":"deprecated","deprecated_at":"2026-12-01T00:00:00Z","retires_at":null},
    {"id":"d"}]}'
  [ "$status" -eq 0 ]
  [ "$(_get 'map([.id, .retiring, .retires])')" = \
    '[["a",false,null],["b",true,"2027-03-01"],["c",true,null],["d",false,null]]' ]
  run md_normalize_anthropic <<<'{"data":[{"id":"a","retires_at":"soon"}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"unusable retires_at for a"* ]]
}

@test "no retirement: nothing is retiring, started or replaced" {
  run _plan
  [ "$status" -eq 0 ]
  [ "$(_get '[.candidates, .orphans, .errors]')" = '[[],[],[]]' ]
  [ "$(jq -c .retiring "$T/retiring.json")" = '[]' ]
  run _fallbacks
  [ "$output" = '[]' ]
}

@test "retiring: a model lists every task it is current or fallback of; an unused model is left out" {
  _model old-1 mid 2025-01-01
  _retire old-1 2027-02-01
  _retire mid-2 2027-06-01
  run _plan
  [ "$(jq -c '.retiring | map([.model, .deadline, .current, .fallback])' "$T/retiring.json")" = \
    '[["mid-2","2027-06-01",["action","duck"],["triage"]]]' ]
}

@test "retiring: a fallback the provider does not list is an error" {
  jq -c 'select(.id != "mid-1")' "$T/rows" > "$T/r" && mv "$T/r" "$T/rows"
  run _plan
  [[ "$(jq -r '.errors[]' "$T/retiring.json")" == *"mid-1"*"action"* ]]
}

# ── Current model ────────────────────────────────────────────────────────────

@test "retirement with a successor: the newest model of the line starts, with the deadline" {
  _model small-2 small 2026-10-01
  _model small-3 small 2026-11-01
  _retire small-1 2027-06-01
  run _plan
  [ "$(_get '.candidates | map([.model, .action, .tasks, .incumbent, .retirement.deadline, .retirement.pause])')" = \
    '[["small-3","start",["triage"],"small-1","2027-06-01",null]]' ]
  [ "$(_get .orphans)" = '[]' ]
}

@test "successor: the line is the API's field, and a retiring or older model is never one" {
  _model small-9 mid 2026-01-15
  _model small-2 small 2026-10-01
  _retire small-2 2027-08-01
  # a date alone is enough, whatever the lifecycle says
  _model small-3 small 2026-11-01
  jq -c 'if .id == "small-3" then .retires_at = "2027-09-01T00:00:00Z" else . end' "$T/rows" > "$T/r" && mv "$T/r" "$T/rows"
  _model small-0 small 2025-01-01
  _retire small-1 2027-06-01
  run _plan
  [ "$(_get '[any(.candidates[]; .retirement), (.orphans | map(.model))]')" = '[false,["small-1"]]' ]
}

@test "successor: a model that already runs another task counts, for the retiring task only" {
  _set '.tasks.audit.claude = ["big-1", "mid-1"]'
  _retire big-1 2027-06-01
  run _plan
  [ "$(_get '.candidates | map([.model, .tasks, .incumbent])')" = '[["big-2",["audit"],"big-1"]]' ]
}

@test "successor: a model that is detected anyway gets one record, for both sets of tasks" {
  _set '.tasks.audit.claude = ["big-1", "mid-1"]'
  _model big-3 big 2026-12-20
  _retire big-1 2027-06-01
  run _plan
  [ "$(_get '.candidates | map([.model, .tasks, .incumbent, .retirement.models])')" = \
    '[["big-3",["deep","audit"],"big-2",["big-1"]]]' ]
}

@test "successor: a newer model that already has a retirement date starts no rollout of its own" {
  _model big-3 big 2026-12-20
  _model big-4 big 2026-12-25
  jq -c 'if .id == "big-4" then .retires_at = "2027-09-01T17:00:00Z" else . end' "$T/rows" > "$T/rows.new"
  mv "$T/rows.new" "$T/rows"
  run _plan
  [ "$status" -eq 0 ]
  [ "$(_get '.candidates | map([.model, .action])')" = '[["big-3","start"]]' ]
  _retire big-2 2027-06-01
  run _plan
  [ "$status" -eq 0 ]
  [ "$(_get '.candidates | map([.model, .action, .retirement.deadline])')" = '[["big-3","start","2027-06-01"]]' ]
}

@test "two retiring models with one successor share a record and take the earlier deadline" {
  _set '.tasks.audit.claude = ["big-1", "mid-1"]'
  _model big-3 big 2026-12-20
  _retire big-1 2027-08-01
  _retire big-2 2027-06-01
  run _plan
  [ "$(_get '.candidates | map([.model, .retirement.models, .retirement.deadline])')" = \
    '[["big-3",["big-1","big-2"],"2027-06-01"]]' ]
  # one comparison cannot clear the successor for both
  [ "$(_get '.candidates[0].retirement.pause')" = '"retirement_several_incumbents"' ]
  run mr_text "$(_get '.candidates[0]')" 30
  [[ "$output" == *"the tasks run different models today"*"retirement_several_incumbents"* ]]
}

@test "retirement without a successor: an orphan, paused with that reason" {
  _retire small-1 2027-06-01
  run _plan
  [ "$(_get '[.candidates, (.orphans | map([.model, .action, .tasks, .retirement.pause]))]')" = \
    '[[],[["small-1","start",["triage"],"retirement_without_successor"]]]' ]
}

@test "deadline too close: paused under the minimum lead time, not at it" {
  local case
  _model small-2 small 2026-10-01
  for case in '2027-01-31 null' '2027-01-30 "retirement_deadline_too_close"' '2026-12-31 "retirement_deadline_too_close"'; do
    _retire small-1 "${case%% *}"
    run _plan
    [ "$(_get '.candidates[0].retirement.pause')" = "${case#* }" ] || { echo "$case: $output"; return 1; }
  done
}

@test "deprecated without a date: the successor starts with no deadline; already retired: paused" {
  _model small-2 small 2026-10-01
  _retire small-1
  run _plan
  [ "$(_get '.candidates | map([.model, .retirement.deadline, .retirement.pause])')" = '[["small-2",null,null]]' ]
  jq -c 'if .id == "small-1" then .lifecycle = "retired" else . end' "$T/rows" > "$T/r" && mv "$T/r" "$T/rows"
  run _plan
  [ "$(_get '.candidates[0].retirement.pause')" = '"retirement_deadline_too_close"' ]
}

# ── Existing records ─────────────────────────────────────────────────────────

R='"provider":"claude","line":"small","incumbent":"small-1"'

@test "link: an open record gains the deadline once" {
  _model small-2 small 2026-10-01
  _retire small-1 2027-06-01
  _issue 41 open model-onboarding "{$R,\"model\":\"small-2\",\"tasks\":[\"triage\"]}"
  run _plan
  [ "$(_get '.candidates | map([.action, .issue, .link.reopen, .link.behind, .link.patch])')" = \
    '[["exists",41,false,[],{"retirement":{"models":["small-1"],"tasks":["triage"],"deadline":"2027-06-01","pause":null},"tasks":["triage"]}]]' ]
  # the patched body is read back as a record that needs nothing more
  jq -j '.[0].body' "$T/issues.json" | mr_patch_body model-onboarding "$(_get '.candidates[0].link.patch')" > "$T/body"
  grep -q '^Notes by hand.$' "$T/body"
  grep -q '^More notes.$' "$T/body"
  jq -n --rawfile b "$T/body" '[{number: 41, state: "open", body: $b}]' > "$T/issues.json"
  run _plan
  [ "$(_get '.candidates | map([.action, has("link")])')" = '[["exists",false]]' ]
  # a new date is news
  _retire small-1 2027-07-01
  run _plan
  [ "$(_get '.candidates[0].link.patch.retirement.deadline')" = '"2027-07-01"' ]
}

@test "link: a record that was told of the pause is not paused again, and a closed one stays closed" {
  _model small-2 small 2026-10-01
  _retire small-1 2027-01-10
  local r='{"models":["small-1"],"tasks":["triage"],"deadline":"2027-01-10","pause":'
  _issue 41 closed model-onboarding "{$R,\"model\":\"small-2\",\"tasks\":[\"triage\"],\"retirement\":${r}null}}"
  run _plan
  [ "$(_get '.candidates[0].link | [.reopen, .patch.retirement.pause]')" = '[true,"retirement_deadline_too_close"]' ]
  echo '[]' > "$T/issues.json"
  _issue 41 closed model-onboarding "{$R,\"model\":\"small-2\",\"tasks\":[\"triage\"],\"retirement\":${r}\"retirement_deadline_too_close\"}}"
  run _plan
  [ "$(_get '.candidates[0] | has("link")')" = false ]
}

@test "link: when the provider moves the date far enough out, the comment says the pause is gone" {
  _model small-2 small 2026-10-01
  _retire small-1 2027-09-01
  _issue 41 open model-onboarding "{$R,\"model\":\"small-2\",\"tasks\":[\"triage\"],\"retirement\":{\"models\":[\"small-1\"],\"tasks\":[\"triage\"],\"deadline\":\"2027-01-10\",\"pause\":\"retirement_deadline_too_close\"}}"
  run _plan
  [ "$(_get '.candidates[0].link | [.unpaused, .patch.retirement.pause]')" = '[true,null]' ]
  run mr_text "$(_get '.candidates[0]')" 30
  [[ "$output" == *"no longer pauses this rollout"*'`model-onboarding:paused` stays'* ]]
}

@test "link: a pause that ends with the same date is reported once on an open issue, and reopens no closed one" {
  _model small-2 small 2026-10-01
  _retire small-1 2027-09-01
  local r='"retirement":{"models":["small-1"],"tasks":["triage"],"deadline":"2027-09-01","pause":'
  _issue 41 open model-onboarding "{$R,\"model\":\"small-2\",\"tasks\":[\"triage\"],${r}\"retirement_deadline_too_close\"}}"
  run _plan
  [ "$(_get '.candidates[0].link | [.reopen, .unpaused, .patch.retirement.pause]')" = '[false,true,null]' ]
  jq '.[0].state = "closed"' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  run _plan
  [ "$(_get '.candidates[0] | has("link")')" = false ]
  echo '[]' > "$T/issues.json"
  _issue 41 open model-onboarding "{$R,\"model\":\"small-2\",\"tasks\":[\"triage\"],${r}null}}"
  run _plan
  [ "$(_get '.candidates[0] | has("link")')" = false ]
}

@test "link: a closed record is reopened for the retiring task; an open one gains it" {
  _set '.tasks.audit.claude = ["big-1", "mid-1"]'
  _retire big-1 2027-06-01
  _issue 41 closed model-onboarding '{"provider":"claude","model":"big-2","line":"big","tasks":["deep"],"incumbent":"big-0"}'
  run _plan
  [ "$(_get '.candidates[0].link | [.reopen, .patch.tasks, .patch.incumbent]')" = '[true,["audit"],"big-1"]' ]
  jq '.[0].state = "open"' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  run _plan
  [ "$(_get '.candidates[0].link | [.reopen, .patch.tasks, .patch.incumbent]')" = '[false,["deep","audit"],null]' ]
}

@test "link: an open record measured against another model is paused for the new task, once" {
  _set '.tasks.audit.claude = ["big-1", "mid-1"]'
  _retire big-1 2027-06-01
  _issue 41 open model-onboarding '{"provider":"claude","model":"big-2","line":"big","tasks":["deep"],"incumbent":"big-0"}'
  run _plan
  [ "$(_get '.candidates[0].link | [.patch.tasks, .patch.incumbent, .patch.retirement.pause]')" = '[["deep","audit"],null,"retirement_several_incumbents"]' ]
  # told once: a person who lifts the pause is not overruled the next day
  local r='"retirement":{"models":["big-1"],"tasks":["audit"],"deadline":"2027-06-01","pause":"retirement_several_incumbents"}'
  echo '[]' > "$T/issues.json"
  _issue 41 open model-onboarding "{\"provider\":\"claude\",\"model\":\"big-2\",\"line\":\"big\",\"tasks\":[\"deep\",\"audit\"],\"incumbent\":\"big-0\",$r}"
  run _plan
  [ "$(_get '.candidates[0] | has("link")')" = false ]
}

@test "link: a record that gains a task another open rollout has is queued behind it" {
  _set '.tasks.audit.claude = ["big-1", "mid-1"]'
  _retire big-1 2027-06-01
  _issue 41 closed model-onboarding '{"provider":"claude","model":"big-2","line":"big","tasks":["deep"],"incumbent":"big-0"}'
  _issue 42 open model-onboarding '{"provider":"claude","model":"big-x","line":"big","tasks":["audit"],"incumbent":"big-1"}'
  run _plan
  [ "$(_get '.candidates[0].link.behind')" = '[42]' ]
}

@test "orphan: its issue is not an onboarding record, and is written once" {
  _retire small-1 2027-06-01
  _issue 50 closed model-retirement '{"provider":"claude","model":"small-1","line":"small","tasks":["triage"],"incumbent":null,"retirement":{"models":["small-1"],"tasks":["triage"],"deadline":"2027-06-01","pause":"retirement_without_successor"}}'
  run _plan
  [ "$(_get '.orphans | map([.action, .issue, has("link")])')" = '[["exists",50,false]]' ]
  [ "$(jq -c . "$T/records.json")" = '[]' ]
  # once a successor appears, the open orphan does not hold it back
  jq '.[0].state = "open"' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  _model small-2 small 2026-12-31
  run _plan
  [ "$(_get '[(.candidates | map([.model, .action])), .orphans]')" = '[[["small-2","start"]],[]]' ]
}

# ── Fallback ─────────────────────────────────────────────────────────────────

@test "retiring fallback: replaced in each chain by the #2948 choice; no onboarding starts" {
  _retire big-1 2027-06-01
  run _plan
  [ "$(_get '[.candidates, .orphans]')" = '[[],[]]' ]
  run _fallbacks
  [ "$status" -eq 0 ]
  [ "$output" = '[{"model":"big-1","deadline":"2027-06-01","chains":{"deep":["big-2","mid-2"],"audit":["big-2","mid-2"]},"stops":[]}]' ]
}

@test "retiring fallback: another retiring model, dated or not, is not the replacement" {
  _retire big-1 2027-06-01
  _retire mid-2
  run _fallbacks
  [ "$(_get '.[] | select(.model == "big-1") | .chains.deep')" = '["big-2","small-1"]' ]
}

@test "retiring fallback: when nothing qualifies the task stops, and says why" {
  _retire big-1 2027-06-01
  _retire mid-2 2027-06-01
  _retire small-1 2027-06-01
  run _fallbacks
  [ "$status" -eq 0 ]
  [ "$(_get '.[] | select(.model == "big-1") | [.chains, (.stops | map([.task, .stop]))]')" = \
    '[{},[["deep","no_fallback_qualifies"],["audit","no_fallback_qualifies"]]]' ]
}

@test "config edit: only the chains and the retirement date change" {
  local e='{"model":"big-1","deadline":"2027-06-01","chains":{"deep":["big-2","mid-2"]}}'
  mr_edit_config claude "$T/config.json" "$e" > "$T/new.json"
  run diff "$T/config.json" "$T/new.json"
  [ "$(grep -c '^[<>]' <<<"$output")" -eq 3 ]
  [ "$(jq -c '[.tasks.deep.claude, .tasks.audit.claude, .models["big-1"].retirement_date]' "$T/new.json")" = \
    '[["big-2","mid-2"],["big-2","big-1"],"2027-06-01"]' ]
  # a date that is already there is replaced, not doubled
  mr_edit_config claude "$T/new.json" "$(jq -c '.deadline = "2027-07-01"' <<<"$e")" > "$T/newer.json"
  [ "$(grep -c retirement_date "$T/newer.json")" -eq 1 ]
  [ "$(jq -r '.models["big-1"].retirement_date' "$T/newer.json")" = 2027-07-01 ]
}

@test "config edit: another layout gives the same content" {
  jq -c . "$T/config.json" > "$T/flat.json"
  local e='{"model":"big-1","deadline":null,"chains":{"triage":["small-1","mid-1"]}}'
  mr_edit_config claude "$T/flat.json" "$e" > "$T/a.json"
  mr_edit_config claude "$T/config.json" "$e" > "$T/b.json"
  [ "$(jq -Sc . "$T/a.json")" = "$(jq -Sc . "$T/b.json")" ]
  [ "$(jq -c '[.tasks.triage, .models["big-1"].retirement_date]' "$T/a.json")" = \
    '[{"claude":["small-1","mid-1"],"copilot":["cop-1"]},null]' ]
}

@test "config edit: replacing a fallback of the committed config still passes its validator" {
  local model
  model="$(jq -r '.tasks.deep.claude[1]' "$ROOT/config/ai-engines.json")"
  jq -n --arg m "$model" '[{model: $m, deadline: "2099-01-01"}]' > "$T/list.json"
  run mr_fallbacks claude "$ROOT/config/ai-engines.json" "$T/list.json"
  [ "$(_get '.[0].stops')" = '[]' ]
  mr_edit_config claude "$ROOT/config/ai-engines.json" "$(_get '.[0]')" > "$T/new.json"
  [ "$(wc -l < "$T/new.json")" -eq "$(($(wc -l < "$ROOT/config/ai-engines.json") + 1))" ]
  run python3 "$ROOT/scripts/validate-ai-engines.py" --config "$T/new.json"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

# ── The scripts, with curl and gh stubbed ────────────────────────────────────

_stubs() {
  mkdir -p "$T/bin" "$T/sent"
  export T GH_LOG="$T/gh.log"
  : > "$GH_LOG"
  echo '[]' > "$T/prs.json"
  jq -s '{data: ., has_more: false}' "$T/rows" > "$T/page.json"
  cat > "$T/bin/curl" <<'SH'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do [ "$1" != -o ] || out="$2"; shift; done
cp "$T/page.json" "$out"; echo 200
SH
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
body() { while [ $# -gt 0 ]; do [ "$1" != --body-file ] || cat "$2"; shift; done; }
sha=0123456789012345678901234567890123456789
case "$*" in
  *"/issues?labels="*) jq -c '[.]' "$T/issues.json" ;;
  "issue create"*)  body "$@" > "$T/sent/issue.md"; echo https://github.com/o/r/issues/77 ;;
  "issue comment"*) [ ! -e "$T/comment-fails" ] || exit 1; body "$@" >> "$T/sent/comment.md" ;;
  "issue edit"*--body-file*) [ ! -e "$T/body-fails" ] || exit 1; body "$@" > "$T/sent/body.md" ;;
  "pr list"*)    cat "$T/prs.json" ;;
  *"/contents/"*) jq '.tasks.deep.claude[1] = "mid-2" | .tasks.audit.claude[1] = "mid-2"' "$T/config.json" ;;
  *"/commits/model-fallback/"*) [ -e "$T/branch-message" ] || exit 1; cat "$T/branch-message" ;;
  *"git/refs -X POST"*) [ ! -e "$T/branch-message" ] || exit 1 ;;
  *git/trees*)   cat > "$T/sent/tree.json"; echo $sha ;;
  *git/commits*) cat > /dev/null; echo $sha ;;
  "pr create"*)  [ ! -e "$T/pr-fails" ] || exit 1; body "$@" > "$T/sent/pr.md"; echo https://github.com/o/r/pull/88 ;;
esac
SH
  chmod +x "$T/bin/curl" "$T/bin/gh"
  export PATH="$T/bin:$PATH" AI_ENGINES_CONFIG="$T/config.json" GITHUB_REPOSITORY=o/r GH_TOKEN=x \
    GITHUB_STEP_SUMMARY="$T/summary.md" GITHUB_OUTPUT="$T/output" ANTHROPIC_API_KEY=k KILL_SWITCH_VALUE="" \
    MODEL_ID="" INCUMBENT="" AI_MODELS_CLAUDE="" MODEL_DETECTION_TODAY="$TODAY"
}

@test "script: the successor's issue carries the deadline, and a second run is silent" {
  _model small-2 small 2026-10-01
  _retire small-1 2027-06-01
  _stubs
  run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^issue create .*Model onboarding: small-2' "$GH_LOG"
  ! grep -q 'issue create.*model-onboarding:paused' "$GH_LOG" || false
  grep -q '^\*\*Deadline: 2027-06-01.\*\*.*`small-1`.*`triage`' "$T/sent/issue.md"
  grep -q '^| Deadline | 2027-06-01 |' "$T/sent/issue.md"
  grep -qxF 'retiring=[{"model":"small-1","deadline":"2027-06-01"}]' "$T/output"
  jq -n --rawfile b "$T/sent/issue.md" '[{number: 77, state: "open", body: $b}]' > "$T/issues.json"
  : > "$GH_LOG"
  run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 0 ]
  ! grep -q '^issue' "$GH_LOG" || false
}

@test "script: no successor, and a deadline too close, are labelled paused with the reason" {
  _retire small-1 2027-06-01
  _stubs
  run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 0 ]
  grep -q '^issue create .*Model retirement: small-1 .*--label model-onboarding --label model-onboarding:paused' "$GH_LOG"
  grep -q 'retirement_without_successor' "$T/sent/issue.md"
  grep -q '^<!-- model-retirement-record: ' "$T/sent/issue.md"
  _model small-2 small 2026-10-01
  _retire small-1 2027-01-10
  _stubs
  run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 0 ]
  grep -q '^issue create .*small-2.*--label model-onboarding:paused' "$GH_LOG"
  grep -q 'at least 30 days.*retirement_deadline_too_close' "$T/sent/issue.md"
}

@test "script: an existing issue is linked, and its marker is written last" {
  _model small-2 small 2026-10-01
  _retire small-1 2027-01-10
  _issue 41 closed model-onboarding "{$R,\"model\":\"small-2\",\"tasks\":[]}"
  _stubs
  touch "$T/comment-fails"
  run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"#41"* ]]
  [ ! -e "$T/sent/body.md" ]
  rm "$T/comment-fails"
  run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^issue reopen 41' "$GH_LOG"
  grep -q '^issue edit 41 .*--add-label model-onboarding:paused --remove-label model-onboarding:needs-task' "$GH_LOG"
  grep -q 'Deadline: 2027-01-10' "$T/sent/comment.md"
  grep -q 'Notes by hand' "$T/sent/body.md"
  grep -q '"retirement":{"models":\["small-1"\]' "$T/sent/body.md"
  ! grep -q '^issue create' "$GH_LOG" || false
}

@test "script: a closed issue is labelled before it is reopened, and closed again when its marker cannot be written" {
  _model small-2 small 2026-10-01
  _retire small-1 2027-01-10
  _issue 41 closed model-onboarding "{$R,\"model\":\"small-2\",\"tasks\":[]}"
  _stubs
  touch "$T/body-fails"
  run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 1 ]
  [ "$(grep -oE '^issue (edit 41 .*--add-label|reopen|edit 41 .*--body-file|close)' "$GH_LOG" | sed 's/ -R o.r//; s/41 --/--/; s/ 41$//' | tr '\n' ',')" = \
    'issue edit --add-label,issue reopen,issue edit --body-file,issue close,' ] || { cat "$GH_LOG"; return 1; }
}

@test "script: a chain model the provider does not list is handed on as one never to choose" {
  _retire big-1 2027-06-01
  sed -i '/"id":"mid-2"/d' "$T/rows"
  _stubs
  run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 1 ]
  grep -qxF 'retiring=[{"model":"big-1","deadline":"2027-06-01"},{"model":"mid-2","unlisted":true}]' "$T/output"
  RETIRING="$(sed 's/^retiring=//' "$T/output")" run bash "$ROOT/scripts/model-fallback-pr.sh" open
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -r '.tree[0].content' "$T/sent/tree.json" | jq -c .tasks.deep.claude)" = '["big-2","small-1"]' ]
}

@test "script: a forced run does not look for retiring models" {
  _model small-2 small 2026-10-01
  _retire small-1 2027-06-01
  _stubs
  MODEL_ID=big-1 run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q 'small-2' "$GH_LOG" || false
  [ ! -s "$T/output" ]
}

@test "fallback script: opens one pull request that changes only the config" {
  _stubs
  RETIRING='[{"model":"big-1","deadline":"2027-06-01"}]' run bash "$ROOT/scripts/model-fallback-pr.sh" open
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c '^pr create' "$GH_LOG")" -eq 1 ]
  grep -q '^pr create .*--head model-fallback/big-1 ' "$GH_LOG"
  [ "$(jq -c '.tree | map(.path)' "$T/sent/tree.json")" = '["config/ai-engines.json"]' ]
  [ "$(jq -r '.tree[0].content' "$T/sent/tree.json" | jq -c '[.tasks.deep.claude, .tasks.audit.claude]')" = \
    '[["big-2","mid-2"],["big-2","mid-2"]]' ]
  grep -qF '| `deep` | `big-2` | `mid-2` |' "$T/sent/pr.md"
}

@test "fallback script: an existing pull request, open or closed, is not opened again" {
  _stubs
  export RETIRING='[{"model":"big-1","deadline":null}]'
  echo '[{"number":9,"state":"CLOSED","isCrossRepository":false}]' > "$T/prs.json"
  run bash "$ROOT/scripts/model-fallback-pr.sh" open
  [ "$status" -eq 0 ]
  [[ "$output" == *"#9 (closed)"* ]]
  ! grep -q '^pr create' "$GH_LOG" || false
  echo '[{"number":9,"state":"OPEN","isCrossRepository":true}]' > "$T/prs.json"
  run bash "$ROOT/scripts/model-fallback-pr.sh" open
  grep -q '^pr create' "$GH_LOG"
}

@test "fallback script: a closed pull request is warned about, an open one is not" {
  _stubs
  export RETIRING='[{"model":"big-1","deadline":null}]'
  echo '[{"number":9,"state":"CLOSED","isCrossRepository":false}]' > "$T/prs.json"
  run bash "$ROOT/scripts/model-fallback-pr.sh" open
  [ "$status" -eq 0 ]
  [[ "$output" == *"::warning::"*"big-1 is retiring and is still a fallback"*"#9 (closed)"* ]]
  echo '[{"number":9,"state":"OPEN","isCrossRepository":false}]' > "$T/prs.json"
  run bash "$ROOT/scripts/model-fallback-pr.sh" open
  [ "$status" -eq 0 ]
  [[ "$output" == *"#9 (open)"* ]]
  [[ "$output" != *"::warning::"* ]]
  # until the fallback it chose is retiring as well
  RETIRING='[{"model":"big-1","deadline":null},{"model":"mid-2","deadline":null}]' run bash "$ROOT/scripts/model-fallback-pr.sh" open
  [[ "$output" == *"::warning::"*"pull request #9 (open) still has a fallback that is retiring"*"deep (mid-2)"* ]]
}

@test "fallback script: a branch a failed run left behind is reused, any other is not touched" {
  _stubs
  export RETIRING='[{"model":"big-1","deadline":null}]'
  echo 'fix(engine): replace the retiring fallback big-1 (#2130)' > "$T/branch-message"
  run bash "$ROOT/scripts/model-fallback-pr.sh" open
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q 'git/refs/heads/model-fallback/big-1 -X PATCH' "$GH_LOG"
  grep -q '^pr create' "$GH_LOG"
  : > "$GH_LOG"
  echo 'work of a person' > "$T/branch-message"
  run bash "$ROOT/scripts/model-fallback-pr.sh" open
  [ "$status" -eq 1 ]
  ! grep -q -- '-X PATCH' "$GH_LOG" || false
}

@test "fallback script: nothing qualifies fails the run; a failed pull request leaves no branch" {
  _stubs
  RETIRING='[{"model":"big-1","deadline":null},{"model":"mid-2","deadline":null},{"model":"small-1","deadline":null}]' \
    run bash "$ROOT/scripts/model-fallback-pr.sh" open
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"*"no model can replace big-1 as the fallback of deep"* ]]
  touch "$T/pr-fails"
  RETIRING='[{"model":"big-1","deadline":null}]' run bash "$ROOT/scripts/model-fallback-pr.sh" open
  [ "$status" -eq 1 ]
  grep -q 'git/refs/heads/model-fallback/big-1 -X DELETE' "$GH_LOG"
}

@test "fallback script: the kill switch, no list and a retiring current model all do nothing" {
  _stubs
  RETIRING='[{"model":"big-1","deadline":null}]' KILL_SWITCH_VALUE=true run bash "$ROOT/scripts/model-fallback-pr.sh" open
  [ "$status" -eq 0 ]
  RETIRING='' run bash "$ROOT/scripts/model-fallback-pr.sh" open
  [ "$status" -eq 0 ]
  [[ "$output" == *"nothing was checked"* ]]
  RETIRING='[{"model":"small-1","deadline":null}]' run bash "$ROOT/scripts/model-fallback-pr.sh" open
  [ "$status" -eq 0 ]
  [[ "$output" == *"No fallback is retiring"* ]]
  [ ! -s "$GH_LOG" ]
}

@test "workflow: the retiring models reach the fallback job, which holds no model credential" {
  [ "$(yq '.jobs.detect.outputs.retiring' "$WORKFLOW")" = '${{ steps.detect.outputs.retiring }}' ]
  [ "$(yq '.jobs.detect.steps[] | select(.id == "detect") | .run' "$WORKFLOW")" = 'bash scripts/model-detection.sh' ]
  [ "$(yq '.jobs.fallback.steps[-1].env.RETIRING' "$WORKFLOW")" = '${{ needs.detect.outputs.retiring }}' ]
  run bash "$ROOT/scripts/model-fallback-pr.sh" policy
  [ "$output" = "kill_switch=$(yq -r .kill_switch.repository_variable "$ROOT/config/model-rollout-policy.yml")" ]
  ! yq '.jobs.fallback' "$WORKFLOW" | grep -q 'ANTHROPIC_API_KEY' || false
}
