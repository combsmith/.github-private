#!/usr/bin/env bats
# Unit tests for engine.sh — the opt-in Claude hooks settings file (#2817, ADR-0021).
#
# ENGINE_CLAUDE_HOOKS_FILE names a hooks settings file. When it is set,
# _claude_chain_invoke passes it to every Claude hop as `--settings <file>`, and
# it keeps `--setting-sources user`, so the PR checkout's own .claude/settings*.json
# still never loads. The file must resolve inside engine.sh's own checkout (in CI,
# .dev-lead/, at the channel tag). Any other path is refused with a warning and
# the hop runs without hooks. When the variable is unset, the claude command line
# is byte-identical to the one without this feature.
#
# The engine runs from a copy of scripts/ and config/ in a temp "checkout", so a
# hooks file can sit inside it without writing into this repository's tree. The
# working directory is a separate "PR checkout".
#
# Run: scripts/test-local.sh tests/dev-lead/unit/test_engine_hooks_settings.bats

bats_require_minimum_version 1.5.0

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
STUB_ENGINES_DIR="$SCRIPT_DIR/tests/dev-lead/fixtures/engines"

setup_file() {
  CHECKOUT="$BATS_FILE_TMPDIR/checkout"
  mkdir -p "$CHECKOUT"
  cp -R "$SCRIPT_DIR/scripts" "$SCRIPT_DIR/config" "$CHECKOUT/"
  export CHECKOUT
}

