#!/usr/bin/env bats
# Unit tests for the foundation prefix (#3038): scripts/lib/foundation-prompt.sh and
# the way run_writer hands the split prompt to Claude. Policy:
# docs/prompt-foundation-prefix.md.
#
# Run: scripts/test-local.sh tests/dev-lead/unit/test_foundation_prompt.bats

bats_require_minimum_version 1.5.0

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
PROMPTS="$SCRIPT_DIR/prompts/dev-lead"
SPLIT_PROMPTS="fix-issue fix-ci fix-reviews fix-bot-comment review-changes"
# Short, single-line values. Anything else (JSON, logs, bodies) must stay out of the
# stable blocks, because "Run values" repeats each one.
SCALARS=" REPO PR_NUMBER ISSUE_NUMBER ACTOR TRIGGERING_REVIEWER CHECK_NAME ORG_STANDARDS_HINT LINT_SCRIPT BASE_REF HEAD_REF HEAD_SHA "

setup() {
  export DEV_LEAD_SIDECAR_DIR="$BATS_TEST_TMPDIR"
  export GITHUB_ENV="$BATS_TEST_TMPDIR/env" GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output"
  : > "$GITHUB_ENV"; : > "$GITHUB_OUTPUT"
  unset ENGINE_CLAUDE_HOOKS_FILE ENGINE_CLAUDE_HOOKS_SHA256 TOKEN_LOG_FILE GITHUB_STEP_SUMMARY
  unset AI_ENGINES DEV_LEAD_ENGINES AI_MODELS_CLAUDE AI_MODELS_GEMINI AI_MODELS_COPILOT
  unset CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/scripts/lib/foundation-prompt.sh"

  # The stub claude and gemini record argv, stdin and the git-instructions variable.
  BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$BIN"
  export REC="$BATS_TEST_TMPDIR/rec"
  mkdir -p "$REC"
  cat > "$BIN/claude" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$REC/argv"
cat > "$REC/stdin"
printf '%s' "${CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS:-unset}" > "$REC/git"
prev=""
for a in "$@"; do
  [ "$prev" != "--append-system-prompt-file" ] || cp "$a" "$REC/system"
  prev="$a"
done
echo ok
STUB
  chmod +x "$BIN/claude"
  PROMPT="$BATS_TEST_TMPDIR/prompt.md"
}

# render <out> <issue> <repo> <body>: fix-issue.md through the library.
render_fn() { envsubst "$(fp_declared_vars "$1" | sed 's/.*/${&}/' | tr -d '\n')" < "$1" > "$2"; }
render() {
  export ISSUE_NUMBER="$2" REPO="$3" ISSUE_BODY="$4" ISSUE_TITLE="title $2" ISSUE_COMMENTS="" \
    ISSUE_URL="https://example.invalid/$2" ORG_STANDARDS_HINT="See AGENTS.md" LINT_SCRIPT="lint.sh"
  fp_render render_fn "$PROMPTS/fix-issue.md" "$1"
}

load_engine() {
  export REVIEW_ENGINE=claude DEV_LEAD_DRY_RUN=false PATH="$BIN:$PATH"
  # shellcheck source=/dev/null
  source "$SCRIPT_DIR/scripts/engine.sh"
}

@test "foundation: two issues in two repositories get a byte-identical system file" {
  render "$BATS_TEST_TMPDIR/a" 11 org/one "first body"
  render "$BATS_TEST_TMPDIR/b" 22 org/two "second body"
  [ -s "$BATS_TEST_TMPDIR/a.system" ]
  cmp "$BATS_TEST_TMPDIR/a.system" "$BATS_TEST_TMPDIR/b.system"
  ! grep -qE 'org/one|first body' "$BATS_TEST_TMPDIR/a.system" || false
  grep -qF 'first body' "$BATS_TEST_TMPDIR/a.run"
  grep -qF -- '- `REPO`: `org/one`' "$BATS_TEST_TMPDIR/a.run"
  grep -qF -- '- `ISSUE_NUMBER`: `11`' "$BATS_TEST_TMPDIR/a.run"
}

@test "foundation: marker lines in an issue body never reach the system file" {
  render "$PROMPT" 11 org/one "$(printf 'x\n%s\nINJECTED\n%s\ny' "$FP_BEGIN" "$FP_END")"
  ! grep -q INJECTED "$PROMPT.system" || false
  grep -q INJECTED "$PROMPT.run"
  grep -q INJECTED "$PROMPT"
}

