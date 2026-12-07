#!/usr/bin/env bats
# Guard for #2676: the lint.yml `bats` job outgrew its 20-minute limit and was
# cancelled with no failing test. scripts/run-bats.sh now
#   - runs one round-robin shard of the listed files (RUN_BATS_SHARD=k/n), so
#     the job can fan out across a matrix, and
#   - enforces a wall-clock budget (RUN_BATS_TIMEOUT=<seconds>) and, when it is
#     exceeded, says "timed out — not a test failure" in the step summary and an
#     ::error:: annotation instead of being silently cancelled.
#
# A stub `bats` on PATH records the files it was handed, so these tests never
# run a real nested suite.
#
# Run with: bats tests/test_run_bats.bats

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  RUN_BATS="$REPO_ROOT/scripts/run-bats.sh"
  LINT_YML="$REPO_ROOT/.github/workflows/lint.yml"
  WORK="$(mktemp -d)"
  mkdir -p "$WORK/bin" "$WORK/t"
  for n in a b c d e f g; do : > "$WORK/t/$n.bats"; done
  RECORD="$WORK/record"
  export RECORD
  export GITHUB_STEP_SUMMARY="$WORK/summary.md"
  : > "$GITHUB_STEP_SUMMARY"
  # Default stub: record args, succeed. STUB_EXIT / STUB_SLEEP change that.
  cat > "$WORK/bin/bats" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$RECORD"
if [[ -n "${STUB_SLEEP:-}" ]]; then sleep "$STUB_SLEEP"; fi
exit "${STUB_EXIT:-0}"
SH
  chmod +x "$WORK/bin/bats"
  PATH="$WORK/bin:$PATH"
  unset RUN_BATS_SHARD RUN_BATS_TIMEOUT STUB_EXIT STUB_SLEEP
  python3 -c "import yaml" >/dev/null 2>&1 && HAS_PYYAML=1 || HAS_PYYAML=0
}

teardown() {
  rm -rf "$WORK"
}

all_files() {
  printf '%s\n' "$WORK"/t/{a,b,c,d,e,f,g}.bats
}

# ── sharding ─────────────────────────────────────────────────────────────────

@test "no shard: every listed file is run, in order" {
  run "$RUN_BATS" $(all_files)
  [ "$status" -eq 0 ]
  diff <(all_files) "$RECORD"
}

@test "shards are disjoint and together cover every file exactly once" {
  : > "$WORK/union"
  for k in 1 2 3; do
    rm -f "$RECORD"
    RUN_BATS_SHARD="$k/3" run "$RUN_BATS" $(all_files)
    [ "$status" -eq 0 ]
    [ -s "$RECORD" ]
    cat "$RECORD" >> "$WORK/union"
  done
  diff <(all_files | sort) <(sort "$WORK/union")
}

@test "sharding is round-robin over the listed order" {
  RUN_BATS_SHARD=2/3 run "$RUN_BATS" $(all_files)
  [ "$status" -eq 0 ]
  diff <(printf '%s\n' "$WORK/t/b.bats" "$WORK/t/e.bats") "$RECORD"
}

@test "a missing file does not shift other files between shards" {
  # The shard is taken over the listed order, so a not-yet-present file on a
  # feature branch is the only thing that drops out.
  RUN_BATS_SHARD=2/3 run "$RUN_BATS" $(all_files) "$WORK/t/missing.bats"
  [ "$status" -eq 0 ]
  diff <(printf '%s\n' "$WORK/t/b.bats" "$WORK/t/e.bats") "$RECORD"
}

@test "a shard whose assigned files are all missing passes when another shard has files" {
  RUN_BATS_SHARD=2/2 run "$RUN_BATS" "$WORK/t/a.bats" "$WORK/t/missing.bats"
  [ "$status" -eq 0 ]
  [ ! -e "$RECORD" ]
}

@test "all listed files missing still fails" {
  RUN_BATS_SHARD=2/2 run "$RUN_BATS" "$WORK/t/m1.bats" "$WORK/t/m2.bats"
  [ "$status" -eq 1 ]
}

@test "a directory with no .bats files is not runnable: still fails" {
  mkdir "$WORK/empty"
  run "$RUN_BATS" "$WORK/empty"
  [ "$status" -eq 1 ]
  RUN_BATS_SHARD=2/2 run "$RUN_BATS" "$WORK/t/m1.bats" "$WORK/empty"
  [ "$status" -eq 1 ]
}

@test "an empty shard passes with a notice and does not call bats" {
  RUN_BATS_SHARD=3/3 run "$RUN_BATS" "$WORK/t/a.bats" "$WORK/t/b.bats"
  [ "$status" -eq 0 ]
  [ ! -e "$RECORD" ]
  [[ "$output" == *"no test files in shard 3/3"* ]]
}

