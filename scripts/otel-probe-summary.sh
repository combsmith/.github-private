#!/usr/bin/env bash
set -euo pipefail
# otel-probe-summary.sh — summarize one OTel probe capture (#2704).
#
# Usage: otel-probe-summary.sh <capture.jsonl> [monthly_runs]
#
# Reads a capture written by scripts/otel-probe-sink.py during one dev-lead run
# with vars.OTEL_PROBE == 'true' (the otel-probe-<run_id> artifact) and prints
# event counts, metric names, total bytes, bytes per session, the skill.name
# verdict and the tail-flush check. Given monthly_runs, it also prints an
# ESTIMATE of fleet monthly volume: this capture's bytes × monthly_runs.
#
# The capture holds full Bash commands and tool parameters. This script prints
# only names, counts, sizes and session ids, never a raw record, so its output is
# safe for a job log.
#
# Exit codes: 0 ok, 1 capture missing or unreadable, 2 usage error.

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/otel-probe.sh
source "$script_dir/lib/otel-probe.sh"

usage() {
  echo "usage: $(basename "$0") <capture.jsonl> [monthly_runs]" >&2
  exit 2
}

[ "$#" -ge 1 ] && [ "$#" -le 2 ] || usage
capture="$1"
runs="${2:-}"
if [ -n "$runs" ] && [[ ! "$runs" =~ ^[0-9]+$ ]]; then
  echo "monthly_runs must be a non-negative integer: $runs" >&2
  usage
fi
if [ ! -f "$capture" ] || [ ! -r "$capture" ]; then
  echo "capture not found or unreadable: $capture" >&2
  exit 1
fi

# indent — prefix each row with two spaces; "(none)" for no rows.
indent() {
  local any=0 line
  while IFS= read -r line || [ -n "$line" ]; do
    any=1
    printf '  %s\n' "$line"
  done
  [ "$any" -eq 1 ] || printf '  (none)\n'
}

total_bytes="$(otel_probe_total_bytes "$capture")"
session_rows="$(otel_probe_session_bytes "$capture")"
sessions=0
[ -z "$session_rows" ] || sessions="$(printf '%s\n' "$session_rows" | grep -c .)"
tail_rows="$(otel_probe_tail_flush "$capture")"
if [ -z "$tail_rows" ]; then
  tail_verdict="no-sessions"
elif printf '%s\n' "$tail_rows" | cut -f2 | grep -qx missing; then
  tail_verdict="missing"
else
  tail_verdict="present"
fi

echo "OTel probe summary (names, counts and sizes only; no raw records)"
echo "capture: $(basename "$capture")"
echo "malformed_lines: $(otel_probe_malformed_count "$capture")"
echo "requests_by_signal:"
otel_probe_request_counts "$capture" | indent
echo "total_bytes: $total_bytes"
echo "sessions: $sessions"
if [ "$sessions" -gt 0 ]; then
  echo "bytes_per_session_mean: $(( total_bytes / sessions ))"
else
  echo "bytes_per_session_mean: n/a"
fi
echo "bytes_by_session:"
printf '%s' "$session_rows" | indent
echo "event_counts:"
otel_probe_event_counts "$capture" | indent
echo "metric_names:"
otel_probe_metric_names "$capture" | indent
echo "skill_name: $(otel_probe_skill_verdict "$capture")"
echo "skill_names_seen:"
otel_probe_skill_names "$capture" | indent
echo "tail_flush: $tail_verdict"
echo "tail_flush_by_session (session, final api_request, last event):"
printf '%s' "$tail_rows" | indent

if [ -n "$runs" ]; then
  fleet="$(otel_probe_fleet_estimate "$total_bytes" "$runs")"
  mib="$(awk -v b="$fleet" 'BEGIN { printf "%.2f", b / 1048576 }')"
  echo "fleet_monthly_ESTIMATE (not measured; scales this one run): ${total_bytes} bytes/run x ${runs} runs/month = ${fleet} bytes (${mib} MiB)"
fi
