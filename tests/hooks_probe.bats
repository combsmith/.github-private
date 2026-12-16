#!/usr/bin/env bats
# Tests for the hooks loading probe (#2813, epic #2812): the pure lib
# (scripts/lib/hooks-probe.sh), its driver (scripts/hooks-probe.sh) and the
# loopback error stub (scripts/hooks-probe-stub.py).
#
# No live Claude or Copilot CLI is used. The driver tests put a fake `claude`
# (and a fake `sudo`) first on PATH: the fake claude runs the hook commands from
# the --settings file it is handed, the way the real CLI would, so the driver's
# wiring and parsing are exercised end to end without a model call.
#
# Every driver run goes through probe(), which UNSETS GITHUB_ACTIONS and
# RUNNER_ENVIRONMENT. This suite runs on GitHub-hosted runners in CI, and the
# probe writes the machine-wide managed-settings file on exactly such a host; a
# test must never reach that write by inheriting the runner's environment.
#
# Run locally: scripts/test-local.sh tests/hooks_probe.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  CLI="${REPO_ROOT}/scripts/hooks-probe.sh"
  STUB="${REPO_ROOT}/scripts/hooks-probe-stub.py"
  # shellcheck source=scripts/lib/hooks-probe.sh
  source "${REPO_ROOT}/scripts/lib/hooks-probe.sh"
  MARKER="$BATS_TEST_TMPDIR/marker.log"
  FAKEBIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$FAKEBIN"
  SUDO_LOG="$BATS_TEST_TMPDIR/sudo.log"
  CLAUDE_LOG="$BATS_TEST_TMPDIR/claude.log"
  : > "$SUDO_LOG"
  : > "$CLAUDE_LOG"
  write_fake_sudo
  write_fake_claude
}

teardown() {
  if [[ -n "${STUB_PID:-}" ]]; then
    kill "$STUB_PID" 2>/dev/null || true
    wait "$STUB_PID" 2>/dev/null || true
  fi
}

# A sudo that records its arguments and refuses: the probe must never get a real
# root write from this suite.
write_fake_sudo() {
  cat > "$FAKEBIN/sudo" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$SUDO_LOG'
exit 1
EOF
  chmod +x "$FAKEBIN/sudo"
}

# A claude that logs its argv and environment facts, then fires the hooks named
# in FAKE_FIRE (space-separated events) from the --settings file. With
# FAKE_STUB=1 it first POSTs to $ANTHROPIC_BASE_URL and fires StopFailure with
# the error type the status maps to (429 rate_limit, 529 server_error), then
# exits 1 like a failed run.
write_fake_claude() {
  cat > "$FAKEBIN/claude" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "--version" ]]; then echo "\${FAKE_VERSION:-2.1.346} (Claude Code)"; exit 0; fi
{
  printf 'ARGS %s\n' "\$*"
  printf 'OAUTH %s\n' "\${CLAUDE_CODE_OAUTH_TOKEN:+set}"
  printf 'BASE %s\n' "\${ANTHROPIC_BASE_URL:-}"
  printf 'COPILOTTOKEN %s\n' "\${COPILOT_GITHUB_TOKEN:+set}"
} >> '$CLAUDE_LOG'
settings=""
while (( \$# )); do
  case "\$1" in --settings) settings="\$2"; shift 2 ;; *) shift ;; esac
done
cat >/dev/null
fire() {
  local ev="\$1" input="\$2" cmd
  [[ -n "\$settings" ]] || return 0
  while IFS= read -r cmd; do
    [[ -n "\$cmd" ]] && printf '%s' "\$input" | bash -c "\$cmd"
  done < <(jq -r --arg e "\$ev" '.hooks[\$e][]?.hooks[]?.command' "\$settings")
}
if [[ "\${FAKE_STUB:-0}" == "1" ]]; then
  code="\$(curl -s -o /dev/null -w '%{http_code}' -X POST "\$ANTHROPIC_BASE_URL/v1/messages" -d '{}')"
  case "\$code" in 429) err=rate_limit ;; 529) err=server_error ;; *) err=unknown ;; esac
  [[ "\${FAKE_FIRE_FAILURE:-1}" == "1" ]] && fire StopFailure "{\"hook_event_name\":\"StopFailure\",\"error\":\"\$err\"}"
  exit 1
fi
for ev in \${FAKE_FIRE:-}; do
  fire "\$ev" "{\"hook_event_name\":\"\$ev\",\"session_id\":\"s\"}"
