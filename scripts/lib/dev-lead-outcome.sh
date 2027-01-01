# shellcheck shell=bash
# scripts/lib/dev-lead-outcome.sh — the job-end outcome record for a dev-lead run
# (#2709, epic #2703, discussion #2695 gap 2).
#
# The dispatch job of dev-lead-reusable.yml writes one record keyed by run_id,
# from an `if: always()`, advisory step ("Record dev-lead run outcome"). It goes
# through the local collector (otel/collector.yaml) as an OTLP log record, so it
# lands in the same store as the Claude Code session telemetry and joins on the
# story-4 resource attributes (scripts/lib/otel-attrs.sh). Runs that fell back to
# Gemini or Copilot are marked instead of silently missing a Claude session.
#
# A pass that hands off (#2143) gets a SECOND record with the same run_id and
# run_attempt, from the push job ("Record push outcome"), which is the one that
# knows the claim-correction verdict (#3114). It carries only what that job knows:
# intent, cc_blocks, cc_verdict and its own conclusion. The dispatch record of such
# a run leaves cc_blocks and cc_verdict null. So count runs by run_id, not rows.
#
# Only facts known at job end are recorded. Whether the PR is later merged or
# reverted is not known then and is not guessed here.
#
# Inputs, and where the workflow step reads them (no parallel tracker):
#   engines used     ENGINE_INVOCATION_LOG_FILE, written by engine.sh's
#                    run_writer_with_fallback for each engine it actually calls,
#                    "<engine>\t<served|failed>" (#2747), then the token ledger
#                    TOKEN_LOG_FILE that emit_token_record
#                    (scripts/lib/token-metrics.sh) appends one line to per
#                    successful engine call: outcome_engines_used. Every engine
#                    the writer called is listed, one that failed included (it
#                    writes no token record). Triage and rubber-duck calls are
#                    listed only when they succeed (token record): a failed one
#                    writes no invocation line and is not listed. An engine
#                    skipped before any call is not listed.
#   fallback, why    ENGINE_FALLBACK_LOG_FILE, written by engine.sh's
#                    run_writer_with_fallback for each engine it passes over:
#                    outcome_fallback_reason.
#   hold applied     HOLD_LABEL_APPLIED_FILE, touched by apply_hold_label
#                    (scripts/lib/hold-label.sh) when the hold label lands.
#   conclusion       ${{ job.status }} at the time the step runs.
#   intent           the classify step's intent_type output.
#   claim correction CLAIM_CORRECTION_OUTCOME_FILE, written by cc_note_verdict
#                    (scripts/lib/claim-correction.sh): outcome_cc_args.
#   rate-limit source ENGINE_RATE_LIMIT_SOURCE_FILE, one line per rate-limited
#                    Claude hop, written by engine.sh: outcome_rate_limit_source.
#   termination,     ENGINE_STAGE_LOG_FILE, written by engine.sh's
#   stage_*          run_writer_with_fallback around each engine call (#3151), with
#                    the job status, start time and timeout-minutes: outcome_stage.
#                    The conclusion cannot tell a stage that timed out: the handler
#                    escalates it gracefully, so the job still reports success.
#
# Record fields (dev_lead_outcome_record, one JSON object, fixed key order):
#   run_id, run_attempt, pr_number, issue_number   number or null
#   repository                                     "owner/repo" or null
#   hold_applied, fallback                         true, false or null
#   conclusion                                     e.g. "success" or null
#   engines_used                                   "claude,gemini" or null
#   fallback_reason                                "claude:rate-limited,..." or null
#   intent                                         e.g. "fix-reviews" or null
#   cc_blocks                                      number: times the claim-correction
#                                                  hook blocked. Null when the hook
#                                                  did not run (off, no Claude hop,
#                                                  or no heartbeat), never 0
#   cc_verdict                                     the fix-reviews terminal status:
#                                                  applied, partial, not-applied,
#                                                  no-changes, blocked, failed or
#                                                  null. Set with the hook off too
#   rate_limit_source                              structured, regex, both or null
#   termination                                    completed, timeout, killed, error,
#                                                  job_timeout, or null (no stage ran)
#   stage_tier                                     e.g. "action" or null
#   stage_budget_sec, stage_elapsed_sec            number or null
# A missing or malformed input is null. The builder never fails.
#
# In OTLP (dev_lead_outcome_otlp) the record is one log record with
# event.name=dev_lead.run_outcome and the attributes dev_lead.conclusion,
# dev_lead.hold_applied, dev_lead.engines_used, dev_lead.fallback,
# dev_lead.fallback_reason, dev_lead.intent, dev_lead.cc_blocks,
# dev_lead.cc_verdict, dev_lead.rate_limit_source, dev_lead.termination,
# dev_lead.stage_tier, dev_lead.stage_budget_sec and dev_lead.stage_elapsed_sec. run_id, run_attempt, repository and the PR or issue
# number travel as the resource attributes (github.*), the same as the session
# telemetry. OTLP has no null, so a null field is left out, which the store reads
# as NULL. Every key must be on the collector allowlist (otel/collector.yaml,
# checked by tests/dev_lead_outcome.bats).
#
# All functions are PURE: args / stdin -> stdout, no network, no files, no
# exported or modified variables. Sourcing defines functions only. Unit-tested in
# tests/dev_lead_outcome.bats.

