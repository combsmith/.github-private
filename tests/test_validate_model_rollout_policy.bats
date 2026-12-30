#!/usr/bin/env bats
# Tests for scripts/validate-model-rollout-policy.py, the check on
# config/model-rollout-policy.yml (#2116, epic #2113; decision record ADR-0022).
# The validator fails when the file:
#   - cannot be read, is not YAML, or is not a mapping;
#   - lacks a required key, or has a key it does not know;
#   - holds a value of the wrong type or out of range;
#   - holds a `TBD` value anywhere, in any case.
#
# Each failing case starts from the committed file and changes one thing, and
# asserts the message for that rule, so a case cannot pass on an unrelated error.
#
# Run with: bats tests/test_validate_model_rollout_policy.bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  VALIDATOR="$ROOT/scripts/validate-model-rollout-policy.py"
  POLICY="$ROOT/config/model-rollout-policy.yml"
  FIXTURE="$BATS_TEST_TMPDIR/model-rollout-policy.yml"
}

# _mutate <python statements on `d`> — write the committed file, changed by the
# statements, to $FIXTURE. `d` is the parsed policy.
_mutate() {
  python3 - "$POLICY" "$FIXTURE" "$1" <<'PY'
import sys, yaml
src, dst, code = sys.argv[1], sys.argv[2], sys.argv[3]
with open(src) as f:
    d = yaml.safe_load(f)
exec(code)
with open(dst, "w") as f:
    yaml.safe_dump(d, f, sort_keys=False)
PY
}

# _validate — run the validator on $FIXTURE.
_validate() {
  run python3 "$VALIDATOR" --policy "$FIXTURE"
}

# _fails_with <text> — the last run failed, printed an ::error:: and <text>.
_fails_with() {
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"* ]]
  [[ "$output" == *"$1"* ]]
}

@test "the committed file passes" {
  run python3 "$VALIDATOR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"model-rollout-policy OK"* ]]
}

@test "an unchanged round-trip copy passes" {
  _mutate "pass"
  _validate
  [ "$status" -eq 0 ]
}

# ── Reading ───────────────────────────────────────────────────────────────────

@test "a missing file fails" {
  run python3 "$VALIDATOR" --policy "$BATS_TEST_TMPDIR/nope.yml"
  _fails_with "could not read"
}

@test "malformed YAML fails" {
  printf 'version: [1\n' > "$FIXTURE"
  _validate
  _fails_with "not valid YAML"
}

@test "a file that is not a mapping fails" {
  printf -- '- 1\n- 2\n' > "$FIXTURE"
  _validate
  _fails_with "must be a mapping"
}

# ── Missing and unknown keys ──────────────────────────────────────────────────

@test "a missing top-level section fails" {
  _mutate "del d['kill_switch']"
  _validate
  _fails_with "kill_switch: missing"
}

@test "a missing nested key fails" {
  _mutate "del d['latency']['p95_max_increase_pct']"
  _validate
  _fails_with "latency.p95_max_increase_pct: missing"
}

@test "a missing spend-cap tier fails" {
  _mutate "del d['spend_cap_usd']['audit']"
  _validate
  _fails_with "spend_cap_usd.audit: missing"
}

@test "each missing key in the committed file is reported" {
  # Delete every leaf key in turn; each copy must fail and name that key.
  run python3 - "$POLICY" <<'PY'
import sys, yaml
with open(sys.argv[1]) as f:
    d = yaml.safe_load(f)
def leaves(node, prefix=()):
    if isinstance(node, dict):
        for k, v in node.items():
            yield from leaves(v, prefix + (k,))
    else:
        yield prefix
for p in leaves(d):
    print(".".join(p))
PY
  [ "$status" -eq 0 ]
  local keys="$output" key n=0
  while IFS= read -r key; do
    n=$((n + 1))
    _mutate "
p = '$key'.split('.')
node = d
for k in p[:-1]:
    node = node[k]
del node[p[-1]]"
    _validate
    [ "$status" -eq 1 ] || { echo "deleting $key did not fail"; return 1; }
    [[ "$output" == *"$key: missing"* ]] || { echo "deleting $key: $output"; return 1; }
  done <<< "$keys"
  [ "$n" -ge 20 ]
}

@test "an unknown top-level key fails" {
  _mutate "d['shaddow'] = {'window_cap_days': 7}"
  _validate
  _fails_with "shaddow: unknown key"
}

@test "an unknown nested key fails" {
  _mutate "d['cost']['max_increase_percent'] = 10"
  _validate
  _fails_with "cost.max_increase_percent: unknown key"
}

