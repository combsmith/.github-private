#!/usr/bin/env bash
set -euo pipefail
# otel-daily-surge.sh: the daily surge check over unsettled data (#3042, part of
# #2882, epic #2703). Run by .github/workflows/otel-daily-surge.yml.
#
# The day checked is the newest day the daily Parquet conversion has written,
# at most yesterday (UTC). The workflow runs when a scheduled conversion
# succeeds (workflow_run), and again late in the day by cron as a fallback; a
# second run for one day changes nothing it already wrote. Two checks, each
# able to file without the other:
#   personas      runs and list-price cost against the trailing 14-day median,
#                 from ONE Athena query (otel/athena/queries/daily-surge.sql)
#   runner queue  median and p90 of the time jobs waited for a runner, from the
#                 Actions API
# Logic: scripts/otel/daily_surge.py. Thresholds: `daily_surge` in
# otel/anomaly-thresholds.json. See otel/athena/README.md ("Daily surge check").
#
# Usage:
#   otel-daily-surge.sh build <dir>     collect and check into <dir>/surge.json;
#                                       stdout is the step summary
#   otel-daily-surge.sh publish <dir>   open or update the issues in it
#
# Environment (names only; this repository is public):
#   SURGE_DRY_RUN       "false" to act; anything else is a dry run (the default):
#                       build makes no AWS or API call, publish writes nothing.
#                       publish is also dry on any pull_request* event.
#   SURGE_ATHENA_LIVE   "true" when AWS credentials are in the environment;
#                       otherwise the persona check is skipped, and says so
#   SURGE_AWS_OUTCOME   outcome of the AWS role step ("failure" is reported as such)
#   SURGE_CONVERTED_AT  start time (ISO 8601, UTC) of the Parquet run that
#                       triggered this one. That run wrote event dates up to the
#                       day before it started, so the day checked is that day,
#                       and never later than TODAY-1. Unset: TODAY-1.
#   SURGE_INPUT_DIR     read daily-surge.csv, queue-jobs.jsonl and
#                       public-repos.txt from here instead (tests, by hand)
#   GITHUB_REPOSITORY   the repository sampled and the one issues are opened in
#                       (labelled otel-surge, as sub-issues of parent_issue)
#   GH_TOKEN            build: actions: read; publish: issues: write
#   ANOMALY_TODAY, OTEL_ATHENA_WORKGROUP, ATHENA_*: as in otel-anomaly-report.sh
#
# Exit codes: 0 done; 1 the query or a gh write failed (what could be checked or
# filed still was); 2 bad input or a required tool is missing.

# The Athena client, the scrubber, TODAY and ensure_label are the weekly report's.
# shellcheck source=scripts/otel-anomaly-report.sh
source "$(dirname "${BASH_SOURCE[0]}")/otel-anomaly-report.sh"

SURGE_PY="${SCRIPT_DIR}/otel/daily_surge.py"
# Runs asked for their jobs, per hour of the day: 24 list calls and at most 96
# job calls, well inside the job token's 1,000 calls an hour.
RUNS_PER_HOUR=4
HOURS_AT_ONCE=6

die() { printf 'otel-daily-surge: %s\n' "$*" >&2; exit 2; }

# Not the weekly job's otel-anomaly: that job lists its label 500 issues deep for
# its cooldown and duplicate checks, and these must not push its own out.
SURGE_LABEL="otel-surge"

DAY="$(date_add "$TODAY" -1)"
if [[ -n "${SURGE_CONVERTED_AT:-}" ]]; then
  CONVERTED_ON="${SURGE_CONVERTED_AT:0:10}"
  valid_date "$CONVERTED_ON" || die "SURGE_CONVERTED_AT must start with a real YYYY-MM-DD date"
  CONVERTED_ON="$(date_add "$CONVERTED_ON" -1)"
  [[ "$CONVERTED_ON" > "$DAY" ]] || DAY="$CONVERTED_ON"
fi
REPO="${GITHUB_REPOSITORY:-}"

# render_surge_query: daily-surge.sql with every `(current_date - INTERVAL '1'
# DAY)` replaced by DAY, so Athena's clock never decides the window.
DAY_TOKEN="(current_date - INTERVAL '1' DAY)"
render_surge_query() {
  local sql
  sql="$(render_query daily-surge)" || return 1
  [[ "$sql" == *"$DAY_TOKEN"* ]] \
    || { echo "otel-daily-surge: daily-surge.sql: no ${DAY_TOKEN} to replace with the day" >&2; return 1; }
  sql="${sql//"$DAY_TOKEN"/"DATE '${DAY}'"}"
  [[ "$sql" != *current_date* ]] \
    || { echo "otel-daily-surge: daily-surge.sql: a current_date is left after the day was filled in" >&2; return 1; }
  printf '%s\n' "$sql"
}