# outcome_engines_used
#   stdin: any mix of engine.sh invocation lines ("<engine>\t<served|failed>")
#   and token ledger lines (JSONL); feed the invocation log first. stdout: the
#   distinct engine names, in the order first seen, joined by commas (e.g.
#   "claude,gemini"). A failed invocation counts: the engine was called. Other
#   lines, and engine names that are not plain lowercase identifiers, are
#   ignored. Prints nothing when no engine is found.
outcome_engines_used() {
  jq -Rr '(fromjson? | .engine? | strings)
      // (split("\t") | select(length == 2 and (.[1] == "served" or .[1] == "failed")) | .[0])
    | select(test("^[a-z][a-z0-9_-]{0,31}$"))' 2>/dev/null \
    | awk '!seen[$0]++' | paste -sd, - || true
}

# outcome_fallback_reason
#   stdin: the engine.sh fallback sidecar, "<engine>\t<reason>" per line.
#   stdout: "<engine>:<reason>" for each engine passed over, the first reason
#   recorded for an engine, in order, joined by commas. Malformed lines are
#   ignored. Prints nothing when no engine was passed over.
outcome_fallback_reason() {
  awk -F '\t' 'NF == 2 && $1 ~ /^[a-z][a-z0-9_-]*$/ && $2 ~ /^[a-z][a-z0-9-]*$/ \
      && length($1) <= 32 && length($2) <= 32 && !seen[$1]++ { print $1 ":" $2 }' \
    | paste -sd, - || true
}

# outcome_rate_limit_source
#   stdin: the engine.sh rate-limit source sidecar, one source per line. stdout:
#   the first valid one (structured, regex or both), or nothing.
outcome_rate_limit_source() {
  grep -m1 -xE 'structured|regex|both' || true
}

# outcome_cc_args
#   stdin: the claim-correction sidecar (cc_note_verdict), "cc_blocks=<n>" and
#   "cc_verdict=<status>" lines. stdout: the first well-formed line of each key,
#   ready to pass to dev_lead_outcome_record as arguments. Other lines are ignored.
outcome_cc_args() {
  awk -F= '(/^cc_blocks=[0-9]+$/ || /^cc_verdict=[a-z-]+$/) && !seen[$1]++' || true
}

# How close to the job's limit a stage must end to count as ended by it. The job
# clock starts before the first step can note the time, and the runner takes a few
# seconds to stop a cancelled step.
OUTCOME_JOB_LIMIT_MARGIN_SEC=120

