#!/usr/bin/env bash
# shellcheck shell=bash
set -euo pipefail
# scripts/hooks/alerts/claude.sh — blocked-session alert adapter for Claude Code
# (#2815, epic #2812). Contract: scripts/lib/alert-adapters.sh. Doc:
# docs/otel-laptop-setup.md, "Blocked-session phone alerts".
#
# Native channel: Remote Control pushes to the Claude phone app
# (https://code.claude.com/docs/en/remote-control#mobile-push-notifications).
# No hook can trigger that push, so the adapter only turns the channel on. Three
# keys, all documented in the settings reference
# (https://code.claude.com/docs/en/settings-reference), go in the user settings
# file (~/.claude/settings.json, or $CLAUDE_CONFIG_DIR/settings.json):
#
#   remoteControlAtStartup   connect Remote Control when a session starts. A
#                            project or local `true` is ignored, so it must be
#                            the user file.
#   inputNeededNotifEnabled  /config "Push when actions required": permission
#                            prompts and questions
#   agentPushNotifEnabled    /config "Push when Claude decides"
#
# Sessions served by a `claude remote-control` server (the maintainer's launchd
# Remote Control hosts) follow the value saved to the account for "Push when
# Claude decides", not the key, so verify_steps prints a one-time /config step.
# The adapter never touches a launchd plist or a server's flags.
#
# Environment: CLAUDE_BIN (default `claude`), CLAUDE_CONFIG_DIR (default ~/.claude).

# shellcheck disable=SC2034  # read by the framework after sourcing
ALERT_ADAPTER_STATUS=experimental

# One place for the user-file path, so configure and tests agree on it.
_claude_settings_file() {
  printf '%s/settings.json\n' "${CLAUDE_CONFIG_DIR:-${HOME}/.claude}"
}

# The framework skips the adapter when the harness is not installed.
alert_detect() {
  command -v "${CLAUDE_BIN:-claude}" >/dev/null 2>&1
}

# Turns the native channel on; the only alert action a hook cannot do for Claude.
alert_configure() {
  alert_install_keys "$(_claude_settings_file)" \
    '{"remoteControlAtStartup": true, "inputNeededNotifEnabled": true, "agentPushNotifEnabled": true}' \
    "${1:-0}"
}

# Prints the maintainer's exit check, since delivery cannot be tested in code.
alert_verify_steps() {
  local version
  version="$("${CLAUDE_BIN:-claude}" --version 2>/dev/null | head -n 1)" || true
  cat <<EOF
Close Claude Code and any other editor of the settings file before running
alerts: the write cannot detect a save made in its last instant.
Claude Code exit check (CLI version: ${version:-unknown}). Record each result in
docs/otel-laptop-setup.md with this version; record a gap, do not work around it.
  0. Phone: the Claude app is installed, signed in to the SAME account and
     organization as this CLI, and allowed to send notifications. The session
     must use api.anthropic.com (no Bedrock, Vertex or Foundry).
  1. Start a new terminal session: \`claude\`. /remote-control (or /status) shows
     Remote Control connected. /config shows "Push when actions required" and
     "Push when Claude decides" on, and no "No mobile registered" warning (if it
     shows, open the phone app once and reconnect).
     Once, in a terminal session, run /config and set "Push when actions required"
     on. If it already shows on, toggle it off and on to save it to your account.
  2. Forced permission prompt: ask Claude to run a command it must ask about
     (for example \`touch /etc/alert-check\` with no allow rule). Leave the
     terminal alone: pushes are skipped while you type in it. Time until the
     push reaches the phone: PASS if under 60 s.
  3. Forced idle prompt: let a session finish its turn and wait, untouched.
     Time until a push reaches the phone: PASS if under 60 s. The docs do not
     say idle prompts are pushed, so "no push" is a gap to record.
  4. Launchd Remote Control hosts (\`claude remote-control\` server mode): their
     sessions follow the value saved to your account for "Push when Claude
     decides", not the settings key. Once, in a terminal session, run /config
     and set it on (if it already shows on, toggle it off and on to save it).
EOF
}
