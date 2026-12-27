#!/usr/bin/env bash
# effort-levels.sh — the reasoning-effort levels `claude --effort` accepts (#2118).
#
# One list, shared by engine.sh (CLAUDE_TRIAGE_EFFORT) and the model A/B scripts
# (AB_CANDIDATE_EFFORT / AB_INCUMBENT_EFFORT), so a level the A/B accepts is always
# one the engine passes on. Sourced; defines names only, no side effects.

EFFORT_LEVELS="low medium high xhigh max"

# effort_level_valid <level> — return 0 iff <level> is exactly one of EFFORT_LEVELS.
effort_level_valid() {
  local level
  for level in $EFFORT_LEVELS; do
    [[ "${1:-}" = "$level" ]] && return 0
  done
  return 1
}