# outcome_stage <job_status> <now> <job_start> <job_limit_sec>
#   stdin: the engine.sh stage log (_note_engine_stage). stdout: how the LAST stage
#   that ran ended, "<termination>\t<tier>\t<budget sec>\t<elapsed sec>"; an
#   unknown budget is "-". <now>, <job_start> are epoch seconds. The first match:
#     completed    exit 0
#     timeout      exit 124, or a SIGKILL (137) once the budget was spent, which is
#                  `timeout --kill-after` ending a CLI that ignored SIGTERM
#     job_timeout  the job was cancelled and the stage ended, or was still running,
#                  at the job's timeout-minutes
#     killed       any other exit by signal (129 to 192), or no exit at all: its
#                  shell was killed, for example by a cancelled run
#     error        any other exit
#   Malformed lines are ignored. Prints nothing when no stage ran.
outcome_stage() {
  awk -F '\t' -v status="${1:-}" -v now="${2:-}" -v job_start="${3:-}" -v limit="${4:-}" \
    -v margin="$OUTCOME_JOB_LIMIT_MARGIN_SEC" '
    function num(x) { return x ~ /^[0-9]+$/ }
    $1 == "start" && NF == 4 && $2 ~ /^[a-z][a-z0-9_-]*$/ && (num($3) || $3 == "-") && num($4) {
      n++; tier[n] = $2; budget[n] = $3; begin[n] = $4; rc[n] = ""; fin[n] = now
    }
    $1 == "end" && NF == 3 && num($2) && num($3) && n && rc[n] == "" { rc[n] = $2; fin[n] = $3 }
    $1 == "skip" && NF == 1 && n { n-- }
    END {
      if (!n) exit
      elapsed = num(fin[n]) ? fin[n] - begin[n] : 0
      if (elapsed < 0) elapsed = 0
      at_limit = status == "cancelled" && num(fin[n]) && num(job_start) && num(limit) \
        && fin[n] - job_start >= limit - margin
      if (rc[n] == "0") how = "completed"
      else if (rc[n] == "124" || (rc[n] == "137" && num(budget[n]) && elapsed >= budget[n] + 0)) how = "timeout"
      else if (at_limit) how = "job_timeout"
      else if (rc[n] == "" || (rc[n] + 0 > 128 && rc[n] + 0 <= 192)) how = "killed"
      else how = "error"
      printf "%s\t%s\t%s\t%d\n", how, tier[n], budget[n], elapsed
    }' || true
}

