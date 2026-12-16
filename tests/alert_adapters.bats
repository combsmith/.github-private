#!/usr/bin/env bats
# Tests for the blocked-session alert adapters (#2815, epic #2812):
#   - scripts/lib/alert-adapters.sh: adapter selection (alert_select), the
#     settings key merge and the hook-entry merge (groundwork for #2816);
#   - scripts/hooks/alerts/claude.sh: the Claude Code adapter;
#   - scripts/hooks/alerts/agy.sh: the Antigravity adapter (#2831);
#   - `otel-laptop-setup.sh alerts`: the laptop entry point, and its refusal
#     under GITHUB_ACTIONS=true.
#
# No network, no real harness: `claude` and `agy` are stubs, and the selection tests use
# fixture adapters in a temp directory (ALERT_ADAPTER_DIR). Run:
#   scripts/test-local.sh tests/alert_adapters.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/otel-laptop-setup.sh"
  LIB="${REPO_ROOT}/scripts/lib/alert-adapters.sh"
  # A private HOME, so the maintainer's real ~/.claude/settings.json is never touched.
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "$HOME"
  # This suite runs in GitHub Actions; the alerts command refuses to run there,
  # so clear the variable and set it only in the refusal test.
  unset GITHUB_ACTIONS ALERT_HARNESSES ALERT_ADAPTER_DIR CLAUDE_CONFIG_DIR CLAUDE_BIN AGY_BIN
  SETTINGS="${HOME}/.claude/settings.json"

  # A stub `claude` that reports a version, so detection and the version line
  # never depend on what the runner has installed.
  STUB_DIR="${BATS_TEST_TMPDIR}/stubs"
  mkdir -p "$STUB_DIR"
  cat > "${STUB_DIR}/claude" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "--version" ]] && { echo "9.9.9 (Claude Code)"; exit 0; }
exit 0
EOF
  chmod +x "${STUB_DIR}/claude"
  export CLAUDE_BIN="${STUB_DIR}/claude"
}

# A stub `agy` with a Remote Control daemon whose state is a file. Every call is
# logged to $AGY_LOG. AGY_NO_RC=1 makes it a CLI without `remote-control`.
_agy_stub() {
  export AGY_LOG="${BATS_TEST_TMPDIR}/agy.log"
  export AGY_STATE="${BATS_TEST_TMPDIR}/agy-rc-running"
  cat > "${STUB_DIR}/agy" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "${AGY_LOG:?}"
case "${1:-}" in
  --version) echo "1.5.28"; exit 0 ;;
  --help)
    echo "Usage: agy [options] [command]"
    [[ "${AGY_NO_RC:-0}" == 1 ]] || echo "  remote-control   manage the Remote Control daemon"
    exit 0 ;;
  remote-control)
    [[ "${AGY_NO_RC:-0}" != 1 ]] || { echo "unknown command" >&2; exit 1; }
    case "${2:-}" in
      status) if [[ -e "$AGY_STATE" ]]; then echo "Remote Control daemon: running"; else echo "Remote Control daemon: not running"; exit 1; fi ;;
      start) touch "$AGY_STATE"; echo "started" ;;
      stop) rm -f "$AGY_STATE" ;;
    esac
    exit 0 ;;
esac
exit 0
EOF
  chmod +x "${STUB_DIR}/agy"
  export AGY_BIN="${STUB_DIR}/agy"
}

# Every file under $HOME with its checksum, to prove a run wrote nothing.
_home_tree() {
  (cd "$HOME" && find . -type f -exec cksum {} + | sort)
}

# Fixture adapters: alpha (onboarded, installed), beta (experimental,
# installed), gamma (onboarded, not installed). configure appends to $ADAPTER_LOG.
_fixtures() {
  export ALERT_ADAPTER_DIR="${BATS_TEST_TMPDIR}/adapters"
  export ADAPTER_LOG="${BATS_TEST_TMPDIR}/configured.log"
  mkdir -p "$ALERT_ADAPTER_DIR"
  local name status detected
  for spec in alpha:onboarded:0 beta:experimental:0 gamma:onboarded:1; do
    IFS=: read -r name status detected <<<"$spec"
    cat > "${ALERT_ADAPTER_DIR}/${name}.sh" <<EOF
# shellcheck shell=bash
ALERT_ADAPTER_STATUS=${status}
alert_detect() { return ${detected}; }
alert_configure() { echo "${name} dry=\${1:-0}" >> "\${ADAPTER_LOG:?}"; }
alert_verify_steps() { echo "verify ${name}"; }
EOF
  done
}