# sample_hour <hour> <file>: jobs of runs created in that hour of DAY, one JSON
# object per line, from runs spread evenly over the hour's newest 100. Runs that
# ended skipped or cancelled are passed over: most never asked for a runner. So
# are runs still pending or waiting: they wait on a concurrency group or an
# Environment, not on a runner. Each failed call adds a line to <file>.failed.
sample_hour() {
  local hour="$1" file="$2" runs ids id
  if ! runs="$(gh api "repos/${REPO}/actions/runs?per_page=100&created=${DAY}T${hour}:00:00Z..${DAY}T${hour}:59:59Z" 2>/dev/null)" \
      || ! ids="$(jq -r --argjson k "$RUNS_PER_HOUR" '
        [.workflow_runs[] | select(.conclusion != "skipped" and .conclusion != "cancelled"
          and .status != "pending" and .status != "waiting") | .id]
        | . as $a | length as $n
        | if $n <= $k then $a[] else (range($k) | $a[. * $n / $k | floor]) end' <<< "$runs" 2>/dev/null)"; then
    echo list >> "${file}.failed"
    return 0
  fi
  while IFS= read -r id; do
    [[ "$id" =~ ^[0-9]+$ ]] || continue
    gh api "repos/${REPO}/actions/runs/${id}/jobs?per_page=100" 2>/dev/null \
      | jq -c '.jobs[] | {status, runner_id, created_at, started_at}' >> "$file" 2>/dev/null \
      || echo jobs >> "${file}.failed"
  done <<< "$ids"
}

