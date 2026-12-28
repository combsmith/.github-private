#!/usr/bin/env bats
# Tests for the CI agents' prompt-cache TTL (#3036, epic #2703).
# Policy: docs/prompt-cache-ttl.md. On a subscription Claude Code writes the main
# conversation's cache at the 1-hour rate (2x base input) unless told otherwise;
# dev-lead and qa-lead ask for the 5-minute rate (1.25x).
#
# Run: scripts/test-local.sh tests/prompt_cache_ttl.bats

bats_require_minimum_version 1.5.0

ADVISE="Produce the advisory (agent — read only, no post)"

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  WF_DIR="${REPO_ROOT}/.github/workflows"
  DEV_LEAD="${WF_DIR}/dev-lead-reusable.yml"
  PERSONA="${WF_DIR}/persona-runner-reusable.yml"
  DOC="${REPO_ROOT}/docs/prompt-cache-ttl.md"
  command -v yq >/dev/null 2>&1 || skip "yq required"
}

@test "dev-lead: the dispatch job env sets the 5-minute TTL" {
  [ "$(yq -r '.jobs.dispatch.env.CLAUDE_CODE_PROMPT_CACHE_TTL' "$DEV_LEAD")" = "5m" ]
}

@test "dev-lead: every step that holds the Claude credential for a pass is in the dispatch job" {
  # The job-level env covers a pass only if no other job starts one. `resume`
  # names the token in its presence preflight and calls no model.
  run yq -r '.jobs | to_entries | .[] | select(.key != "dispatch") | .key as $j | .value.steps[]
    | select(.env.CLAUDE_CODE_OAUTH_TOKEN) | $j + ": " + .name' "$DEV_LEAD"
  [ "$status" -eq 0 ]
  [ "$output" = "resume: Engine token preflight (#1525)" ]
}

@test "qa-lead: the advisory step sets 5m for qa-lead and leaves other personas on the default" {
  # An empty value is ignored by Claude Code, so other personas are unchanged.
  [ "$(NAME="$ADVISE" yq -r '.jobs.run.steps[] | select(.name == strenv(NAME)) | .env.CLAUDE_CODE_PROMPT_CACHE_TTL' "$PERSONA")" \
    = "\${{ inputs.persona == 'qa-lead' && '5m' || '' }}" ]
}

@test "nothing in the two workflows or the engine overrides the TTL" {
  run grep -nE 'ENABLE_PROMPT_CACHING_1H|FORCE_PROMPT_CACHING_5M|promptCacheTtl|unset[^#]*PROMPT_CACHE_TTL|-u CLAUDE_CODE_PROMPT_CACHE_TTL' \
    "$DEV_LEAD" "$PERSONA" "${REPO_ROOT}/scripts/engine.sh"
  [ "$status" -eq 1 ]
  # Set exactly once per workflow, so no step shadows the job-level value.
  [ "$(grep -cE '^[[:space:]]+CLAUDE_CODE_PROMPT_CACHE_TTL:' "$DEV_LEAD")" -eq 1 ]
  [ "$(grep -cE '^[[:space:]]+CLAUDE_CODE_PROMPT_CACHE_TTL:' "$PERSONA")" -eq 1 ]
}

@test "dev-lead (behavioral): engine.sh hands the TTL to the model CLI" {
  run env -u PR_REVIEW_MODEL_USER CLAUDE_CODE_PROMPT_CACHE_TTL=5m bash -c '
    source "$1/scripts/engine.sh" >/dev/null 2>&1
    _ENGINE_CLAUDE_CREDENTIAL=oauth
    _engine_child printenv CLAUDE_CODE_PROMPT_CACHE_TTL' _ "$REPO_ROOT"
  [ "$status" -eq 0 ]
  [ "$output" = "5m" ]
}

@test "pr-review and the laptop settings do not set a TTL (policy: undecided / 1h default)" {
  run grep -n 'PROMPT_CACHE_TTL' "${WF_DIR}/pr-review.yml" "${REPO_ROOT}/scripts/otel-laptop-setup.sh"
  [ "$status" -eq 1 ]
}

@test "the weekly report's configured TTLs are the workflows' (#3040)" {
  local cfg="${REPO_ROOT}/otel/anomaly-thresholds.json"
  [ "$(jq -r '.detections.ttl.configured["dev-lead"]' "$cfg")" = "$(yq -r '.jobs.dispatch.env.CLAUDE_CODE_PROMPT_CACHE_TTL' "$DEV_LEAD")" ]
  grep -qF "inputs.persona == 'qa-lead' && '$(jq -r '.detections.ttl.configured["qa-lead"]' "$cfg")'" "$PERSONA"
  # every other persona is left on Claude Code's subscription default
  [ "$(jq -r '.detections.ttl.configured | keys | join(" ")' "$cfg")" = "dev-lead qa-lead" ]
  [ "$(jq -r '.detections.ttl.default' "$cfg")" = 1h ]
}

@test "the policy doc has a row per agent and is linked from the engine configuration doc" {
  local row
  for row in 'dev-lead (CI) | `5m`' 'qa-lead (CI) | `5m`' 'pr-review (CI) | Undecided' 'Laptop and desk sessions | `1h`'; do
    grep -qF "| $row" "$DOC" || { echo "missing policy row: $row"; return 1; }
  done
  grep -qF '(prompt-cache-ttl.md)' "${REPO_ROOT}/docs/engine-configuration.md"
}
