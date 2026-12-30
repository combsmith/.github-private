# shellcheck shell=bash
# scripts/lib/model-preflight.sh — the decisions of the candidate preflight
# (#2119, epic #2113; rules in ADR-0022 and config/model-rollout-policy.yml).
#
# Every function is PURE (ADR-0004): arguments and files named in them in, stdout
# and exit status out; no network and no environment. scripts/model-preflight.sh
# does the I/O. Tests: tests/test_model_preflight.bats.
#
# A probe result is one line, "<STATUS><TAB><reason>":
#   PASS          the probe succeeded
#   FAIL          the candidate rejected the request or gave no usable answer
#   REFUSAL       the candidate's safety classifier declined (#2117)
#   INCONCLUSIVE  throttle, timeout, 5xx or credential problem: says nothing about
#                 the candidate, so it never counts as a pass (ADR-0022)
#   NOT_RUN       the probe had no credential to run with
#   NOT_USED      engine.sh does not use this with the provider (#2131), so it is no gap

# mp_is_model_id <text> — an id that is safe in a URL path and a JSON string.
mp_is_model_id() {
  [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]
}

# mp_engine_params — what scripts/engine.sh sends to Claude for each tier, as JSON.
# null / [] / false = not sent (the CLI default applies). When engine.sh starts or
# stops sending one, change it here; the suite compares --effort with the real calls.
mp_engine_params() {
  jq -cn '
    def tier($name; $effort): {tier: $name, effort: $effort, thinking: null,
                               sampling: [], prefill: false, structured_output: false};
    [tier("triage"; null), tier("deep"; "high"), tier("audit"; "high"),
     tier("action"; null), tier("single"; "high")]'
}

# mp_compatibility <record.json> <params.json> [required days] [accepted days] [refused]
# Compares the provider's model record (GET /v1/models/<id>; the file holds `null`
# when it could not be read) with mp_engine_params output. Prints
#   {status: PASS|MISMATCH|NOT_RUN, mismatches: [{name, tiers, detail}]}
# and fails on input that is neither.
#
# - effort, thinking and structured_output are in the record's capabilities. One we
#   send that the record does not say is supported is a mismatch.
# - The record says nothing about sampling parameters or assistant prefill, and the
#   current models answer both with a 400. Sending either is therefore a mismatch.
# - The record has no data-retention field either. That is NOT a mismatch (every
#   rollout would pause): only a requirement listed in the policy file
#   (<required days>) above <accepted days>, or a liveness call refused for that
#   reason (<refused> = 1), is.
mp_compatibility() {
  jq -cn --slurpfile record "$1" --slurpfile params "$2" \
    --arg required "${3:-}" --arg accepted "${4:-}" --arg refused "${5:-0}" '
    def days: if test("^[0-9]+$") then tonumber else error("not a number of days: \(.)") end;
    (if ($record | length) == 1 and ($record[0] == null or ($record[0] | type == "object" and (.id | type) == "string"))
     then $record[0] else error("not a model record") end) as $r
    | (if ($params | length) == 1 and ($params[0] | type) == "array" and ($params[0] | length) > 0
       then $params[0] else error("not an engine parameter list") end) as $p
    | ($r.capabilities // {}) as $caps
    | [ (if $r == null then empty else $p[] end) as $t
        | ( ($t.effort // empty)
            | select(($caps.effort.supported == true and $caps.effort[.].supported == true) | not)
            | {name: "effort", detail: "effort \(.) is not reported as supported"} ),
          ( ($t.thinking // empty)
            | select(($caps.thinking.supported == true and $caps.thinking.types[.].supported == true) | not)
            | {name: "thinking", detail: "thinking type \(.) is not reported as supported"} ),
          ( select($t.structured_output == true)
            | select(($caps.structured_outputs.supported == true) | not)
            | {name: "structured_output", detail: "structured output is not reported as supported"} ),
          ( $t.sampling[]?
            | {name: "sampling", detail: "\(.) is sent, and current models reject sampling parameters"} ),
          ( select($t.prefill == true)
            | {name: "prefill", detail: "an assistant prefill is sent, and current models reject it"} )
        | . + {tier: $t.tier} ]
    | [group_by([.name, .detail])[] | {name: .[0].name, tiers: map(.tier), detail: .[0].detail}]
    | . + (if $refused == "1" then
             [{name: "data_retention", tiers: [], detail: "the liveness call was refused for data retention"}]
           elif $required == "" then []
           elif ($required | days) > ($accepted | days) then
             [{name: "data_retention", tiers: [], detail: "needs \($required) days of retention; the policy accepts \($accepted)"}]
           else [] end)
    | {status: (if length > 0 then "MISMATCH" elif $r == null then "NOT_RUN" else "PASS" end),
       mismatches: .}'
}

# mp_retention_refused <file>... — did a failed call name data retention as the reason?
mp_retention_refused() {
  grep -qiE 'data[ -]retention' "$@" 2>/dev/null
}

# mp_cli_result <rc> <stdout file> <failure class> [key unusable]
# Judges one `claude --print --output-format json` call. <failure class> is
# _claude_hop_failure_class from engine.sh. <key unusable> = 1: the failure names
# the API key (spend limit, credit), which the API reports as a 400, so it says
# nothing about the candidate.
mp_cli_result() {
  local rc="$1" out="$2" class="$3" key_unusable="${4:-0}" fields refused="" http="" answered=""
  # One line of three words, so an empty field cannot shift the others.
  fields="$(jq -rs '[.[] | select(type == "object")] | last // {}
    | "\(.stop_reason == "refusal") \(if .is_error == true then (.api_error_status // "none") else "none" end) \(.is_error != true and ((.result // "") | tostring | test("\\S")))"' \
    "$out" 2>/dev/null)" || fields="false none false"
  read -r refused http answered <<<"$fields"
  if [[ "$refused" = true ]]; then
    printf 'REFUSAL\trefusal\n'
  elif [[ "$rc" -eq 0 && "$answered" = true ]]; then
    printf 'PASS\tok\n'
  elif [[ "$rc" -eq 124 || "$rc" -eq 137 ]]; then
    printf 'INCONCLUSIVE\ttimeout\n'
  elif [[ "$http" = 401 || "$http" = 403 || "$key_unusable" = 1 ]]; then
    printf 'INCONCLUSIVE\tcredential\n'
  elif [[ "$class" = rate_limit || "$class" = server_error ]]; then
    printf 'INCONCLUSIVE\t%s\n' "$class"
  elif [[ "$rc" -eq 0 && "$http" = none ]]; then
    printf 'FAIL\tempty-result\n'
  else
    printf 'FAIL\t%s\n' "$class"
  fi
}

# mp_triage_result <outcome> <rc> <stdout file> <failure class> [key unusable]
# <outcome> is triage_shadow_outcome from triage-shadow.sh, the rest as above. A
# failed call is judged like the other probes, so a 401 or 403 is not held against
# the candidate.
mp_triage_result() {
  case "$1" in
    ok)                    printf 'PASS\tok\n' ;;
    refusal)               printf 'REFUSAL\trefusal\n' ;;
    rate-limited|timeout)  printf 'INCONCLUSIVE\t%s\n' "$1" ;;
    error)                 mp_cli_result "$2" "$3" "$4" "${5:-0}" ;;
    *)                     printf 'FAIL\t%s\n' "$1" ;;
  esac
}

