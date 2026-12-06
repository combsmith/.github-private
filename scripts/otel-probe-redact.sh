#!/usr/bin/env bash
set -euo pipefail
# otel-probe-redact.sh — write a redacted copy of an OTel probe capture (#2704).
#
# Usage: otel-probe-redact.sh <capture.jsonl> <redacted.jsonl>
#
# Epic #2703 decision: Bash commands, file paths and user.email never leave the
# machine. The raw capture holds them, and artifacts of public-repo runs are
# downloadable by any signed-in GitHub user, so only the redacted copy may be
# uploaded. Redaction FAILS CLOSED (allowlist, not denylist): numbers and booleans
# are kept; a string value is kept only when its attribute key is in the "safe"
# list below (event.name, session.id, tool_name, skill.name, ...) or its property
# is an OTLP structural key (name, unit, *TimeUnixNano, severityText, ...). EVERY
# other string value, including attributes we did not anticipate and log bodies,
# becomes "<redacted:N bytes>" (N = the value's UTF-8 size). Keys are kept, as is
# the top-level "bytes" size, so the summary of the redacted copy equals the
# summary of the raw capture. Lines that are not JSON objects are dropped, since
# they cannot be redacted safely.
#
# Exit codes: 0 ok, 1 capture missing or unreadable, 2 usage error.

if [ "$#" -ne 2 ]; then
  echo "usage: $(basename "$0") <capture.jsonl> <redacted.jsonl>" >&2
  exit 2
fi
capture="$1"
out="$2"
if [ ! -f "$capture" ] || [ ! -r "$capture" ]; then
  echo "capture not found or unreadable: $capture" >&2
  exit 1
fi

# shellcheck disable=SC2016 # jq program, not shell
jq -cR '
  def safe: ["event.name","event.timestamp","session.id","model","tool_name","decision","source","success","skill.name","skill_name","plugin.name","plugin_name","mcp_server_name","mcp_server.name","agent.name","agent_name","service.name","service.version","os.type","host.arch","terminal.type","app.version"];
  def structural: ["name","unit","timeUnixNano","startTimeUnixNano","observedTimeUnixNano","severityText","version","signal","key"];
  def numeric: ["intValue","doubleValue","asInt","asDouble","count","boolValue"];
  def size: (if type == "string" then . else tojson end) | utf8bytelength;
  def mask: "<redacted:\(size) bytes>";
  # same shape the summarizer accepts for a fallback event name (eventName, body.stringValue)
  def evlike: type == "string" and test("^(claude_code\\.)?[a-z_]+$");
  def isnum: type == "string" and test("^-?[0-9]+(\\.[0-9]+)?([eE][+-]?[0-9]+)?$");
  # mask every string leaf, keep numbers, booleans, null and numeric-looking OTLP int/double strings
  def maskall:
    if type == "string" then mask
    elif type == "array" then map(maskall)
    elif type == "object" then with_entries(
      if (.key as $k | numeric | index($k)) and (.value | isnum) then .
      else .value |= maskall end)
    else . end;
  def redact:
    if type == "object" then
      if (.key | type) == "string" and has("value") and (.value | type) == "object" then
        # OTLP KeyValue: the key stays; the value survives only for an allowlisted key
        (.key as $k | (safe | index($k)) != null) as $ok
        | .value |= (if $ok then with_entries(if .key == "stringValue" then . else .value |= maskall end) else maskall end)
      else
        with_entries(
          if (.value | type) == "string" then
            (if (.key as $k | structural | index($k)) then .
             elif .key == "eventName" and (.value | evlike) then .
             elif (.key as $k | numeric | index($k)) and (.value | isnum) then .
             else .value |= mask end)
          elif .key == "body" and (.value | type) == "object" and (.value | keys) == ["stringValue"] and (.value.stringValue | evlike) then .
          else .value |= redact end)
      end
    elif type == "array" then map(redact)
    elif type == "string" then mask
    else . end;
  fromjson? | select(type == "object") | redact' "$capture" > "$out"