_configured() {
  [[ -f "$ADAPTER_LOG" ]] && cut -d' ' -f1 "$ADAPTER_LOG" | paste -sd, - || true
}

# ---------------------------------------------------------------------------
# alert_select — pure selection
# ---------------------------------------------------------------------------

_inventory() {
  printf 'alpha\tonboarded\t1\nbeta\texperimental\t1\ngamma\tonboarded\t0\n'
}

@test "select: default runs every detected onboarded adapter, gates experimental, skips missing" {
  source "$LIB"
  run alert_select "" "$(_inventory)"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^run' <<<"$output")" -eq 1 ]
  grep -q $'^run\talpha$' <<<"$output"
  grep -q $'^skip\tbeta\t.*experimental' <<<"$output"
  grep -q $'^skip\tgamma\t.*not installed' <<<"$output"
}

@test "select: a named list runs only the named adapters, in the order given" {
  source "$LIB"
  run alert_select "gamma, beta,alpha" "$(_inventory)"
  [ "$status" -eq 0 ]
  [ "$(grep '^run' <<<"$output" | cut -f2 | paste -sd, -)" = "beta,alpha" ]
  grep -q $'^skip\tgamma\t.*not installed' <<<"$output"
}

@test "select: an experimental adapter runs when it is named" {
  source "$LIB"
  run alert_select "beta" "$(_inventory)"
  [ "$output" = $'run\tbeta' ]
}

@test "select: an unknown harness is reported as having no adapter and skipped" {
  source "$LIB"
  run alert_select "alpha,codex" "$(_inventory)"
  grep -q $'^run\talpha$' <<<"$output"
  grep -q $'^skip\tcodex\t.*no adapter' <<<"$output"
  [ "$(grep -c '^run' <<<"$output")" -eq 1 ]
}

@test "select: a name that is not a plain adapter name never runs (no path in a name)" {
  source "$LIB"
  run alert_select "../alpha,alpha/x,Alpha" "$(_inventory)"
  [ "$(grep -c '^run' <<<"$output" || true)" -eq 0 ]
  [ "$(grep -c $'^skip\t.*no adapter' <<<"$output")" -eq 3 ]
}

@test "select: a name given twice runs once" {
  source "$LIB"
  run alert_select "alpha,alpha" "$(_inventory)"
  [ "$output" = $'run\talpha' ]
}

@test "select: an adapter with an invalid status is skipped, even when named" {
  source "$LIB"
  run alert_select "" $'delta\tbeta-ish\t1'
  grep -q $'^skip\tdelta\t.*invalid status' <<<"$output"
  run alert_select "delta" $'delta\tbeta-ish\t1'
  grep -q $'^skip\tdelta\t.*invalid status' <<<"$output"
  [ "$(grep -c '^run' <<<"$output" || true)" -eq 0 ]
}

# ---------------------------------------------------------------------------
# otel-laptop-setup.sh alerts — selection end to end, with fixture adapters
# ---------------------------------------------------------------------------

@test "alerts: refuses to run under GITHUB_ACTIONS=true and configures nothing" {
  _fixtures
  GITHUB_ACTIONS=true run bash "$SCRIPT" alerts
  [ "$status" -eq 2 ]
  [[ "$output" == *"GITHUB_ACTIONS"* ]]
  [ ! -e "$ADAPTER_LOG" ]
  [ ! -e "$SETTINGS" ]
}

@test "alerts: refuses under GITHUB_ACTIONS=true with the real adapters too" {
  GITHUB_ACTIONS=true run bash "$SCRIPT" alerts
  [ "$status" -eq 2 ]
  [[ "$output" == *"GITHUB_ACTIONS"* ]]
  [ ! -e "$SETTINGS" ]
}

@test "alerts: default configures detected onboarded adapters only" {
  _fixtures
  run bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [ "$(_configured)" = "alpha" ]
  [[ "$output" == *"verify alpha"* ]]
  [[ "$output" == *"beta"*"experimental"* ]]
  [[ "$output" == *"gamma"*"not installed"* ]]
}

@test "alerts: ALERT_HARNESSES picks the adapters, experimental included when named" {
  _fixtures
  ALERT_HARNESSES=beta run bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [ "$(_configured)" = "beta" ]
}

