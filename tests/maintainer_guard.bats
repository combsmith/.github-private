#!/usr/bin/env bats
# Tests for the laptop maintainer guard (#2816, epic #2812):
#   - scripts/hooks/guards/maintainer-guard.sh: the PreToolUse Bash hook. Its
#     rules are pure functions (ADR-0004), tested here as tables of commands
#     that must trigger a rule and near misses that must not;
#   - `otel-laptop-setup.sh guards`: the laptop installer, and its refusal under
#     GITHUB_ACTIONS=true.
#
# No network and no real ~/.claude: HOME is a temp directory. Run:
#   scripts/test-local.sh tests/maintainer_guard.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  GUARD="${REPO_ROOT}/scripts/hooks/guards/maintainer-guard.sh"
  SCRIPT="${REPO_ROOT}/scripts/otel-laptop-setup.sh"
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "$HOME"
  unset GITHUB_ACTIONS CLAUDE_CONFIG_DIR MAINTAINER_GIT_EMAIL GUARD_MAX_BYTES
  SETTINGS="${HOME}/.claude/settings.json"
  ME="maintainer@example.com"
}

# _hook_json <command> [tool] [cwd]
#   The PreToolUse input Claude Code sends on stdin.
_hook_json() {
  jq -n --arg c "$1" --arg t "${2:-Bash}" --arg d "${3:-$BATS_TEST_TMPDIR}" \
    '{session_id: "s", hook_event_name: "PreToolUse", cwd: $d, tool_name: $t, tool_input: {command: $c}}'
}

# _table <rule-label> <configured-email> <expected-email>
#   Reads lines from stdin: ask<TAB>COMMAND or none<TAB>COMMAND. Runs
#   guard_decide on each and fails, listing every row that came out wrong. For
#   `ask`, the reason must name <rule-label>.
_table() {
  local label="$1" have="$2" want="$3" expect cmd out bad=""
  # shellcheck source=/dev/null
  source "$GUARD"
  while IFS=$'\t' read -r expect cmd; do
    [[ -n "$expect" ]] || continue
    out="$(guard_decide "$cmd" "$have" "$want")"
    if [[ "$expect" == ask ]]; then
      [[ "$out" == *"$label"* ]] || bad+="  expected ask (${label}): ${cmd} -> '${out}'"$'\n'
    else
      [[ -z "$out" ]] || bad+="  expected none: ${cmd} -> '${out}'"$'\n'
    fi
  done
  if [[ -n "$bad" ]]; then
    printf 'wrong decisions:\n%s' "$bad" >&2
    return 1
  fi
}

# ---------------------------------------------------------------------------
# Rule tables (AC 1, 2, 5)
# ---------------------------------------------------------------------------

@test "rule admin-merge: gh pr merge --admin asks; other merges do not" {
  _table admin-merge "$ME" "$ME" <<'EOF'
ask	gh pr merge 12 --admin
ask	gh pr merge --admin --squash 12
ask	gh pr merge 12 --squash --admin=true
ask	cd repo && gh pr merge https://github.com/o/r/pull/1 --admin --delete-branch
ask	GH_TOKEN=x gh pr merge 3 --admin
ask	/opt/homebrew/bin/gh pr merge 3 --admin
ask	echo ok; gh pr merge 3 "--admin"
none	gh pr merge 12 --squash --auto
none	gh pr view 12 --json title
none	gh pr list --search "admin"
none	echo "gh pr merge with admin is forbidden"
EOF
}

@test "rule bare-stash: an unnamed stash asks; named stashes and other subcommands do not" {
  _table bare-stash "$ME" "$ME" <<'EOF'
ask	git stash
ask	git stash push
ask	git stash -u
ask	git stash push --include-untracked
ask	git -C ../repo stash
ask	git status && git stash
ask	sudo git stash
ask	bash -c "git stash"
ask	(git stash)
none	git stash push -m x
none	git stash push --message=wip
none	git stash push -mwip
none	git stash save "wip on thing"
none	git stash list
none	git stash pop
none	git stash show -p stash@{0}
none	git status
none	echo git stash
none	grep -r "git stash" docs
EOF
}

@test "rule bare-stash: a backslash-newline continuation is joined before matching" {
  source "$GUARD"
  run guard_decide $'git \\\n  stash' "$ME" "$ME"
  [[ "$output" == *bare-stash* ]]
}