done
exit "\${FAKE_RC:-0}"
EOF
  chmod +x "$FAKEBIN/claude"
}

# probe <args...> — run the driver off any GitHub-hosted context, fakes first.
probe() {
  run env -u GITHUB_ACTIONS -u RUNNER_ENVIRONMENT \
    PATH="$FAKEBIN:$PATH" HOOKS_PROBE_COPILOT=hooks-probe-no-such-copilot \
    HOOKS_PROBE_TIMEOUT=60 bash "$CLI" "$@"
}

# ---------------------------------------------------------------------------
# hook command and settings document
# ---------------------------------------------------------------------------

@test "sq: single-quotes a string, including an embedded quote" {
  run hooks_probe_sq "a b"
  [ "$output" = "'a b'" ]
  run hooks_probe_sq "it's"
  [ "$(bash -c "printf '%s' $output")" = "it's" ]
}

@test "hook_command: appends one labelled line holding the hook's stdin" {
  local cmd
  cmd="$(hooks_probe_hook_command settings:Stop "$MARKER")"
  printf '{"hook_event_name":"Stop",\n"x":1}' | bash -c "$cmd"
  printf '{"hook_event_name":"Stop"}' | bash -c "$cmd"
  [ "$(grep -c . "$MARKER")" -eq 2 ]
  [ "$(head -n1 "$MARKER")" = 'settings:Stop {"hook_event_name":"Stop","x":1}' ]
}

@test "settings_json: one command hook per event, labelled prefix:event" {
  run hooks_probe_settings_json "$MARKER" settings SessionStart Stop
  [ "$status" -eq 0 ]
  local doc="$output"
  [ "$(jq -r '.hooks | keys | join(",")' <<<"$doc")" = "SessionStart,Stop" ]
  [ "$(jq -r '[.hooks[][] .hooks[] .type] | unique | join(",")' <<<"$doc")" = "command" ]
  echo '{}' | bash -c "$(jq -r '.hooks.Stop[0].hooks[0].command' <<<"$doc")"
  grep -q '^settings:Stop {}$' "$MARKER"
}