# mp_compatibility_gemini <record.json> — mp_compatibility for Google's model record
# (GET /v1beta/models/<id>, or `null`). engine.sh sends Gemini a prompt and a model, no
# effort, thinking or sampling, so the only question is whether the model takes a prompt.
mp_compatibility_gemini() {
  jq -cs '
    (if length == 1 and (.[0] == null or (.[0] | type == "object" and (.name | type) == "string"))
     then .[0] else error("not a model record") end) as $r
    | (if $r == null or (($r.supportedGenerationMethods // []) | index("generateContent")) != null then []
       else [{name: "generateContent", tiers: [], detail: "the model does not answer generateContent"}] end)
    | {status: (if length > 0 then "MISMATCH" elif $r == null then "NOT_RUN" else "PASS" end), mismatches: .}' "$1"
}

# mp_gemini_result <rc> <rate limited: 0|1> <stdout file> <stderr file>
# Judges one Gemini CLI call; the caller asks engine.sh whether it was a rate limit.
mp_gemini_result() {
  if [[ "$1" -eq 0 ]]; then
    if grep -q '[^[:space:]]' "$3" 2>/dev/null; then printf 'PASS\tok\n'; else printf 'FAIL\tempty-result\n'; fi
  elif [[ "$1" -eq 124 || "$1" -eq 137 ]]; then
    printf 'INCONCLUSIVE\ttimeout\n'
  elif [[ "$2" -eq 1 ]]; then
    printf 'INCONCLUSIVE\trate_limit\n'
  elif grep -qiE 'API[ _]key not valid|API_KEY_INVALID|PERMISSION_DENIED|UNAUTHENTICATED|set an auth method|must specify the GEMINI_API_KEY' "$3" "$4" 2>/dev/null; then
    printf 'INCONCLUSIVE\tcredential\n'
  elif grep -qE 'INTERNAL|UNAVAILABLE|DEADLINE_EXCEEDED|(^|[^0-9])50[0234]([^0-9]|$)' "$3" "$4" 2>/dev/null; then
    printf 'INCONCLUSIVE\tserver_error\n'
  else
    printf 'FAIL\trejected\n'
  fi
}

# mp_headroom_result <rc> <response header file> [key unusable]
# Prints {status, reason, http_status, x_ratelimit_headers, anthropic_ratelimit_headers}.
# check_provider_headroom reads the x-ratelimit-*-tokens pair. NO_HEADERS is a 2xx
# without it: the candidate answered, but the engine cannot see its usage. The
# API documents its own pair as anthropic-ratelimit-tokens-*, so that one is
# recorded too: it tells an engine that reads the wrong names from a model
# that returns no limits. <key unusable> = 1: the error body blames the API key
# (spend limit, credit), whatever the status, so it says nothing about the candidate.
mp_headroom_result() {
  local rc="$1" file="$2" http x=false a=false status reason
  # The last status line: a proxy or a 100 Continue can put others before it.
  http="$(sed -nE 's/^HTTP\/[0-9.]+ ([0-9]{3}).*/\1/p' "$file" 2>/dev/null | tail -n 1)"
  if grep -qiE '^x-ratelimit-remaining-tokens:[[:space:]]*[0-9]+' "$file" 2>/dev/null \
     && grep -qiE '^x-ratelimit-limit-tokens:[[:space:]]*[0-9]+' "$file" 2>/dev/null; then x=true; fi
  if grep -qiE '^anthropic-ratelimit-tokens-remaining:[[:space:]]*[0-9]+' "$file" 2>/dev/null \
     && grep -qiE '^anthropic-ratelimit-tokens-limit:[[:space:]]*[0-9]+' "$file" 2>/dev/null; then a=true; fi
  reason="http-$http"
  # A failed request says nothing about the candidate, whatever headers arrived
  # first (a proxy's "200 Connection established" before a failed handshake).
  case "$http" in
    *) if [[ "$rc" -ne 0 ]]; then
         status=INCONCLUSIVE
         if [[ "$rc" -eq 124 || "$rc" -eq 137 ]]; then reason="timeout"; else reason="request-failed"; fi
         http=""
       else
         case "$http" in
           2??) if [[ "$x" = true ]]; then status=PASS; reason=ok; else status=NO_HEADERS; reason=no-x-ratelimit-tokens-headers; fi ;;
           401|402|403|408|429|5??) status=INCONCLUSIVE ;;
           [0-9]*) if [[ "${3:-0}" = 1 ]]; then status=INCONCLUSIVE; reason=credential; else status=FAIL; fi ;;
           *) status=INCONCLUSIVE; reason="no-response" ;;
         esac
       fi ;;
  esac
  jq -cn --arg s "$status" --arg r "$reason" --arg h "$http" --argjson x "$x" --argjson a "$a" \
    '{status: $s, reason: $r, http_status: ($h | if . == "" then null else tonumber end),
      x_ratelimit_headers: $x, anthropic_ratelimit_headers: $a}'
}

