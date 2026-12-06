#!/usr/bin/env bats
# Tests for the opt-in OTel probe (#2704): the summarizer lib
# (scripts/lib/otel-probe.sh), its CLI (scripts/otel-probe-summary.sh) and the
# loopback capture sink (scripts/otel-probe-sink.py).
#
# The fixtures under tests/fixtures/otel-probe/ are hand-written captures in the
# sink's format: one JSON object per line, {"signal", "bytes", "payload"}, where
# payload is an OTLP/HTTP-JSON export request body.
#   complete.jsonl      one session; the final event is api_request; real skill
#   missing-tail.jsonl  complete.jsonl without its last request (the final
#                       api_request was never flushed)
#   custom-skill.jsonl  skill.name only ever carries the custom_skill placeholder
#   two-sessions.jsonl  two sessions, the eventName and resource-level session.id
#                       forms, and one malformed line
#   no-skill.jsonl      no skill.name attribute at all
#   empty.jsonl         nothing captured
#
# Run locally: scripts/test-local.sh tests/otel_probe.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  FIX="${BATS_TEST_DIRNAME}/fixtures/otel-probe"
  CLI="${REPO_ROOT}/scripts/otel-probe-summary.sh"
  SINK="${REPO_ROOT}/scripts/otel-probe-sink.py"
  # shellcheck source=scripts/lib/otel-probe.sh
  source "${REPO_ROOT}/scripts/lib/otel-probe.sh"
}

# Stop the sink on every test outcome. SINK_PID is set where the sink starts.
teardown() {
  if [[ -n "${SINK_PID:-}" ]]; then
    kill "$SINK_PID" 2>/dev/null || true
    wait "$SINK_PID" 2>/dev/null || true
  fi
}

# ---------------------------------------------------------------------------
# event counts and metric names
# ---------------------------------------------------------------------------

@test "event_counts: counts each event name, normalised to claude_code.*" {
  run otel_probe_event_counts "$FIX/complete.jsonl"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'claude_code.api_request\t2\nclaude_code.tool_result\t1\nclaude_code.user_prompt\t1')" ]
}

@test "event_counts: falls back to the body and to eventName when event.name is absent" {
  run otel_probe_event_counts "$FIX/two-sessions.jsonl"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'claude_code.api_request\t2\nclaude_code.tool_result\t1\nclaude_code.user_prompt\t1')" ]
}

@test "event_counts: empty capture prints nothing" {
  run otel_probe_event_counts "$FIX/empty.jsonl"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "metric_names: lists each metric name once, sorted" {
  run otel_probe_metric_names "$FIX/complete.jsonl"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'claude_code.cost.usage\nclaude_code.token.usage')" ]
}

@test "request_counts: requests per signal" {
  run otel_probe_request_counts "$FIX/two-sessions.jsonl"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'logs\t2\nmetrics\t1')" ]
}

@test "malformed_count: counts lines that are not JSON objects" {
  run otel_probe_malformed_count "$FIX/two-sessions.jsonl"
  [ "$output" = "1" ]
  run otel_probe_malformed_count "$FIX/complete.jsonl"
  [ "$output" = "0" ]
}

# ---------------------------------------------------------------------------
# bytes
# ---------------------------------------------------------------------------

@test "total_bytes: sums the recorded request sizes" {
  run otel_probe_total_bytes "$FIX/complete.jsonl"
  [ "$output" = "2000" ]
  run otel_probe_total_bytes "$FIX/empty.jsonl"
  [ "$output" = "0" ]
}

@test "total_bytes: a request without a bytes field is sized from its payload" {
  printf '%s\n' '{"signal":"logs","payload":{"a":1}}' > "$BATS_TEST_TMPDIR/c.jsonl"
  run otel_probe_total_bytes "$BATS_TEST_TMPDIR/c.jsonl"
  [ "$output" = "7" ]
}

@test "session_bytes: attributes each request's bytes to its session" {
  run otel_probe_session_bytes "$FIX/two-sessions.jsonl"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'sess-a\t500\nsess-b\t500')" ]
}

@test "session_bytes: single session takes every byte" {
  run otel_probe_session_bytes "$FIX/complete.jsonl"
  [ "$output" = "$(printf 'sess-1\t2000')" ]
}

# ---------------------------------------------------------------------------
# skill.name
# ---------------------------------------------------------------------------