@test "alerts: an unknown or missing harness is reported and skipped, the rest still run" {
  _fixtures
  ALERT_HARNESSES=nope,gamma,alpha run bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [ "$(_configured)" = "alpha" ]
  [[ "$output" == *"nope"*"no adapter"* ]]
  [[ "$output" == *"gamma"*"not installed"* ]]
}

@test "alerts: --dry-run is passed to each adapter's configure" {
  _fixtures
  run bash "$SCRIPT" alerts --dry-run
  [ "$status" -eq 0 ]
  [ "$(cat "$ADAPTER_LOG")" = "alpha dry=1" ]
}

@test "alerts: an unknown option exits 2" {
  _fixtures
  run bash "$SCRIPT" alerts --frobnicate
  [ "$status" -eq 2 ]
  [ ! -e "$ADAPTER_LOG" ]
}

# ---------------------------------------------------------------------------
# The Claude Code adapter (scripts/hooks/alerts/claude.sh)
# ---------------------------------------------------------------------------

@test "claude: the adapter is onboarded after the recorded exit check (#2815 AC 3)" {
  [ -f "${REPO_ROOT}/scripts/hooks/alerts/claude.sh" ]
  run bash -c "source '${REPO_ROOT}/scripts/hooks/alerts/claude.sh'; echo \"\$ALERT_ADAPTER_STATUS\""
  [ "$output" = "onboarded" ]
}

@test "claude: a default run configures an onboarded, detected Claude" {
  run bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [ "$(jq -r '.remoteControlAtStartup' "$SETTINGS")" = "true" ]
}

@test "claude: named run adds the Remote Control and both push keys" {
  run env ALERT_HARNESSES=claude bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [ "$(jq -r '.remoteControlAtStartup' "$SETTINGS")" = "true" ]
  [ "$(jq -r '.inputNeededNotifEnabled' "$SETTINGS")" = "true" ]
  [ "$(jq -r '.agentPushNotifEnabled' "$SETTINGS")" = "true" ]
  [ "$(jq -r 'keys | join(",")' "$SETTINGS")" = "agentPushNotifEnabled,inputNeededNotifEnabled,remoteControlAtStartup" ]
}

@test "claude: existing keys are kept and a key set to false is turned on" {
  mkdir -p "$(dirname "$SETTINGS")"
  cat > "$SETTINGS" <<'EOF'
{
  "model": "opus",
  "permissions": {"allow": ["Bash(ls)"]},
  "env": {"FOO": "bar"},
  "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "true"}]}]},
  "inputNeededNotifEnabled": false
}
EOF
  run env ALERT_HARNESSES=claude bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [ "$(jq -r '.model' "$SETTINGS")" = "opus" ]
  [ "$(jq -c '.permissions' "$SETTINGS")" = '{"allow":["Bash(ls)"]}' ]
  [ "$(jq -c '.env' "$SETTINGS")" = '{"FOO":"bar"}' ]
  [ "$(jq -r '.hooks.Stop[0].hooks[0].command' "$SETTINGS")" = "true" ]
  [ "$(jq -r '.inputNeededNotifEnabled' "$SETTINGS")" = "true" ]
  # the first write backs the existing file up
  [ "$(find "$(dirname "$SETTINGS")" -name 'settings.json.bak.*' | wc -l)" -eq 1 ]
}

@test "claude: a re-run is idempotent: same bytes, no rewrite, no second backup" {
  mkdir -p "$(dirname "$SETTINGS")"
  echo '{"model": "opus"}' > "$SETTINGS"
  run env ALERT_HARNESSES=claude bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  before="$(cksum < "$SETTINGS")"
  backups="$(find "$(dirname "$SETTINGS")" -name 'settings.json.bak.*' | wc -l)"
  run env ALERT_HARNESSES=claude bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [[ "$output" == *"unchanged"* ]]
  [ "$(cksum < "$SETTINGS")" = "$before" ]
  [ "$(find "$(dirname "$SETTINGS")" -name 'settings.json.bak.*' | wc -l)" -eq "$backups" ]
}

@test "claude: a symlinked settings file is written through the link, which survives" {
  mkdir -p "$(dirname "$SETTINGS")" "${BATS_TEST_TMPDIR}/dotfiles"
  echo '{"model": "opus"}' > "${BATS_TEST_TMPDIR}/dotfiles/settings.json"
  ln -s "${BATS_TEST_TMPDIR}/dotfiles/settings.json" "$SETTINGS"
  run env ALERT_HARNESSES=claude bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [ -L "$SETTINGS" ]
  [ "$(jq -r '.remoteControlAtStartup' "${BATS_TEST_TMPDIR}/dotfiles/settings.json")" = "true" ]
  [ "$(jq -r '.model' "${BATS_TEST_TMPDIR}/dotfiles/settings.json")" = "opus" ]
}