@test "settings_json: needs at least one event" {
  run hooks_probe_settings_json "$MARKER" settings
  [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# marker parsing and verdicts
# ---------------------------------------------------------------------------

@test "fired_events: the events that fired for one prefix, sorted, once each" {
  printf '%s\n' 'settings:Stop {}' 'managed:Stop {}' 'settings:SessionStart {}' 'settings:Stop {}' > "$MARKER"
  run hooks_probe_fired_events "$MARKER" settings
  [ "$output" = "$(printf 'SessionStart\nStop')" ]
  run hooks_probe_fired_events "$MARKER" managed
  [ "$output" = "Stop" ]
}

@test "fired_events: a missing or empty marker prints nothing" {
  run hooks_probe_fired_events "$BATS_TEST_TMPDIR/none" settings
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "verdict: yes when the label is in the marker, whatever the run did" {
  echo 'settings:Stop {}' > "$MARKER"
  run hooks_probe_verdict 1 "$MARKER" settings:Stop
  [ "$output" = "yes" ]
  run hooks_probe_verdict 0 "$MARKER" settings:Stop
  [ "$output" = "yes" ]
}

@test "verdict: no only when the run got far enough to fire; unknown otherwise" {
  echo 'settings:SessionStart {}' > "$MARKER"
  run hooks_probe_verdict 1 "$MARKER" settings:Stop
  [ "$output" = "no" ]
  run hooks_probe_verdict 0 "$MARKER" settings:Stop
  [ "$output" = "unknown" ]
  run hooks_probe_verdict 1 "$BATS_TEST_TMPDIR/none" settings:Stop
  [ "$output" = "no" ]
}

@test "verdict: a label is matched whole, not as a prefix" {
  echo 'settings:StopFailure {}' > "$MARKER"
  run hooks_probe_verdict 1 "$MARKER" settings:Stop
  [ "$output" = "no" ]
}

@test "error_type: reads StopFailure's error for 429 and 529" {
  printf '%s\n' 'c429:StopFailure {"hook_event_name":"StopFailure","error":"rate_limit"}' \
    'c529:StopFailure {"hook_event_name":"StopFailure","error":"server_error"}' > "$MARKER"
  run hooks_probe_error_type "$MARKER" c429:StopFailure
  [ "$output" = "rate_limit" ]
  run hooks_probe_error_type "$MARKER" c529:StopFailure
  [ "$output" = "server_error" ]
}

@test "error_type: an object error yields its type; a malformed line is unknown" {
  echo 'c:StopFailure {"error":{"type":"rate_limit","message":"m"}}' > "$MARKER"
  run hooks_probe_error_type "$MARKER" c:StopFailure
  [ "$output" = "rate_limit" ]
  echo 'c:StopFailure not-json' > "$MARKER"
  run hooks_probe_error_type "$MARKER" c:StopFailure
  [ "$output" = "unknown" ]
  echo 'c:StopFailure {"hook_event_name":"StopFailure"}' > "$MARKER"
  run hooks_probe_error_type "$MARKER" c:StopFailure
  [ "$output" = "unknown" ]
}

@test "error_type: nothing when the hook never fired" {
  : > "$MARKER"
  run hooks_probe_error_type "$MARKER" c:StopFailure
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "combine: yes, no, mixed and unknown" {
  run hooks_probe_combine yes yes
  [ "$output" = "yes" ]
  run hooks_probe_combine no no
  [ "$output" = "no" ]
  run hooks_probe_combine yes no
  [ "$output" = "mixed" ]
  run hooks_probe_combine yes unknown
  [ "$output" = "unknown" ]
}

# ---------------------------------------------------------------------------
# host detection (the managed-settings guard)
# ---------------------------------------------------------------------------

@test "host_check: accepts only an ephemeral GitHub-hosted Linux runner" {
  run hooks_probe_host_check true github-hosted Linux
  [ "$status" -eq 0 ]
}

@test "host_check: refuses a laptop, a self-hosted runner and a non-Linux host" {
  run hooks_probe_host_check "" "" Linux
  [ "$status" -ne 0 ]
  [[ "$output" == *"not a GitHub Actions run"* ]]
  run hooks_probe_host_check true self-hosted Linux
  [ "$status" -ne 0 ]
  [[ "$output" == *"github-hosted"* ]]
  run hooks_probe_host_check true "" Linux
  [ "$status" -ne 0 ]
  run hooks_probe_host_check false github-hosted Linux
  [ "$status" -ne 0 ]
  run hooks_probe_host_check true github-hosted Darwin
  [ "$status" -ne 0 ]
  [[ "$output" == *"Linux"* ]]
}

# ---------------------------------------------------------------------------
# CLI version
# ---------------------------------------------------------------------------

@test "cli_version: parses the version out of claude --version" {
  run hooks_probe_cli_version "2.1.346 (Claude Code)"
  [ "$output" = "2.1.346" ]
  run hooks_probe_cli_version "garbage"
  [ -z "$output" ]
}

@test "version_at_least: compares numerically, field by field" {
  hooks_probe_version_at_least 2.1.345 2.1.345
  hooks_probe_version_at_least 2.1.1000 2.1.345
  hooks_probe_version_at_least 2.2.0 2.1.345
  hooks_probe_version_at_least 3.0.0 2.1.345
  run hooks_probe_version_at_least 2.1.344 2.1.345
  [ "$status" -ne 0 ]
  run hooks_probe_version_at_least 1.9.999 2.1.345
  [ "$status" -ne 0 ]
  run hooks_probe_version_at_least "" 2.1.345
  [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# JSON shape
# ---------------------------------------------------------------------------

@test "result: question, answer, detail and evidence" {
  run hooks_probe_result a yes "hooks fired" '{"fired":["Stop"]}'
  [ "$status" -eq 0 ]
  [ "$(jq -c . <<<"$output")" = '{"question":"a","answer":"yes","detail":"hooks fired","evidence":{"fired":["Stop"]}}' ]
  run hooks_probe_result d skipped "skipped: copilot not installed"
  [ "$(jq -c .evidence <<<"$output")" = '{}' ]
}

@test "result: rejects an answer outside the vocabulary" {
  run hooks_probe_result a maybe "x"
  [ "$status" -ne 0 ]
}

@test "report: schema, version check and every result" {
  local ra rb
  ra="$(hooks_probe_result a yes x)"
  rb="$(hooks_probe_result b unknown y)"
  run hooks_probe_report 2.1.346 2.1.345 "$ra" "$rb"
  [ "$status" -eq 0 ]
  [ "$(jq -r .schema <<<"$output")" = "hooks-probe/v1" ]
  [ "$(jq -r .claude_version <<<"$output")" = "2.1.346" ]
  [ "$(jq -r .min_claude_version <<<"$output")" = "2.1.345" ]
  [ "$(jq -r .version_meets_minimum <<<"$output")" = "true" ]
  [ "$(jq -r '[.results[].question] | join(",")' <<<"$output")" = "a,b" ]
  run hooks_probe_report 2.1.300 2.1.345 "$ra"
  [ "$(jq -r .version_meets_minimum <<<"$output")" = "false" ]
  run hooks_probe_report "" 2.1.345 "$ra"
  [ "$(jq -r .claude_version <<<"$output")" = "unknown" ]
  [ "$(jq -r .version_meets_minimum <<<"$output")" = "false" ]
}

# ---------------------------------------------------------------------------
# driver
# ---------------------------------------------------------------------------

@test "driver: usage errors" {
  probe
  [ "$status" -eq 2 ]
  probe bogus
  [ "$status" -eq 2 ]
}

@test "driver: every claude hop uses the engine's isolation flags" {
  grep -q 'claude --print --setting-sources user --add-dir "\$PWD"' "$CLI"
  FAKE_FIRE="Stop" probe settings-file
  [ "$status" -eq 0 ]
  grep -q -- '^ARGS --print --setting-sources user --add-dir .* --settings ' "$CLAUDE_LOG"
}

@test "(a) settings-file: yes with the events that fired" {
  FAKE_FIRE="SessionStart Stop" probe settings-file
  [ "$status" -eq 0 ]
  [ "$(jq -r .question <<<"$output")" = "a" ]
  [ "$(jq -r .answer <<<"$output")" = "yes" ]
  [ "$(jq -c .evidence.fired <<<"$output")" = '["SessionStart","Stop"]' ]
  [ "$(jq -r .evidence.cli_rc <<<"$output")" = "0" ]
}

@test "(a) settings-file: no when the run finished and no hook fired" {
  FAKE_FIRE="" probe settings-file
  [ "$status" -eq 0 ]
  [ "$(jq -r .answer <<<"$output")" = "no" ]
  [ "$(jq -c .evidence.fired <<<"$output")" = '[]' ]
}

@test "(a) settings-file: unknown when the run failed and no hook fired" {
  FAKE_FIRE="" FAKE_RC=1 probe settings-file
  [ "$status" -eq 0 ]
  [ "$(jq -r .answer <<<"$output")" = "unknown" ]
  [ "$(jq -r .evidence.cli_rc <<<"$output")" = "1" ]
}

@test "(b) managed: refuses off a GitHub-hosted runner, before any write or run" {
  probe managed
  [ "$status" -eq 3 ]
  [ "$(jq -r .question <<<"$output")" = "b" ]
  [ "$(jq -r .answer <<<"$output")" = "unknown" ]
  [[ "$(jq -r .detail <<<"$output")" == refused:* ]]
  [ ! -s "$SUDO_LOG" ]
  [ ! -s "$CLAUDE_LOG" ]
}

@test "(b) managed: refuses a self-hosted runner" {
  run env GITHUB_ACTIONS=true RUNNER_ENVIRONMENT=self-hosted PATH="$FAKEBIN:$PATH" bash "$CLI" managed
  [ "$status" -eq 3 ]
  [[ "$(jq -r .detail <<<"$output")" == refused:* ]]
  [ ! -s "$SUDO_LOG" ]
  [ ! -s "$CLAUDE_LOG" ]
}

@test "(b) managed: on a hosted runner it writes through sudo, and reports a failed write" {
  # The fake sudo refuses, so nothing is written; the run shows the write is
  # attempted only through sudo and never reaches claude without the file.
  run env GITHUB_ACTIONS=true RUNNER_ENVIRONMENT=github-hosted PATH="$FAKEBIN:$PATH" \
    HOOKS_PROBE_TIMEOUT=60 bash "$CLI" managed
  if [[ "$(uname -s)" != Linux ]]; then
    [ "$status" -eq 3 ]
    return 0
  fi
  if [[ -e /etc/claude-code/managed-settings.json ]]; then
    # A pre-existing managed file is never clobbered.
    [ "$status" -eq 3 ]
    [[ "$(jq -r .detail <<<"$output")" == *"already exists"* ]]
    return 0
  fi
  [ "$(jq -r .answer <<<"$output")" = "unknown" ]
  if [[ -d /etc/claude-code ]]; then
    # Directory present: the exclusive create is what the fake sudo refuses, and
    # that is a refusal (exit 3), not a write failure.
    [ "$status" -eq 3 ]
    [[ "$(jq -r .detail <<<"$output")" == *"could not create"*"exclusively"* ]]
    grep -q 'set -C' "$SUDO_LOG"
  else
    # Directory absent: the sudo mkdir is what the fake sudo refuses.
    [ "$status" -eq 0 ]
    [[ "$(jq -r .detail <<<"$output")" == *"could not write"*"sudo mkdir failed"* ]]
    grep -q 'mkdir -p /etc/claude-code' "$SUDO_LOG"
  fi
  [ ! -s "$CLAUDE_LOG" ]
}

@test "(c) stop-failure: 429 and 529 come from the loopback stub, never with a real credential" {
  FAKE_STUB=1 CLAUDE_CODE_OAUTH_TOKEN=real-looking-token probe stop-failure
  [ "$status" -eq 0 ]
  [ "$(jq -r .question <<<"$output")" = "c" ]
  [ "$(jq -r .answer <<<"$output")" = "yes" ]
  [ "$(jq -r '.evidence.status_429.fired' <<<"$output")" = "yes" ]
  [ "$(jq -r '.evidence.status_429.error' <<<"$output")" = "rate_limit" ]
  [ "$(jq -r '.evidence.status_529.fired' <<<"$output")" = "yes" ]
  [ "$(jq -r '.evidence.status_529.error' <<<"$output")" = "server_error" ]
  [ "$(jq -r '.evidence.status_429.stub_hits' <<<"$output")" -ge 1 ]
  run grep -c '^BASE http://127\.0\.0\.1:[0-9]*$' "$CLAUDE_LOG"
  [ "$output" -eq 2 ]
  run grep -c '^OAUTH set$' "$CLAUDE_LOG"
  [ "$output" -eq 0 ]
}

@test "(c) stop-failure: no when the stub was hit and StopFailure never fired" {
  FAKE_STUB=1 FAKE_FIRE_FAILURE=0 probe stop-failure
  [ "$status" -eq 0 ]
  [ "$(jq -r .answer <<<"$output")" = "no" ]
  [ "$(jq -r '.evidence.status_429.error' <<<"$output")" = "" ]
}

@test "(d) copilot: skipped when the Copilot CLI is not installed" {
  probe copilot
  [ "$status" -eq 0 ]
  [ "$(jq -r .question <<<"$output")" = "d" ]
  [ "$(jq -r .answer <<<"$output")" = "skipped" ]
  [ "$(jq -r .detail <<<"$output")" = "skipped: copilot not installed" ]
}

write_fake_copilot() {
  cat > "$FAKEBIN/copilot" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "--version" ]]; then echo "0.0.1"; exit 0; fi
printf 'OAUTH %s\n' "\${CLAUDE_CODE_OAUTH_TOKEN:+set}" >> '$BATS_TEST_TMPDIR/copilot.log'
printf 'TOKEN %s\n' "\${COPILOT_GITHUB_TOKEN:+set}" >> '$BATS_TEST_TMPDIR/copilot.log'
exit 0
EOF
  chmod +x "$FAKEBIN/copilot"
}

@test "(d) copilot: skipped with no dedicated Copilot token, no fallback" {
  write_fake_copilot
  run env -u GITHUB_ACTIONS -u RUNNER_ENVIRONMENT -u COPILOT_GITHUB_TOKEN \
    GH_PAT=x GH_PAT_DON_PETRY=y PATH="$FAKEBIN:$PATH" HOOKS_PROBE_TIMEOUT=60 bash "$CLI" copilot
  [ "$status" -eq 0 ]
  [ "$(jq -r .answer <<<"$output")" = "skipped" ]
  [ "$(jq -r .detail <<<"$output")" = "skipped: no dedicated Copilot token" ]
  [ ! -e "$BATS_TEST_TMPDIR/copilot.log" ]
}

@test "(d) copilot: runs without CLAUDE_CODE_OAUTH_TOKEN" {
  write_fake_copilot
  run env -u GITHUB_ACTIONS -u RUNNER_ENVIRONMENT COPILOT_GITHUB_TOKEN=t \
    CLAUDE_CODE_OAUTH_TOKEN=secret PATH="$FAKEBIN:$PATH" HOOKS_PROBE_TIMEOUT=60 bash "$CLI" copilot
  [ "$status" -eq 0 ]
  grep -qx 'OAUTH ' "$BATS_TEST_TMPDIR/copilot.log"
  grep -qx 'TOKEN set' "$BATS_TEST_TMPDIR/copilot.log"
}

@test "claude hops run without COPILOT_GITHUB_TOKEN, including the stub hop" {
  COPILOT_GITHUB_TOKEN=t CLAUDE_CODE_OAUTH_TOKEN=o FAKE_FIRE="Stop" probe settings-file
  [ "$status" -eq 0 ]
  grep -q '^COPILOTTOKEN $' "$CLAUDE_LOG"
  ! grep -q '^COPILOTTOKEN set' "$CLAUDE_LOG" || false
  grep -q '^OAUTH set' "$CLAUDE_LOG"
  : > "$CLAUDE_LOG"
  COPILOT_GITHUB_TOKEN=t FAKE_STUB=1 probe stop-failure
  [ "$status" -eq 0 ]
  grep -q '^COPILOTTOKEN ' "$CLAUDE_LOG"
  ! grep -q '^COPILOTTOKEN set' "$CLAUDE_LOG"
}

@test "all: one JSON report with the CLI version and four answers" {
  local out="$BATS_TEST_TMPDIR/report.json"
  FAKE_FIRE="Stop" probe all --out "$out"
  [ "$status" -eq 0 ]
  jq -e . "$out" >/dev/null
  [ "$(jq -r .schema "$out")" = "hooks-probe/v1" ]
  [ "$(jq -r .claude_version "$out")" = "2.1.346" ]
  [ "$(jq -r .version_meets_minimum "$out")" = "true" ]
  [ "$(jq -r '[.results[].question] | join(",")' "$out")" = "a,b,c,d" ]
  [[ "$(jq -r '.results[] | select(.question=="b") | .detail' "$out")" == refused:* ]]
  [ "$(jq -r '.results[] | select(.question=="d") | .answer' "$out")" = "skipped" ]
  [ ! -s "$SUDO_LOG" ]
}

@test "all: an old CLI is flagged as not evidence" {
  local out="$BATS_TEST_TMPDIR/report.json"
  FAKE_VERSION=2.1.300 probe all --out "$out"
  [ "$status" -eq 0 ]
  [ "$(jq -r .version_meets_minimum "$out")" = "false" ]
}

@test "all: needs --out" {
  probe all
  [ "$status" -eq 2 ]
}

# ---------------------------------------------------------------------------
# loopback stub
# ---------------------------------------------------------------------------

start_stub() {
  local status="$1" portf="$BATS_TEST_TMPDIR/port.$1"
  HITS="$BATS_TEST_TMPDIR/hits.$1"
  python3 "$STUB" --status "$status" --port-file "$portf" --hits "$HITS" &
  STUB_PID=$!
  for _ in $(seq 1 50); do [ -s "$portf" ] && break; sleep 0.1; done
  [ -s "$portf" ]
  PORT="$(cat "$portf")"
}

@test "stub: answers 429 with a rate_limit_error body and counts the hit" {
  start_stub 429
  run curl -s -o "$BATS_TEST_TMPDIR/body" -w '%{http_code}' -X POST "http://127.0.0.1:$PORT/v1/messages" -d '{}'
  [ "$output" = "429" ]
  [ "$(jq -r .error.type "$BATS_TEST_TMPDIR/body")" = "rate_limit_error" ]
  [ "$(grep -c . "$HITS")" -eq 1 ]
}

@test "stub: answers 529 with an overloaded_error body" {
  start_stub 529
  run curl -s -o "$BATS_TEST_TMPDIR/body" -w '%{http_code}' -X POST "http://127.0.0.1:$PORT/v1/messages" -d '{}'
  [ "$output" = "529" ]
  [ "$(jq -r .error.type "$BATS_TEST_TMPDIR/body")" = "overloaded_error" ]
}

@test "stub: rejects a status other than 429 or 529" {
  run python3 "$STUB" --status 200 --port-file "$BATS_TEST_TMPDIR/p" --hits "$BATS_TEST_TMPDIR/h"
  [ "$status" -ne 0 ]
}

@test "stub: binds to loopback only" {
  run grep -n "127.0.0.1" "$STUB"
  [ "$status" -eq 0 ]
  run ! grep -nE "0\.0\.0\.0|bind\(\(\"\"" "$STUB"
}
