# shellcheck shell=bash
# scripts/lib/otel-probe.sh — pure functions that summarize an OTel probe capture
# (#2704, epic #2703). These are measurement aids for the observability ADR, not
# part of the production pipeline.
#
# A capture is what scripts/otel-probe-sink.py writes: one JSON object per line,
#   {"signal": "logs"|"metrics", "bytes": <request body size>, "payload": <OTLP/HTTP-JSON body>}
# The payload holds Claude Code's events (resourceLogs) or metrics
# (resourceMetrics). With OTEL_LOG_TOOL_DETAILS=1 the payload holds full Bash
# commands and tool parameters, so every function here prints only names,
# counts, sizes and session ids. None of them prints an attribute value other
# than an event, metric or skill name.
#
# A line that is not a JSON object is skipped and counted by
# otel_probe_malformed_count. All functions take the capture path as $1, need
# jq, and print tab-separated rows sorted by their first column.
#
# Usage:
#   source scripts/lib/otel-probe.sh
#   otel_probe_event_counts capture.jsonl

# skill.name values that hide the real skill (see the Claude Code monitoring docs:
# without OTEL_LOG_TOOL_DETAILS=1 project skills report as custom_skill).
OTEL_PROBE_SKILL_PLACEHOLDERS='["custom_skill","custom","third-party"]'

