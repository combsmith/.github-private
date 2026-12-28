#!/usr/bin/env bats
# Tests for scripts/lib/model-chain.sh: which [current, fallback] a promotion
# writes (#2948, ADR-0023). Pure: a config file in, JSON and a status out.
#
# Run with: bats tests/test_model_chain.bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  CFG="$BATS_TEST_TMPDIR/ai-engines.json"
  # shellcheck source=../scripts/lib/model-chain.sh
  source "$ROOT/scripts/lib/model-chain.sh"
  # Groups: big-2 and big-3 share one; every other model has its own.
  cat > "$CFG" <<'JSON'
{
  "models": {
    "big-3":   {"provider": "claude",  "status": "active", "rate_limit_group": "big-new"},
    "big-2":   {"provider": "claude",  "status": "active", "rate_limit_group": "big-new"},
    "big-1":   {"provider": "claude",  "status": "active", "rate_limit_group": "big-old"},
    "mid-3":   {"provider": "claude",  "status": "active", "rate_limit_group": "mid-3"},
    "mid-2":   {"provider": "claude",  "status": "active", "rate_limit_group": "mid-2"},
    "mid-1":   {"provider": "claude",  "status": "active", "rate_limit_group": "mid-1"},
    "small-1": {"provider": "claude",  "status": "active", "rate_limit_group": "small-1"},
    "tale-1":  {"provider": "claude",  "status": "active", "rate_limit_group": "tale-1"},
    "gem-1":   {"provider": "gemini",  "status": "active", "rate_limit_group": "gem-1"},
    "cop-2":   {"provider": "copilot", "status": "active"},
    "cop-1":   {"provider": "copilot", "status": "active"}
  },
  "tasks": {
    "triage": {"claude": ["small-1", "mid-2"], "copilot": ["cop-1"]},
    "deep":   {"claude": ["big-2", "big-1"], "gemini": ["gem-1"]},
    "audit":  {"claude": ["big-2", "mid-1"]},
    "action": {"claude": ["mid-2", "mid-1"]},
    "duck":   {"claude": ["mid-2"]},
    "fable":  {"claude": ["tale-1"]}
  }
}
JSON
}

# _set <jq filter> — change the config in place.
_set() {
  jq "$1" "$CFG" > "$CFG.new"
  mv "$CFG.new" "$CFG"
}

# _chains — the chains of $output, compact.
_chains() { jq -c '.chains' <<<"$output"; }

# _why <from> — why the candidate from <from> did not qualify.
_why() { jq -r --arg f "$1" '.considered[] | select(.from == $f) | .why' <<<"$output"; }

@test "the previous current model qualifies: it becomes the fallback" {
  run mc_select_chains "$CFG" mid-3 action
  [ "$status" -eq 0 ]
  [ "$(_chains)" = '{"action":["mid-3","mid-2"]}' ]
}

@test "the previous current model shares the new one's limit: the existing fallback stays" {
  run mc_select_chains "$CFG" big-3 deep
  [ "$status" -eq 0 ]
  [ "$(_chains)" = '{"deep":["big-3","big-1"]}' ]
}

@test "each target task keeps its own fallback" {
  run mc_select_chains "$CFG" big-3 deep audit
  [ "$status" -eq 0 ]
  [ "$(_chains)" = '{"deep":["big-3","big-1"],"audit":["big-3","mid-1"]}' ]
}

@test "the existing fallback is retiring: the current model of another task is used" {
  _set '.models["big-1"].retirement_date = "2027-05-28"'
  run mc_select_chains "$CFG" big-3 deep
  [ "$status" -eq 0 ]
  [ "$(_chains)" = '{"deep":["big-3","mid-2"]}' ]
}

@test "a retiring previous current model is passed over for the existing fallback" {
  _set '.models["mid-2"].retirement_date = "2027-05-28"'
  run mc_select_chains "$CFG" mid-3 action
  [ "$status" -eq 0 ]
  [ "$(_chains)" = '{"action":["mid-3","mid-1"]}' ]
}

@test "cross-task choice: triage's light model comes last, and fable is not a task to borrow from" {
  _set '.models["big-1"].status = "retired" | .models["mid-2"].status = "retired"'
  run mc_select_chains "$CFG" big-3 deep audit
  # audit keeps mid-1; deep has only triage's model left.
  [ "$status" -eq 0 ]
  [ "$(_chains)" = '{"deep":["big-3","small-1"],"audit":["big-3","mid-1"]}' ]
  _set '.models["small-1"].status = "retired"'
  run mc_select_chains "$CFG" big-3 deep
  [ "$status" -eq 1 ]
  [[ "$output" != *"tale-1"* ]]
}

@test "cross-task choice: another target task is not a source, its current model is being replaced" {
  # duck runs small-1, which qualifies on its own merits, and action's own two
  # models are retired. Only the exclusion of target tasks keeps small-1 out.
  _set '.tasks.duck.claude = ["small-1"] | .tasks.triage.claude = ["mid-2"]
        | .models["mid-2"].status = "retired" | .models["mid-1"].status = "retired"
        | .models["big-2"].status = "retired"'
  run mc_select_chains "$CFG" mid-3 action
  [ "$(_chains)" = '{"action":["mid-3","small-1"]}' ]
  run mc_select_chains "$CFG" mid-3 action duck
  [ "$status" -eq 1 ]
  [ "$(jq -r '.stop' <<<"$output")" = "no_fallback_qualifies" ]
  [ "$(jq -r '.task' <<<"$output")" = "action" ]
  [ -z "$(_why current_of_duck)" ]
}

