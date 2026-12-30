# shellcheck shell=bash
# scripts/lib/advisory-reads.sh — pr-review's advisory reads (#3089, epic #3083,
# ADR-0026): two other model families read the PR between triage and the review model.
# This file decides whether to ask, gathers what scripts/advisory/advise.py needs, and
# records what came of it. It tells the review nothing.
#
# Env (the "Review each PR" step of .github/workflows/pr-review.yml):
#   PR_REVIEW_ADVISORY_READS  off (default), shadow or on. `on` does what `shadow` does
#                             until #3093 gives the Results to the review model.
#   ADVISORY_READS_DIR        where the Results go, uploaded as the artifact
#                             `advisory-reads`: <owner>/<repo>/<number>/<head sha>/. It
#                             must be out of the model user's reach, so never under
#                             /tmp/cascade; the workflow uses the runner's temp directory.
#   ADVISORY_AZURE_KEY, ADVISORY_BEDROCK_KEY   given to advise.py and to nothing else.
#   PR_REVIEW_ADVISORY_DAY_USD   replaces ceiling_usd_per_day of config/advisory-readers.json
#                             when not empty (#3090).
#   PR_REVIEW_DEADLINE_EPOCH  when the job times out, in epoch seconds (#3147). Without it, or
#                             too close to it, no reader is asked.
#   GITHUB_REPOSITORY         where the run's artifacts are, which hold the day's spend.
#
# Sourced by review-one-pr.sh after engine.sh (emit_token_record, DEEP_TIMEOUT_SEC) and
# deep-specialist.sh (classify_triage_type). Defines functions only.

_ADVISORY_READS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# advise.py ends by itself within 25 minutes (WHOLE + GRACE there, 1485 s). This is the
# stop for one that does not.
ADVISORY_READS_TIMEOUT_SEC="${ADVISORY_READS_TIMEOUT_SEC:-1560}"
# The same for day_spend.py, whose requests share 180 s (WHOLE there).
ADVISORY_DAY_TIMEOUT_SEC="${ADVISORY_DAY_TIMEOUT_SEC:-210}"
# Kept free beside the reads' limit and the review model's (#3147): day_spend.py's limit, the
# seconds each `timeout` waits before it kills (10, 10 and engine.sh's 30), and 40 to post.
_ADVISORY_TIME_MARGIN_SEC=300

# advisory_reads_init — settle the mode, and take this feature's variables out of the
# environment: no process this shell starts (a model CLI, gh, the posting script) sees
# them. They stay readable here, where a verdict is checked for a key's value.
advisory_reads_init() {
  export -n ADVISORY_AZURE_KEY ADVISORY_BEDROCK_KEY PR_REVIEW_ADVISORY_READS ADVISORY_READS_DIR \
    PR_REVIEW_ADVISORY_DAY_USD PR_REVIEW_DEADLINE_EPOCH
  case "${PR_REVIEW_ADVISORY_READS:-off}" in
    off | shadow | on) ;;
    *)
      echo "::warning::PR_REVIEW_ADVISORY_READS is not off, shadow or on — no advisory read is made"
      PR_REVIEW_ADVISORY_READS=off
      ;;
  esac
}

advisory_reads_enabled() { [[ "${PR_REVIEW_ADVISORY_READS:-off}" != "off" ]]; }

