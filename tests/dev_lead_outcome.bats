#!/usr/bin/env bats
# Tests for the dev-lead job-end outcome record (#2709, epic #2703, discussion
# #2695 gap 2):
#
#   pure      scripts/lib/dev-lead-outcome.sh: the record builder, the helpers
#             that read the token ledger (engines used) and the engine.sh fallback
#             sidecar (fallback and why), and the OTLP/JSON converter. Covers the
#             four cases the story names: a Claude-only run, a run that fell back
#             to another engine, a held run, and a run with missing inputs
#             (fields are null, never a failure), plus a full fallback where no
#             Claude session ran.
#   wiring    the advisory always() step in .github/workflows/dev-lead-reusable.yml
#             that builds the record and posts it to the local collector, read
#             with yq and run against a fake collector.
#   collector the converted record goes through the REAL collector
#             (otel/collector.yaml) and survives its allowlist redaction, with the
#             story-4 resource attributes. Skipped when the pinned binary cannot
#             be fetched, except in CI, where it fails.
#
# Run: scripts/test-local.sh tests/dev_lead_outcome.bats

bats_require_minimum_version 1.5.0

STEP="Record dev-lead run outcome (advisory)"

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  WF="${REPO_ROOT}/.github/workflows/dev-lead-reusable.yml"
  CONFIG="${REPO_ROOT}/otel/collector.yaml"
  # shellcheck source=scripts/lib/otel-attrs.sh
  source "${REPO_ROOT}/scripts/lib/otel-attrs.sh"
  # shellcheck source=scripts/lib/dev-lead-outcome.sh
  source "${REPO_ROOT}/scripts/lib/dev-lead-outcome.sh"
  unset GITHUB_ACTIONS GITHUB_REPOSITORY GITHUB_WORKFLOW GITHUB_WORKFLOW_REF GITHUB_REF \
    GITHUB_RUN_ID GITHUB_RUN_ATTEMPT PR_NUMBER ISSUE_NUMBER OTEL_SOURCE OTEL_PERSONA \
    OTEL_JOB_WORKFLOW_REF TOKEN_LOG_FILE ENGINE_FALLBACK_LOG_FILE ENGINE_INVOCATION_LOG_FILE \
    HOLD_LABEL_APPLIED_FILE
}