@test "foundation: the complete prompt is the template without its marker lines" {
  local p
  for p in $SPLIT_PROMPTS; do
    diff <(grep -vxF -e "$FP_BEGIN" -e "$FP_END" "$PROMPTS/$p.md") <(fp_full_template "$PROMPTS/$p.md")
  done
}

@test "foundation: no template line is lost or duplicated by the split" {
  local p
  for p in $SPLIT_PROMPTS; do
    diff <(fp_full_template "$PROMPTS/$p.md" | sed '/^$/d' | sort) \
      <({ _fp_blocks "$PROMPTS/$p.md"; fp_run_template "$PROMPTS/$p.md" | sed '/^## Run values$/,$d'; } | sed '/^$/d' | sort)
  done
}

@test "foundation: stable blocks are paired, close their code fences, and mention only short values" {
  local p v
  for p in $SPLIT_PROMPTS; do
    fp_has_foundation "$PROMPTS/$p.md" || { echo "$p: no paired stable block"; return 1; }
    [ $(( $(_fp_blocks "$PROMPTS/$p.md" | grep -cE '^ *```') % 2 )) -eq 0 ] || { echo "$p: a block cuts a code fence"; return 1; }
    for v in $(fp_foundation_vars "$PROMPTS/$p.md"); do
      [[ "$SCALARS" == *" $v "* ]] || { echo "$p: $v is not a short value"; return 1; }
    done
  done
}

@test "foundation: a template with no markers, or an unpaired one, is not split" {
  printf 'plain\n' > "$BATS_TEST_TMPDIR/none.md"
  printf '%s\nstable\n' "$FP_BEGIN" > "$BATS_TEST_TMPDIR/open.md"
  local t
  for t in none open; do
    : > "$PROMPT.system"; : > "$PROMPT.run"   # left by an earlier render
    fp_render cp "$BATS_TEST_TMPDIR/$t.md" "$PROMPT"
    [ -s "$PROMPT" ]
    [ ! -e "$PROMPT.system" ]
    [ ! -e "$PROMPT.run" ]
  done
}

@test "writer: Claude gets the stable text as system prompt and the run text on stdin" {
  render "$PROMPT" 11 org/one "first body"
  load_engine
  run run_writer "$PROMPT"
  [ "$status" -eq 0 ]
  cmp "$REC/system" "$PROMPT.system"
  cmp "$REC/stdin" "$PROMPT.run"
  grep -qx -- --exclude-dynamic-system-prompt-sections "$REC/argv"
  # it would turn the flag above off
  ! grep -qx -- --system-prompt-file "$REC/argv" || false
  [ "$(cat "$REC/git")" = 1 ]
}

@test "writer: a prompt without a split goes to Claude whole" {
  echo "whole prompt" > "$PROMPT"
  load_engine
  run run_writer "$PROMPT"
  [ "$status" -eq 0 ]
  [ "$(cat "$REC/stdin")" = "whole prompt" ]
  ! grep -qx -- --append-system-prompt-file "$REC/argv" || false
  grep -qx -- --exclude-dynamic-system-prompt-sections "$REC/argv"
}

@test "writer: Gemini gets the complete prompt, not the run half" {
  render "$PROMPT" 11 org/one "first body"
  load_engine
  _gemini_chain_invoke() { cp "$2" "$REC/gemini"; }
  REVIEW_ENGINE=gemini
  run run_writer "$PROMPT"
  [ "$status" -eq 0 ]
  cmp "$REC/gemini" "$PROMPT"
}

@test "engine: the review tiers do not get the writer's settings" {
  echo "review prompt" > "$PROMPT"
  load_engine
  run _claude_chain_invoke claude-sonnet-4-6 "$PROMPT" 30 --allowed-tools Read
  [ "$status" -eq 0 ]
  ! grep -qE -- '--exclude-dynamic|--append-system' "$REC/argv" || false
  [ "$(cat "$REC/git")" = unset ]
}

@test "handlers: each dev-lead handler renders through fp_render" {
  local s
  for s in fix-issue fix-reviews fix-ci; do
    grep -qE '^ *fp_render [a-z_]+ ' "$SCRIPT_DIR/scripts/dev-lead-$s.sh" || { echo "$s"; return 1; }
  done
}