@test "rule pkill-killall: pkill and killall ask; kill and pgrep do not" {
  _table pkill-killall "$ME" "$ME" <<'EOF'
ask	pkill -f claude
ask	killall node
ask	/usr/bin/pkill chrome
ask	sleep 1; killall -9 python3
ask	sudo pkill -u root sshd
none	kill 1234
none	pgrep -f claude
none	ps aux | grep pkill
none	echo "do not pkill"
EOF
}

@test "rule headful-chrome: Chrome or Chromium without --headless asks; headless does not" {
  _table headful-chrome "$ME" "$ME" <<'EOF'
ask	google-chrome https://example.com
ask	chromium --remote-debugging-port=9222
ask	chromium-browser
ask	nohup google-chrome-stable &
ask	"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --remote-debugging-port=9222
ask	/Applications/Chromium.app/Contents/MacOS/Chromium
ask	open -a "Google Chrome" https://example.com
ask	open -a Chromium
none	google-chrome --headless=new --dump-dom https://example.com
none	chromium --headless --screenshot https://example.com
none	"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new
none	open -a "Google Chrome" --args --headless
none	open https://example.com
none	pgrep chrome
none	echo google-chrome
EOF
}

@test "rule commit-identity: a commit under another identity asks; the expected one does not" {
  _table commit-identity "bot@example.com" "$ME" <<'EOF'
ask	git commit -m "x"
ask	git -C repo commit --amend --no-edit
ask	git add . && git commit -m wip
none	git log -1
none	git status
none	echo git commit
EOF
  _table commit-identity "$ME" "$ME" <<'EOF'
none	git commit -m "x"
none	git add . && git commit -m wip
EOF
  # Per-command overrides are compared too.
  _table commit-identity "$ME" "$ME" <<'EOF'
ask	git -c user.email=bot@example.com commit -m x
ask	GIT_COMMITTER_EMAIL=bot@example.com git commit -m x
ask	GIT_AUTHOR_EMAIL=bot@example.com git commit -m x
none	git -c user.email=maintainer@example.com commit -m x
none	git -c core.pager=cat commit -m x
EOF
}

@test "rule commit-identity: email comparison ignores case" {
  _table commit-identity "Maintainer@Example.COM" "$ME" <<'EOF'
none	git commit -m x
EOF
}

@test "rule commit-identity: an unset expected identity asks on commit and names the variable" {
  source "$GUARD"
  run guard_decide "git commit -m x" "$ME" ""
  [ "$status" -eq 0 ]
  [[ "$output" == *commit-identity* ]]
  [[ "$output" == *MAINTAINER_GIT_EMAIL* ]]
  run guard_decide "git status" "$ME" ""
  [ -z "$output" ]
}

@test "rules: unrelated commands get no decision (AC 2)" {
  _table none "$ME" "$ME" <<'EOF'
none	ls -la
none	npm test
none	git push origin HEAD
none	gh pr create --fill
none	scripts/test-local.sh tests/maintainer_guard.bats
none
EOF
}

@test "rules: ANSI-C quoting in a guarded command is not decoded, so it asks" {
  _table ansi-c-quoting "$ME" "$ME" <<'EOF'
ask	git $'stash'
ask	$'\x67it' stash
ask	pkill $'-f' x
none	echo $'a\tb'
none	printf $'%s\n' hello
EOF
}

@test "rules: a command matching two rules names both" {
  source "$GUARD"
  run guard_decide "git stash; pkill node" "$ME" "$ME"
  [[ "$output" == *bare-stash* ]]
  [[ "$output" == *pkill-killall* ]]
}

# ---------------------------------------------------------------------------
# The hook end to end: JSON in, JSON out (AC 1, 2)
# ---------------------------------------------------------------------------

@test "hook: a triggering command returns an ask decision naming the rule" {
  run --separate-stderr bash -c '"$1" <<<"$2"' _ "$GUARD" "$(_hook_json "git stash")"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.hookSpecificOutput.hookEventName' <<<"$output")" = PreToolUse ]
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$output")" = ask ]
  [[ "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output")" == *bare-stash* ]]
}