# _advisory_time_allows — whether the reads, and then the review, both fit before the job's
#   deadline (#3147). If not, it says why. run_agentic gives the single and the deep path's
#   model the same limit, DEEP_TIMEOUT_SEC.
_advisory_time_allows() {
  local deadline="${PR_REVIEW_DEADLINE_EPOCH:-}" left needed
  # 12 digits at most, so that the arithmetic cannot overflow.
  if [[ ! "$deadline" =~ ^[0-9]{1,12}$ ]]; then
    echo "    [advisory] the job's deadline is not known — no read"
    return 1
  fi
  left=$((10#$deadline - $(date +%s)))
  needed=$((ADVISORY_READS_TIMEOUT_SEC + ${DEEP_TIMEOUT_SEC:-2400} + _ADVISORY_TIME_MARGIN_SEC))
  if [[ "$left" -lt "$needed" ]]; then
    echo "    [advisory] too little time left in the job: $left s, and $needed s are needed — no read"
    return 1
  fi
}

# advisory_reads_run <pr_url> <head_sha> <base_ref> <triage_json> <diff_file>
#   Ask the readers about one PR, once per head commit: an engine fallback runs
#   review-one-pr.sh again for the same PR, and must not pay for the reads twice.
#   A subshell, so nothing it sets, exports or exits with reaches the review. The caller
#   ignores its status.
advisory_reads_run() (
  local url="$1" sha="$2" base_ref="$3" triage="$4" diff="$5"
  local repo number out work ref path=deep effort=elsewhere day=unreadable rc=0

  advisory_reads_enabled || exit 0
  if [[ -z "${ADVISORY_READS_DIR:-}" ]]; then
    echo "    [advisory] ADVISORY_READS_DIR is not set — no read"
    exit 0
  fi
  if [[ ! "$url" =~ ^https://github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)/pull/([0-9]+)$ ]]; then
    echo "    [advisory] not a pull request URL — no read"
    exit 0
  fi
  repo="${BASH_REMATCH[1]}" number="${BASH_REMATCH[2]}"
  out="$ADVISORY_READS_DIR/$repo/$number/$sha"
  if [[ -e "$out" ]]; then
    echo "    [advisory] already asked about this commit — no second read"
    exit 0
  fi
  if ! grep -q '^diff --git ' "$diff" 2>/dev/null; then
    echo "    [advisory] no diff to send — no read"
    exit 0
  fi
  _advisory_time_allows || exit 0
  # Only a public repository's diff goes to the readers' vendors. A visibility that
  # cannot be read is not public.
  if [[ "$(gh api "repos/$repo" --jq .visibility 2>/dev/null </dev/null)" != "public" ]]; then
    echo "    [advisory] $repo is not known to be public — no read"
    exit 0
  fi

  umask 077
  work="$(mktemp -d)" || exit 0
  trap 'rm -rf "$work"' EXIT
  if ! mkdir -p "$out" 2>/dev/null; then
    echo "::warning::[advisory] could not make the Results directory — no read"
    exit 0
  fi

  # The base branch's rules, never the PR's own. gh prints GitHub's error body on a
  # failure, so a failed fetch leaves no file; advise.py takes an absent one as no rules.
  ref="$(jq -rn --arg ref "$base_ref" '$ref | @uri')"
  gh api "repos/$repo/contents/AGENTS.md?ref=$ref" -H "Accept: application/vnd.github.raw+json" \
    > "$work/rules" 2>/dev/null </dev/null || rm -f "$work/rules"

  # The same test review-one-pr.sh picks its path by.
  if [[ "$(jq -r '.escalate' <<< "$triage" 2>/dev/null)" = "false" ]]; then path=single; fi
  if [[ "$(jq -r '.risk' <<< "$triage" 2>/dev/null)" = "HIGH" ]] \
     || [[ "$(classify_triage_type "$triage")" = "security" ]]; then
    effort=critical
  fi

  echo "    [advisory] mode=$PR_REVIEW_ADVISORY_READS path=$path effort=$effort"
  # What is left of the day's ceiling (#3090), before the keys are exported. With no key
  # nobody is asked, so the fleet's API budget is not spent on it.
  if [[ -n "${ADVISORY_AZURE_KEY:-}${ADVISORY_BEDROCK_KEY:-}" ]]; then
    day="$(timeout --kill-after=10 "$ADVISORY_DAY_TIMEOUT_SEC" \
      python3 "$_ADVISORY_READS_LIB_DIR/../advisory/day_spend.py" --repo="${GITHUB_REPOSITORY:-}" \
      --reads="$ADVISORY_READS_DIR" --ceiling="${PR_REVIEW_ADVISORY_DAY_USD:-}" </dev/null)" || day=unreadable
  fi
  export ADVISORY_AZURE_KEY ADVISORY_BEDROCK_KEY # this subshell's children only
  timeout --kill-after=10 "$ADVISORY_READS_TIMEOUT_SEC" \
    python3 "$_ADVISORY_READS_LIB_DIR/../advisory/advise.py" --path "$path" --effort "$effort" \
    --rules "$work/rules" --diff "$diff" --out "$out" --day-left="$day" </dev/null || rc=$?
  export -n ADVISORY_AZURE_KEY ADVISORY_BEDROCK_KEY
  if [[ "$rc" -ne 0 ]]; then
    echo "::warning::[advisory] advise.py exited $rc — the review goes on without the reads"
  fi
  _advisory_reads_record "$out" "$url"
)

# _advisory_reads_record <results_dir> <context> — one token record for each read that
# was asked. A count the vendor did not give is 0 here and null in the Result, and
# cost.json holds what such a read may have cost. advise.py writes cost.json before it
# asks, so without that file nothing was asked.
_advisory_reads_record() {
  local dir="$1" context="$2" result row engine model input output ms outcome
  for result in "$dir"/advice.*.json; do
    [[ -f "$result" ]] || continue
    # No field may be empty: read folds two tabs into one.
    row="$(jq -r --slurpfile cost "$dir/cost.json" '
      select(.usage.asks > 0)
      | [$cost[0].readers[.reader].family // "unknown", .model // "unknown", .usage.input_tokens // 0, .usage.output_tokens // 0,
         ((.usage.seconds // 0) * 1000 | floor), if .status == "completed" then "ok" else .reason // "unknown" end]
      | @tsv' "$result" 2>/dev/null)" || continue
    [[ -n "$row" ]] || continue
    IFS=$'\t' read -r engine model input output ms outcome <<< "$row"
    emit_token_record "${TOKEN_WORKFLOW:-pr-review}" advisory "$engine" "$model" \
      "$input" 0 "$output" "$context" 0 "$ms" "" "$outcome" || true
  done
}