@test "claude: --dry-run prints the target and merged document and writes nothing" {
  run env ALERT_HARNESSES=claude bash "$SCRIPT" alerts --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"# target: ${SETTINGS}"* ]]
  [[ "$output" == *'"remoteControlAtStartup": true'* ]]
  [ ! -e "$SETTINGS" ]
}

@test "claude: honours CLAUDE_CONFIG_DIR" {
  export CLAUDE_CONFIG_DIR="${BATS_TEST_TMPDIR}/alt-config"
  run env ALERT_HARNESSES=claude bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [ "$(jq -r '.remoteControlAtStartup' "${CLAUDE_CONFIG_DIR}/settings.json")" = "true" ]
  [ ! -e "$SETTINGS" ]
}

@test "claude: a settings file that is not a JSON object is left alone and the run fails" {
  mkdir -p "$(dirname "$SETTINGS")"
  echo 'not json' > "$SETTINGS"
  run env ALERT_HARNESSES=claude bash "$SCRIPT" alerts
  [ "$status" -eq 3 ]
  [ "$(cat "$SETTINGS")" = "not json" ]
}

@test "claude: not installed is reported and skipped; nothing is written" {
  export CLAUDE_BIN="${BATS_TEST_TMPDIR}/absent/claude"
  run env ALERT_HARNESSES=claude bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [[ "$output" == *"claude"*"not installed"* ]]
  [ ! -e "$SETTINGS" ]
}

@test "claude: prints the exit-check steps, with the CLI version and the server-host /config step" {
  run env ALERT_HARNESSES=claude bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [[ "$output" == *"9.9.9 (Claude Code)"* ]]
  [[ "$output" == *"permission prompt"* ]]
  [[ "$output" == *"idle prompt"* ]]
  [[ "$output" == *"60 s"* ]]
  # sessions under a `claude remote-control` server follow the account value
  [[ "$output" == *"Push when Claude decides"* ]]
  [[ "$output" == *"claude remote-control"* ]]
}

# ---------------------------------------------------------------------------
# The Antigravity adapter (scripts/hooks/alerts/agy.sh, #2831)
# ---------------------------------------------------------------------------

@test "agy: the adapter is experimental until the exit checks are recorded (#2831 AC 3)" {
  [ -f "${REPO_ROOT}/scripts/hooks/alerts/agy.sh" ]
  run bash -c "source '${REPO_ROOT}/scripts/hooks/alerts/agy.sh'; echo \"\$ALERT_ADAPTER_STATUS\""
  [ "$output" = "experimental" ]
}

@test "agy: detect succeeds when agy is installed and fails when it is not" {
  _agy_stub
  run bash -c "source '${REPO_ROOT}/scripts/hooks/alerts/agy.sh'; alert_detect"
  [ "$status" -eq 0 ]
  AGY_BIN="${BATS_TEST_TMPDIR}/absent/agy" run bash -c "source '${REPO_ROOT}/scripts/hooks/alerts/agy.sh'; alert_detect"
  [ "$status" -ne 0 ]
}

@test "agy: not installed is reported and skipped; nothing is started" {
  _agy_stub
  export AGY_BIN="${BATS_TEST_TMPDIR}/absent/agy"
  run env ALERT_HARNESSES=agy bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [[ "$output" == *"agy"*"not installed"* ]]
  [ ! -e "$AGY_LOG" ]
}

@test "agy: a default run does not configure an experimental Antigravity" {
  _agy_stub
  run bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [[ "$output" == *"agy"*"experimental"* ]]
  [ ! -e "$AGY_STATE" ]
  ! grep -q "remote-control start" "$AGY_LOG" || false
}

@test "agy: a named run starts the Remote Control daemon when it is not running" {
  _agy_stub
  run env ALERT_HARNESSES=agy bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [ -e "$AGY_STATE" ]
  [ "$(grep -c '^remote-control start$' "$AGY_LOG")" -eq 1 ]
}