@test "hook: any other command prints nothing and exits 0" {
  run --separate-stderr bash -c '"$1" <<<"$2"' _ "$GUARD" "$(_hook_json "git stash push -m x")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "hook: a tool other than Bash gets no decision" {
  run --separate-stderr bash -c '"$1" <<<"$2"' _ "$GUARD" "$(_hook_json "git stash" Write)"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "hook: input that is not JSON fails with exit 2, so onFailure block applies" {
  run --separate-stderr bash -c '"$1" <<<"not json"' _ "$GUARD"
  [ "$status" -eq 2 ]
  [ -z "$output" ]
}

@test "hook: commit identity is read from git config in the session cwd" {
  local repo="${BATS_TEST_TMPDIR}/repo"
  git init -q "$repo"
  git -C "$repo" config user.email "bot@example.com"
  export MAINTAINER_GIT_EMAIL="$ME"
  run --separate-stderr bash -c '"$1" <<<"$2"' _ "$GUARD" "$(_hook_json "git commit -m x" Bash "$repo")"
  [ "$status" -eq 0 ]
  [[ "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output")" == *commit-identity* ]]
  [[ "$output" == *bot@example.com* ]]

  git -C "$repo" config user.email "$ME"
  run --separate-stderr bash -c '"$1" <<<"$2"' _ "$GUARD" "$(_hook_json "git commit -m x" Bash "$repo")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# ---------------------------------------------------------------------------
# Linear time (AC 3)
# ---------------------------------------------------------------------------

# The installed timeout, read from the installer so the test tracks it.
_installed_timeout() {
  # shellcheck source=/dev/null
  source "$GUARD"
  printf '%s\n' "$GUARD_TIMEOUT_SECONDS"
}

@test "linear: pathological inputs just under the size cap return within the hook timeout" {
  local limit size start elapsed shape in="${BATS_TEST_TMPDIR}/in.json"
  # shellcheck source=/dev/null
  source "$GUARD"
  limit="$GUARD_TIMEOUT_SECONDS"
  size=$(( GUARD_MAX_BYTES_DEFAULT - 1 ))
  [ "$limit" -gt 0 ]
  # Shapes that make a backtracking matcher or a per-character shell loop slow:
  # many separators, many git options, a long unbroken word, ANSI-C quoting,
  # quote characters, a near-match repeated, and the costliest shapes for this
  # guard: as many simple commands as fit, each naming a guarded program.
  for shape in "; " "git -c a=b " "a" "(\$'" "\"'\\ " "gh pr merge --admi " "gh;" "git;" "pkill;" "open -a x;" "/a"; do
    python3 -c 'import json, sys; s = sys.argv[1]; n = int(sys.argv[2]); print(json.dumps({"tool_name": "Bash", "cwd": sys.argv[3], "tool_input": {"command": (s * (n // len(s) + 1))[:n]}}))' \
      "$shape" "$size" "$BATS_TEST_TMPDIR" > "$in"
    start=$SECONDS
    run --separate-stderr timeout "$limit" "$GUARD" < "$in"
    elapsed=$(( SECONDS - start ))
    [ "$status" -eq 0 ] || { echo "shape '${shape}': status ${status} after ${elapsed}s" >&2; false; }
    (( elapsed < limit ))
  done
}

@test "linear: input over the size cap asks without scanning it" {
  local in="${BATS_TEST_TMPDIR}/in.json"
  python3 -c 'import json; print(json.dumps({"tool_name": "Bash", "tool_input": {"command": "git stash push -m x; " * 20000}}))' > "$in"
  run --separate-stderr "$GUARD" < "$in"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$output")" = ask ]
  [[ "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$output")" == *too-long* ]]
}

@test "linear: the guard uses no regex matching on the command" {
  # Matching is split and compare only: no [[ =~ ]], grep or sed over the
  # command text (awk is used only to join line continuations).
  run grep -nE '=~|(^|[^a-z])(grep|sed)([^a-z]|$)' "$GUARD"
  [ "$status" -eq 1 ]
}

# ---------------------------------------------------------------------------
# Installer: otel-laptop-setup.sh guards (AC 3, 4)
# ---------------------------------------------------------------------------

@test "guards: refuses to install under GITHUB_ACTIONS=true and writes nothing" {
  GITHUB_ACTIONS=true run --separate-stderr "$SCRIPT" guards
  [ "$status" -eq 2 ]
  [[ "$stderr" == *GITHUB_ACTIONS* ]]
  [ ! -e "$SETTINGS" ]
  [ ! -e "${HOME}/.claude/hooks/maintainer-guard.sh" ]
}

@test "guards: installs the hook copy and a Bash PreToolUse entry with onFailure block and a timeout" {
  run --separate-stderr "$SCRIPT" guards
  [ "$status" -eq 0 ]
  local hook="${HOME}/.claude/hooks/maintainer-guard.sh"
  [ -x "$hook" ]
  cmp -s "$hook" "$GUARD"
  [ "$(jq -r '.hooks.PreToolUse | length' "$SETTINGS")" -eq 1 ]
  [ "$(jq -r '.hooks.PreToolUse[0].matcher' "$SETTINGS")" = Bash ]
  [ "$(jq -r '.hooks.PreToolUse[0].hooks[0].type' "$SETTINGS")" = command ]
  [ "$(jq -r '.hooks.PreToolUse[0].hooks[0].onFailure' "$SETTINGS")" = block ]
  [ "$(jq -r '.hooks.PreToolUse[0].hooks[0].timeout' "$SETTINGS")" = "$(_installed_timeout)" ]
  [[ "$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$SETTINGS")" == *"$hook"* ]]
}

@test "guards: the installed command runs the hook" {
  "$SCRIPT" guards 2>/dev/null
  local cmd
  cmd="$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$SETTINGS")"
  run --separate-stderr bash -c "$cmd" <<<"$(_hook_json "pkill node")"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$output")" = ask ]
}

@test "guards: a re-run is idempotent and keeps other hooks and keys" {
  mkdir -p "${HOME}/.claude"
  echo '{"model": "x", "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "true"}]}]}}' > "$SETTINGS"
  "$SCRIPT" guards 2>/dev/null
  local before
  before="$(cat "$SETTINGS")"
  run --separate-stderr "$SCRIPT" guards
  [ "$status" -eq 0 ]
  [ "$(cat "$SETTINGS")" = "$before" ]
  [ "$(jq -r '.model' "$SETTINGS")" = x ]
  [ "$(jq -r '.hooks.Stop | length' "$SETTINGS")" -eq 1 ]
  [ "$(jq -r '[.hooks.PreToolUse[].hooks[]] | length' "$SETTINGS")" -eq 1 ]
}

@test "guards: --dry-run prints the target and the entry and writes nothing" {
  run --separate-stderr "$SCRIPT" guards --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"# target: ${SETTINGS}"* ]]
  [[ "$output" == *onFailure* ]]
  [ ! -e "$SETTINGS" ]
  [ ! -e "${HOME}/.claude/hooks/maintainer-guard.sh" ]
}