# dev_lead_outcome_record [key=value ...]
#   Build the record from key=value arguments. Keys: run_id run_attempt
#   repository pr_number issue_number conclusion hold_applied engines_used
#   fallback fallback_reason intent cc_blocks cc_verdict rate_limit_source
#   termination stage_tier stage_budget_sec stage_elapsed_sec. An empty, missing or malformed value is null; an
#   unknown key is ignored. fallback defaults to true when fallback_reason is
#   set. Prints one line of JSON and exits 0.
dev_lead_outcome_record() {
  local arg key value
  local run_id="" run_attempt="" repository="" pr_number="" issue_number=""
  local conclusion="" hold_applied="" engines_used="" fallback="" fallback_reason=""
  local intent="" cc_blocks="" cc_verdict="" rate_limit_source=""
  local termination="" stage_tier="" stage_budget_sec="" stage_elapsed_sec=""
  for arg in "$@"; do
    [[ "$arg" == *=* ]] || continue
    key="${arg%%=*}" value="${arg#*=}"
    case "$key" in
      run_id|run_attempt|pr_number|issue_number|stage_budget_sec|stage_elapsed_sec)
        [[ "$value" =~ ^[0-9]{1,15}$ ]] || value="" ;;
      repository)
        [[ "$value" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || value="" ;;
      conclusion)
        [[ "$value" =~ ^[a-z_]{1,32}$ ]] || value="" ;;
      hold_applied|fallback)
        [[ "$value" == true || "$value" == false ]] || value="" ;;
      engines_used)
        [[ "$value" =~ ^[a-z][a-z0-9_-]*(,[a-z][a-z0-9_-]*)*$ && ${#value} -le 128 ]] || value="" ;;
      fallback_reason)
        [[ "$value" =~ ^[a-z][a-z0-9_-]*:[a-z][a-z0-9-]*(,[a-z][a-z0-9_-]*:[a-z][a-z0-9-]*)*$ && ${#value} -le 128 ]] || value="" ;;
      intent)
        # Every intent scripts/dev-lead-intent.sh emits (tests/dev_lead_outcome.bats
        # fails when it gains one this list lacks).
        case "$value" in
          skip|enable-auto-merge|fix-bot-comment|fix-ci|fix-reviews|issue|on-mention|rebase|review-changes) ;;
          *) value="" ;;
        esac ;;
      cc_blocks)
        [[ "$value" =~ ^[0-9]{1,6}$ ]] || value="" ;;
      cc_verdict)
        case "$value" in
          applied|partial|not-applied|no-changes|blocked|failed) ;;
          *) value="" ;;
        esac ;;
      rate_limit_source)
        case "$value" in structured|regex|both) ;; *) value="" ;; esac ;;
      termination)
        [[ "$value" =~ ^(completed|timeout|killed|error|job_timeout)$ ]] || value="" ;;
      stage_tier)
        [[ "$value" =~ ^[a-z][a-z0-9_-]{0,31}$ ]] || value="" ;;
      *) continue ;;
    esac
    printf -v "$key" '%s' "$value"
  done
  [[ -n "$fallback" || -z "$fallback_reason" ]] || fallback=true
  jq -cn \
    --arg run_id "$run_id" --arg run_attempt "$run_attempt" --arg repository "$repository" \
    --arg pr_number "$pr_number" --arg issue_number "$issue_number" \
    --arg hold_applied "$hold_applied" --arg conclusion "$conclusion" \
    --arg engines_used "$engines_used" --arg fallback "$fallback" \
    --arg fallback_reason "$fallback_reason" --arg intent "$intent" \
    --arg cc_blocks "$cc_blocks" --arg cc_verdict "$cc_verdict" \
    --arg rate_limit_source "$rate_limit_source" --arg termination "$termination" \
    --arg stage_tier "$stage_tier" --arg stage_budget_sec "$stage_budget_sec" \
    --arg stage_elapsed_sec "$stage_elapsed_sec" '
    def num: if . == "" then null else tonumber end;
    def str: if . == "" then null else . end;
    def bool: if . == "" then null else . == "true" end;
    {
      run_id: ($run_id | num),
      run_attempt: ($run_attempt | num),
      repository: ($repository | str),
      pr_number: ($pr_number | num),
      issue_number: ($issue_number | num),
      hold_applied: ($hold_applied | bool),
      conclusion: ($conclusion | str),
      engines_used: ($engines_used | str),
      fallback: ($fallback | bool),
      fallback_reason: ($fallback_reason | str),
      intent: ($intent | str),
      cc_blocks: ($cc_blocks | num),
      cc_verdict: ($cc_verdict | str),
      rate_limit_source: ($rate_limit_source | str),
      termination: ($termination | str),
      stage_tier: ($stage_tier | str),
      stage_budget_sec: ($stage_budget_sec | num),
      stage_elapsed_sec: ($stage_elapsed_sec | num)
    }'
}