@test "agy: a re-run is idempotent: a running daemon is not started again" {
  _agy_stub
  run env ALERT_HARNESSES=agy bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  run env ALERT_HARNESSES=agy bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [[ "$output" == *"already running"* ]]
  [ "$(grep -c '^remote-control start$' "$AGY_LOG")" -eq 1 ]
}

@test "agy: existing settings are preserved: no file under HOME is written or added" {
  _agy_stub
  mkdir -p "${HOME}/.gemini/antigravity"
  echo '{"model": "keep", "hooks": {"Stop": []}}' > "${HOME}/.gemini/antigravity/settings.json"
  echo '{"PreToolUse": []}' > "${HOME}/.gemini/antigravity/hooks.json"
  before="$(_home_tree)"
  run env ALERT_HARNESSES=agy bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [ -e "$AGY_STATE" ]
  [ "$(_home_tree)" = "$before" ]
  run env ALERT_HARNESSES=agy bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [ "$(_home_tree)" = "$before" ]
}

@test "agy: configure adds no hook and no third-party notifier" {
  _agy_stub
  run env ALERT_HARNESSES=agy bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  grep -q '^remote-control start$' "$AGY_LOG"
  # the only commands run are the help probe and the native daemon
  [ -z "$(grep -v -e '^--help$' -e '^--version$' -e '^remote-control status$' -e '^remote-control start$' "$AGY_LOG" || true)" ]
  ! grep -rq "PreToolUse" "$HOME" || false
}

@test "agy: --dry-run prints the command and starts nothing" {
  _agy_stub
  run env ALERT_HARNESSES=agy bash "$SCRIPT" alerts --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"remote-control start"* ]]
  [ ! -e "$AGY_STATE" ]
  ! grep -q "^remote-control start$" "$AGY_LOG" || false
}

@test "agy: a CLI without the remote-control command fails configure and starts nothing" {
  _agy_stub
  run env AGY_NO_RC=1 ALERT_HARNESSES=agy bash "$SCRIPT" alerts
  [ "$status" -eq 3 ]
  [[ "$output" == *"remote-control"* ]]
  [[ "$output" == *"configure FAILED"* ]]
  [ ! -e "$AGY_STATE" ]
}

@test "agy: a daemon that does not report running after start fails configure" {
  _agy_stub
  # a start that exits 0 but leaves no daemon behind
  sed -i.orig 's/start) touch "\$AGY_STATE"; echo "started" ;;/start) echo "started" ;;/' "${STUB_DIR}/agy"
  run env ALERT_HARNESSES=agy bash "$SCRIPT" alerts
  [ "$status" -eq 3 ]
  [[ "$output" == *"not running after start"* ]]
}

@test "agy: prints the exit-check steps with the CLI version, both cases and the 60 s bar" {
  _agy_stub
  run env ALERT_HARNESSES=agy bash "$SCRIPT" alerts
  [ "$status" -eq 0 ]
  [[ "$output" == *"1.5.28"* ]]
  [[ "$output" == *"permission prompt"* ]]
  [[ "$output" == *"finished turn"* ]]
  [[ "$output" == *"60 s"* ]]
  # a gap is recorded, never worked around with a PreToolUse hook
  [[ "$output" == *"PreToolUse"* ]]
}

# ---------------------------------------------------------------------------
# alert_merge_hooks / alert_install_hooks — groundwork for #2816
# ---------------------------------------------------------------------------

_hooks() {
  cat <<'EOF'
{"Notification": [{"matcher": "permission_prompt", "hooks": [{"type": "command", "command": "/opt/alert.sh"}]}]}
EOF
}

@test "hooks: entries are added to a file that has none" {
  source "$LIB"
  run alert_merge_hooks "${BATS_TEST_TMPDIR}/missing.json" "$(_hooks)"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.hooks.Notification[0].hooks[0].command' <<<"$output")" = "/opt/alert.sh" ]
}

@test "hooks: merging twice does not duplicate an entry" {
  source "$LIB"
  local f="${BATS_TEST_TMPDIR}/s.json"
  alert_merge_hooks "${BATS_TEST_TMPDIR}/missing.json" "$(_hooks)" > "$f"
  run alert_merge_hooks "$f" "$(_hooks)"
  [ "$status" -eq 0 ]
  [ "$(jq '.hooks.Notification | length' <<<"$output")" -eq 1 ]
  [ "$(jq '.hooks.Notification[0].hooks | length' <<<"$output")" -eq 1 ]
}