@test "guards: honours CLAUDE_CONFIG_DIR" {
  export CLAUDE_CONFIG_DIR="${BATS_TEST_TMPDIR}/cfg"
  run --separate-stderr "$SCRIPT" guards
  [ "$status" -eq 0 ]
  [ -x "${CLAUDE_CONFIG_DIR}/hooks/maintainer-guard.sh" ]
  [ "$(jq -r '.hooks.PreToolUse[0].matcher' "${CLAUDE_CONFIG_DIR}/settings.json")" = Bash ]
  [ ! -e "$SETTINGS" ]
}

@test "guards: warns when MAINTAINER_GIT_EMAIL is not set" {
  run --separate-stderr "$SCRIPT" guards
  [ "$status" -eq 0 ]
  [[ "$stderr" == *MAINTAINER_GIT_EMAIL* ]]
}

@test "guards: an unknown option exits 2" {
  run --separate-stderr "$SCRIPT" guards --bogus
  [ "$status" -eq 2 ]
  [ ! -e "$SETTINGS" ]
}

@test "guards: a config dir with a space in its path still runs the hook" {
  export CLAUDE_CONFIG_DIR="${BATS_TEST_TMPDIR}/my cfg"
  "$SCRIPT" guards 2>/dev/null
  local cmd
  cmd="$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "${CLAUDE_CONFIG_DIR}/settings.json")"
  run --separate-stderr bash -c "$cmd" <<<"$(_hook_json "killall node")"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$output")" = ask ]
}