# _outcome_pct_decode <value>
#   Decode %HH escapes only. A "%" not followed by two hex digits stays literal,
#   so malformed or unencoded input is never mangled.
_outcome_pct_decode() {
  local rest="$1" out="" hex
  while [[ "$rest" == *%* ]]; do
    out+="${rest%%%*}"
    rest="${rest#*%}"
    if [[ "$rest" =~ ^([0-9A-Fa-f]{2}) ]]; then
      hex="${BASH_REMATCH[1]}"
      printf -v hex '\\x%s' "$hex"
      # shellcheck disable=SC2059
      printf -v hex "$hex"
      out+="$hex"
      rest="${rest:2}"
    else
      out+="%"
    fi
  done
  printf '%s' "${out}${rest}"
}

# _outcome_resource_json <encoded OTEL_RESOURCE_ATTRIBUTES value>
#   Decode the `key=value,...` list otel_resource_attributes prints (values
#   percent-encoded) into a JSON array of OTLP string attributes.
_outcome_resource_json() {
  local list="${1:-}" pair key value out="[]"
  local -a pairs=()
  [[ -n "$list" ]] && IFS=, read -r -a pairs <<< "$list"
  for pair in "${pairs[@]}"; do
    [[ "$pair" == *=* ]] || continue
    key="${pair%%=*}" value="${pair#*=}"
    [[ -n "$key" ]] || continue
    value="$(_outcome_pct_decode "$value")"
    out="$(jq -c --arg k "$key" --arg v "$value" '. + [{key: $k, value: {stringValue: $v}}]' <<< "$out")"
  done
  printf '%s\n' "$out"
}

# dev_lead_outcome_otlp <record_json> <encoded_resource_attributes> [time_unix_nano]
#   Print the OTLP/HTTP-JSON logs payload (POST /v1/logs) holding the record as
#   one log record. <encoded_resource_attributes> is otel_resource_attributes'
#   output. A null field is left out; a record that is not JSON yields a record
#   with only event.name. time_unix_nano is set only when it is all digits.
dev_lead_outcome_otlp() {
  local record="${1:-}" resource time="${3:-}"
  jq -e 'type == "object"' >/dev/null 2>&1 <<< "$record" || record='{}'
  [[ "$time" =~ ^[0-9]{1,20}$ ]] || time=""
  resource="$(_outcome_resource_json "${2:-}")"
  jq -cn --argjson r "$record" --argjson res "$resource" --arg t "$time" '
    def sattr($k; $v): if ($v | type) == "string" then [{key: $k, value: {stringValue: $v}}] else [] end;
    def battr($k; $v): if ($v | type) == "boolean" then [{key: $k, value: {boolValue: $v}}] else [] end;
    def iattr($k; $v): if ($v | type) == "number" then [{key: $k, value: {intValue: ($v | tostring)}}] else [] end;
    {
      resourceLogs: [{
        resource: {attributes: $res},
        scopeLogs: [{
          scope: {name: "dev-lead-outcome"},
          logRecords: [(
            {
              severityText: "INFO",
              attributes: (
                [{key: "event.name", value: {stringValue: "dev_lead.run_outcome"}}]
                + sattr("dev_lead.conclusion"; $r.conclusion)
                + battr("dev_lead.hold_applied"; $r.hold_applied)
                + sattr("dev_lead.engines_used"; $r.engines_used)
                + battr("dev_lead.fallback"; $r.fallback)
                + sattr("dev_lead.fallback_reason"; $r.fallback_reason)
                + sattr("dev_lead.intent"; $r.intent)
                + iattr("dev_lead.cc_blocks"; $r.cc_blocks)
                + sattr("dev_lead.cc_verdict"; $r.cc_verdict)
                + sattr("dev_lead.rate_limit_source"; $r.rate_limit_source)
                + sattr("dev_lead.termination"; $r.termination)
                + sattr("dev_lead.stage_tier"; $r.stage_tier)
                + iattr("dev_lead.stage_budget_sec"; $r.stage_budget_sec)
                + iattr("dev_lead.stage_elapsed_sec"; $r.stage_elapsed_sec)
              )
            } + (if $t == "" then {} else {timeUnixNano: $t} end)
          )]
        }]
      }]
    }'
}
