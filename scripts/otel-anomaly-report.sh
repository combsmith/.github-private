#!/usr/bin/env bash
set -euo pipefail
# otel-anomaly-report.sh: the weekly OTel anomaly report (#2889, part of #2882,
# epic #2703). Run by .github/workflows/otel-anomaly-report.yml.
#
# Runs the five #2882 analyses over the 14 newest settled days and renders one
# report (scripts/otel/anomaly_report.py), then opens or updates the week's
# issue. See otel/athena/README.md ("Weekly anomaly report").
#
#   run-features.sql (#2883)          the runs; cut to the window
#   run-outliers-mad.sql (#2884)      window_days widened from 14 to 21 so it
#                                     covers the window, then filtered to it
#   persona-daily-series.sql (#2885)  then scripts/otel/changepoints.py
#   tool-loops.sql (#2886)
#   cost-per-outcome.sql (#2887)
#   run_anomalies.py (#2888)          over the windowed run features
#
# The window: a run is settled once its newest partition is older than the
# 7-day rewrite window (run-features `unsettled`), so the 14 newest settled
# first-event days are TODAY-21 .. TODAY-8. The title date is the Monday of
# TODAY's ISO week, so every run in one week updates the same issue.
#
# Usage:
#   otel-anomaly-report.sh window           print "START END WEEK"
#   otel-anomaly-report.sh build <dir>      collect, analyse and render into
#                                           <dir>/report.md and <dir>/title;
#                                           stdout is the step summary
#   otel-anomaly-report.sh publish <dir>    open the week's issue, or update it
#
# The build also writes the week's change-point and Isolation Forest results as
# <dir>/anomaly-results.csv (#2907). A live build stores it as the run_date=TODAY
# partition of otel_agent.anomaly_results (otel/athena/ddl/60-anomaly_results.sql):
#   s3://<bucket>/parquet/anomaly_results/run_date=TODAY/anomaly_results.csv
# It uploads that one fixed key, then deletes every other object in the
# partition, so a rerun for the same run_date replaces it and never appends.
# The bucket is the one the workgroup's enforced result location names; it is
# never printed. Not stored when either analysis did not run (an earlier
# partition for the same day is kept).
#
# Modes of build:
#   live      ANOMALY_DRY_RUN=false: the five queries in the Athena workgroup
#             (AWS credentials in the environment: the workflow's role,
#             otel-anomaly-report). Results are read from the query's own
#             output location; the bucket is never named here.
#   offline   ANOMALY_INPUT_DIR=<dir> holding the five query results as CSV
#             (run-features.csv, run-outliers-mad.csv, persona-daily-series.csv,
#             tool-loops.csv, cost-per-outcome.csv; downloaded from the console,
#             or test fixtures). It may also hold a precomputed iforest.tsv or
#             changepoints.tsv. No AWS call.
#   dry-run   otherwise (the default): print the window and the queries; no AWS
#             call and no report.
#
# Environment (names only; this repository is public):
#   ANOMALY_DRY_RUN        "false" for live; anything else is dry-run (default true)
#   ANOMALY_INPUT_DIR      offline input directory (see above)
#   ANOMALY_TODAY          YYYY-MM-DD, the current UTC date (tests)
#   OTEL_ATHENA_WORKGROUP  default otel-report (otel/aws/foundation.yaml AnomalyReportWorkGroup)
#   ATHENA_POLL_SECONDS    seconds between status polls (default 5)
#   ATHENA_MAX_POLLS       polls before a query is stopped (default 180)
#   GITHUB_REPOSITORY      publish: the repository the issue is opened in
#   GH_TOKEN               publish: a token with issues: write
#
# Exit codes: 0 report built (an analysis that failed is "not run" in it), or
# dry-run, or published; 1 run-features failed (no report) or a gh call failed;
# 2 bad input or a required tool is missing.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
QUERY_DIR="${REPO_ROOT}/otel/athena/queries"
PRICING_FILE="${REPO_ROOT}/otel/athena/pricing.tsv"
REPORT_PY="${SCRIPT_DIR}/otel/anomaly_report.py"
LABEL="otel-anomaly-report"
QUERIES=(run-features run-outliers-mad persona-daily-series tool-loops cost-per-outcome)
MAD_WINDOW_DAYS=21
IFOREST_TOP=5
MIB=1048576
RESULTS_PREFIX="parquet/anomaly_results"
RESULTS_OBJECT="anomaly_results.csv"

WORKGROUP="${OTEL_ATHENA_WORKGROUP:-otel-report}"
POLL="${ATHENA_POLL_SECONDS:-5}"
MAX_POLLS="${ATHENA_MAX_POLLS:-180}"