# ── TBD ───────────────────────────────────────────────────────────────────────

@test "a TBD number fails" {
  _mutate "d['cost']['max_increase_pct'] = 'TBD'"
  _validate
  _fails_with "cost.max_increase_pct: TBD"
}

@test "a TBD string fails even where any string is allowed" {
  _mutate "d['kill_switch']['repository_variable'] = 'tbd'"
  _validate
  _fails_with "kill_switch.repository_variable: TBD"
}

@test "a TBD list item fails" {
  _mutate "d['pause_triggers'].append('TBD')"
  _validate
  _fails_with "pause_triggers[19]: TBD"
}

@test "a TBD inside a longer string fails" {
  _mutate "d['default']['chain_source'] = 'TBD: pick a file'"
  _validate
  _fails_with "default.chain_source: TBD"
}

# ── Types and ranges ──────────────────────────────────────────────────────────

@test "the fallback order ADR-0023 replaced is rejected (#2948)" {
  _mutate "d['default']['fallback_order'] = 'keep_existing_next_hop'"
  _validate
  _fails_with "default.fallback_order: must be one of previous_current_then_existing_fallback_then_other_task"
}

@test "a string where a number belongs fails" {
  _mutate "d['spend_cap_usd']['triage'] = '25'"
  _validate
  _fails_with "spend_cap_usd.triage: must be a number"
}

@test "a boolean where a number belongs fails" {
  _mutate "d['rings']['spike_cap_multiplier'] = True"
  _validate
  _fails_with "rings.spike_cap_multiplier: must be a number"
}

@test "a fractional value where an integer belongs fails" {
  _mutate "d['shadow']['window_cap_days'] = 7.5"
  _validate
  _fails_with "shadow.window_cap_days: must be an integer"
}

@test "a number where a boolean belongs fails" {
  _mutate "d['large_prompts']['gate'] = 0"
  _validate
  _fails_with "large_prompts.gate: must be a boolean"
}

@test "a scalar where a list belongs fails" {
  _mutate "d['quality_gate']['routing_tiers'] = 'triage'"
  _validate
  _fails_with "quality_gate.routing_tiers: must be a list"
}

@test "an empty list fails" {
  _mutate "d['pause_triggers'] = []"
  _validate
  _fails_with "pause_triggers: must not be empty"
}

@test "a section that is not a mapping fails" {
  _mutate "d['latency'] = 10"
  _validate
  _fails_with "latency: must be a mapping"
}

@test "a negative tolerance fails" {
  _mutate "d['latency']['p50_max_increase_pct'] = -5"
  _validate
  _fails_with "latency.p50_max_increase_pct: must be >= 0"
}

@test "an agreement above 100 percent fails" {
  _mutate "d['eval_judge']['min_calibration_agreement_pct'] = 101"
  _validate
  _fails_with "eval_judge.min_calibration_agreement_pct: must be <= 100"
}

@test "a value outside its allowed set fails" {
  _mutate "d['refusal']['at_triage'] = 'fall_back'"
  _validate
  _fails_with "refusal.at_triage: must be one of"
}

@test "INSUFFICIENT data may only wait" {
  _mutate "d['insufficient_data'] = 'pass'"
  _validate
  _fails_with "insufficient_data: must be one of"
}

@test "a routing tier that is not a chain tier fails" {
  _mutate "d['quality_gate']['routing_tiers'] = ['triage', 'duck']"
  _validate
  _fails_with "quality_gate.routing_tiers[1]: must be one of"
}

@test "a kill-switch name that is not a variable name fails" {
  _mutate "d['kill_switch']['repository_variable'] = 'model-rollout-paused'"
  _validate
  _fails_with "kill_switch.repository_variable: must match"
}

@test "a price source that is not an https URL fails" {
  _mutate 'd["cost"]["price_source"]["claude"] = "http://example.com/pricing"'
  _validate
  _fails_with "cost.price_source.claude: must match"
  _mutate 'd["cost"]["price_source"]["claude"] = "https://example.com/a b"'
  _validate
  _fails_with "cost.price_source.claude: must match"
}

@test "a provider that is off, or not watched, needs its reason (#2131)" {
  for key in detection.disabled retirement.not_watched; do
    _mutate "d['${key%.*}']['${key#*.}']['copilot'] = ''"
    _validate
    _fails_with "$key.copilot: must match"
    _mutate "del d['${key%.*}']['${key#*.}']"
    _validate
    _fails_with "$key: missing"
  done
}

