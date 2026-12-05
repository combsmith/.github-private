#!/usr/bin/env bash
set -euo pipefail
# otel-probe-redact.sh — write a redacted copy of an OTel probe capture (#2704).
#
# Usage: otel-probe-redact.sh <capture.jsonl> <redacted.jsonl>
#
# Epic #2703 decision: Bash commands, file paths and user.email never leave the
# machine. The raw capture holds them, and artifacts of public-repo runs are
# downloadable by any signed-in GitHub user, so only the redacted copy may be
# uploaded. The values of full_command, tool_parameters, tool_input, file_path,
# prompt, user.email, user.id, user.account_uuid, user.account_id, organization.id and
# error (free text that can carry paths and command output) are replaced with "<redacted:N bytes>" (N = the value's
# UTF-8 size). Keys, event and metric names, skill and tool names, timestamps and
# the top-level "bytes" size are kept, so the summary of the redacted copy equals
# the summary of the raw capture. Lines that are not JSON objects are dropped,
# since they cannot be redacted safely.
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
  def sensitive: ["full_command","tool_parameters","tool_input","file_path","prompt","user.email","user.id","user.account_uuid","user.account_id","organization.id","error"];
  def size: (if type == "string" then . else tojson end) | utf8bytelength;
  def mask: "<redacted:\(size) bytes>";
  def redact:
    if type == "object" then
      (if (.key? | type) == "string" and (.key as $k | sensitive | index($k)) and has("value")
       then .value |= (if type == "object" then with_entries(.value |= mask) else mask end)
       else . end)
      | with_entries(
          if (.key as $k | sensitive | index($k)) and (.value | type) != "object" and (.value | type) != "array"
          then .value |= mask
          else .value |= redact end)
    elif type == "array" then map(redact)
    else . end;
  fromjson? | select(type == "object") | redact' "$capture" > "$out"