die() { printf 'otel-anomaly-report: %s\n' "$*" >&2; exit 2; }

for tool in jq awk date python3; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool missing: $tool"
done

valid_date() {
  [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
  [[ "$(date -u -d "$1" +%F 2>/dev/null)" == "$1" ]]
}
date_add() { date -u -d "$1 $2 days" +%F; }

[[ "$POLL" =~ ^[0-9]{1,3}$ ]] || die "ATHENA_POLL_SECONDS must be a number of seconds"
[[ "$MAX_POLLS" =~ ^[0-9]{1,5}$ ]] || die "ATHENA_MAX_POLLS must be at least 1"
MAX_POLLS=$((10#$MAX_POLLS))
(( MAX_POLLS >= 1 )) || die "ATHENA_MAX_POLLS must be at least 1"
[[ "$WORKGROUP" =~ ^[A-Za-z0-9._-]{1,128}$ ]] || die "OTEL_ATHENA_WORKGROUP is not a workgroup name"

TODAY="${ANOMALY_TODAY:-$(date -u +%F)}"
valid_date "$TODAY" || die "ANOMALY_TODAY must be a real YYYY-MM-DD date"
START_DATE="$(date_add "$TODAY" -21)"
END_DATE="$(date_add "$TODAY" -8)"
# Monday of TODAY's ISO week (%u: 1 = Monday .. 7 = Sunday)
WEEK_DATE="$(date_add "$TODAY" "-$(( $(date -u -d "$TODAY" +%u) - 1 ))")"
TITLE="OTel anomaly report ${WEEK_DATE}"

# scrub_aws <text>: the step summary and the report are public, and an AWS error
# can carry an account ID, an ARN or an S3 URI.
scrub_aws() {
  sed -E 's/[0-9]{12}/<acct>/g; s#arn:aws[a-z-]*:[^ "]+#<arn>#g; s#s3://[^ "]+#s3://<bucket>/...#g; s#otel-agent-telemetry-[A-Za-z0-9-]+#<bucket>#g' <<< "$1"
}

# render_query <name>: the saved query, rendered by otel-parquet.sh (comments
# removed; these queries have no placeholder). run-outliers-mad gets its window
# widened, and fails if the params line is not where it is expected.
render_query() {
  local name="$1" sql
  sql="$(bash "${SCRIPT_DIR}/otel-parquet.sh" render "${QUERY_DIR}/${name}.sql")" || return 1
  if [[ "$name" == run-outliers-mad ]]; then
    [[ "$sql" == *"SELECT 14 AS window_days"* ]] || {
      printf 'otel-anomaly-report: run-outliers-mad.sql: no "SELECT 14 AS window_days" to widen\n' >&2
      return 1
    }
    sql="${sql//"SELECT 14 AS window_days"/"SELECT ${MAD_WINDOW_DAYS} AS window_days"}"
  fi
  printf '%s\n' "$sql"
}

# ---------------------------------------------------------------------------
# Athena (live only)
# ---------------------------------------------------------------------------

Q_ID="" Q_ERR="" Q_BYTES=0 Q_OUT=""
# The telemetry bucket, taken from the first query's result location (#2907).
RESULTS_BUCKET=""

stop_inflight() {
  local id="$Q_ID"
  [[ -n "$id" ]] || return 0
  Q_ID=""
  aws athena stop-query-execution --query-execution-id "$id" >/dev/null 2>&1 || true
}
trap stop_inflight EXIT
trap 'stop_inflight; exit 143' INT TERM

# run_query <sql>: start it in the workgroup and wait. On success sets Q_BYTES
# and Q_OUT (the result's S3 location; never printed). On failure sets Q_ERR.
run_query() {
  local sql="$1" id out state polls=0
  Q_BYTES=0 Q_ERR="" Q_OUT=""
  if ! id="$(aws athena start-query-execution --work-group "$WORKGROUP" \
      --query-string "$sql" --query QueryExecutionId --output text 2>&1)" \
      || [[ ! "$id" =~ ^[A-Za-z0-9-]{1,128}$ ]]; then
    Q_ERR="could not start the query: $(scrub_aws "${id:0:300}")"
    return 1
  fi
  Q_ID="$id"
  while :; do
    out="$(aws athena get-query-execution --query-execution-id "$id" --output json 2>/dev/null)" || out=""
    state="$(jq -r '.QueryExecution.Status.State // empty' <<< "$out" 2>/dev/null || true)"
    case "$state" in
      SUCCEEDED)
        Q_ID=""
        Q_BYTES="$(jq -r '.QueryExecution.Statistics.DataScannedInBytes // 0' <<< "$out")"
        [[ "$Q_BYTES" =~ ^[0-9]+$ ]] || Q_BYTES=0
        Q_OUT="$(jq -r '.QueryExecution.ResultConfiguration.OutputLocation // empty' <<< "$out")"
        # Athena may report the S3 prefix rather than the object: the result
        # is then <prefix>/<query execution id>.csv.
        if [[ "$Q_OUT" =~ ^s3://[^[:space:]]+$ && ! "$Q_OUT" =~ \.csv$ ]]; then
          Q_OUT="${Q_OUT%/}/${id}.csv"
        fi
        if [[ ! "$Q_OUT" =~ ^s3://[^[:space:]]+\.csv$ ]]; then
          Q_ERR="no result location"
          return 1
        fi
        return 0 ;;
      FAILED|CANCELLED)
        Q_ID=""
        Q_ERR="${state}: $(scrub_aws "$(jq -r '.QueryExecution.Status.StateChangeReason // "no reason given"' <<< "$out" | head -c 300)")"
        return 1 ;;
    esac
    polls=$((polls + 1))
    if (( polls >= MAX_POLLS )); then
      stop_inflight
      Q_ERR="timed out after ${polls} polls"
      return 1
    fi
    sleep "$POLL"
  done
}

# bucket_of <s3 uri>: its bucket, or nothing when it is not a valid bucket name.
bucket_of() {
  local b="${1#s3://}"
  b="${b%%/*}"
  if [[ "$b" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]]; then
    printf '%s' "$b"
  fi
}

# store_results <dir>: the week's anomaly-results.csv replaces the run_date
# partition (#2907). Upload to the fixed key first, then delete the rest of the
# partition: a failed upload deletes nothing. Never fails the build.
store_results() {
  local dir="$1" file="${1}/anomaly-results.csv" part name rows
  for name in changepoints iforest; do
    if [[ -f "${dir}/${name}.error" ]]; then
      printf -- '- anomaly_results: not stored: %s did not run, so run_date=%s is left as it was\n' "$name" "$TODAY"
      return 0
    fi
  done
  if [[ ! -s "$file" ]]; then
    printf -- '- anomaly_results: not stored: no results file\n'
    return 0
  fi
  if [[ -z "$RESULTS_BUCKET" ]]; then
    printf -- '- anomaly_results: not stored: no query result location to take the bucket from\n'
    return 0
  fi
  part="s3://${RESULTS_BUCKET}/${RESULTS_PREFIX}/run_date=${TODAY}/"
  rows=$(( $(wc -l < "$file") - 1 ))
  if ! aws s3 cp "$file" "${part}${RESULTS_OBJECT}" --only-show-errors >/dev/null 2>&1; then
    printf -- '- anomaly_results: FAILED: could not write run_date=%s; nothing deleted\n' "$TODAY"
    echo "::warning title=OTel anomaly report::could not store the results for run_date=${TODAY}" >&2
    return 0
  fi
  if ! aws s3 rm "$part" --recursive --exclude "$RESULTS_OBJECT" --only-show-errors >/dev/null 2>&1; then
    printf -- '- anomaly_results: wrote run_date=%s (%s rows), but could not remove older objects in it\n' "$TODAY" "$rows"
    echo "::warning title=OTel anomaly report::run_date=${TODAY} may hold older objects beside the new results" >&2
    return 0
  fi
  printf -- '- anomaly_results: wrote run_date=%s (%s rows), replacing the partition\n' "$TODAY" "$rows"
}

billed_bytes() {
  local mb=$(( ($1 + MIB - 1) / MIB ))
  (( mb < 10 )) && mb=10
  echo $(( mb * MIB ))
}

scan_rate() {
  [[ -f "$PRICING_FILE" ]] || return 0
  awk -F'\t' -v today="$TODAY" '
    $1 ~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/ && $2 == "athena_scan_per_tb" && $1 <= today && $1 >= best { best = $1; rate = $3 }
    END { if (rate != "") print rate }' "$PRICING_FILE"
}

# collect_live <dir>: each query's CSV into <dir>/<name>.csv, or <name>.error.
collect_live() {
  local dir="$1" name sql billed=0 scanned=0 rate
  for name in "${QUERIES[@]}"; do
    if ! sql="$(render_query "$name")"; then
      printf 'could not render the query\n' > "${dir}/${name}.error"
      printf -- '- %s: FAILED: could not render the query\n' "$name"
      continue
    fi
    if ! run_query "$sql"; then
      printf '%s\n' "$Q_ERR" > "${dir}/${name}.error"
      printf -- '- %s: FAILED: %s\n' "$name" "$Q_ERR"
      continue
    fi
    if [[ -z "$RESULTS_BUCKET" ]]; then
      RESULTS_BUCKET="$(bucket_of "$Q_OUT")"
    fi
    scanned=$(( scanned + Q_BYTES ))
    billed=$(( billed + $(billed_bytes "$Q_BYTES") ))
    if ! aws s3 cp "$Q_OUT" "${dir}/${name}.csv" --only-show-errors >/dev/null 2>&1; then
      rm -f "${dir}/${name}.csv"
      printf 'could not download the result\n' > "${dir}/${name}.error"
      printf -- '- %s: FAILED: could not download the result\n' "$name"
      continue
    fi
    printf -- '- %s: scanned %s bytes\n' "$name" "$Q_BYTES"
  done
  rate="$(scan_rate)"
  if [[ -n "$rate" ]]; then
    awk -v b="$billed" -v s="$scanned" -v r="$rate" 'BEGIN {
      printf "\nAthena scan cost this run: $%.2f (scanned %.0f bytes, billed %.0f bytes at $%s per TB)\n",
        b / (1024 ^ 4) * r, s, b, r }'
  fi
}

# collect_offline <src> <dir>
collect_offline() {
  local src="$1" dir="$2" name f
  [[ -d "$src" ]] || die "ANOMALY_INPUT_DIR is not a directory: ${src}"
  for name in "${QUERIES[@]}"; do
    if [[ -f "${src}/${name}.csv" ]]; then
      cp "${src}/${name}.csv" "${dir}/${name}.csv"
      printf -- '- %s: read from the input directory\n' "$name"
    else
      printf 'not in the input directory\n' > "${dir}/${name}.error"
      printf -- '- %s: not in the input directory\n' "$name"
    fi
  done
  for f in iforest.tsv changepoints.tsv; do
    if [[ -f "${src}/${f}" ]]; then
      cp "${src}/${f}" "${dir}/${f}"
    fi
  done
}

# analyse <dir>: the two script analyses, unless precomputed. A failure leaves
# <name>.error with the script's last stderr line.
analyse() {
  local dir="$1" err
  if [[ ! -f "${dir}/changepoints.tsv" ]]; then
    if [[ -f "${dir}/persona-daily-series.csv" ]]; then
      if ! python3 "${SCRIPT_DIR}/otel/changepoints.py" "${dir}/persona-daily-series.csv" \
          > "${dir}/changepoints.tsv" 2> "${dir}/changepoints.stderr"; then
        rm -f "${dir}/changepoints.tsv"
        err="$(tail -n 1 "${dir}/changepoints.stderr")"
        printf 'changepoints.py failed: %s\n' "$(scrub_aws "${err:-no message}")" > "${dir}/changepoints.error"
      fi
    else
      printf 'persona-daily-series query not run\n' > "${dir}/changepoints.error"
    fi
  fi
  if [[ ! -f "${dir}/iforest.tsv" ]]; then
    if ! python3 "${SCRIPT_DIR}/otel/run_anomalies.py" --top "$IFOREST_TOP" "${dir}/run-features-window.csv" \
        > "${dir}/iforest.tsv" 2> "${dir}/iforest.stderr"; then
      rm -f "${dir}/iforest.tsv"
      err="$(tail -n 1 "${dir}/iforest.stderr")"
      printf 'run_anomalies.py failed: %s\n' "$(scrub_aws "${err:-no message}")" > "${dir}/iforest.error"
    fi
  fi
}

# ---------------------------------------------------------------------------
# commands
# ---------------------------------------------------------------------------

cmd_window() {
  printf '%s %s %s\n' "$START_DATE" "$END_DATE" "$WEEK_DATE"
}

cmd_build() {
  local dir="${1:-}" name mode
  [[ -n "$dir" ]] || die "usage: otel-anomaly-report.sh build <dir>"

  if [[ -n "${ANOMALY_INPUT_DIR:-}" ]]; then
    mode=offline
  elif [[ "${ANOMALY_DRY_RUN:-true}" == "false" ]]; then
    mode=live
  else
    mode=dry-run
  fi

  printf '## OTel anomaly report\n\n'
  [[ "$mode" == dry-run ]] && printf '**DRY-RUN**: no AWS call is made and no issue is opened.\n\n'
  printf -- '- window: settled runs with a first event in %s .. %s\n' "$START_DATE" "$END_DATE"
  printf -- '- issue: `%s`\n' "$TITLE"
  printf -- '- workgroup `%s`\n\n' "$WORKGROUP"

  if [[ "$mode" == dry-run ]]; then
    for name in "${QUERIES[@]}"; do
      render_query "$name" >/dev/null || die "cannot render ${name}.sql"
      printf -- '- would run `otel/athena/queries/%s.sql`\n' "$name"
    done
    printf -- '- would run `scripts/otel/changepoints.py` and `scripts/otel/run_anomalies.py --top %s`\n' "$IFOREST_TOP"
    return 0
  fi

  mkdir -p "$dir"
  if [[ "$mode" == offline && -d "$ANOMALY_INPUT_DIR" ]] \
      && [[ "$(cd "$ANOMALY_INPUT_DIR" && pwd -P)" == "$(cd "$dir" && pwd -P)" ]]; then
    die "ANOMALY_INPUT_DIR must differ from the build directory (it is cleaned first)"
  fi
  rm -f "${dir}"/*.csv "${dir}"/*.tsv "${dir}"/*.error "${dir}"/*.stderr "${dir}/report.md" "${dir}/title"
  if [[ "$mode" == live ]]; then
    collect_live "$dir"
  else
    collect_offline "$ANOMALY_INPUT_DIR" "$dir"
  fi

  if [[ ! -f "${dir}/run-features.csv" ]]; then
    printf '\nNo report: run-features did not run, so there are no runs to analyse.\n'
    echo "::error title=OTel anomaly report::run-features did not run; no report" >&2
    return 1
  fi
  python3 "$REPORT_PY" window --start "$START_DATE" --end "$END_DATE" \
    "${dir}/run-features.csv" "${dir}/run-features-window.csv"
  analyse "$dir"
  if ! python3 "$REPORT_PY" results --dir "$dir" --start "$START_DATE" --end "$END_DATE" \
      > "${dir}/anomaly-results.csv.tmp"; then
    rm -f "${dir}/anomaly-results.csv.tmp"
    echo "::warning title=OTel anomaly report::could not build the results table rows" >&2
  else
    mv "${dir}/anomaly-results.csv.tmp" "${dir}/anomaly-results.csv"
  fi
  if [[ "$mode" == live ]]; then
    store_results "$dir"
  fi
  python3 "$REPORT_PY" render --dir "$dir" --start "$START_DATE" --end "$END_DATE" \
    --week "$WEEK_DATE" > "${dir}/report.md.tmp"
  mv "${dir}/report.md.tmp" "${dir}/report.md"
  printf '%s\n' "$TITLE" > "${dir}/title"

  for name in "${QUERIES[@]}" changepoints iforest; do
    if [[ -f "${dir}/${name}.error" ]]; then
      echo "::warning title=OTel anomaly report::${name} not run: $(scrub_aws "$(head -n 1 "${dir}/${name}.error")")" >&2
    fi
  done
  printf '\n<details><summary>Report</summary>\n\n'
  cat "${dir}/report.md"
  printf '\n</details>\n'
}

cmd_publish() {
  local dir="${1:-}" repo="${GITHUB_REPOSITORY:-}" title number
  [[ -n "$dir" && -s "${dir}/report.md" && -s "${dir}/title" ]] || die "publish: no built report in '${dir}'"
  [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "publish: GITHUB_REPOSITORY is not owner/repo"
  command -v gh >/dev/null 2>&1 || die "required tool missing: gh"
  title="$(head -n 1 "${dir}/title")"
  [[ "$title" =~ ^OTel\ anomaly\ report\ [0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "publish: unexpected title"

  if ! gh api "repos/${repo}/labels/${LABEL}" >/dev/null 2>&1; then
    gh label create "$LABEL" -R "$repo" --color 5319E7 \
      --description "Weekly OTel anomaly report (#2889)" >/dev/null 2>&1 || true
  fi

  # The label's issues in any state, matched on the exact title: one report a
  # week, even when the first one was already closed.
  number="$(gh issue list -R "$repo" --label "$LABEL" --state all --limit 200 --json number,title \
    | jq -r --arg t "$title" '[.[] | select(.title == $t) | .number] | min // empty')" \
    || { echo "otel-anomaly-report: could not list the report issues" >&2; return 1; }

  if [[ -n "$number" ]]; then
    gh issue edit "$number" -R "$repo" --body-file "${dir}/report.md" >/dev/null
    printf 'Updated #%s: %s\n' "$number" "$title"
  else
    gh issue create -R "$repo" --title "$title" --label "$LABEL" --body-file "${dir}/report.md"
    printf 'Opened: %s\n' "$title"
  fi
}

case "${1:-}" in
  window) cmd_window ;;
  build) shift; cmd_build "$@" ;;
  publish) shift; cmd_publish "$@" ;;
  *) die "usage: otel-anomaly-report.sh window | build <dir> | publish <dir>" ;;
esac