@test "hooks: existing hooks, other events and other keys are kept" {
  source "$LIB"
  local f="${BATS_TEST_TMPDIR}/s.json"
  cat > "$f" <<'EOF'
{"model": "opus",
 "hooks": {
   "Stop": [{"hooks": [{"type": "command", "command": "stop.sh"}]}],
   "Notification": [
     {"matcher": "permission_prompt", "hooks": [{"type": "command", "command": "mine.sh"}]},
     {"matcher": "idle_prompt", "hooks": [{"type": "command", "command": "idle.sh"}]}
   ]}}
EOF
  run alert_merge_hooks "$f" "$(_hooks)"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.model' <<<"$output")" = "opus" ]
  [ "$(jq -r '.hooks.Stop[0].hooks[0].command' <<<"$output")" = "stop.sh" ]
  # the new hook joins the existing group with the same matcher
  [ "$(jq '.hooks.Notification | length' <<<"$output")" -eq 2 ]
  [ "$(jq -r '.hooks.Notification[0].hooks | map(.command) | join(",")' <<<"$output")" = "mine.sh,/opt/alert.sh" ]
  [ "$(jq -r '.hooks.Notification[1].hooks[0].command' <<<"$output")" = "idle.sh" ]
}

@test "hooks: alert_install_hooks writes once, then reports unchanged" {
  source "$LIB"
  local f="${BATS_TEST_TMPDIR}/cfg/settings.json"
  run alert_install_hooks "$f" "$(_hooks)"
  [ "$status" -eq 0 ]
  [ "$(jq '.hooks.Notification[0].hooks | length' "$f")" -eq 1 ]
  before="$(cksum < "$f")"
  run alert_install_hooks "$f" "$(_hooks)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"unchanged"* ]]
  [ "$(cksum < "$f")" = "$before" ]
}

@test "hooks: a hooks argument that is not an object of arrays is refused" {
  source "$LIB"
  run alert_merge_hooks "${BATS_TEST_TMPDIR}/missing.json" '{"Notification": "x"}'
  [ "$status" -ne 0 ]
}

@test "hooks: a hook already in a later group with the same matcher is not added again" {
  source "$LIB"
  local f="${BATS_TEST_TMPDIR}/s.json"
  cat > "$f" <<'JSON'
{"hooks":{"Notification":[
 {"matcher":"permission_prompt","hooks":[{"type":"command","command":"h1"}]},
 {"matcher":"permission_prompt","hooks":[{"type":"command","command":"h2"}]}]}}
JSON
  run alert_merge_hooks "$f" '{"Notification":[{"matcher":"permission_prompt","hooks":[{"type":"command","command":"h2"}]}]}'
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.hooks.Notification[].hooks[].command]' <<<"$output")" = '["h1","h2"]' ]
}

@test "settings: a file holding two top-level JSON objects is refused" {
  source "$LIB"
  local f="${BATS_TEST_TMPDIR}/two.json"
  printf '{"a":1}\n{"b":2}\n' > "$f"
  run alert_merge_keys "$f" '{"x":true}'
  [ "$status" -eq 3 ]
}

@test "settings: a read-only settings file in a writable directory is updated and stays read-only" {
  source "$LIB"
  local f="${BATS_TEST_TMPDIR}/ro.json"
  echo '{"a":1}' > "$f"
  chmod 444 "$f"
  run alert_install_keys "$f" '{"x":true}'
  [ "$status" -eq 0 ]
  [ "$(jq -r '.x' "$f")" = "true" ]
  [ ! -w "$f" ]
}

@test "select: a named harness is found without spawning awk" {
  source "$LIB"
  run alert_select "beta" "$(printf 'alpha\tonboarded\t1\nbeta\texperimental\t1\n')"
  [ "$output" = "$(printf 'run\tbeta')" ]
}

@test "settings: a save made after the file was read is not replaced" {
  mkdir -p "$(dirname "$SETTINGS")"
  echo '{"model": "old"}' > "$SETTINGS"
  run bash -c 'source "$1"; snap="$(_alert_snapshot "$2")"; echo "{\"model\": \"new\"}" > "$2"; alert_write_settings "$2" "{\"model\": \"old\", \"a\": 1}" 0 "$snap"' _ "$LIB" "$SETTINGS"
  [ "$status" -eq 3 ]
  [ "$(jq -r '.model' "$SETTINGS")" = "new" ]
  [ "$(jq 'has("a")' "$SETTINGS")" = "false" ]
}