# Shared jq definitions.
#   attrs — an OTLP attribute list as a {key: scalar} object.
#   evname — a log record's event name, normalised to claude_code.<name>.
#   events — every log record of one capture line as {name, session, t, seq, skill}.
#   points — every metric data point as {metric, session, skill}.
#   sessions_of — the distinct session ids of one capture line.
# shellcheck disable=SC2016 # jq program, not shell
_OTEL_PROBE_JQ_DEFS='
def attrs: (.attributes // [])
  | map({key: .key, value: (.value | (.stringValue // .intValue // .doubleValue // .boolValue // null))})
  | from_entries;
def full: if startswith("claude_code.") then . else "claude_code." + . end;
def is_identifier: test("^[a-zA-Z0-9_.]+$");
def name_like: select(type == "string" and test("^(claude_code\\.)?[a-z_]+$")) | full;
def evname($a): (($a["event.name"] // null) | if . == null then null else tostring | full end)
  // (.eventName | select(. != null) | tostring | name_like)
  // (.body.stringValue | select(. != null) | tostring | name_like)
  // "(unnamed)";
def events:
  (.payload.resourceLogs // [])[] | (.resource | attrs) as $r
  | (.scopeLogs // [])[] | (.logRecords // [])[]
  | attrs as $a
  | {name: evname($a),
     session: (($a["session.id"] // $r["session.id"] // "unknown") | tostring),
     t: ((.timeUnixNano // .observedTimeUnixNano // "0") | tostring),
     seq: (($a["event.sequence"] // 0) | tonumber? // 0),
     skill: $a["skill.name"]};
def points:
  (.payload.resourceMetrics // [])[] | (.resource | attrs) as $r
  | (.scopeMetrics // [])[] | (.metrics // [])[]
  | .name as $m
  | ((.sum // .gauge // .histogram // .exponentialHistogram // .summary // {}).dataPoints // [])[]
  | attrs as $a
  | {metric: $m,
     session: (($a["session.id"] // $r["session.id"] // "unknown") | tostring),
     skill: $a["skill.name"]};
def sessions_of: [events.session, points.session] | unique;
def size: (.bytes // (.payload | select(. != null) | tojson | utf8bytelength) // 0) | tonumber? // 0;
'

# _otel_probe_lines <capture> — the capture's valid lines (JSON objects), compact.
_otel_probe_lines() {
  local capture="$1"
  jq -cR 'fromjson? | select(type == "object")' "$capture"
}

# _otel_probe_jq <capture> <program> — run <program> over the valid lines as one array.
_otel_probe_jq() {
  local capture="$1" program="$2"
  _otel_probe_lines "$capture" | jq -rs "${_OTEL_PROBE_JQ_DEFS} ${program}"
}

# otel_probe_malformed_count <capture> — lines that are not a JSON object.
otel_probe_malformed_count() {
  local capture="$1" total valid
  total="$(grep -c . "$capture" || true)"
  valid="$(_otel_probe_lines "$capture" | grep -c . || true)"
  echo $(( ${total:-0} - ${valid:-0} ))
}

# otel_probe_request_counts <capture> — "signal<TAB>requests".
otel_probe_request_counts() {
  _otel_probe_jq "$1" '
    group_by(.signal // "unknown")[] | "\(.[0].signal // "unknown")\t\(length)"'
}

# otel_probe_event_counts <capture> — "event_name<TAB>count".
otel_probe_event_counts() {
  _otel_probe_jq "$1" '
    [.[] | events.name] | group_by(.)[] | "\(.[0])\t\(length)"'
}

# otel_probe_metric_names <capture> — each metric name seen, once.
otel_probe_metric_names() {
  _otel_probe_jq "$1" '
    [.[] | (.payload.resourceMetrics // [])[] | (.scopeMetrics // [])[]
     | (.metrics // [])[] | .name | select(. != null)] | unique[]'
}

# otel_probe_total_bytes <capture> — sum of the recorded request body sizes. A
# line without "bytes" is sized from its payload's compact JSON.
otel_probe_total_bytes() {
  _otel_probe_jq "$1" '[.[] | size] | add // 0'
}

# otel_probe_session_bytes <capture> — "session<TAB>bytes". One Claude Code
# process is one session and exports its own requests, so a request's bytes go to
# its (first) session id; a request with none goes to "unknown".
otel_probe_session_bytes() {
  _otel_probe_jq "$1" '
    [.[] | {s: (sessions_of | first // "unknown"), b: size}]
    | group_by(.s)[] | "\(.[0].s)\t\(map(.b) | add)"'
}

# otel_probe_skill_names <capture> — each distinct skill.name value seen.
otel_probe_skill_names() {
  _otel_probe_jq "$1" '
    [.[] | (events, points) | .skill | select(. != null) | tostring] | unique[]'
}

# otel_probe_skill_verdict <capture> — real | placeholder-only | absent.
#   real              at least one skill.name is a real skill name
#   placeholder-only  every skill.name is a placeholder such as custom_skill
#   absent            no skill.name attribute was captured
otel_probe_skill_verdict() {
  _otel_probe_jq "$1" "
    ${OTEL_PROBE_SKILL_PLACEHOLDERS} as \$ph
    | [.[] | (events, points) | .skill | select(. != null) | tostring] | unique
    | if length == 0 then \"absent\"
      elif all(.[]; . as \$s | \$ph | index(\$s)) then \"placeholder-only\"
      else \"real\" end"
}

# otel_probe_tail_flush <capture> — "session<TAB>present|missing<TAB>last_event".
# A finished session's last event is the api_request for its final model turn. If
# the last batch was never flushed, the session ends on an earlier event instead
# (typically the tool_result the lost request followed). Events are ordered by
# timeUnixNano (compared as integers of any length), then event.sequence.
otel_probe_tail_flush() {
  _otel_probe_jq "$1" '
    [.[] | events] | group_by(.session)[]
    | sort_by([(.t | length), .t, .seq]) | last
    | "\(.session)\t\(if .name == "claude_code.api_request" then "present" else "missing" end)\t\(.name)"'
}

# otel_probe_fleet_estimate <bytes_per_run> <monthly_runs> — bytes_per_run ×
# monthly_runs. An ESTIMATE: it scales one measured run. Fails on a run count or
# byte count that is not a non-negative integer.
otel_probe_fleet_estimate() {
  local bytes="$1" runs="$2"
  if [[ ! "$bytes" =~ ^[0-9]+$ ]] || [[ ! "$runs" =~ ^[0-9]+$ ]]; then
    echo "otel_probe_fleet_estimate: bytes and runs must be non-negative integers" >&2
    return 1
  fi
  echo $(( 10#$bytes * 10#$runs ))
}