@test "skill_verdict: real skill names → real" {
  run otel_probe_skill_verdict "$FIX/complete.jsonl"
  [ "$output" = "real" ]
  run otel_probe_skill_names "$FIX/complete.jsonl"
  [ "$output" = "dev-lead-implement" ]
}

@test "skill_verdict: only custom_skill → placeholder-only" {
  run otel_probe_skill_verdict "$FIX/custom-skill.jsonl"
  [ "$output" = "placeholder-only" ]
  run otel_probe_skill_names "$FIX/custom-skill.jsonl"
  [ "$output" = "custom_skill" ]
}

@test "skill_verdict: no skill.name attribute → absent" {
  run otel_probe_skill_verdict "$FIX/no-skill.jsonl"
  [ "$output" = "absent" ]
}

# ---------------------------------------------------------------------------
# tail flush
# ---------------------------------------------------------------------------

@test "tail_flush: final api_request present" {
  run otel_probe_tail_flush "$FIX/complete.jsonl"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'sess-1\tpresent\tclaude_code.api_request')" ]
}

@test "tail_flush: capture missing its final api_request → missing" {
  run otel_probe_tail_flush "$FIX/missing-tail.jsonl"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf 'sess-1\tmissing\tclaude_code.tool_result')" ]
}

@test "tail_flush: judged per session, ordered by timestamp" {
  run otel_probe_tail_flush "$FIX/two-sessions.jsonl"
  [ "$output" = "$(printf 'sess-a\tpresent\tclaude_code.api_request\nsess-b\tmissing\tclaude_code.tool_result')" ]
}

@test "tail_flush: event.sequence breaks a timestamp tie" {
  cat > "$BATS_TEST_TMPDIR/tie.jsonl" <<'EOF'
{"signal":"logs","bytes":1,"payload":{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"timeUnixNano":"5","attributes":[{"key":"event.name","value":{"stringValue":"api_request"}},{"key":"session.id","value":{"stringValue":"s"}},{"key":"event.sequence","value":{"intValue":"9"}}]},{"timeUnixNano":"5","attributes":[{"key":"event.name","value":{"stringValue":"tool_result"}},{"key":"session.id","value":{"stringValue":"s"}},{"key":"event.sequence","value":{"intValue":"2"}}]}]}]}]}}
EOF
  run otel_probe_tail_flush "$BATS_TEST_TMPDIR/tie.jsonl"
  [ "$output" = "$(printf 's\tpresent\tclaude_code.api_request')" ]
}

@test "tail_flush: timestamps compare numerically, not as strings" {
  cat > "$BATS_TEST_TMPDIR/len.jsonl" <<'EOF'
{"signal":"logs","bytes":1,"payload":{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"timeUnixNano":"10","attributes":[{"key":"event.name","value":{"stringValue":"api_request"}},{"key":"session.id","value":{"stringValue":"s"}}]},{"timeUnixNano":"9","attributes":[{"key":"event.name","value":{"stringValue":"tool_result"}},{"key":"session.id","value":{"stringValue":"s"}}]}]}]}]}}
EOF
  run otel_probe_tail_flush "$BATS_TEST_TMPDIR/len.jsonl"
  [ "$output" = "$(printf 's\tpresent\tclaude_code.api_request')" ]
}

# ---------------------------------------------------------------------------
# fleet estimate
# ---------------------------------------------------------------------------

@test "fleet_estimate: bytes per run × runs" {
  run otel_probe_fleet_estimate 2000 300
  [ "$status" -eq 0 ]
  [ "$output" = "600000" ]
}