@test "a Gemini source that is missing or not an https URL fails (#2131)" {
  _mutate 'd["retirement"]["source"]["gemini"] = "ftp://example.com"'
  _validate
  _fails_with "retirement.source.gemini: must match"
  _mutate 'del d["cost"]["price_source"]["gemini"]'
  _validate
  _fails_with "cost.price_source.gemini: missing"
  _mutate 'del d["default"]["rate_limit_source"]["gemini"]'
  _validate
  _fails_with "default.rate_limit_source.gemini: missing"
}

@test "a watch interval shorter than the schedule, or a watch of no days, fails (#2129)" {
  _mutate "d['post_promotion_watch']['interval_hours'] = 3"
  _validate
  _fails_with "post_promotion_watch.interval_hours: must be >= 4"
  _mutate "d['post_promotion_watch']['days_after_stable'] = 0"
  _validate
  _fails_with "post_promotion_watch.days_after_stable: must be >= 1"
}

@test "a retirement lead time that is missing, negative or not whole days fails" {
  _mutate "del d['retirement']"
  _validate
  _fails_with "retirement: missing"
  _mutate "d['retirement']['min_lead_days'] = -1"
  _validate
  _fails_with "retirement.min_lead_days: must be >= 0"
  _mutate "d['retirement']['min_lead_days'] = 1.5"
  _validate
  _fails_with "retirement.min_lead_days: must be an integer"
}

@test "an unknown pause trigger fails" {
  _mutate "d['pause_triggers'].append('feeling_unsure')"
  _validate
  _fails_with "pause_triggers[19]: must be one of"
}

@test "a duplicated pause trigger fails" {
  _mutate "d['pause_triggers'].append('holdout_regression')"
  _validate
  _fails_with "pause_triggers: duplicate"
}

@test "an unsupported schema version fails" {
  _mutate "d['version'] = 2"
  _validate
  _fails_with "version: must be one of"
}

@test "every failure is reported, not only the first" {
  _mutate "
del d['kill_switch']
d['cost']['max_increase_pct'] = 'TBD'"
  _validate
  _fails_with "kill_switch: missing"
  [[ "$output" == *"cost.max_increase_pct: TBD"* ]]
}

@test "a non-finite number fails" {
  _mutate "d['eval_judge']['min_calibration_agreement_pct'] = float('nan')"
  _validate
  _fails_with "eval_judge.min_calibration_agreement_pct: must be a finite number"
  _mutate "d['cost']['max_increase_pct'] = float('inf')"
  _validate
  _fails_with "cost.max_increase_pct: must be a finite number"
}

@test "a duplicate mapping key fails as invalid YAML" {
  printf 'version: 1\nversion: 1\n' > "$FIXTURE"
  _validate
  _fails_with "duplicate key"
}

@test "invalid UTF-8 is reported, not a traceback" {
  printf '\377\376bad' > "$FIXTURE"
  _validate
  _fails_with "could not read"
  [[ "$output" != *"Traceback"* ]]
}

@test "a kill-switch name with a trailing newline fails" {
  _mutate "d['kill_switch']['repository_variable'] = 'MODEL_ROLLOUT_PAUSED\n'"
  _validate
  _fails_with "kill_switch.repository_variable: must match"
}

@test "a YAML merge key is accepted" {
  python3 - "$POLICY" "$FIXTURE" <<'PY'
import sys
src, dst = sys.argv[1:3]
text = open(src).read()
text = text.replace("latency:\n", "latency:\n  <<: {p50_max_increase_pct: 10}\n", 1)
open(dst, "w").write(text)
PY
  _validate
  [ "$status" -eq 0 ]
}

@test "a duplicate key inside a merged mapping fails" {
  printf 'a: &x {k: 1, k: 2}\nb:\n  <<: *x\n' > "$FIXTURE"
  _validate
  _fails_with "duplicate key"
}

@test "a repeated merge key fails" {
  python3 - "$POLICY" "$FIXTURE" <<'PY'
import sys
src, dst = sys.argv[1:3]
text = open(src).read()
text = text.replace("latency:\n", "latency:\n  <<: {p50_max_increase_pct: 10}\n  <<: {p50_max_increase_pct: 20}\n", 1)
open(dst, "w").write(text)
PY
  _validate
  _fails_with "duplicate key '<<'"
}