# mp_report <candidate> <compatibility json> <liveness> <headroom json>
#           <effort low> <effort medium> <effort high> <triage> <triage decision json|"">
# The machine-readable result. overall: fail on any mismatch or FAIL; pass when
# everything passed; else inconclusive. NO_HEADERS alone does not hold a pass back:
# the engine proceeds without the headers.
mp_report() {
  jq -n --arg model "$1" --argjson compat "$2" --arg live "$3" --argjson headroom "$4" \
    --arg low "$5" --arg medium "$6" --arg high "$7" --arg triage "$8" --arg decision "${9:-}" '
    def probe: split("\t") | {status: .[0], reason: .[1]};
    {compatibility: $compat, liveness: ($live | probe), headroom: $headroom,
     effort: {low: ($low | probe), medium: ($medium | probe), high: ($high | probe)},
     triage: (($triage | probe) + {decision: (if $decision == "" then null else ($decision | fromjson) end)})} as $checks
    | [$checks | .compatibility, .liveness, .headroom, .effort[], .triage | .status] as $all
    | {schema_version: 1, candidate: $model,
       overall: (if any($all[]; . == "FAIL" or . == "MISMATCH") then "fail"
                 elif all($all[]; . == "PASS" or . == "NO_HEADERS" or . == "NOT_USED") then "pass"
                 else "inconclusive" end),
       checks: $checks}'
}

# mp_summary <report.json> — the step summary section.
mp_summary() {
  jq -r '
    def row($name; $c): "| \($name) | **\($c.status)** | \($c.reason) |";
    .checks as $c
    | "## Candidate liveness & effort probe — `\(.candidate)`", "",
      "Overall: **\(.overall)**. The same results are in the `model-preflight` artifact.", "",
      "| check | result | reason |", "|-------|--------|--------|",
      "| compatibility (model record vs what `engine.sh` sends) | **\($c.compatibility.status)** | "
        + ([$c.compatibility.mismatches[]
            | .name + (if (.tiers | length) > 0 then " (\(.tiers | join(", ")))" else "" end) + ": " + .detail]
           | if length > 0 then join("; ")
             elif $c.compatibility.status == "PASS" then "ok" else "no model record" end) + " |",
      row("liveness (`--print` returns a non-empty `.result`)"; $c.liveness),
      row("headroom probe (`max_tokens: 1`, 2xx with `x-ratelimit-*-tokens`)"; $c.headroom),
      ($c.effort | to_entries[] | row("`--effort \(.key)` accepted"; .value)),
      row("triage prompt through `run_triage` parses"; $c.triage),
      "",
      (if $c.headroom.status == "NO_HEADERS" and $c.headroom.anthropic_ratelimit_headers then
         "> The response carried `anthropic-ratelimit-tokens-*` headers, which `check_provider_headroom` does not read. That is an engine gap, not a candidate fault.", ""
       else empty end),
      (if $c.liveness.status != "PASS" then
         "> :warning: Liveness probe did NOT pass. The A/B below will likely classify `infra`.", ""
       else empty end)' "$1"
}
