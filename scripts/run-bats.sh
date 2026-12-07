#!/usr/bin/env bash
set -euo pipefail
# run-bats.sh — resilient wrapper around `bats` for the lint.yml `bats` job.
#
# Plain `bats <file> ...` aborts the whole run (executing zero tests) the moment
# one listed path is missing — so a single not-yet-present test file on a feature
# branch turns the entire CI job red with no test signal at all.
#
# This wrapper instead runs every listed file that exists, emits a GitHub
# `::warning::` annotation for any that is missing, and fails only when a real
# test fails or when none of the listed files exist.
#
# Usage: run-bats.sh <test-file> [<test-file> ...]
#
# Environment (both optional; #2676):
#   RUN_BATS_SHARD=k/n    run only shard k of n (1 <= k <= n). Listed arguments
#                         are dealt round-robin in the order given: argument i
#                         (1-based) goes to shard ((i-1) mod n)+1. A directory
#                         argument is one unit. Sharding is done on the listed
#                         order, before missing files are dropped, so a missing
#                         file never moves other files between shards. An empty
#                         shard passes with a notice.
#   RUN_BATS_TIMEOUT=<s>  wall-clock budget in seconds. Past it, bats is killed
#                         and the run is reported as TIMED OUT (not a test
#                         failure) in an ::error:: annotation and the step
#                         summary; exit status 124. Set it below the job's
#                         timeout-minutes so the script reports before GitHub
#                         cancels the job.
#
# When GITHUB_STEP_SUMMARY is set, one line with the outcome (passed / test
# failure / timed out) and the wall time is appended to it.

if [[ "$#" -eq 0 ]]; then
  echo "run-bats: no test files given" >&2
  exit 2
fi

shard_k=1
shard_n=1
shard_label="all files"
if [[ -n "${RUN_BATS_SHARD:-}" ]]; then
  if [[ ! "$RUN_BATS_SHARD" =~ ^([0-9]+)/([0-9]+)$ ]]; then
    echo "run-bats: RUN_BATS_SHARD must be k/n, got '$RUN_BATS_SHARD'" >&2
    exit 2
  fi
  shard_k=$((10#${BASH_REMATCH[1]}))
  shard_n=$((10#${BASH_REMATCH[2]}))
  if (( shard_n < 1 || shard_k < 1 || shard_k > shard_n )); then
    echo "run-bats: RUN_BATS_SHARD needs 1 <= k <= n, got '$RUN_BATS_SHARD'" >&2
    exit 2
  fi
  shard_label="shard $shard_k/$shard_n"
fi

budget=""
if [[ -n "${RUN_BATS_TIMEOUT:-}" ]]; then
  if [[ ! "$RUN_BATS_TIMEOUT" =~ ^[1-9][0-9]*$ ]]; then
    echo "run-bats: RUN_BATS_TIMEOUT must be a positive number of seconds, got '$RUN_BATS_TIMEOUT'" >&2
    exit 2
  fi
  budget="$RUN_BATS_TIMEOUT"
fi

summary() {
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '%s\n' "$1" >> "$GITHUB_STEP_SUMMARY"
  fi
}

present_tmp="$(mktemp)"
trap 'rm -f "$present_tmp"' EXIT
listed=0
idx=0
for f in "$@"; do
  idx=$((idx + 1))
  if (( (idx - 1) % shard_n + 1 != shard_k )); then
    continue
  fi
  listed=$((listed + 1))
  if [[ -f "$f" ]]; then
    printf '%s\n' "$f" >> "$present_tmp"
  elif [[ -d "$f" ]]; then
    # Expand directory to find .bats files within it
    find "$f" -type f -name "*.bats" -print | sort >> "$present_tmp"
  else
    echo "::warning::run-bats: test file '$f' not found — skipping" >&2
  fi
done

if [[ ! -s "$present_tmp" ]]; then
  if (( listed == 0 )); then
    echo "::notice::run-bats: no test files in $shard_label (only $# listed) — nothing to run"
    summary "bats ($shard_label): no test files in this shard — nothing to run."
    exit 0
  fi
  # This shard's files are all missing. Fail only when no listed file exists at
  # all; if another shard can run tests, a missing file here is just a warning.
  any_present=0
  for f in "$@"; do
    if [[ -f "$f" ]]; then any_present=1; break; fi
    if [[ -d "$f" ]] && [[ -n "$(find "$f" -type f -name '*.bats' -print -quit)" ]]; then
      any_present=1; break
    fi
  done
  if (( any_present )); then
    echo "::notice::run-bats: every file assigned to $shard_label is missing — nothing to run here" >&2
    summary "bats ($shard_label): every assigned file is missing — nothing to run."
    exit 0
  fi
  echo "run-bats: no test files exist out of $listed listed ($shard_label) — nothing to run" >&2
  exit 1
fi

set --
while IFS= read -r file; do
  set -- "$@" "$file"
done < "$present_tmp"
echo "run-bats: $shard_label — running $# file(s)"

start=$SECONDS
status=0
if [[ -n "$budget" ]]; then
  if command -v timeout >/dev/null 2>&1; then
    # Not --foreground: timeout signals its whole process group, so the bats
    # children die too. -k escalates to SIGKILL if TERM is ignored.
    timeout -k 30 "$budget" bats "$@" || status=$?
  else
    echo "::warning::run-bats: RUN_BATS_TIMEOUT set but 'timeout' is not installed — running without a budget" >&2
    budget=""
    bats "$@" || status=$?
  fi
else
  bats "$@" || status=$?
fi
elapsed=$((SECONDS - start))

# 124 is timeout's own "deadline fired" status. 137 (SIGKILL) is a confirmed
# timeout only when the budget had elapsed; otherwise something else killed bats.
if [[ -n "$budget" ]] && { (( status == 124 )) || (( status == 137 && elapsed >= budget )); }; then
  echo "::error title=bats timed out::run-bats: $shard_label timed out after ${elapsed}s (budget ${budget}s) — this is a timeout, not a test failure; tests after the cut-off did not run"
  summary "bats ($shard_label): **timed out** after ${elapsed}s (budget ${budget}s) — not a test failure. Tests after the cut-off did not run; shard the suite further or raise the budget."
  exit 124
fi
if (( status == 0 )); then
  summary "bats ($shard_label): passed — $# file(s), wall time ${elapsed}s."
else
  summary "bats ($shard_label): **test failure** (bats exit $status) — $# file(s), wall time ${elapsed}s."
fi
exit "$status"