@test "a reused merged anchor with an explicit key override is not a duplicate" {
  python3 - "$POLICY" "$FIXTURE" <<'PY'
import sys
src, dst = sys.argv[1:3]
text = open(src).read()
text = text.replace("shadow:\n", "shadow:\n  <<: [&x {<<: {window_cap_days: 3}, window_cap_days: 4}, *x]\n", 1)
open(dst, "w").write(text)
PY
  _validate
  [ "$status" -eq 0 ]
  [[ "$output" != *"duplicate key"* ]]
}

@test "a recursive YAML alias is reported, not a traceback" {
  printf 'version: 1\nextra: &loop [*loop]\n' > "$FIXTURE"
  _validate
  _fails_with "recursive YAML alias"
  [[ "$output" != *"Traceback"* ]]
}

@test "the held-out sets, retry limit and shadow bars are checked (#2127)" {
  _mutate "d['quality_gate']['sets_by_task']['duck'] = []"
  _validate
  _fails_with "quality_gate.sets_by_task.duck: must not be empty"
  _mutate "d['quality_gate']['sets_by_task']['fable'] = ['triage']"
  _validate
  _fails_with "quality_gate.sets_by_task.fable: unknown key"
  _mutate "d['quality_gate']['sets_by_task']['deep'] = ['../deep']"
  _validate
  _fails_with "quality_gate.sets_by_task.deep[0]: must match"
  _mutate "d['quality_gate']['max_infra_retries'] = -1"
  _validate
  _fails_with "quality_gate.max_infra_retries: must be >= 0"
  _mutate "d['shadow']['min_prs'] = 0"
  _validate
  _fails_with "shadow.min_prs: must be >= 1"
  _mutate "d['shadow']['min_escalate_agreement_pct'] = 101"
  _validate
  _fails_with "shadow.min_escalate_agreement_pct: must be <= 100"
}

@test "the decided shadow bars are 50 PRs and 90% agreement (#2127)" {
  grep -qx '  min_prs: 50' "$POLICY"
  grep -qx '  min_escalate_agreement_pct: 90' "$POLICY"
}

@test "required_days_by_model is optional, and its values are checked" {
  _mutate "d['data_retention'].pop('required_days_by_model', None)"
  _validate
  [ "$status" -eq 0 ]
  _mutate "d['data_retention']['required_days_by_model'] = {'claude-x': 90}"
  _validate
  [ "$status" -eq 0 ]
  _mutate "d['data_retention']['required_days_by_model'] = {'claude-x': 'long'}"
  _validate
  _fails_with "data_retention.required_days_by_model.claude-x: must be a number"
  _mutate "d['data_retention']['required_days_by_model'] = 30"
  _validate
  _fails_with "data_retention.required_days_by_model: must be a mapping"
}

# ── Promotion keys (#2128) ────────────────────────────────────────────────────

@test "a gated task without a traffic stream, or with a malformed one, fails" {
  _mutate "del d['rings']['traffic_by_task']['deep']"
  _validate
  _fails_with "rings.traffic_by_task.deep: missing"
  _mutate "d['rings']['traffic_by_task']['deep'] = ['pr-review']"
  _validate
  _fails_with "rings.traffic_by_task.deep"
}

@test "the promotion limits must be whole numbers of at least 1, and the rate-limit source an https URL" {
  _mutate "d['rings']['min_calls'] = 0"
  _validate
  _fails_with "rings.min_calls"
  _mutate "d['rings']['max_sweeps_to_next'] = 0"
  _validate
  _fails_with "rings.max_sweeps_to_next"
  _mutate "d['default']['rate_limit_source']['claude'] = 'http://x'"
  _validate
  _fails_with "default.rate_limit_source.claude"
}

@test "the limits on inconclusive windows and failed calls are checked (#3062)" {
  _mutate "del d['shadow']['max_insufficient_windows']"
  _validate
  _fails_with "shadow.max_insufficient_windows: missing"
  _mutate "d['shadow']['max_insufficient_windows'] = 0"
  _validate
  _fails_with "shadow.max_insufficient_windows: must be >= 1"
  _mutate "d['shadow']['max_failed_calls_pct'] = 101"
  _validate
  _fails_with "shadow.max_failed_calls_pct: must be <= 100"
}

@test "a failed-call limit that one failure in min_prs calls would break fails (#3062)" {
  _mutate "d['shadow'].update(min_prs=50, max_failed_calls_pct=1.9)"
  _validate
  _fails_with "shadow.max_failed_calls_pct: must allow one failed call in shadow.min_prs"
  _mutate "d['shadow'].update(min_prs=50, max_failed_calls_pct=2)"
  _validate
  [ "$status" -eq 0 ]
}