@test "fleet_estimate: rejects a non-integer run count" {
  run otel_probe_fleet_estimate 2000 abc
  [ "$status" -ne 0 ]
  run otel_probe_fleet_estimate 2000 -5
  [ "$status" -ne 0 ]
  run otel_probe_fleet_estimate 2000 ""
  [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

@test "cli: prints every AC #2 field for a complete capture" {
  run bash "$CLI" "$FIX/complete.jsonl"
  [ "$status" -eq 0 ]
  [[ "$output" == *"total_bytes: 2000"* ]]
  [[ "$output" == *"sessions: 1"* ]]
  [[ "$output" == *"bytes_per_session_mean: 2000"* ]]
  [[ "$output" == *"claude_code.api_request	2"* ]]
  [[ "$output" == *"claude_code.token.usage"* ]]
  [[ "$output" == *"skill_name: real"* ]]
  [[ "$output" == *"tail_flush: present"* ]]
}

@test "cli: lists every session row, including the last" {
  run bash "$CLI" "$FIX/two-sessions.jsonl"
  [ "$status" -eq 0 ]
  [[ "$output" == *"  sess-a	500"* ]]
  [[ "$output" == *"  sess-b	500"* ]]
  [[ "$output" == *"  sess-b	missing	claude_code.tool_result"* ]]
  [[ "$output" == *"malformed_lines: 1"* ]]
}

@test "cli: missing tail and placeholder-only skill are reported" {
  run bash "$CLI" "$FIX/missing-tail.jsonl"
  [ "$status" -eq 0 ]
  [[ "$output" == *"tail_flush: missing"* ]]
  run bash "$CLI" "$FIX/custom-skill.jsonl"
  [ "$status" -eq 0 ]
  [[ "$output" == *"skill_name: placeholder-only"* ]]
}

@test "cli: no estimate unless a monthly run count is given" {
  run bash "$CLI" "$FIX/complete.jsonl"
  [ "$status" -eq 0 ]
  run ! grep -q "ESTIMATE" <<< "$output"
}

@test "cli: monthly run count prints a labelled fleet estimate" {
  run bash "$CLI" "$FIX/complete.jsonl" 300
  [ "$status" -eq 0 ]
  [[ "$output" == *"ESTIMATE"* ]]
  [[ "$output" == *"2000 bytes/run x 300 runs/month = 600000 bytes"* ]]
}

@test "cli: never prints raw attribute values from the capture" {
  run bash "$CLI" "$FIX/complete.jsonl" 10
  [ "$status" -eq 0 ]
  run ! grep -q "PROBE-SENSITIVE-COMMAND" <<< "$output"
}

@test "cli: empty capture still summarises cleanly" {
  run bash "$CLI" "$FIX/empty.jsonl"
  [ "$status" -eq 0 ]
  [[ "$output" == *"total_bytes: 0"* ]]
  [[ "$output" == *"sessions: 0"* ]]
  [[ "$output" == *"tail_flush: no-sessions"* ]]
}

@test "cli: usage errors" {
  run bash "$CLI"
  [ "$status" -eq 2 ]
  run bash "$CLI" "$BATS_TEST_TMPDIR/does-not-exist.jsonl"
  [ "$status" -eq 1 ]
  run bash "$CLI" "$FIX/complete.jsonl" lots
  [ "$status" -eq 2 ]
}

# ---------------------------------------------------------------------------
# sink round trip
# ---------------------------------------------------------------------------

@test "sink: records loopback OTLP posts and the summarizer reads them" {
  local out="$BATS_TEST_TMPDIR/capture.jsonl" portf="$BATS_TEST_TMPDIR/port"
  python3 "$SINK" --out "$out" --port-file "$portf" &
  local pid=$!
  SINK_PID=$pid
  for _ in $(seq 1 50); do [ -s "$portf" ] && break; sleep 0.1; done
  [ -s "$portf" ]
  local port; port="$(cat "$portf")"
  # teardown() stops the sink if an assertion below fails before the kill
  local logs='{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"timeUnixNano":"1","attributes":[{"key":"event.name","value":{"stringValue":"api_request"}},{"key":"session.id","value":{"stringValue":"s1"}}]}]}]}]}'
  curl -fsS -H 'Content-Type: application/json' --data "$logs" "http://127.0.0.1:$port/v1/logs" >/dev/null
  curl -fsS -H 'Content-Type: application/json' --data '{"resourceSpans":[]}' "http://127.0.0.1:$port/v1/traces" >/dev/null
  kill "$pid"; wait "$pid" 2>/dev/null || true
  [ "$(grep -c . "$out")" -eq 1 ]
  run otel_probe_total_bytes "$out"
  [ "$output" = "${#logs}" ]
  run otel_probe_tail_flush "$out"
  [ "$output" = "$(printf 's1\tpresent\tclaude_code.api_request')" ]
}

@test "sink: binds to loopback only" {
  run grep -n "127.0.0.1" "$SINK"
  [ "$status" -eq 0 ]
  run ! grep -nE "0\.0\.0\.0|bind\(\(\"\"" "$SINK"
}

# ---------------------------------------------------------------------------
# redaction (epic #2703: commands, file paths and user.email never leave the runner)
# ---------------------------------------------------------------------------

@test "redact: strips command, path and email; keeps names; summary bytes match raw" {
  local red="$BATS_TEST_TMPDIR/capture.redacted.jsonl"
  run bash "$REPO_ROOT/scripts/otel-probe-redact.sh" "$FIX/sensitive.jsonl" "$red"
  [ "$status" -eq 0 ]
  run ! grep -E "SECRET|leaky.person|example.invalid|ENOENT" "$red"
  grep -q '<redacted:' "$red"
  grep -q 'dev-lead-implement' "$red"
  grep -q '"event.name"' "$red"
  grep -q 'tool_result' "$red"
  grep -q 'api_request' "$red"
  run otel_probe_total_bytes "$red"
  [ "$output" = "2048" ]
  run otel_probe_total_bytes "$FIX/sensitive.jsonl"
  [ "$output" = "2048" ]
  run otel_probe_skill_names "$red"
  [ "$output" = "dev-lead-implement" ]
  run otel_probe_event_counts "$red"
  [ "$output" = "$(otel_probe_event_counts "$FIX/sensitive.jsonl")" ]
}

@test "redact: replaces the value with its byte size" {
  local red="$BATS_TEST_TMPDIR/r.jsonl"
  bash "$REPO_ROOT/scripts/otel-probe-redact.sh" "$FIX/sensitive.jsonl" "$red"
  grep -q '<redacted:28 bytes>' "$red"
}

@test "redact: fails closed on an unknown attribute key; names survive" {
  local in="$BATS_TEST_TMPDIR/unk.jsonl" red="$BATS_TEST_TMPDIR/unk.redacted.jsonl"
  printf '%s\n' '{"signal":"logs","bytes":10,"payload":{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"body":{"stringValue":"BODY-SECRET"},"attributes":[{"key":"event.name","value":{"stringValue":"tool_result"}},{"key":"tool_name","value":{"stringValue":"Bash"}},{"key":"skill.name","value":{"stringValue":"my-skill"}},{"key":"brand_new_attr","value":{"stringValue":"ghp_UNKNOWN-SECRET-TOKEN"}},{"key":"duration_ms","value":{"intValue":"42"}}]}]}]}]}}' > "$in"
  run bash "$REPO_ROOT/scripts/otel-probe-redact.sh" "$in" "$red"
  [ "$status" -eq 0 ]
  run ! grep -E "UNKNOWN-SECRET|BODY-SECRET" "$red"
  grep -q '"brand_new_attr"' "$red"
  grep -q '<redacted:24 bytes>' "$red"
  grep -q 'Bash' "$red"
  grep -q 'my-skill' "$red"
  grep -q '"intValue":"42"' "$red"
}

@test "redact: usage and missing-input errors" {
  run bash "$REPO_ROOT/scripts/otel-probe-redact.sh"
  [ "$status" -eq 2 ]
  run bash "$REPO_ROOT/scripts/otel-probe-redact.sh" "$BATS_TEST_TMPDIR/nope" "$BATS_TEST_TMPDIR/o"
  [ "$status" -eq 1 ]
}

@test "redact: keeps validated fallback event names and bare asInt strings; masks other text" {
  local red="$BATS_TEST_TMPDIR/two.redacted.jsonl"
  bash "$REPO_ROOT/scripts/otel-probe-redact.sh" "$FIX/two-sessions.jsonl" "$red"
  diff <(bash "$REPO_ROOT/scripts/otel-probe-summary.sh" "$FIX/two-sessions.jsonl" | tail -n +4) \
       <(bash "$REPO_ROOT/scripts/otel-probe-summary.sh" "$red" | tail -n +4)
  local in="$BATS_TEST_TMPDIR/bare.jsonl" out="$BATS_TEST_TMPDIR/bare.redacted.jsonl"
  echo '{"signal":"metrics","bytes":9,"payload":{"x":{"asInt":"42","note":"SECRET"},"body":{"stringValue":"rm -rf /home/x"}}}' > "$in"
  bash "$REPO_ROOT/scripts/otel-probe-redact.sh" "$in" "$out"
  grep -q '"asInt":"42"' "$out"
  run ! grep -E "SECRET|rm -rf" "$out"
}
