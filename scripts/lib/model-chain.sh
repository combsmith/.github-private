# shellcheck shell=bash
# scripts/lib/model-chain.sh — which chain a model promotion writes (#2948, ADR-0023).
#
# A chain (tasks.<task>.<provider> in config/ai-engines.json) is [current, fallback].
# The onboarding pipeline (epic #2113) calls this function wherever it needs the
# pair; do not write a second one. Pure (ADR-0004): a config file and arguments in,
# JSON and a status out; no network, no environment, nothing written.
# Tests: tests/test_model_chain.bats.

# The rule, in jq. Exceptions, one model only: duck, fable and every Copilot chain
# (scripts/validate-ai-engines.py holds the same list).
# $cross_task is the order the "current model of another task" step looks in:
# the full-strength tasks first and triage's light model last. fable is left out: it
# is a family key that no engine task runs.
# shellcheck disable=SC2016  # a jq program
_MC_JQ='
  ["action", "deep", "audit", "single", "duck", "triage"] as $cross_task
  | ($cfg | if length == 1 then .[0] else error("the config is not one JSON document") end) as $c
  | $ARGS.positional as $targets
  | $c.models[$model] as $new
  | $new.provider as $p
  | def one_model: $p == "copilot" or . == "duck" or . == "fable";
    def group: .rate_limit_group // "";
    # why <model id> cannot be the fallback; null when it can
    def why: $c.models[.] as $m
      | if $m == null then "not_in_catalog"
        elif $m.provider != $p then "other_provider"
        elif $m.status != "active" then "not_active"
        elif $m.retirement_date != null then "retirement_announced"
        elif ($m | group) == "" then "rate_limit_group_unknown"
        elif ($m | group) == ($new | group) then "shares_rate_limit_group"
        else null end;
    def candidates($task): $c.tasks[$task][$p] as $chain
      | {from: "previous_current", model: $chain[0]},
        ($chain[1] // empty | {from: "existing_fallback", model: .}),
        (($cross_task - $targets)[] | {from: "current_of_\(.)", model: ($c.tasks[.][$p][0] // empty)});
    def decide: . as $task
      | if ($c.tasks[$task][$p] // []) == [] then {stop: "task_has_no_chain", task: $task}
        elif one_model then {task: $task, chain: [$model]}
        elif ($new | group) == "" then {stop: "model_rate_limit_group_unknown", task: $task}
        else [candidates($task) | . + {why: (.model | why)}] as $all
          | ([$all[] | select(.why == null)] | first) as $pick
          | if $pick then {task: $task, chain: [$model, $pick.model]}
            else {stop: "no_fallback_qualifies", task: $task, considered: $all} end
        end;
    if $new == null then {stop: "model_not_in_catalog"}
    elif $new.status == "retired" then {stop: "model_retired"}
    else [$targets[] | decide] as $all
      | ([$all[] | select(.stop)] | first)
        // {chains: ($all | map({key: .task, value: .chain}) | from_entries)}
    end
  | {model: $model, provider: $p} + .
'

# mc_select_chains <config.json> <new model> <target task>...
# The fallback of a task is the first of these that qualifies:
#   1. the task's previous current model
#   2. its existing fallback
#   3. the current model of another task of the same provider
# A model qualifies when it is active in the catalog, has no announced retirement
# date, and is in another rate-limit group than the new model. An unknown group
# does not qualify.
#
# Status 0: every target has a chain. Prints {model, provider, chains: {<task>: [...]}}.
# Status 1: stop for a human. Prints {model, provider, stop, task?, considered?};
#   never part of a result, so one task without a fallback stops them all. stop is
#   model_not_in_catalog, model_retired, model_rate_limit_group_unknown,
#   task_has_no_chain or no_fallback_qualifies (considered: each candidate and why).
# Status 2: the input could not be used; the message is on stderr.
mc_select_chains() {
  local config="${1:-}" model="${2:-}" out
  if [[ "$#" -lt 3 ]]; then
    echo "mc_select_chains: usage: <config.json> <new model> <target task>..." >&2
    return 2
  fi
  shift 2
  out="$(jq -cn --slurpfile cfg "$config" --arg model "$model" "$_MC_JQ" --args -- "$@")" || return 2
  printf '%s\n' "$out"
  jq -e 'has("chains")' <<<"$out" >/dev/null || return 1
}