@test "nothing qualifies: a named stop, no chain, and why each candidate failed" {
  _set '.models["big-1"].status = "retired"
        | .models["mid-2"].status = "preview"
        | .models["small-1"].retirement_date = "2027-01-01"'
  run mc_select_chains "$CFG" big-3 deep
  [ "$status" -eq 1 ]
  [ "$(jq -r '.stop' <<<"$output")" = "no_fallback_qualifies" ]
  [ "$(jq -r '.task' <<<"$output")" = "deep" ]
  [ "$(jq -r 'has("chains")' <<<"$output")" = "false" ]
  [ "$(_why previous_current)" = "shares_rate_limit_group" ]
  [ "$(_why existing_fallback)" = "not_active" ]
  [ "$(_why current_of_action)" = "not_active" ]
  [ "$(_why current_of_triage)" = "retirement_announced" ]
}

@test "one task without a fallback stops the whole promotion" {
  _set '.models |= map_values(if .rate_limit_group == "mid-1" then . else .retirement_date = "2027-01-01" end)'
  run mc_select_chains "$CFG" big-3 audit deep
  [ "$status" -eq 1 ]
  [ "$(jq -r '.task' <<<"$output")" = "deep" ]
  [ "$(jq -r 'has("chains")' <<<"$output")" = "false" ]
}

@test "an unknown group does not qualify as a fallback" {
  _set 'del(.models["mid-2"].rate_limit_group)'
  run mc_select_chains "$CFG" mid-3 action
  [ "$status" -eq 0 ]
  [ "$(_chains)" = '{"action":["mid-3","mid-1"]}' ]
  _set 'del(.models[].rate_limit_group) | .models["mid-3"].rate_limit_group = "mid-3"'
  run mc_select_chains "$CFG" mid-3 action
  [ "$status" -eq 1 ]
  [ "$(jq -r '.stop' <<<"$output")" = "no_fallback_qualifies" ]
  [ "$(_why previous_current)" = "rate_limit_group_unknown" ]
}

@test "the new model's own group is unknown: stop" {
  _set 'del(.models["big-3"].rate_limit_group)'
  run mc_select_chains "$CFG" big-3 deep
  [ "$status" -eq 1 ]
  [ "$(jq -r '.stop' <<<"$output")" = "model_rate_limit_group_unknown" ]
}

@test "the new model is not in the catalog, or is retired: stop" {
  run mc_select_chains "$CFG" big-9 deep
  [ "$status" -eq 1 ]
  [ "$(jq -r '.stop' <<<"$output")" = "model_not_in_catalog" ]
  _set '.models["big-3"].status = "retired"'
  run mc_select_chains "$CFG" big-3 deep
  [ "$status" -eq 1 ]
  [ "$(jq -r '.stop' <<<"$output")" = "model_retired" ]
}

@test "the exceptions take one model and need no group: duck, fable, Copilot" {
  _set 'del(.models["mid-3"].rate_limit_group)'
  run mc_select_chains "$CFG" mid-3 duck fable
  [ "$status" -eq 0 ]
  [ "$(_chains)" = '{"duck":["mid-3"],"fable":["mid-3"]}' ]
  run mc_select_chains "$CFG" cop-2 triage
  [ "$status" -eq 0 ]
  [ "$(_chains)" = '{"triage":["cop-2"]}' ]
}

@test "running it again on its own result changes nothing" {
  run mc_select_chains "$CFG" big-3 deep
  first="$(_chains)"
  _set ".tasks.deep.claude = $(jq -c '.chains.deep' <<<"$output")"
  run mc_select_chains "$CFG" big-3 deep
  [ "$status" -eq 0 ]
  [ "$(_chains)" = "$first" ]
}

@test "a target task with no chain for the provider: stop" {
  run mc_select_chains "$CFG" big-3 single
  [ "$status" -eq 1 ]
  [ "$(jq -r '.stop' <<<"$output")" = "task_has_no_chain" ]
}

@test "unusable input is status 2, not a stop: no task, no file, broken JSON" {
  run mc_select_chains "$CFG" big-3
  [ "$status" -eq 2 ]
  run mc_select_chains "$BATS_TEST_TMPDIR/none.json" big-3 deep
  [ "$status" -eq 2 ]
  printf '{' > "$CFG"
  run mc_select_chains "$CFG" big-3 deep
  [ "$status" -eq 2 ]
  : > "$CFG"
  run mc_select_chains "$CFG" big-3 deep
  [ "$status" -eq 2 ]
}

@test "the committed config: the Opus pair would be chosen again by the function" {
  run mc_select_chains "$ROOT/config/ai-engines.json" "$(jq -r '.tasks.deep.claude[0]' "$ROOT/config/ai-engines.json")" deep audit single
  [ "$status" -eq 0 ]
  [ "$(_chains)" = "$(jq -c '.tasks | {deep: .deep.claude, audit: .audit.claude, single: .single.claude}' "$ROOT/config/ai-engines.json")" ]
}