teardown() {
  local f
  for f in "${BATS_TEST_TMPDIR}"/*.pid; do
    [ -f "$f" ] || continue
    kill "$(cat "$f")" 2>/dev/null || true
  done
}

# _field <json> <jq filter>
_field() { jq -c "$2" <<< "$1"; }

# A token ledger line as emit_token_record writes it.
_tok() {
  printf '{"ts":"2026-12-06T00:00:00Z","workflow":"dev-lead","tier":"%s","engine":"%s","model":"%s","input_tokens":10,"output_tokens":5,"run_id":"1"}\n' "$1" "$2" "$3"
}

# ---------------------------------------------------------------------------
# sourcing
# ---------------------------------------------------------------------------

@test "sourcing the lib defines the functions and runs nothing" {
  run bash -c 'set +e; before="$-"; source "$1/scripts/lib/dev-lead-outcome.sh" > "$2" 2>&1; [ ! -s "$2" ] && [ "$-" = "$before" ] && declare -F dev_lead_outcome_record dev_lead_outcome_otlp outcome_engines_used outcome_fallback_reason >/dev/null' _ "$REPO_ROOT" "${BATS_TEST_TMPDIR}/source.out"
  [ "$status" -eq 0 ]
}

# ---------------------------------------------------------------------------
# outcome_engines_used: the token ledger (emit_token_record) -> engines
# ---------------------------------------------------------------------------

@test "engines: distinct engines in first-seen order" {
  run outcome_engines_used < <(_tok action claude claude-sonnet-5-5; _tok action gemini gemini-pro; _tok triage claude claude-haiku-5-5)
  [ "$status" -eq 0 ]
  [ "$output" = "claude,gemini" ]
}

@test "engines: empty ledger, malformed lines and odd engine names print nothing and never fail" {
  run outcome_engines_used < /dev/null
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run outcome_engines_used <<< $'not json\n{"engine":"../../etc"}\n{"engine":42}\n{"engine":""}\n{}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "engines: invocation lines count a failed call, before the token ledger (#2747)" {
  # Claude failed (no token record), Gemini served, the duck ran on Claude.
  run outcome_engines_used < <(printf 'claude\tfailed\ngemini\tserved\n'; _tok action gemini gemini-pro; _tok duck claude claude-sonnet-5-5)
  [ "$status" -eq 0 ]
  [ "$output" = "claude,gemini" ]
  # Claude failed, nothing served.
  run outcome_engines_used <<< $'claude\tfailed'
  [ "$status" -eq 0 ]
  [ "$output" = "claude" ]
}

@test "engines: malformed invocation lines are ignored (#2747)" {
  run outcome_engines_used <<< $'claude\tskipped\nclaude\nCLAUDE\tfailed\n../x\tserved\nclaude\tfailed\textra\n\tserved'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# ---------------------------------------------------------------------------
# outcome_fallback_reason: the engine.sh sidecar -> why
# ---------------------------------------------------------------------------

@test "fallback reason: engine:reason pairs, one per engine, first reason wins" {
  run outcome_fallback_reason <<< $'claude\trate-limited\ngemini\tunconfigured\nclaude\trate-limited'
  [ "$status" -eq 0 ]
  [ "$output" = "claude:rate-limited,gemini:unconfigured" ]
}

@test "fallback reason: an empty sidecar or malformed lines print nothing" {
  run outcome_fallback_reason < /dev/null
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run outcome_fallback_reason <<< $'claude\nCLAUDE\tRate Limited\nx/y\trate-limited\n\t\n'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# ---------------------------------------------------------------------------
# dev_lead_outcome_record: the four story cases
# ---------------------------------------------------------------------------

@test "record: a Claude-only run" {
  run dev_lead_outcome_record run_id=123456 run_attempt=1 repository=combsmith/widget \
    pr_number=42 issue_number= conclusion=success hold_applied=false \
    engines_used=claude fallback=false fallback_reason=
  [ "$status" -eq 0 ]
  [ "$output" = '{"run_id":123456,"run_attempt":1,"repository":"combsmith/widget","pr_number":42,"issue_number":null,"hold_applied":false,"conclusion":"success","engines_used":"claude","fallback":false,"fallback_reason":null,"intent":null,"cc_blocks":null,"cc_verdict":null,"rate_limit_source":null}' ]
}

@test "record: a run that fell back to another engine" {
  run dev_lead_outcome_record run_id=7 run_attempt=2 repository=combsmith/widget \
    issue_number=9 conclusion=success hold_applied=false \
    engines_used=claude,gemini fallback=true fallback_reason=claude:rate-limited
  [ "$status" -eq 0 ]
  [ "$(_field "$output" '.fallback')" = "true" ]
  [ "$(_field "$output" '.fallback_reason')" = '"claude:rate-limited"' ]
  [ "$(_field "$output" '.engines_used')" = '"claude,gemini"' ]
  [ "$(_field "$output" '.issue_number')" = "9" ]
  [ "$(_field "$output" '.run_attempt')" = "2" ]
}

@test "record: a held run" {
  run dev_lead_outcome_record run_id=7 run_attempt=1 repository=combsmith/widget \
    pr_number=42 conclusion=success hold_applied=true engines_used=claude fallback=false
  [ "$status" -eq 0 ]
  [ "$(_field "$output" '.hold_applied')" = "true" ]
}

@test "record: missing inputs are null, never a failure" {
  run dev_lead_outcome_record
  [ "$status" -eq 0 ]
  [ "$output" = '{"run_id":null,"run_attempt":null,"repository":null,"pr_number":null,"issue_number":null,"hold_applied":null,"conclusion":null,"engines_used":null,"fallback":null,"fallback_reason":null,"intent":null,"cc_blocks":null,"cc_verdict":null,"rate_limit_source":null}' ]
}

@test "record: malformed values are null, an unknown key is ignored, and it still exits 0" {
  run dev_lead_outcome_record run_id=abc run_attempt=-1 repository='a/b/c' pr_number='4 2' \
    conclusion='Not A Status' hold_applied=maybe engines_used='claude;rm' fallback=yes \
    fallback_reason='claude: rate limited' bogus=1 noequals
  [ "$status" -eq 0 ]
  [ "$(_field "$output" '[.[] | select(. != null)] | length')" = "0" ]
}

@test "record: the hook fields are kept when valid (#3114)" {
  local v
  run dev_lead_outcome_record intent=fix-reviews cc_blocks=2 cc_verdict=applied rate_limit_source=structured
  [ "$status" -eq 0 ]
  [ "$(_field "$output" '[.intent, .cc_blocks, .cc_verdict, .rate_limit_source]')" = '["fix-reviews",2,"applied","structured"]' ]
  # a hook that ran and never blocked is 0, not null
  run dev_lead_outcome_record cc_blocks=0
  [ "$(_field "$output" '.cc_blocks')" = "0" ]
  for v in applied partial not-applied no-changes blocked failed; do
    [ "$(dev_lead_outcome_record cc_verdict="$v" | jq -r .cc_verdict)" = "$v" ]
  done
  for v in structured regex both; do
    [ "$(dev_lead_outcome_record rate_limit_source="$v" | jq -r .rate_limit_source)" = "$v" ]
  done
}

@test "record: unknown or malformed hook fields are null (#3114)" {
  local args
  for args in "intent=fix-everything cc_blocks=-1 cc_verdict=rate-limited rate_limit_source=guess" \
    "intent=Fix cc_blocks=1.5 cc_verdict=APPLIED rate_limit_source=regex,both" \
    "intent= cc_blocks=1234567 cc_verdict= rate_limit_source="; do
    # shellcheck disable=SC2086 # one argument per word
    run dev_lead_outcome_record $args
    [ "$status" -eq 0 ]
    [ "$(_field "$output" '[.[] | select(. != null)] | length')" = "0" ]
  done
}

@test "record: every intent dev-lead-intent.sh can emit is accepted (#3114)" {
  local v intents
  intents="$(grep -oE 'emit_intent "[a-z-]+"' "$REPO_ROOT/scripts/dev-lead-intent.sh" | cut -d'"' -f2 | sort -u)"
  [ "$(wc -l <<< "$intents")" -ge 8 ]
  while IFS= read -r v; do
    [ "$(dev_lead_outcome_record intent="$v" | jq -r .intent)" = "$v" ] || { echo "not accepted: $v"; return 1; }
  done <<< "$intents"
}

@test "sidecars: the first valid rate-limit source, and the claim-correction arguments (#3114)" {
  [ "$(printf 'junk\nstructured\nregex\n' | outcome_rate_limit_source)" = "structured" ]
  [ -z "$(printf 'junk\n' | outcome_rate_limit_source)" ]
  [ "$(printf 'cc_blocks=1\ncc_verdict=applied\ncc_verdict=failed\nrun_id=9\n' | outcome_cc_args)" = "$(printf 'cc_blocks=1\ncc_verdict=applied')" ]
  [ "$(printf 'cc_blocks=\ncc_verdict=no-changes\n' | outcome_cc_args)" = "cc_verdict=no-changes" ]
  run bash -eo pipefail -c 'source "$1"; outcome_rate_limit_source < /dev/null; outcome_cc_args < /dev/null' _ "$REPO_ROOT/scripts/lib/dev-lead-outcome.sh"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "record: a fallback reason without an explicit flag implies fallback=true" {
  run dev_lead_outcome_record fallback_reason=claude:rate-limited
  [ "$status" -eq 0 ]
  [ "$(_field "$output" '.fallback')" = "true" ]
}

@test "record: a full fallback where no Claude session ran still yields a record" {
  run dev_lead_outcome_record run_id=8 run_attempt=1 repository=combsmith/widget issue_number=5 \
    conclusion=failure hold_applied=false engines_used=gemini fallback=true \
    fallback_reason=claude:rate-limited
  [ "$status" -eq 0 ]
  [ "$(_field "$output" '.engines_used')" = '"gemini"' ]
  [ "$(_field "$output" '.conclusion')" = '"failure"' ]
  [ "$(_field "$output" '.fallback')" = "true" ]
}

# ---------------------------------------------------------------------------
# dev_lead_outcome_otlp: the OTLP/JSON log record for the collector
# ---------------------------------------------------------------------------

@test "otlp: one log record named dev_lead.run_outcome, with the story-4 resource attributes" {
  export GITHUB_ACTIONS=true GITHUB_REPOSITORY=combsmith/widget GITHUB_WORKFLOW='Dev Lead' \
    GITHUB_RUN_ID=123 GITHUB_RUN_ATTEMPT=1 PR_NUMBER=42 OTEL_PERSONA=dev-lead
  local record attrs
  record="$(dev_lead_outcome_record run_id=123 run_attempt=1 repository=combsmith/widget pr_number=42 \
    conclusion=success hold_applied=true engines_used=claude,gemini fallback=true \
    fallback_reason=claude:rate-limited)"
  attrs="$(otel_resource_attributes)"
  run dev_lead_outcome_otlp "$record" "$attrs" 1765000000000000000
  [ "$status" -eq 0 ]
  [ "$(_field "$output" '.resourceLogs | length')" = "1" ]
  [ "$(_field "$output" '[.resourceLogs[].scopeLogs[].logRecords[]] | length')" = "1" ]
  local res rec
  res="$(_field "$output" '.resourceLogs[0].resource.attributes | map({(.key): .value.stringValue}) | add')"
  [ "$(_field "$res" '.source')" = '"claude-code-ci"' ]
  [ "$(_field "$res" '.persona')" = '"dev-lead"' ]
  [ "$(_field "$res" '."github.repository"')" = '"combsmith/widget"' ]
  [ "$(_field "$res" '."github.workflow"')" = '"Dev Lead"' ]
  [ "$(_field "$res" '."github.run_id"')" = '"123"' ]
  [ "$(_field "$res" '."github.run_attempt"')" = '"1"' ]
  [ "$(_field "$res" '."github.pr_number"')" = '"42"' ]
  rec="$(_field "$output" '.resourceLogs[0].scopeLogs[0].logRecords[0]')"
  [ "$(_field "$rec" '.timeUnixNano')" = '"1765000000000000000"' ]
  [ "$(_field "$rec" '.attributes[] | select(.key == "event.name") | .value.stringValue')" = '"dev_lead.run_outcome"' ]
  [ "$(_field "$rec" '.attributes[] | select(.key == "dev_lead.conclusion") | .value.stringValue')" = '"success"' ]
  [ "$(_field "$rec" '.attributes[] | select(.key == "dev_lead.hold_applied") | .value.boolValue')" = "true" ]
  [ "$(_field "$rec" '.attributes[] | select(.key == "dev_lead.engines_used") | .value.stringValue')" = '"claude,gemini"' ]
  [ "$(_field "$rec" '.attributes[] | select(.key == "dev_lead.fallback") | .value.boolValue')" = "true" ]
  [ "$(_field "$rec" '.attributes[] | select(.key == "dev_lead.fallback_reason") | .value.stringValue')" = '"claude:rate-limited"' ]
}

@test "otlp: the hook fields map to dev_lead.* attributes, the count as an int (#3114)" {
  run dev_lead_outcome_otlp "$(dev_lead_outcome_record intent=fix-reviews cc_blocks=0 cc_verdict=partial rate_limit_source=both)" ""
  [ "$status" -eq 0 ]
  [ "$(_field "$output" '.resourceLogs[0].scopeLogs[0].logRecords[0].attributes | map({(.key): .value}) | add | del(."event.name")')" = \
    '{"dev_lead.intent":{"stringValue":"fix-reviews"},"dev_lead.cc_blocks":{"intValue":"0"},"dev_lead.cc_verdict":{"stringValue":"partial"},"dev_lead.rate_limit_source":{"stringValue":"both"}}' ]
}

@test "otlp: null fields are omitted; a record of nulls and no resource still converts" {
  run dev_lead_outcome_otlp "$(dev_lead_outcome_record)" ""
  [ "$status" -eq 0 ]
  [ "$(_field "$output" '.resourceLogs[0].resource.attributes')" = "[]" ]
  [ "$(_field "$output" '[.resourceLogs[0].scopeLogs[0].logRecords[0].attributes[].key]')" = '["event.name"]' ]
}

@test "otlp: an unparseable record still yields a valid payload with only event.name" {
  run dev_lead_outcome_otlp "not json" "source=claude-code-ci"
  [ "$status" -eq 0 ]
  [ "$(_field "$output" '[.resourceLogs[0].scopeLogs[0].logRecords[0].attributes[].key]')" = '["event.name"]' ]
}

@test "otlp: percent-encoded resource values are decoded" {
  run dev_lead_outcome_otlp "$(dev_lead_outcome_record)" "github.workflow=Dev%20Lead%2C%20v2,source=claude-code-ci"
  [ "$status" -eq 0 ]
  [ "$(_field "$output" '.resourceLogs[0].resource.attributes[] | select(.key == "github.workflow") | .value.stringValue')" = '"Dev Lead, v2"' ]
}

@test "otlp: a percent sign not followed by two hex digits stays literal" {
  run dev_lead_outcome_otlp "$(dev_lead_outcome_record)" "github.workflow=test%g%s%4,source=a%2Fb"
  [ "$status" -eq 0 ]
  [ "$(_field "$output" '.resourceLogs[0].resource.attributes[] | select(.key == "github.workflow") | .value.stringValue')" = '"test%g%s%4"' ]
  [ "$(_field "$output" '.resourceLogs[0].resource.attributes[] | select(.key == "source") | .value.stringValue')" = '"a/b"' ]
}

@test "hold: mark_hold_applied touches the sidecar, and fix-issue escalation uses it" {
  source "${REPO_ROOT}/scripts/lib/hold-label.sh"
  export HOLD_LABEL_APPLIED_FILE="${BATS_TEST_TMPDIR}/hold-applied"
  mark_hold_applied
  [ -e "$HOLD_LABEL_APPLIED_FILE" ]
  rm -f "$HOLD_LABEL_APPLIED_FILE"
  gh() { return 0; }
  add_label_rest() { return 0; }
  # shellcheck disable=SC1090
  eval "$(sed -n '/^ensure_needs_human_label()/,/^}/p' "${REPO_ROOT}/scripts/dev-lead-fix-issue.sh")"
  REPO=o/r ISSUE_NUMBER=1 NEEDS_HUMAN_LABEL=dev-lead:needs-human ensure_needs_human_label
  [ -e "$HOLD_LABEL_APPLIED_FILE" ]
  rm -f "$HOLD_LABEL_APPLIED_FILE"
  add_label_rest() { return 1; }
  REPO=o/r ISSUE_NUMBER=1 NEEDS_HUMAN_LABEL=dev-lead:needs-human ensure_needs_human_label
  [ ! -e "$HOLD_LABEL_APPLIED_FILE" ]
}

@test "wiring: a handoff makes hold_applied null (the push job may still hold)" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  _workdir
  export OTELCOL_OTLP_PORT=1 HANDOFF=true
  _run_step
  [ "$status" -eq 0 ]
  [[ "$output" == *'"hold_applied":null'* ]]
  [ "$(_step "$STEP" '.env.HANDOFF')" = '${{ steps.handoff.outputs.handoff }}' ]
}

@test "otlp: every record attribute key is on the collector allowlist" {
  local allowed key
  allowed="$(yq -r '.processors.redaction.allowed_keys[]' "$CONFIG")"
  while IFS= read -r key; do
    grep -qxF -- "$key" <<< "$allowed" || { echo "not allowlisted: $key"; return 1; }
  done < <(dev_lead_outcome_otlp "$(dev_lead_outcome_record run_id=1 run_attempt=1 repository=o/r pr_number=1 \
    issue_number=1 conclusion=success hold_applied=true engines_used=claude fallback=true \
    fallback_reason=claude:rate-limited intent=fix-reviews cc_blocks=1 cc_verdict=applied \
    rate_limit_source=regex)" "" | jq -r '.resourceLogs[].scopeLogs[].logRecords[].attributes[].key')
}

@test "config: each dev_lead.* key is type-checked by transform/sanitize on logs and metrics" {
  local key
  for key in dev_lead.conclusion dev_lead.hold_applied dev_lead.engines_used dev_lead.fallback dev_lead.fallback_reason \
    dev_lead.intent dev_lead.cc_blocks dev_lead.cc_verdict dev_lead.rate_limit_source; do
    K="$key" yq -e '.processors.redaction.allowed_keys[] | select(. == strenv(K))' "$CONFIG" >/dev/null || { echo "not allowlisted: $key"; return 1; }
    for scope in log resource; do
      K="$key" S="$scope" yq -e '.processors["transform/sanitize"].log_statements[] | select(test("^delete_key\\(" + strenv(S) + "\\.attributes, \"" + strenv(K) + "\"\\)"))' "$CONFIG" >/dev/null \
        || { echo "no log rule: $scope $key"; return 1; }
    done
    for scope in datapoint resource; do
      K="$key" S="$scope" yq -e '.processors["transform/sanitize"].metric_statements[] | select(test("^delete_key\\(" + strenv(S) + "\\.attributes, \"" + strenv(K) + "\"\\)"))' "$CONFIG" >/dev/null \
        || { echo "no metric rule: $scope $key"; return 1; }
    done
  done
}

# ---------------------------------------------------------------------------
# wiring: the always() step in dev-lead-reusable.yml
# ---------------------------------------------------------------------------

_step() { NAME="$1" yq -r ".jobs.dispatch.steps[] | select(.name == strenv(NAME)) | $2" "$WF"; }
_index() { NAME="$1" yq -r '.jobs.dispatch.steps | to_entries | .[] | select(.value.name == strenv(NAME)) | .key' "$WF"; }

@test "wiring: the step is advisory (continue-on-error, bounded) and runs if: always()" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  [ -n "$(_index "$STEP")" ]
  [ "$(_step "$STEP" '.["continue-on-error"]')" = "true" ]
  [ "$(_step "$STEP" '.["timeout-minutes"]')" = "1" ]
  [[ "$(_step "$STEP" '.if')" == always\(\)* ]]
  [[ "$(_step "$STEP" '.if')" == *"vars.OTEL_PROBE != 'true'"* ]]
}

@test "wiring: the step runs after every handler and before the collector flush" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  local me flush i name
  me="$(_index "$STEP")"
  flush="$(_index "Flush OTel collector (advisory)")"
  (( me < flush ))
  while IFS=$'\t' read -r i name; do
    (( i < me )) || { echo "handler after the outcome step: $name"; return 1; }
  done < <(yq -r '.jobs.dispatch.steps | to_entries | .[] | select(.value.name | test("^Run |^Enable auto-merge")) | [.key, .value.name] | @tsv' "$WF")
}

@test "wiring: the job env names the hold and fallback sidecars; the step passes the job status" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  [ "$(yq -r '.jobs.dispatch.env.ENGINE_FALLBACK_LOG_FILE' "$WF")" = '/tmp/dev-lead-engine-fallback-${{ github.run_id }}.tsv' ]
  [ "$(yq -r '.jobs.dispatch.env.ENGINE_INVOCATION_LOG_FILE' "$WF")" = '/tmp/dev-lead-engine-invocations-${{ github.run_id }}.tsv' ]
  [ "$(yq -r '.jobs.dispatch.env.HOLD_LABEL_APPLIED_FILE' "$WF")" = '/tmp/dev-lead-hold-applied-${{ github.run_id }}' ]
  [ "$(_step "$STEP" '.env.JOB_STATUS')" = '${{ job.status }}' ]
  [ "$(_step "$STEP" '.env.OTELCOL_OTLP_PORT')" = "4318" ]
  [ "$(_step "$STEP" '.env.OTEL_DIR')" = '${{ runner.temp }}/otel-${{ github.run_id }}' ]
  [ "$(_step "$STEP" '.env.OTEL_PERSONA')" = "dev-lead" ]
}

# _workdir: a workspace shaped like the dispatch job's, with the sidecars.
_workdir() {
  WORK="${BATS_TEST_TMPDIR}/work"
  mkdir -p "$WORK"
  ln -s "$REPO_ROOT" "$WORK/.dev-lead"
  export OTEL_DIR="${BATS_TEST_TMPDIR}/otel"
  mkdir -p "$OTEL_DIR/out"
  export TOKEN_LOG_FILE="${BATS_TEST_TMPDIR}/token.jsonl"
  export ENGINE_FALLBACK_LOG_FILE="${BATS_TEST_TMPDIR}/fallback.tsv"
  export ENGINE_INVOCATION_LOG_FILE="${BATS_TEST_TMPDIR}/invocations.tsv"
  export HOLD_LABEL_APPLIED_FILE="${BATS_TEST_TMPDIR}/hold-applied"
  export ENGINE_RATE_LIMIT_SOURCE_FILE="${BATS_TEST_TMPDIR}/rate-limit-source"
  export CLAIM_CORRECTION_OUTCOME_FILE="${BATS_TEST_TMPDIR}/claim-correction"
  export RUN_INTENT=fix-reviews
  export GITHUB_ACTIONS=true GITHUB_REPOSITORY=combsmith/widget GITHUB_WORKFLOW=dev-lead \
    GITHUB_RUN_ID=555 GITHUB_RUN_ATTEMPT=1 OTEL_PERSONA=dev-lead PR_NUMBER=42 ISSUE_NUMBER= \
    JOB_STATUS=success AGENT_REF=refs/tags/dev-lead/v1-ring0
}

_run_step() {
  local script="${BATS_TEST_TMPDIR}/step.sh"
  _step "$STEP" '.run' > "$script"
  [ -s "$script" ]
  cd "$WORK" && run bash -e "$script"
}

@test "wiring (behavioral): no collector -> the record is logged, nothing posted, exit 0" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  _workdir
  export OTELCOL_OTLP_PORT=1
  _run_step
  [ "$status" -eq 0 ]
  [[ "$output" == *'"run_id":555'* ]]
  [[ "$output" == *"not shipped"* ]]
}

@test "wiring (behavioral): a fallback, held run is posted to the collector with its resource attributes" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  _workdir
  { _tok action claude claude-sonnet-5-5; _tok action gemini gemini-pro; } > "$TOKEN_LOG_FILE"
  printf 'claude\trate-limited\n' > "$ENGINE_FALLBACK_LOG_FILE"
  : > "$HOLD_LABEL_APPLIED_FILE"
  local capture="${BATS_TEST_TMPDIR}/capture.jsonl" portfile="${BATS_TEST_TMPDIR}/port"
  ( python3 -I "$REPO_ROOT/scripts/otel-probe-sink.py" --out "$capture" --port-file "$portfile" \
      >/dev/null 2>&1 < /dev/null 3>&- & echo "$!" > "$OTEL_DIR/collector.pid" )
  cp "$OTEL_DIR/collector.pid" "${BATS_TEST_TMPDIR}/sink.pid"
  local i
  for i in $(seq 1 50); do [ -s "$portfile" ] && break; sleep 0.1; done
  export OTELCOL_OTLP_PORT="$(cat "$portfile")"
  _run_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"sent to the collector"* ]]
  local payload rec res
  payload="$(jq -c 'select(.signal == "logs") | .payload' "$capture")"
  rec="$(_field "$payload" '.resourceLogs[0].scopeLogs[0].logRecords[0].attributes | map({(.key): .value}) | add')"
  res="$(_field "$payload" '.resourceLogs[0].resource.attributes | map({(.key): .value.stringValue}) | add')"
  [ "$(_field "$rec" '."dev_lead.hold_applied".boolValue')" = "true" ]
  [ "$(_field "$rec" '."dev_lead.fallback".boolValue')" = "true" ]
  [ "$(_field "$rec" '."dev_lead.fallback_reason".stringValue')" = '"claude:rate-limited"' ]
  [ "$(_field "$rec" '."dev_lead.engines_used".stringValue')" = '"claude,gemini"' ]
  [ "$(_field "$rec" '."dev_lead.conclusion".stringValue')" = '"success"' ]
  [ "$(_field "$res" '."github.run_id"')" = '"555"' ]
  [ "$(_field "$res" '.source')" = '"claude-code-ci"' ]
  [ "$(_field "$res" '.ring')" = '"ring0"' ]
  [ "$(_field "$res" '."github.pr_number"')" = '"42"' ]
}

@test "wiring (behavioral): no sidecars and no ledger -> hold and fallback are false, engines null" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  _workdir
  export OTELCOL_OTLP_PORT=1
  _run_step
  [ "$status" -eq 0 ]
  [[ "$output" == *'"hold_applied":false'* ]]
  [[ "$output" == *'"fallback":false'* ]]
  [[ "$output" == *'"engines_used":null'* ]]
}

@test "wiring (behavioral): Claude failed, Gemini served -> engines_used lists both (#2747)" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  _workdir
  export OTELCOL_OTLP_PORT=1
  # A failed Claude call writes no token record; only the invocation log has it.
  _tok action gemini gemini-pro > "$TOKEN_LOG_FILE"
  printf 'claude\trate-limited\n' > "$ENGINE_FALLBACK_LOG_FILE"
  printf 'claude\tfailed\ngemini\tserved\n' > "$ENGINE_INVOCATION_LOG_FILE"
  _run_step
  [ "$status" -eq 0 ]
  [[ "$output" == *'"engines_used":"claude,gemini"'* ]]
  [[ "$output" == *'"fallback":true'* ]]
}

@test "wiring (behavioral): Claude failed, nothing served -> engines_used is claude (#2747)" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  _workdir
  export OTELCOL_OTLP_PORT=1 JOB_STATUS=failure
  printf 'claude\tfailed\n' > "$ENGINE_INVOCATION_LOG_FILE"
  _run_step
  [ "$status" -eq 0 ]
  [[ "$output" == *'"engines_used":"claude"'* ]]
  [[ "$output" == *'"fallback":false'* ]]
  [[ "$output" == *'"conclusion":"failure"'* ]]
}

@test "wiring (behavioral): an engine skipped before any call is not in engines_used (#2747)" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  _workdir
  export OTELCOL_OTLP_PORT=1
  _tok action claude claude-sonnet-5-5 > "$TOKEN_LOG_FILE"
  printf 'gemini\tunconfigured\n' > "$ENGINE_FALLBACK_LOG_FILE"
  printf 'claude\tserved\n' > "$ENGINE_INVOCATION_LOG_FILE"
  _run_step
  [ "$status" -eq 0 ]
  [[ "$output" == *'"engines_used":"claude"'* ]]
}

# ---------------------------------------------------------------------------
# the hook results, and the second record of a handoff (#3114)
# ---------------------------------------------------------------------------

PUSH_STEP="Record push outcome (advisory)"
_push() { NAME="$1" yq -r "explode(.) | .jobs.push.steps[] | select(.name == strenv(NAME)) | $2" "$WF"; }

@test "wiring: each job names its hook sidecars, and the intent comes from outputs (#3114)" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  local cc='/tmp/dev-lead-claim-correction-${{ github.run_id }}'
  [ "$(yq -r '.jobs.dispatch.env.ENGINE_RATE_LIMIT_SOURCE_FILE' "$WF")" = '/tmp/dev-lead-rate-limit-source-${{ github.run_id }}' ]
  [ "$(yq -r '.jobs.dispatch.env.CLAIM_CORRECTION_OUTCOME_FILE' "$WF")" = "$cc" ]
  [ "$(yq -r '.jobs.push.env.CLAIM_CORRECTION_OUTCOME_FILE' "$WF")" = "$cc" ]
  [ "$(_step "$STEP" '.env.RUN_INTENT')" = '${{ steps.intent.outputs.intent_type }}' ]
  [ "$(_push "$PUSH_STEP" '.env.RUN_INTENT')" = '${{ needs.dispatch.outputs.intent }}' ]
  [ "$(_push "$PUSH_STEP" '.env.JOB_STATUS')" = '${{ job.status }}' ]
}

@test "wiring: the push job starts the collector before the push and records after it; all advisory (#3114)" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  local s start="Start OTel collector (advisory)" flush="Flush OTel collector (advisory)" upload="Upload push outcome (advisory)"
  for s in "$start" "$PUSH_STEP" "$flush" "$upload"; do
    [ "$(_push "$s" '.["continue-on-error"]')" = "true" ] || { echo "not advisory: $s"; return 1; }
    [[ "$(_push "$s" '.["timeout-minutes"]')" =~ ^[12]$ ]]
    [[ "$(_push "$s" '.if')" == *"vars.OTEL_PROBE != 'true'"* ]]
    [ "$s" = "$start" ] || [[ "$(_push "$s" '.if')" == always\(\)* ]]
  done
  [ "$(yq -r 'explode(.) | .jobs.push.steps[-4:] | .[].name' "$WF")" = "$(printf '%s\n' "Push the pass on the test-suite verdict" "$PUSH_STEP" "$flush" "$upload")" ]
  [ "$(yq -r 'explode(.) | .jobs.push.steps[].name' "$WF" | grep -nxF -e "$start" -e "Push the pass on the test-suite verdict" | cut -d: -f2 | head -1)" = "$start" ]
  # the collector process does not inherit the job's token
  [ "$(_push "$start" '.env | has("GH_TOKEN")')" = "true" ]
  [ -z "$(_push "$start" '.env.GH_TOKEN')" ]
  # its config is in the push job's sparse checkout
  _push "Checkout dev-lead scripts" '.with["sparse-checkout"]' | grep -qx otel
  [ "$(_push "$upload" '.with.name')" = 'otel-${{ github.run_id }}-${{ github.run_attempt }}-push' ]
  [ "$(_push "$upload" '.with.path')" = '${{ runner.temp }}/otel-${{ github.run_id }}/out/otel-logs.jsonl' ]
}

@test "wiring (behavioral): a pass that ends in the dispatch job records its hook results (#3114)" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  _workdir
  export OTELCOL_OTLP_PORT=1
  printf 'cc_blocks=1\ncc_verdict=no-changes\n' > "$CLAIM_CORRECTION_OUTCOME_FILE"
  printf 'structured\nregex\n' > "$ENGINE_RATE_LIMIT_SOURCE_FILE"
  _run_step
  [ "$status" -eq 0 ]
  [[ "$output" == *'"intent":"fix-reviews","cc_blocks":1,"cc_verdict":"no-changes","rate_limit_source":"structured"'* ]]
}

@test "wiring (behavioral): on a handoff the dispatch job reports no verdict (#3114)" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  _workdir
  export OTELCOL_OTLP_PORT=1 HANDOFF=true
  printf 'cc_blocks=1\ncc_verdict=applied\n' > "$CLAIM_CORRECTION_OUTCOME_FILE"
  printf 'regex\n' > "$ENGINE_RATE_LIMIT_SOURCE_FILE"
  _run_step
  [ "$status" -eq 0 ]
  [[ "$output" == *'"intent":"fix-reviews","cc_blocks":null,"cc_verdict":null,"rate_limit_source":"regex"'* ]]
}

_run_push_step() {
  _push "$PUSH_STEP" '.run' > "${BATS_TEST_TMPDIR}/push-step.sh"
  [ -s "${BATS_TEST_TMPDIR}/push-step.sh" ]
  cd "$WORK" && run bash -e "${BATS_TEST_TMPDIR}/push-step.sh"
}

@test "wiring (behavioral): the push job sends the verdict, keyed to the same run, to a collector that is still starting (#3114)" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  _workdir
  printf 'cc_blocks=1\ncc_verdict=applied\n' > "$CLAIM_CORRECTION_OUTCOME_FILE"
  local capture="${BATS_TEST_TMPDIR}/capture.jsonl" payload rec res
  export OTELCOL_OTLP_PORT OTEL_WAIT_SEC=20
  OTELCOL_OTLP_PORT="$(_free_port)"
  # A fake collector on a fixed port that listens only after a second.
  cat > "${BATS_TEST_TMPDIR}/late.py" <<'PY_SERVER'
import http.server, sys, time
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        with open(sys.argv[2], "ab") as f:
            f.write(self.rfile.read(int(self.headers["Content-Length"])).strip() + b"\n")
        self.send_response(200 if self.path == "/v1/logs" else 404)
        self.end_headers()
time.sleep(1)
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY_SERVER
  ( python3 -I "${BATS_TEST_TMPDIR}/late.py" "$OTELCOL_OTLP_PORT" "$capture" \
      >/dev/null 2>&1 < /dev/null 3>&- & echo "$!" > "$OTEL_DIR/collector.pid" )
  cp "$OTEL_DIR/collector.pid" "${BATS_TEST_TMPDIR}/sink.pid"
  _run_push_step
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"sent to the collector"* ]]
  [ "$(wc -l < "$capture")" -eq 1 ]
  payload="$(cat "$capture")"
  rec="$(_field "$payload" '.resourceLogs[0].scopeLogs[0].logRecords[0].attributes | map({(.key): .value}) | add')"
  res="$(_field "$payload" '.resourceLogs[0].resource.attributes | map({(.key): .value.stringValue}) | add')"
  [ "$(_field "$rec" '."dev_lead.intent".stringValue')" = '"fix-reviews"' ]
  [ "$(_field "$rec" '."dev_lead.cc_blocks".intValue')" = '"1"' ]
  [ "$(_field "$rec" '."dev_lead.cc_verdict".stringValue')" = '"applied"' ]
  # facts this job cannot know are left out, never false
  [ "$(_field "$rec" 'has("dev_lead.hold_applied") or has("dev_lead.fallback") or has("dev_lead.engines_used")')" = "false" ]
  # the same run as the dispatch job's record
  [ "$(_field "$res" '[."github.run_id", ."github.run_attempt", ."github.pr_number", .ring]')" = '["555","1","42","ring0"]' ]
}

@test "wiring (behavioral): no verdict and no collector -> nulls in the log, a warning, exit 0 (#3114)" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  _workdir
  export JOB_STATUS=cancelled OTELCOL_OTLP_PORT=1 OTEL_WAIT_SEC=1
  _run_push_step
  [ "$status" -eq 0 ]
  [[ "$output" == *'"conclusion":"cancelled"'*'"cc_blocks":null,"cc_verdict":null'* ]]
  [[ "$output" == *"not shipped"* ]]
  # a live process that never listens is given up on after OTEL_WAIT_SEC
  ( sleep 60 >/dev/null 2>&1 < /dev/null 3>&- & echo "$!" > "$OTEL_DIR/collector.pid" )
  cp "$OTEL_DIR/collector.pid" "${BATS_TEST_TMPDIR}/sink.pid"
  _run_push_step
  [ "$status" -eq 0 ]
  [[ "$output" == *"not shipped"* ]]
}

# ---------------------------------------------------------------------------
# collector: the record survives the real redaction chain (AC #2)
# ---------------------------------------------------------------------------

_free_port() {
  python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
}

@test "collector: the outcome record and its resource attributes survive redaction" {
  local bin rc=0
  bin="$(bash "$REPO_ROOT/scripts/otelcol-install.sh" 2>/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ "${GITHUB_ACTIONS:-}" = "true" ] || [ "${CI:-}" = "true" ]; then
      echo "collector install failed ($rc) in CI"; return 1
    fi
    skip "otelcol-contrib not available (install exit $rc)"
  fi
  local port out pid i code
  port="$(_free_port)"
  out="${BATS_TEST_TMPDIR}/out"
  mkdir -p "$out"
  ( OTELCOL_OTLP_PORT="$port" OTELCOL_FILE_DIR="$out" "$bin" --config "$CONFIG" \
      > "${BATS_TEST_TMPDIR}/collector.log" 2>&1 < /dev/null 3>&- & echo "$!" > "${BATS_TEST_TMPDIR}/collector.pid" )
  pid="$(cat "${BATS_TEST_TMPDIR}/collector.pid")"
  for i in $(seq 1 60); do
    code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' --data '{}' "http://127.0.0.1:${port}/v1/logs" || true)"
    [ "$code" = "200" ] && break
    sleep 0.5
  done
  [ "$code" = "200" ]

  export GITHUB_ACTIONS=true GITHUB_REPOSITORY=combsmith/widget GITHUB_WORKFLOW=dev-lead \
    GITHUB_RUN_ID=987654 GITHUB_RUN_ATTEMPT=2 ISSUE_NUMBER=17 OTEL_PERSONA=dev-lead
  local payload
  payload="$(dev_lead_outcome_otlp "$(dev_lead_outcome_record run_id=987654 run_attempt=2 \
    repository=combsmith/widget issue_number=17 conclusion=failure hold_applied=true \
    engines_used=gemini fallback=true fallback_reason=claude:rate-limited,copilot:unconfigured \
    intent=fix-reviews cc_blocks=1 cc_verdict=not-applied rate_limit_source=structured)" \
    "$(otel_resource_attributes)" "$(date +%s%N)")"
  code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
    --data-binary @- "http://127.0.0.1:${port}/v1/logs" <<< "$payload")"
  [ "$code" = "200" ]
  kill -TERM "$pid"
  for i in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done

  local rec res
  rec="$(jq -c '[.resourceLogs[].scopeLogs[].logRecords[] | select(any(.attributes[]; .key == "event.name" and .value.stringValue == "dev_lead.run_outcome"))][0].attributes | map({(.key): .value}) | add' "$out/otel-logs.jsonl")"
  res="$(jq -c '[.resourceLogs[] | select(any(.scopeLogs[].logRecords[].attributes[]; .value.stringValue == "dev_lead.run_outcome"))][0].resource.attributes | map({(.key): .value.stringValue}) | add' "$out/otel-logs.jsonl")"
  [ "$(_field "$rec" '."dev_lead.conclusion".stringValue')" = '"failure"' ]
  [ "$(_field "$rec" '."dev_lead.hold_applied".boolValue')" = "true" ]
  [ "$(_field "$rec" '."dev_lead.engines_used".stringValue')" = '"gemini"' ]
  [ "$(_field "$rec" '."dev_lead.fallback".boolValue')" = "true" ]
  [ "$(_field "$rec" '."dev_lead.fallback_reason".stringValue')" = '"claude:rate-limited,copilot:unconfigured"' ]
  [ "$(_field "$rec" '."dev_lead.intent".stringValue')" = '"fix-reviews"' ]
  [ "$(_field "$rec" '."dev_lead.cc_blocks".intValue')" = '"1"' ]
  [ "$(_field "$rec" '."dev_lead.cc_verdict".stringValue')" = '"not-applied"' ]
  [ "$(_field "$rec" '."dev_lead.rate_limit_source".stringValue')" = '"structured"' ]
  [ "$(_field "$res" '.source')" = '"claude-code-ci"' ]
  [ "$(_field "$res" '.persona')" = '"dev-lead"' ]
  [ "$(_field "$res" '."github.repository"')" = '"combsmith/widget"' ]
  [ "$(_field "$res" '."github.run_id"')" = '"987654"' ]
  [ "$(_field "$res" '."github.run_attempt"')" = '"2"' ]
  [ "$(_field "$res" '."github.issue_number"')" = '"17"' ]
}

@test "collector: hostile values on every dev_lead.* key are dropped, on the record and the resource" {
  local bin rc=0
  bin="$(bash "$REPO_ROOT/scripts/otelcol-install.sh" 2>/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ "${GITHUB_ACTIONS:-}" = "true" ] || [ "${CI:-}" = "true" ]; then
      echo "collector install failed ($rc) in CI"; return 1
    fi
    skip "otelcol-contrib not available (install exit $rc)"
  fi
  local port out pid i code
  port="$(_free_port)"
  out="${BATS_TEST_TMPDIR}/out"
  mkdir -p "$out"
  ( OTELCOL_OTLP_PORT="$port" OTELCOL_FILE_DIR="$out" "$bin" --config "$CONFIG" \
      > "${BATS_TEST_TMPDIR}/collector.log" 2>&1 < /dev/null 3>&- & echo "$!" > "${BATS_TEST_TMPDIR}/collector.pid" )
  pid="$(cat "${BATS_TEST_TMPDIR}/collector.pid")"
  for i in $(seq 1 60); do
    code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' --data '{}' "http://127.0.0.1:${port}/v1/logs" || true)"
    [ "$code" = "200" ] && break
    sleep 0.5
  done
  [ "$code" = "200" ]

  local tok="ghp_""abcdefghijklmnopqrstuvwxyz0123456789"
  local keys='["dev_lead.conclusion","dev_lead.hold_applied","dev_lead.engines_used","dev_lead.fallback","dev_lead.fallback_reason","dev_lead.intent","dev_lead.cc_verdict","dev_lead.rate_limit_source"]'
  local payload
  payload="$(jq -cn --arg tok "$tok" --argjson keys "$keys" '
    def hostile: [
      {stringValue: "free text at /home/runner/work/secret.txt"},
      {stringValue: $tok},
      {kvlistValue: {values: [{key: "k", value: {stringValue: "v"}}]}},
      {arrayValue: {values: [{stringValue: "x"}]}},
      {stringValue: "yes"},
      {intValue: "7"}
    ];
    [hostile[] as $v | [$keys[] | {key: ., value: $v}] as $attrs
      | {resource: {attributes: $attrs},
         scopeLogs: [{logRecords: [{timeUnixNano: "1765000000000000000",
           attributes: ($attrs + [{key: "event.name", value: {stringValue: "dev_lead.hostile_probe"}}])}]}]}]
    | {resourceLogs: .}')"
  code="$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' \
    --data-binary @- "http://127.0.0.1:${port}/v1/logs" <<< "$payload")"
  [ "$code" = "200" ]
  kill -TERM "$pid"
  for i in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done

  [ -s "$out/otel-logs.jsonl" ]
  # The probe record arrived, and no dev_lead.* attribute survived on it or its resource.
  [ "$(jq -s '[.[].resourceLogs[].scopeLogs[].logRecords[] | select(any(.attributes[]; .value.stringValue == "dev_lead.hostile_probe"))] | length' "$out/otel-logs.jsonl")" -ge 1 ]
  # "yes" fits the string keys' pattern (^[a-z0-9_:,-]+$), so it may stay there; it must not on the bool keys.
  [ "$(jq -s '[.[].resourceLogs[] | (.resource.attributes[]?, (.scopeLogs[].logRecords[].attributes[]?)) | select(.key | startswith("dev_lead.") and . != "dev_lead.hostile_probe") | select(.value.stringValue != "yes" or .key == "dev_lead.hold_applied" or .key == "dev_lead.fallback")] | length' "$out/otel-logs.jsonl")" = "0" ]
  ! grep -qF "$tok" "$out/otel-logs.jsonl" || false
  ! grep -qF "/home/runner" "$out/otel-logs.jsonl"
}
