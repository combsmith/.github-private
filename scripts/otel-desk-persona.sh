#!/usr/bin/env bash
# otel-desk-persona.sh — Claude Code `otelHeadersHelper` for maintainer laptops
# (#2714, epic #2703). Prints {"x-otel-persona": "<label>"} so the local
# collector can label every desk session's telemetry with a persona, the way CI
# runs carry dev-lead, qa-lead and so on. The collector copies the header into
# the `persona` resource attribute only when the session did not set one
# (otel/collector.yaml, resource/desk_persona).
#
# Claude Code runs this at startup and periodically, in the session's working
# directory. The label, first match wins:
#   1. $CLAUDE_OTEL_PERSONA, when the session was started with it set;
#   2. the first line of the nearest `.claude/otel-persona` file, walking up
#      from the working directory (name a folder's sessions, for example
#      "factory-orchestrator", once);
#   3. "desk:<repository>", the main repository's directory name (a worktree
#      reports its parent repository);
#   4. "desk".
# A label keeps only [A-Za-z0-9._:-] and at most 64 characters: never a path.
# The helper never fails: any error falls back to "desk", so telemetry always
# exports.
set -uo pipefail

clean() {
  local v="${1//[^A-Za-z0-9._:-]/}"
  printf '%s' "${v:0:64}"
}

label=""
if [[ -n "${CLAUDE_OTEL_PERSONA:-}" ]]; then
  label="$(clean "$CLAUDE_OTEL_PERSONA")"
fi

if [[ -z "$label" ]]; then
  dir="$(pwd -P 2>/dev/null || true)"
  while [[ -n "$dir" && "$dir" != "/" ]]; do
    if [[ -f "$dir/.claude/otel-persona" && -r "$dir/.claude/otel-persona" ]]; then
      IFS= read -r first < "$dir/.claude/otel-persona" || true
      label="$(clean "${first:-}")"
      break
    fi
    dir="$(dirname "$dir")"
  done
fi

if [[ -z "$label" ]]; then
  # --git-common-dir may print a path relative to the working directory, and
  # --path-format=absolute needs git 2.31, so resolve it with cd instead.
  common="$(git rev-parse --git-common-dir 2>/dev/null || true)"
  [[ -z "$common" ]] || common="$(cd "$common" 2>/dev/null && pwd -P || true)"
  if [[ -n "$common" ]]; then
    # .../<repo>/.git for a checkout or a worktree; a bare repository is <repo>.git.
    if [[ "$(basename "$common")" == ".git" ]]; then
      repo="$(basename "$(dirname "$common")")"
    else
      repo="$(basename "$common" .git)"
    fi
    repo="$(clean "$repo")"
    [[ -z "$repo" ]] || label="desk:${repo}"
  fi
fi

[[ -n "$label" ]] || label="desk"
printf '{"x-otel-persona":"%s"}\n' "$label"
