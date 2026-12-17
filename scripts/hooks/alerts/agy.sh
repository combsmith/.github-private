#!/usr/bin/env bash
# shellcheck shell=bash
set -euo pipefail
# scripts/hooks/alerts/agy.sh — blocked-session alert adapter for Antigravity
# (`agy`, #2831, epic #2812). Contract: scripts/lib/alert-adapters.sh. Doc:
# docs/otel-laptop-setup.md, "Antigravity adapter".
#
# Native channel: Antigravity's Remote Control. The CLI has `--remote-control`
# and a `remote-control` daemon subcommand (`start`, `status`, `stop`), seen on
# agy 1.5.15. Third-party guides say it pushes to the phone when an agent waits
# for a tool confirmation or finishes a plan; Google's own documentation for
# that push has not been found, so the exit check is what proves it.
#
# Hooks cannot carry the alert: hooks.json (1.5.28) has no permission or
# notification event and no http handler (google-antigravity/antigravity-cli#2464).
# The adapter therefore installs NO hook. Holding an approval in a PreToolUse
# hook, as third-party notifiers do, hides Antigravity's own prompt; if Remote
# Control does not cover permission prompts, that is a gap to record, not to
# work around.
#
# configure turns the channel on through the daemon, which serves every session
# rather than one `--remote-control` launch. No settings key that turns Remote
# Control on for every session has been found documented, so no settings file
# is written. Whether the daemon survives a logout or reboot is part of the exit
# check.
#
# Environment: AGY_BIN (default `agy`).

# shellcheck disable=SC2034  # read by the framework after sourcing
ALERT_ADAPTER_STATUS=experimental

_agy() {
  "${AGY_BIN:-agy}" "$@"
}

# Exit 0 when the Remote Control daemon reports itself running. A status that
# fails, or prints "not running", "stopped" or "inactive", counts as not running.
_agy_rc_running() {
  local out
  out="$(_agy remote-control status 2>&1)" || return 1
  ! grep -qiE 'not running|stopped|inactive' <<<"$out"
}

# The framework skips the adapter when the harness is not installed.
alert_detect() {
  command -v "${AGY_BIN:-agy}" >/dev/null 2>&1
}

# Turns the native channel on: starts the Remote Control daemon unless it is
# already running. Writes no file and adds no hook or third-party notifier.
alert_configure() {
  local dry="${1:-0}" help
  # Captured first: `| grep -q` under pipefail can fail on SIGPIPE. Some CLIs
  # print help on stderr, so both streams are read.
  help="$(_agy --help 2>&1)" || true
  if ! grep -q 'remote-control' <<<"$help"; then
    echo "alerts: agy: this CLI has no 'remote-control' command (seen from 1.5.15); update agy, then rerun" >&2
    return 3
  fi
  if _agy_rc_running; then
    echo "alerts: agy: Remote Control daemon already running (unchanged)" >&2
    return 0
  fi
  if [[ "$dry" == 1 ]]; then
    echo "# would run: ${AGY_BIN:-agy} remote-control start"
    return 0
  fi
  if ! _agy remote-control start >&2; then
    echo "alerts: agy: 'remote-control start' failed" >&2
    return 3
  fi
  if ! _agy_rc_running; then
    echo "alerts: agy: Remote Control daemon not running after start; check '${AGY_BIN:-agy} remote-control status'" >&2
    return 3
  fi
  echo "alerts: agy: started the Remote Control daemon" >&2
}

# Prints the maintainer's exit check, since delivery cannot be tested in code.
alert_verify_steps() {
  local version
  version="$(_agy --version 2>/dev/null | head -n 1)" || true
  cat <<EOF
Antigravity exit check (CLI version: ${version:-unknown}). Record each result in
docs/otel-laptop-setup.md with this version; record a gap, do not work around it.
Never hold an approval in a PreToolUse hook to fake the alert: it hides
Antigravity's own prompt.
  0. Phone: the Antigravity Remote Control client is set up, signed in to the
     SAME account as this CLI, and allowed to send notifications.
  1. \`agy remote-control status\` shows the daemon running. Start a new \`agy\`
     session and confirm it appears on the phone.
  2. Forced permission prompt: ask the agent to run a command it must ask about
     (for example \`touch /etc/alert-check\`). Leave the terminal alone. Time
     until the push reaches the phone: PASS if under 60 s. Only this case can
     move the adapter to onboarded.
  3. Idle or finished turn: let the agent finish its turn (or a plan) and wait,
     untouched. Time until a push reaches the phone: PASS if under 60 s;
     "no push" is a gap to record.
  4. Persistence: log out and back in (or reboot), then rerun step 1. If the
     daemon is not running, record it: rerun \`alerts\` after each login until a
     persistent setting is documented.
EOF
}