setup() {
  export GITHUB_ENV="$BATS_TEST_TMPDIR/github_env"
  export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github_output"
  : > "$GITHUB_ENV"
  : > "$GITHUB_OUTPUT"
  export DEV_LEAD_SIDECAR_DIR="$BATS_TEST_TMPDIR"
  export DEV_LEAD_DRY_RUN=false
  unset ENGINE_CLAUDE_HOOKS_FILE ENGINE_CLAUDE_HOOKS_SHA256 TOKEN_LOG_FILE ENGINE_USAGE_JSON
  unset AI_ENGINES DEV_LEAD_ENGINES AI_MODELS_CLAUDE AI_MODELS_GEMINI AI_MODELS_COPILOT

  # The stub claude writes its argv, one argument per line, then behaves as the
  # shared fixture stub.
  STUB_BIN_DIR="$BATS_TEST_TMPDIR/bin"
  ARGV_LOG="$BATS_TEST_TMPDIR/argv"
  mkdir -p "$STUB_BIN_DIR"
  cp "$STUB_ENGINES_DIR/stub-claude" "$STUB_BIN_DIR/claude.fixture"
  # shellcheck disable=SC2016  # expanded by the stub, not here
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" >> "$ARGV_LOG"\necho "--" >> "$ARGV_LOG"\nexec "$0.fixture" "$@"\n' \
    > "$STUB_BIN_DIR/claude"
  chmod +x "$STUB_BIN_DIR"/*
  export PATH="$STUB_BIN_DIR:$PATH" ARGV_LOG
  export STUB_ENGINE_EXIT=0

  TEST_PROMPT="$BATS_TEST_TMPDIR/prompt"
  echo "test prompt content" > "$TEST_PROMPT"

  HOOKS_FILE="$CHECKOUT/config/claude-hooks.json"
  echo '{"hooks":{}}' > "$HOOKS_FILE"

  # The PR checkout the engine works in.
  PR_DIR="$BATS_TEST_TMPDIR/pr"
  mkdir -p "$PR_DIR"
  cd "$PR_DIR"
}

teardown() {
  rm -f "$CHECKOUT/config/claude-hooks.json" "$CHECKOUT/config/escape.json"
}

_source_engine() {
  export REVIEW_ENGINE=claude
  # shellcheck source=/dev/null
  source "$CHECKOUT/scripts/engine.sh"
}

_invoke() {
  _claude_chain_invoke "claude-sonnet-4-6" "$TEST_PROMPT" 30 --allowed-tools Read
}

# The baseline command line, written out by hand: what every hop ran before #2817.
_baseline_argv() {
  printf '%s\n' --print --setting-sources user --add-dir "$PR_DIR" --model claude-sonnet-4-6 \
    --allowed-tools Read --
}

@test "hooks: unset → the claude argv is byte-identical to the baseline" {
  _source_engine
  run _invoke
  [ "$status" -eq 0 ]
  diff <(_baseline_argv) "$ARGV_LOG"
}

@test "hooks: set to an empty string → the argv is unchanged and nothing is warned" {
  export ENGINE_CLAUDE_HOOKS_FILE=""
  _source_engine
  run --separate-stderr _invoke
  [ "$status" -eq 0 ]
  diff <(_baseline_argv) "$ARGV_LOG"
  [[ "$stderr" != *hooks* ]] || false
}

@test "hooks: a file in the engine's checkout → --settings added, --setting-sources user kept" {
  export ENGINE_CLAUDE_HOOKS_FILE="$HOOKS_FILE"
  _source_engine
  run _invoke
  [ "$status" -eq 0 ]
  local resolved
  resolved="$(realpath -e -- "$HOOKS_FILE")"
  diff <(printf '%s\n' --print --setting-sources user --settings "$resolved" --add-dir "$PR_DIR" \
    --model claude-sonnet-4-6 --allowed-tools Read --) "$ARGV_LOG"
}

@test "hooks: every hop of a chain gets --settings" {
  export ENGINE_CLAUDE_HOOKS_FILE="$HOOKS_FILE"
  export STUB_ENGINE_EXIT_BY_MODEL="claude-sonnet-4-6=1|claude-opus-4-7=0"
  export STUB_ENGINE_RESPONSE_BY_MODEL="claude-sonnet-4-6=You've hit your limit · resets 5pm (UTC)|claude-opus-4-7=ok"
  _source_engine
  run _claude_chain_invoke "claude-sonnet-4-6,claude-opus-4-7" "$TEST_PROMPT" 30
  [ "$status" -eq 0 ]
  [ "$(grep -cx -- --settings "$ARGV_LOG")" -eq 2 ]
  [ "$(grep -cx -- user "$ARGV_LOG")" -eq 2 ]
}

@test "hooks: the mktemp-failure passthrough gets the same --settings" {
  export ENGINE_CLAUDE_HOOKS_FILE="$HOOKS_FILE"
  _source_engine
  mktemp() { return 1; }
  run _invoke
  [ "$status" -eq 0 ]
  local resolved
  resolved="$(realpath -e -- "$HOOKS_FILE")"
  diff <(printf '%s\n' --print --setting-sources user --settings "$resolved" --add-dir "$PR_DIR" \
    --model claude-sonnet-4-6 --allowed-tools Read --) "$ARGV_LOG"
}

@test "hooks: the mktemp-failure passthrough is unchanged when unset" {
  _source_engine
  mktemp() { return 1; }
  run _invoke
  [ "$status" -eq 0 ]
  diff <(_baseline_argv) "$ARGV_LOG"
}

@test "hooks: a file in the PR working directory is refused with a warning" {
  echo '{"hooks":{}}' > "$PR_DIR/settings.json"
  export ENGINE_CLAUDE_HOOKS_FILE="$PR_DIR/settings.json"
  _source_engine
  run --separate-stderr _invoke
  [ "$status" -eq 0 ]
  diff <(_baseline_argv) "$ARGV_LOG"
  [[ "$stderr" == *"::warning::"*"ENGINE_CLAUDE_HOOKS_FILE"* ]]
}

@test "hooks: a relative path that resolves into the PR checkout is refused" {
  mkdir -p "$PR_DIR/.claude"
  echo '{"hooks":{}}' > "$PR_DIR/.claude/settings.json"
  export ENGINE_CLAUDE_HOOKS_FILE=".claude/settings.json"
  _source_engine
  run --separate-stderr _invoke
  [ "$status" -eq 0 ]
  diff <(_baseline_argv) "$ARGV_LOG"
  [[ "$stderr" == *"::warning::"* ]]
}

@test "hooks: a ../ path that climbs out of the checkout is refused" {
  echo '{"hooks":{}}' > "$PR_DIR/settings.json"
  local rel
  rel="$(realpath --relative-to="$CHECKOUT/config" "$PR_DIR/settings.json")"
  [[ "$rel" == ../* ]]
  export ENGINE_CLAUDE_HOOKS_FILE="$CHECKOUT/config/$rel"
  [ -f "$ENGINE_CLAUDE_HOOKS_FILE" ]
  _source_engine
  run --separate-stderr _invoke
  [ "$status" -eq 0 ]
  diff <(_baseline_argv) "$ARGV_LOG"
  [[ "$stderr" == *"::warning::"* ]]
}

@test "hooks: a symlink in the checkout that points outside it is refused" {
  echo '{"hooks":{}}' > "$PR_DIR/settings.json"
  ln -s "$PR_DIR/settings.json" "$CHECKOUT/config/escape.json"
  export ENGINE_CLAUDE_HOOKS_FILE="$CHECKOUT/config/escape.json"
  _source_engine
  run --separate-stderr _invoke
  [ "$status" -eq 0 ]
  diff <(_baseline_argv) "$ARGV_LOG"
  [[ "$stderr" == *"::warning::"* ]]
}

@test "hooks: a sibling directory that shares the checkout's name prefix is refused" {
  mkdir -p "${CHECKOUT}-evil"
  echo '{"hooks":{}}' > "${CHECKOUT}-evil/settings.json"
  export ENGINE_CLAUDE_HOOKS_FILE="${CHECKOUT}-evil/settings.json"
  _source_engine
  run --separate-stderr _invoke
  [ "$status" -eq 0 ]
  diff <(_baseline_argv) "$ARGV_LOG"
  [[ "$stderr" == *"::warning::"* ]]
}

@test "hooks: a missing file is refused with a warning" {
  export ENGINE_CLAUDE_HOOKS_FILE="$CHECKOUT/config/no-such-hooks.json"
  _source_engine
  run --separate-stderr _invoke
  [ "$status" -eq 0 ]
  diff <(_baseline_argv) "$ARGV_LOG"
  [[ "$stderr" == *"::warning::"* ]]
}

@test "hooks: a directory inside the checkout is refused" {
  export ENGINE_CLAUDE_HOOKS_FILE="$CHECKOUT/config"
  _source_engine
  run --separate-stderr _invoke
  [ "$status" -eq 0 ]
  diff <(_baseline_argv) "$ARGV_LOG"
  [[ "$stderr" == *"::warning::"* ]]
}

# ── dev-lead-reusable.yml: the ring selects its hooks through the checkout ───
# The dispatch job sets ENGINE_CLAUDE_HOOKS_FILE only when the agent_ref
# checkout (.dev-lead/) carries config/claude-hooks.json (ADR-0021: no ring
# table). These run the step's own `run:` script, extracted with yq.

HOOKS_STEP="Select the channel's Claude hooks file"

_wf() { printf '%s\n' "$SCRIPT_DIR/.github/workflows/dev-lead-reusable.yml"; }

_hooks_step_run() {
  NAME="$HOOKS_STEP" yq -r '.jobs.dispatch.steps[] | select(.name == strenv(NAME)) | .run' "$(_wf)"
}

_step_index() {
  NAME="$1" yq -r '.jobs.dispatch.steps | to_entries | .[] | select(.value.name == strenv(NAME)) | .key' "$(_wf)"
}

# Run the step in a fake workspace. $1: what .dev-lead/config/claude-hooks.json is
# (file, symlink or none).
_run_hooks_step() {
  local ws="$BATS_TEST_TMPDIR/ws" script
  mkdir -p "$ws/.dev-lead/config"
  case "$1" in
    file) echo '{"hooks":{}}' > "$ws/.dev-lead/config/claude-hooks.json" ;;
    symlink)
      echo '{"hooks":{}}' > "$ws/pr-settings.json"
      ln -s "$ws/pr-settings.json" "$ws/.dev-lead/config/claude-hooks.json" ;;
  esac
  script="$BATS_TEST_TMPDIR/step.sh"
  _hooks_step_run > "$script"
  [ -s "$script" ]
  : > "$GITHUB_ENV"
  (cd "$ws" && GITHUB_WORKSPACE="$ws" bash -euo pipefail "$script")
}

@test "workflow: the hooks step runs in dispatch after the .dev-lead checkout and before any engine pass" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  local step checkout first_pass
  step="$(_step_index "$HOOKS_STEP")"
  checkout="$(_step_index "Checkout dev-lead scripts")"
  first_pass="$(_step_index "Run fix-ci")"
  [ -n "$step" ] && [ -n "$checkout" ] && [ -n "$first_pass" ]
  [ "$step" -gt "$checkout" ]
  [ "$step" -lt "$first_pass" ]
  # config/ is in the channel checkout, so the file can arrive with it.
  yq -r '.jobs.dispatch.steps[] | select(.name == "Checkout dev-lead scripts") | .with["sparse-checkout"]' "$(_wf)" \
    | grep -qx config
}

@test "workflow: the channel checkout carries the hooks file → ENGINE_CLAUDE_HOOKS_FILE points into .dev-lead/" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  _run_hooks_step file
  grep -qx "ENGINE_CLAUDE_HOOKS_FILE=$BATS_TEST_TMPDIR/ws/.dev-lead/config/claude-hooks.json" "$GITHUB_ENV"
}

@test "workflow: no hooks file at the channel (stable today) → ENGINE_CLAUDE_HOOKS_FILE is not set" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  _run_hooks_step none
  run ! grep -q ENGINE_CLAUDE_HOOKS_FILE "$GITHUB_ENV"
}

@test "workflow: a symlinked hooks file is not selected" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  _run_hooks_step symlink
  run ! grep -q ENGINE_CLAUDE_HOOKS_FILE "$GITHUB_ENV"
}

@test "workflow: no other job and no caller input sets ENGINE_CLAUDE_HOOKS_FILE" {
  command -v yq >/dev/null 2>&1 || skip "yq required"
  [ "$(grep -c 'ENGINE_CLAUDE_HOOKS_FILE' "$(_wf)")" -eq 1 ]
  run ! yq -e '.on.workflow_call.inputs | has("hooks_file")' "$(_wf)"
}

@test "hooks: a file changed after its sha256 was pinned is refused" {
  export ENGINE_CLAUDE_HOOKS_FILE="$HOOKS_FILE"
  ENGINE_CLAUDE_HOOKS_SHA256="$(sha256sum "$HOOKS_FILE" | cut -d' ' -f1)"
  export ENGINE_CLAUDE_HOOKS_SHA256
  _source_engine
  run --separate-stderr _claude_hooks_settings_file
  [ "$output" = "$(realpath -e -- "$HOOKS_FILE")" ]
  echo '{"hooks":{"x":1}}' > "$HOOKS_FILE"
  run --separate-stderr _claude_hooks_settings_file
  [ -z "$output" ]
  [[ "$stderr" == *"sha256 mismatch"* ]]
}

@test "hooks: a file changed after hop 1 (rate-limited) → hop 2 runs without --settings" {
  export ENGINE_CLAUDE_HOOKS_FILE="$HOOKS_FILE"
  ENGINE_CLAUDE_HOOKS_SHA256="$(sha256sum "$HOOKS_FILE" | cut -d' ' -f1)"
  export ENGINE_CLAUDE_HOOKS_SHA256
  # The first hop rewrites the hooks file, then reports a rate limit.
  # shellcheck disable=SC2016  # expanded by the stub, not here
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" >> "$ARGV_LOG"\necho "--" >> "$ARGV_LOG"\n[ "$(grep -c -- "^--$" "$ARGV_LOG")" -eq 1 ] && echo "{\\"hooks\\":{\\"x\\":1}}" > "$HOOKS_FILE"\nexec "$0.fixture" "$@"\n' \
    > "$STUB_BIN_DIR/claude"
  export HOOKS_FILE
  export STUB_ENGINE_EXIT_BY_MODEL="claude-sonnet-4-6=1|claude-opus-4-7=0"
  export STUB_ENGINE_RESPONSE_BY_MODEL="claude-sonnet-4-6=You've hit your limit · resets 5pm (UTC)|claude-opus-4-7=ok"
  _source_engine
  run --separate-stderr _claude_chain_invoke "claude-sonnet-4-6,claude-opus-4-7" "$TEST_PROMPT" 30
  [ "$status" -eq 0 ]
  [ "$(grep -cx -- --settings "$ARGV_LOG")" -eq 1 ]
  [[ "$stderr" == *"sha256 mismatch"* ]]
}