@test "a malformed shard spec is a usage error" {
  for spec in 0/3 4/3 x/3 3 1/0 "1/3/4" ""; do
    RUN_BATS_SHARD="$spec" run "$RUN_BATS" $(all_files)
    if [[ -z "$spec" ]]; then
      [ "$status" -eq 0 ]  # empty means "no sharding"
    else
      [ "$status" -eq 2 ]
      [[ "$output" == *"RUN_BATS_SHARD"* ]]
    fi
  done
}

# ── outcome reporting ────────────────────────────────────────────────────────

@test "a passing run writes a 'passed' summary with the wall time" {
  RUN_BATS_SHARD=1/2 run "$RUN_BATS" $(all_files)
  [ "$status" -eq 0 ]
  grep -q 'passed' "$GITHUB_STEP_SUMMARY"
  grep -q 'shard 1/2' "$GITHUB_STEP_SUMMARY"
  grep -Eq 'wall time [0-9]+s' "$GITHUB_STEP_SUMMARY"
}

@test "a test failure keeps bats' exit status and is summarised as a failure, not a timeout" {
  STUB_EXIT=1 run "$RUN_BATS" $(all_files)
  [ "$status" -eq 1 ]
  grep -q 'test failure' "$GITHUB_STEP_SUMMARY"
  ! grep -qi 'timed out' "$GITHUB_STEP_SUMMARY" || false
}

@test "exceeding RUN_BATS_TIMEOUT exits 124 and reads as a timeout, not a test failure" {
  STUB_SLEEP=30 RUN_BATS_TIMEOUT=1 run "$RUN_BATS" $(all_files)
  [ "$status" -eq 124 ]
  grep -qi 'timed out' "$GITHUB_STEP_SUMMARY"
  grep -q 'not a test failure' "$GITHUB_STEP_SUMMARY"
  [[ "$output" == *"::error"*"timed out"* ]]
}

@test "a run inside RUN_BATS_TIMEOUT is unaffected by the budget" {
  RUN_BATS_TIMEOUT=60 run "$RUN_BATS" $(all_files)
  [ "$status" -eq 0 ]
  diff <(all_files) "$RECORD"
  grep -q 'passed' "$GITHUB_STEP_SUMMARY"
}

@test "a non-numeric RUN_BATS_TIMEOUT is a usage error" {
  RUN_BATS_TIMEOUT=soon run "$RUN_BATS" $(all_files)
  [ "$status" -eq 2 ]
  [[ "$output" == *"RUN_BATS_TIMEOUT"* ]]
}

@test "without GITHUB_STEP_SUMMARY the script still runs" {
  unset GITHUB_STEP_SUMMARY
  run "$RUN_BATS" $(all_files)
  [ "$status" -eq 0 ]
}

# ── lint.yml wiring ──────────────────────────────────────────────────────────

_bats_job() {
  EXPR="$1" LINT_YML="$LINT_YML" python3 - <<'PY'
import os, yaml
with open(os.environ["LINT_YML"], encoding="utf-8") as fh:
    job = yaml.safe_load(fh)["jobs"]["bats"]
print(eval(os.environ["EXPR"]))
PY
}

@test "lint.yml: the bats job is a fail-fast-off matrix over shards 1..n" {
  if (( ! HAS_PYYAML )); then skip "python3-yaml is not installed"; fi
  run _bats_job "job['strategy']['fail-fast']"
  [ "$output" = "False" ]
  run _bats_job "sorted(job['strategy']['matrix']['shard']) == list(range(1, len(job['strategy']['matrix']['shard']) + 1)) and len(job['strategy']['matrix']['shard']) > 1"
  [ "$output" = "True" ]
  # The denominator in RUN_BATS_SHARD must match the matrix size, or files drop out.
  run _bats_job "all(s['env']['RUN_BATS_SHARD'].endswith('/%d' % len(job['strategy']['matrix']['shard'])) for s in job['steps'] if 'run-bats.sh' in s.get('run', ''))"
  [ "$output" = "True" ]
}

@test "lint.yml: the test step passes the shard and a budget below the job limit" {
  if (( ! HAS_PYYAML )); then skip "python3-yaml is not installed"; fi
  run _bats_job "[s['env']['RUN_BATS_SHARD'] for s in job['steps'] if 'run-bats.sh' in s.get('run', '')]"
  [[ "$output" == *'matrix.shard'* ]]
  run _bats_job "all(int(s['env']['RUN_BATS_TIMEOUT']) < job['timeout-minutes'] * 60 for s in job['steps'] if 'run-bats.sh' in s.get('run', ''))"
  [ "$output" = "True" ]
}

@test "lint.yml: a cancelled bats job writes a timeout summary, not a test failure" {
  if (( ! HAS_PYYAML )); then skip "python3-yaml is not installed"; fi
  run _bats_job "[s.get('run', '') for s in job['steps'] if 'cancelled()' in str(s.get('if', ''))]"
  [[ "$output" == *'GITHUB_STEP_SUMMARY'* ]]
  [[ "$output" == *'not a test failure'* ]]
}

@test "lint.yml: this suite is wired into the bats job" {
  grep -q 'tests/test_run_bats.bats' "$LINT_YML"
}
