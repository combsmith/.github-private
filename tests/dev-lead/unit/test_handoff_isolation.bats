#!/usr/bin/env bats
# The bats suites never write to a dev-lead run they were started from (#3059).
#
# The dispatch job exports DEV_LEAD_PHASE=work and DEV_LEAD_HANDOFF_DIR, and the
# agent session it starts runs these suites. A test that reached dlh_hand_off
# without its own handoff directory wrote its fixture (PR #54) into the run's real
# one, and the push job acted on it. setup_suite.bash drops the variables before any
# test file starts; these tests keep that true for every directory.

SCRIPT_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"

setup() {
  AMBIENT_DIR="$BATS_TEST_TMPDIR/ambient"
  mkdir -p "$AMBIENT_DIR/handoff" "$BATS_TEST_TMPDIR/home"
  : > "$AMBIENT_DIR/github_output"
  : > "$AMBIENT_DIR/github_env"
  cd "$SCRIPT_DIR"
}

# _fresh_bats <bats args...> — a new bats run started the way a session inside the
# dispatch job starts one, with none of THIS run's bats or suite-guard state.
_fresh_bats() {
  # bats puts its own libexec directory first on PATH, where `bats` is the
  # internal entry point rather than the launcher; start from the launcher.
  local path=":$PATH:"
  path="${path//":${BATS_LIBEXEC:-}:"/:}"
  path="${path#:}"
  env -i PATH="${path%:}" HOME="$BATS_TEST_TMPDIR/home" TMPDIR="$BATS_TEST_TMPDIR" \
    DEV_LEAD_PHASE=work \
    DEV_LEAD_HANDOFF_DIR="$AMBIENT_DIR/handoff" \
    GITHUB_OUTPUT="$AMBIENT_DIR/github_output" \
    GITHUB_ENV="$AMBIENT_DIR/github_env" \
    bats --tap "$@"
}

_assert_run_untouched() {
  [ -z "$(ls -A "$AMBIENT_DIR/handoff")" ]
  [ ! -s "$AMBIENT_DIR/github_output" ]
  [ ! -s "$AMBIENT_DIR/github_env" ]
}

@test "handoff isolation: every directory of bats files has suite hooks that drop the run's handoff and command files (#3059)" {
  cat > "$BATS_TEST_TMPDIR/probe.bats" <<'PROBE'
@test "probe: no variable of the surrounding run is visible" {
  [ -z "${DEV_LEAD_HANDOFF_DIR+x}${DEV_LEAD_PHASE+x}${GITHUB_OUTPUT+x}${GITHUB_ENV+x}" ]
}
PROBE
  local dir dirs=0
  while IFS= read -r dir; do
    dirs=$((dirs + 1))
    [ -f "$dir/setup_suite.bash" ] || { echo "no setup_suite.bash in $dir"; false; }
    run _fresh_bats --setup-suite-file "$dir/setup_suite.bash" "$BATS_TEST_TMPDIR/probe.bats"
    echo "$dir: $output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"ok 1 probe"* ]]
  done < <(find tests -type f -name '*.bats' | sed 's|/[^/]*$||' | sort -u)
  [ "$dirs" -ge 3 ]
}

# One real test that wrote the PR #54 handoff before the fix. It sets no phase, so
# with an inherited DEV_LEAD_PHASE=work it handed off instead of pushing.
@test "handoff isolation: a real fix-reviews test leaves the run's handoff directory untouched (#3059)" {
  run _fresh_bats -f '^#2013: a claim citing the commit THIS pass produced resolves' \
    tests/dev-lead/unit/test_fix_reviews.bats
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"1..1"* ]]
  _assert_run_untouched
}