# collect_queue <file>: the whole day, HOURS_AT_ONCE hours at a time.
collect_queue() {
  local file="$1" hour tmp failed
  tmp="$(mktemp -d)"
  for hour in {00..23}; do
    sample_hour "$hour" "${tmp}/${hour}" &
    (( (10#$hour + 1) % HOURS_AT_ONCE != 0 )) || wait
  done
  wait
  find "$tmp" -type f ! -name '*.failed' -exec cat {} + > "$file"
  failed="$(find "$tmp" -type f -name '*.failed' -exec cat {} + | wc -l)"
  rm -rf "$tmp"
  if (( failed > 0 )); then
    echo "::warning title=OTel daily surge::$((failed)) Actions API calls failed; the queue sample is smaller" >&2
  fi
}

# collect_personas <dir>: the one query, into <dir>/daily-surge.csv.
collect_personas() {
  local dir="$1" sql
  if ! sql="$(render_surge_query)"; then
    Q_ERR="could not render the query"
    return 1
  fi
  run_query "$sql" || return 1
  if ! aws s3 cp "$Q_OUT" "${dir}/daily-surge.csv" --only-show-errors >/dev/null 2>&1; then
    rm -f "${dir}/daily-surge.csv"
    Q_ERR="could not download the result"
    return 1
  fi
  printf -- '- Athena: one query, scanned %s bytes\n' "$Q_BYTES"
}

surge_build() {
  local dir="${1:-}" rc=0 f
  [[ -n "$dir" ]] || die "usage: otel-daily-surge.sh build <dir>"
  printf '## OTel daily surge check\n\n- day checked: %s (UTC, unsettled)\n' "$DAY"
  if [[ "${SURGE_DRY_RUN:-true}" != false ]]; then
    render_surge_query >/dev/null || die "cannot render daily-surge.sql"
    printf -- '- **DRY-RUN**: would run `otel/athena/queries/daily-surge.sql` and sample the job queue times of the day; no AWS or API call is made\n'
    return 0
  fi
  [[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "GITHUB_REPOSITORY is not owner/repo"
  mkdir -p "$dir"
  if [[ -n "${SURGE_INPUT_DIR:-}" ]]; then
    [[ -d "$SURGE_INPUT_DIR" && -r "$SURGE_INPUT_DIR" ]] || die "SURGE_INPUT_DIR is not a readable directory: ${SURGE_INPUT_DIR}"
    [[ "$(cd "$SURGE_INPUT_DIR" && pwd -P)" != "$(cd "$dir" && pwd -P)" ]] \
      || die "SURGE_INPUT_DIR must differ from the build directory (it is cleaned first)"
  fi
  rm -f "${dir}/daily-surge.csv" "${dir}/queue-jobs.jsonl" "${dir}/public-repos.txt" "${dir}/surge.json"

  if [[ -n "${SURGE_INPUT_DIR:-}" ]]; then
    for f in daily-surge.csv queue-jobs.jsonl public-repos.txt; do
      [[ ! -f "${SURGE_INPUT_DIR}/${f}" ]] || cp "${SURGE_INPUT_DIR}/${f}" "${dir}/${f}"
    done
  else
    command -v gh >/dev/null 2>&1 || die "required tool missing: gh"
    collect_queue "${dir}/queue-jobs.jsonl"
    if [[ "${SURGE_ATHENA_LIVE:-false}" != true ]]; then
      if [[ "${SURGE_AWS_OUTCOME:-}" == failure ]]; then
        printf -- '- personas: FAILED: AWS authentication failed\n'
        echo "::error title=OTel daily surge::the persona check did not run: AWS authentication failed" >&2
        rc=1
      else
        printf -- '- personas: not checked: no AWS role is configured\n'
      fi
    elif ! collect_personas "$dir"; then
      printf -- '- personas: FAILED: %s\n' "$Q_ERR"
      echo "::error title=OTel daily surge::the persona check did not run: ${Q_ERR}" >&2
      rc=1
    # The org's public repositories now, so that a repository created this week
    # is named. Without the list, the one committed in cost-per-outcome.sql is used.
    elif ! gh api "orgs/${REPO%%/*}/repos?type=public&per_page=100" --paginate --jq '.[].full_name' \
        > "${dir}/public-repos.txt" 2>/dev/null; then
      rm -f "${dir}/public-repos.txt"
      echo "::warning title=OTel daily surge::could not list the public repositories; using the committed list" >&2
    fi
  fi

  python3 "$SURGE_PY" detect --dir "$dir" --day "$DAY" > "${dir}/surge.json.tmp"
  mv "${dir}/surge.json.tmp" "${dir}/surge.json"
  jq -r '.summary, "", "Over a threshold: " + ([.candidates[].key] | if . == [] then "none" else join(", ") end)' "${dir}/surge.json"
  if jq -e '.day_missing' "${dir}/surge.json" >/dev/null; then
    echo "::warning title=OTel daily surge::no telemetry rows for ${DAY}, so no persona was checked" >&2
  fi
  return "$rc"
}

surge_publish() {
  local dir="${1:-}" plan issues n i num url title parent rc=0
  [[ -n "$dir" && -s "${dir}/surge.json" ]] || die "publish: no surge.json in '${dir}'"
  [[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "GITHUB_REPOSITORY is not owner/repo"
  command -v gh >/dev/null 2>&1 || die "required tool missing: gh"
  plan="${dir}/surge-plan.json" issues="${dir}/surge-issues.json"
  # Any state: a closed issue is still this week's issue. Only the surge label:
  # one issue per persona a week stays far inside 500.
  gh issue list -R "$REPO" --label "$SURGE_LABEL" --state all --limit 500 --json number,state,body > "$issues" \
    || { echo "otel-daily-surge: could not list the ${SURGE_LABEL} issues" >&2; return 1; }
  python3 "$SURGE_PY" plan --surge "${dir}/surge.json" --issues "$issues" > "$plan"
  parent="$(jq -r '.parent_issue' "$plan")"
  [[ "$parent" =~ ^[0-9]+$ ]] || die "plan: parent_issue is not a number"

  printf '## OTel daily surge issues\n\n'
  if [[ "${SURGE_DRY_RUN:-true}" != false || "${GITHUB_EVENT_NAME:-}" == pull_request* ]]; then
    jq -r '(.create[] | "- would open: \(.title)"), (.update[] | "- would update #\(.number): \(.title)"),
      (.unchanged[] | "- unchanged: #\(.number)")' "$plan"
    return 0
  fi
  ensure_label "$REPO" "$SURGE_LABEL" D93F0B "OTel daily surge issue, unsettled data (#3042)"

  # A second run for the same day (the cron fallback after the conversion's
  # trigger) finds the same body: no write.
  jq -r '.unchanged[] | "- unchanged: #\(.number)"' "$plan"
  n="$(jq '.update | length' "$plan")"
  for ((i = 0; i < n; i++)); do
    num="$(jq -r ".update[$i].number" "$plan")"
    jq -r ".update[$i].body" "$plan" > "${dir}/surge-body.md"
    if gh issue edit "$num" -R "$REPO" --body-file "${dir}/surge-body.md" >/dev/null; then
      printf -- '- updated #%s\n' "$num"
    else
      echo "::error title=OTel daily surge::could not update #${num}" >&2
      rc=1
    fi
  done
  n="$(jq '.create | length' "$plan")"
  for ((i = 0; i < n; i++)); do
    title="$(jq -r ".create[$i].title" "$plan")"
    jq -r ".create[$i].body" "$plan" > "${dir}/surge-body.md"
    if ! url="$(gh issue create -R "$REPO" --title "$title" --label "$SURGE_LABEL" --body-file "${dir}/surge-body.md")" \
        || [[ ! "${url##*/}" =~ ^[0-9]+$ ]]; then
      echo "::error title=OTel daily surge::could not open: ${title}" >&2
      rc=1
      continue
    fi
    num="${url##*/}"
    printf -- '- opened #%s: %s\n' "$num" "$title"
    # Under the OTel anomaly parent, beside the weekly job's investigations.
    if ! link_sub_issue "$REPO" "$parent" "$num"; then
      echo "::warning title=OTel daily surge::#${num} could not be added as a sub-issue of #${parent}" >&2
      rc=1
    fi
  done
  return "$rc"
}

case "${1:-}" in
  build) shift; surge_build "$@" ;;
  publish) shift; surge_publish "$@" ;;
  *) die "usage: otel-daily-surge.sh build <dir> | publish <dir>" ;;
esac
