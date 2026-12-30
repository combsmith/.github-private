#!/usr/bin/env bash
set -euo pipefail
# otel-anomaly-report.sh: the weekly OTel anomaly report (#2889, part of #2882,
# epic #2703). Run by .github/workflows/otel-anomaly-report.yml.
#
# Runs the five #2882 analyses over the 14 newest settled days and renders one
# report (scripts/otel/anomaly_report.py), then opens or updates the week's
# issue. See otel/athena/README.md ("Weekly anomaly report").
#
# Investigation issues (#2910): build also evaluates each detection against
# otel/anomaly-thresholds.json (anomaly_report.py detect) into
# <dir>/candidates.json; publish plans against the open and closed
# `otel-anomaly` issues (anomaly_report.py plan) and opens, updates or closes
# them, each new one a sub-issue of the config's parent_issue and routed to
# dev-lead by a separate label call made with dev-lead's PAT. See
# otel/athena/README.md ("Investigation issues").
#
#   run-features.sql (#2883)          the runs; cut to the window
#   run-outliers-mad.sql (#2884)      window_days widened from 14 to 21 so it
#                                     covers the window, then filtered to it
#   persona-daily-series.sql (#2885)  then scripts/otel/changepoints.py
#   tool-loops.sql (#2886)
#   cost-per-outcome.sql (#2887)
#   run_anomalies.py (#2888)          over the windowed run features
#   prompt-cache.sql (#3040)          the Prompt cache section and its TTL
#                                     recommendation (scripts/otel/prompt_cache.py)
#   model-mix.sql (#3044)             the Model mix section (scripts/otel/model_mix.py)
#   laptop-sessions.sql (#3043)       the Laptop sessions section and its
#                                     detection (scripts/otel/laptop_sessions.py)
#   observability-cost.sql (#3106)    the AWS part of the Observability cost
#                                     section (scripts/otel/observability_cost.py)
#
# Churn (#3103) also reads the runs since the window, unsettled as they are
# (run-features-churn.csv), and asks GitHub whether each churning work item is
# open and what triggered the runs of one that mostly change nothing. Only
# public repositories are asked about, and only by a live build.
#
# Observability cost (#3106) also reads from GitHub, for GITHUB_REPOSITORY and
# only in a live build: the runs of the otel-* workflows in the window, the
# telemetry issues, and the PRs opened for them.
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
#   otel-anomaly-report.sh publish <dir>    file the investigation issues, then
#                                           open the week's issue, or update it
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
#   live      ANOMALY_DRY_RUN=false: the nine queries in the Athena workgroup
#             (AWS credentials in the environment: the workflow's role,
#             otel-anomaly-report). Results are read from the query's own
#             output location; the bucket is never named here.
#   offline   ANOMALY_INPUT_DIR=<dir> holding the nine query results as CSV
#             (run-features.csv, run-outliers-mad.csv, persona-daily-series.csv,
#             tool-loops.csv, cost-per-outcome.csv, prompt-cache.csv, model-mix.csv,
#             laptop-sessions.csv, observability-cost.csv; downloaded from the console,
#             or test fixtures). It may also hold a precomputed iforest.tsv or
#             changepoints.tsv, and the GitHub answers work-item-states.tsv and
#             run-triggers.tsv (without them a state is "unknown"), and
#             observability-runs.tsv and observability-items.tsv (without them
#             that cost is "not read"). No AWS or GitHub call.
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
#   GITHUB_REPOSITORY      publish: the repository the issue is opened in;
#                          build (live): the one the observability cost is read for
#   GH_TOKEN               build (live): any token, for the churn and cost lookups,
#                          which read public repositories only;
#                          publish: a token with issues: write and actions: read
#   DEV_LEAD_TOKEN         publish: dev-lead's PAT (GH_PAT_DON_PETRY), used ONLY
#                          to add the dev-lead label: a label added with
#                          GITHUB_TOKEN starts no workflow. Without it the
#                          investigation plan is printed and nothing is filed.
#   ANOMALY_ISSUES_DRY_RUN publish: "true" writes nothing at all (no label, no
#                          issue, no report) and prints the issues it would open
#                          and the bodies it would update. Forced on for any
#                          pull_request* GITHUB_EVENT_NAME.
#   ANOMALY_DEV_LEAD_WAIT_SECONDS  how long to wait for a dev-lead run (900)
#   ANOMALY_DEV_LEAD_POLL_SECONDS  seconds between checks (60)
#
# Exit codes: 0 report built (an analysis that failed is "not run" in it), or
# dry-run, or published; 1 run-features failed (no report) or a gh call failed
# (publish carries on past a failed investigation-issue call, then exits 1);
# 2 bad input or a required tool is missing.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
QUERY_DIR="${REPO_ROOT}/otel/athena/queries"
PRICING_FILE="${REPO_ROOT}/otel/athena/pricing.tsv"
REPORT_PY="${SCRIPT_DIR}/otel/anomaly_report.py"
LABEL="otel-anomaly-report"
ISSUE_LABEL="otel-anomaly"
OUTCOMES=(fixed wont-fix false-positive not-seen-again)
QUERIES=(run-features run-outliers-mad persona-daily-series tool-loops cost-per-outcome prompt-cache model-mix laptop-sessions observability-cost)
# The labels of the issues this pipeline opens (#3106)
TELEMETRY_LABELS=("$ISSUE_LABEL" "$LABEL" otel-surge)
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
  for f in iforest.tsv changepoints.tsv work-item-states.tsv run-triggers.tsv observability-runs.tsv observability-items.tsv; do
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

# run_trigger <repo> <run id> <attempt>: "<event><TAB><reason>" of a run
# attempt. The reason is the one dev-lead logs as a notice when it classifies the
# event ("intent=... reason=..."), so it is empty for the other personas. Fails
# when the event cannot be read.
run_trigger() {
  local run="repos/${1}/actions/runs/${2}/attempts/${3}" event job jobs reason=""
  event="$(gh api "$run" --jq '.event // empty' 2>/dev/null)" && [[ "$event" =~ ^[a-z_]+$ ]] || return 1
  # dev-lead classifies in its dispatch job: that one first, and at most 5
  jobs="$(gh api "${run}/jobs?per_page=100" --jq '[.jobs[] | select(.conclusion != "skipped")]
    | sort_by(.name | test("dispatch") | not) | .[:5][].id' 2>/dev/null)" || jobs=""
  for job in $jobs; do
    reason="$(gh api "repos/${1}/check-runs/${job}/annotations?per_page=100" \
      --jq '[.[].message // "" | capture("^intent=[^ ]* reason=(?<r>[^\n\t]+)") | .r][0] // empty' 2>/dev/null)" || reason=""
    [[ -z "$reason" ]] || break
  done
  printf '%s\t%s\n' "$event" "$reason"
}

# collect_github <dir>: what GitHub knows of the churning work items (#3103):
# work-item-states.tsv and run-triggers.tsv. A lookup that fails leaves its row
# out, and the report says "unknown". Never fails the build.
collect_github() {
  local dir="$1" kind repo a b answer done_=0 failed=0
  if ! command -v gh >/dev/null 2>&1 || ! python3 "$REPORT_PY" lookups --dir "$dir" --start "$START_DATE" \
      --end "$END_DATE" --week "$WEEK_DATE" > "${dir}/lookups.tsv" 2> "${dir}/lookups.stderr"; then
    echo "::warning title=OTel anomaly report::the churn lookups did not run; work item states are unknown" >&2
    return 0
  fi
  while IFS=$'\t' read -r kind repo a b <&3; do
    if [[ "$kind" == item ]] \
        && answer="$(gh api "repos/${repo}/issues/${b}" \
          --jq 'if .pull_request.merged_at then "merged" else .state // empty end' 2>/dev/null)" \
        && [[ "$answer" =~ ^(open|closed|merged)$ ]]; then
      printf '%s\t%s\t%s\t%s\n' "$repo" "$a" "$b" "$answer" >> "${dir}/work-item-states.tsv"
    elif [[ "$kind" == run ]] && answer="$(run_trigger "$repo" "$a" "$b")"; then
      printf '%s\t%s\t%s\t%s\n' "$repo" "$a" "$b" "$answer" >> "${dir}/run-triggers.tsv"
    else
      failed=$(( failed + 1 ))
    fi
    done_=$(( done_ + 1 ))
  done 3< "${dir}/lookups.tsv"
  printf -- '- GitHub lookups for churn: %s, %s failed\n' "$done_" "$failed"
  if (( failed > 0 )); then
    echo "::warning title=OTel anomaly report::${failed} of ${done_} GitHub lookups for churn failed" >&2
  fi
}

# otel_runs <repo>: "<workflow><TAB><runs><TAB><minutes>" for each otel-*.yml
# workflow, over its finished runs created in the window. A run's time is from its
# start to its last update: with two jobs in parallel it counts once.
otel_runs() {
  local f name seconds
  for f in "${REPO_ROOT}"/.github/workflows/otel-*.yml; do
    name="$(basename "$f" .yml)"
    seconds="$(gh api --paginate "repos/${1}/actions/workflows/${name}.yml/runs?created=${START_DATE}..${END_DATE}&per_page=100" \
      --jq '.workflow_runs[] | select(.status == "completed" and .conclusion != "skipped")
        | (.updated_at | fromdateiso8601) - (.run_started_at | fromdateiso8601)' 2>/dev/null)" || return 1
    awk -v n="$name" 'NF { runs++; s += $1 } END { printf "%s\t%d\t%.1f\n", n, runs, s / 60 }' <<< "$seconds"
  done
}

# telemetry_items <repo>: "<repo><TAB>issue|pr<TAB><number>" for each issue this
# pipeline opened (by label, open or closed), and for each PR whose branch
# dev-lead named after one of them (dev-lead/issue-<number>-...).
telemetry_items() {
  local repo="$1" label found issues="" page=1 prs
  for label in "${TELEMETRY_LABELS[@]}"; do
    found="$(gh api --paginate "repos/${repo}/issues?labels=${label}&state=all&per_page=100" \
      --jq '.[] | [(if .pull_request then "pr" else "issue" end), .number] | @tsv' 2>/dev/null)" || return 1
    issues+="${found}"$'\n'
  done
  issues="$(awk 'NF' <<< "$issues" | sort -u)"
  [[ -n "$issues" ]] || return 0
  awk -v r="$repo" '{ print r "\t" $0 }' <<< "$issues"
  # A PR an agent worked on in the window was updated since the window began.
  while :; do
    prs="$(gh api "repos/${repo}/pulls?state=all&sort=updated&direction=desc&per_page=100&page=${page}" \
      --jq '.[] | [.number, .updated_at[:10], .head.ref] | @tsv' 2>/dev/null)" || return 1
    awk -F'\t' -v r="$repo" 'NR == FNR { if ($1 == "issue") want[$2] = 1; next }
      match($3, /^dev-lead\/issue-[0-9]+/) && (substr($3, 16, RLENGTH - 15) in want) { print r "\tpr\t" $1 }' \
      <(printf '%s\n' "$issues") <(printf '%s\n' "$prs")
    awk -F'\t' -v s="$START_DATE" 'NF { n++; last = $2 } END { exit !(n == 100 && last >= s) }' <<< "$prs" || return 0
    page=$(( page + 1 ))
  done
}

# collect_observability <dir>: observability-runs.tsv and observability-items.tsv
# (#3106). A failed call leaves its file out, so the report says "not read" and
# never gives a partial figure. Never fails the build.
collect_observability() {
  local dir="$1" repo="${GITHUB_REPOSITORY:-}" failed=""
  if [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && command -v gh >/dev/null 2>&1; then
    if otel_runs "$repo" > "${dir}/runs.tmp"; then
      mv "${dir}/runs.tmp" "${dir}/observability-runs.tsv"
    else
      failed="runner time"
    fi
    if telemetry_items "$repo" > "${dir}/items.tmp"; then
      mv "${dir}/items.tmp" "${dir}/observability-items.tsv"
    else
      failed+="${failed:+ and }telemetry issues"
    fi
    rm -f "${dir}/runs.tmp" "${dir}/items.tmp"
  else
    failed="runner time and telemetry issues"
  fi
  printf -- '- GitHub lookups for the observability cost: failed: %s\n' "${failed:-none}"
  if [[ -n "$failed" ]]; then
    echo "::warning title=OTel anomaly report::the observability cost lookups failed: ${failed}" >&2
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
    printf -- '- would ask GitHub for the state and the triggers of the churning public work items\n'
    printf -- '- would ask GitHub for the runs of the `otel-*` workflows and the telemetry issues and their PRs\n'
    return 0
  fi

  mkdir -p "$dir"
  if [[ "$mode" == offline && -d "$ANOMALY_INPUT_DIR" ]] \
      && [[ "$(cd "$ANOMALY_INPUT_DIR" && pwd -P)" == "$(cd "$dir" && pwd -P)" ]]; then
    die "ANOMALY_INPUT_DIR must differ from the build directory (it is cleaned first)"
  fi
  rm -f "${dir}"/*.csv "${dir}"/*.tsv "${dir}"/*.error "${dir}"/*.stderr "${dir}"/*.json "${dir}/report.md" "${dir}/title"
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
  # churn alone also counts the runs since the window, not settled yet (#3103)
  python3 "$REPORT_PY" window --include-unsettled --start "$START_DATE" --end "$TODAY" \
    "${dir}/run-features.csv" "${dir}/run-features-churn.csv"
  if [[ "$mode" == live ]]; then
    collect_github "$dir"
    collect_observability "$dir"
  fi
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

  # The investigation candidates (#2910). A failure here is loud but keeps the
  # report: publish files nothing without candidates.json.
  if python3 "$REPORT_PY" detect --dir "$dir" --start "$START_DATE" --end "$END_DATE" \
      --week "$WEEK_DATE" --today "$TODAY" > "${dir}/candidates.json.tmp" 2> "${dir}/detect.stderr"; then
    mv "${dir}/candidates.json.tmp" "${dir}/candidates.json"
    printf -- '- investigation candidates: %s\n' \
      "$(jq -r '[.candidates[].key] | if length == 0 then "none" else map("`" + . + "`") | join(", ") end' "${dir}/candidates.json")"
  else
    rm -f "${dir}/candidates.json.tmp"
    echo "::error title=OTel anomaly report::the investigation detections failed: $(scrub_aws "$(tail -n 1 "${dir}/detect.stderr")")" >&2
  fi

  for name in "${QUERIES[@]}" changepoints iforest; do
    if [[ -f "${dir}/${name}.error" ]]; then
      echo "::warning title=OTel anomaly report::${name} not run: $(scrub_aws "$(head -n 1 "${dir}/${name}.error")")" >&2
    fi
  done
  printf '\n<details><summary>Report</summary>\n\n'
  cat "${dir}/report.md"
  printf '\n</details>\n'
}

# ensure_label <repo> <name> <color> <description>
ensure_label() {
  gh api "repos/${1}/labels/${2}" >/dev/null 2>&1 \
    || gh label create "$2" -R "$1" --color "$3" --description "$4" >/dev/null 2>&1 || true
}

# print_plan <plan.json> <verb prefix>: the plan as Markdown (step summary).
print_plan() {
  jq -r --arg w "$2" '
    def usd: . as $n | (($n * 100 | round)) as $c
      | "$\($c / 100 | floor | tostring).\(("0" + ($c % 100 | tostring))[-2:])";
    "\n## Investigation issues\n",
    (if (.create | length) + (.update | length) + (.close | length) == 0 then "Nothing to open, update or close." else empty end),
    (.create[] | "### \($w)open: \(.title)\n\nKey `\(.key)`, estimated weekly impact \(.impact_usd | usd) (list-price estimate)" +
      (if .previous then ", earlier issue #\(.previous)" else "" end) +
      ".\n\n<details><summary>Body</summary>\n\n\(.body)\n</details>\n"),
    (.update[] | "### \($w)update #\(.number) (`\(.key)`)\n\n<details><summary>New body</summary>\n\n\(.body)\n</details>\n"),
    (.close[] | "### \($w)close #\(.number) (`\(.key)`) as otel-anomaly:\(.outcome // "not-seen-again")\n\n\(.reason)\n"),
    (if (.over_cap | length) > 0 then "### Over the cap\n" else empty end),
    (.over_cap[] | "- `\(.key)`: \(.title) (\(.impact_usd | usd) a week)")
  ' "$1"
}

# wait_for_dev_lead <repo> <records file>: each record is
# "<number>\t<since>\t<title>". Waits for a dev-lead.yml issues run per issue;
# for any with none, removes and re-adds the label once (dev-lead's PAT).
wait_for_dev_lead() {
  local repo="$1" records="$2" wait="${ANOMALY_DEV_LEAD_WAIT_SECONDS:-900}" poll="${ANOMALY_DEV_LEAD_POLL_SECONDS:-60}"
  local waited=0 runs num since title pending
  [[ "$wait" =~ ^[0-9]+$ && "$poll" =~ ^[0-9]+$ ]] || die "ANOMALY_DEV_LEAD_WAIT_SECONDS and _POLL_SECONDS must be numbers"
  [[ -s "$records" ]] || return 0
  while :; do
    runs="$(gh run list -R "$repo" --workflow dev-lead.yml --event issues --limit 100 \
      --json displayTitle,createdAt 2>/dev/null)" || runs='[]'
    [[ -n "$runs" ]] || runs='[]'
    pending="${records}.pending"
    : > "$pending"
    while IFS=$'\t' read -r num since title; do
      if jq -e --arg t "$title" --arg s "$since" 'any(.[]; .displayTitle == $t and .createdAt >= $s)' <<< "$runs" >/dev/null 2>&1; then
        printf -- '- #%s: a dev-lead run started\n' "$num"
      else
        printf '%s\t%s\t%s\n' "$num" "$since" "$title" >> "$pending"
      fi
    done < "$records"
    mv "$pending" "$records"
    [[ -s "$records" ]] || return 0
    (( waited < wait )) || break
    sleep "$poll"
    waited=$(( waited + (poll > 0 ? poll : 1) ))
  done
  local rc=0
  while IFS=$'\t' read -r num since title; do
    if ! GH_TOKEN="$DEV_LEAD_TOKEN" gh issue edit "$num" -R "$repo" --remove-label dev-lead >/dev/null 2>&1; then
      # the removal was rejected: go on only when a successful read confirms the label is gone
      local names
      if ! names="$(GH_TOKEN="$DEV_LEAD_TOKEN" gh issue view "$num" -R "$repo" --json labels --jq '.labels[].name' 2>/dev/null)" \
          || grep -qx dev-lead <<< "$names"; then
        note_failure "#${num}: could not remove the dev-lead label to re-add it"
        rc=1
        continue
      fi
    fi
    if GH_TOKEN="$DEV_LEAD_TOKEN" gh issue edit "$num" -R "$repo" --add-label dev-lead >/dev/null; then
      printf -- '- #%s: no dev-lead run within %ss; the dev-lead label was removed and re-added once\n' "$num" "$wait"
    else
      note_failure "#${num}: could not re-add the dev-lead label"
      rc=1
    fi
  done < "$records"
  return "$rc"
}

# note_failure <text>: a write that failed. Warned now, and listed in the published
# report (finish_report), whose plan section says what was planned, not what happened.
FAILURES_FILE=""
note_failure() {
  echo "::warning title=OTel anomaly issues::$1" >&2
  [[ -z "$FAILURES_FILE" ]] || printf -- '- %s\n' "$1" >> "$FAILURES_FILE"
}

# link_sub_issue <repo> <parent> <number>: make <number> a sub-issue of <parent>.
link_sub_issue() {
  local repo="$1" parent="$2" num="$3" id
  id="$(gh api "repos/${repo}/issues/${num}" --jq .id)" && [[ "$id" =~ ^[0-9]+$ ]] \
    && gh api "repos/${repo}/issues/${parent}/sub_issues" -X POST -F sub_issue_id="$id" >/dev/null
}

# file_issues <dir> <repo> <week> <mode>: plan the investigation issues and,
# unless dry-run, carry the plan out. Appends the report section to
# <dir>/report-full.md.
file_issues() {
  local dir="$1" repo="$2" week="$3" mode="$4" n i num url id title key since room outcome rc=0
  local plan="${dir}/plan.json" issues="${dir}/gh-anomaly-issues.json" prs="${dir}/gh-prs.json"
  FAILURES_FILE="${dir}/failures.txt"
  : > "$FAILURES_FILE"
  gh issue list -R "$repo" --label "$ISSUE_LABEL" --state all --limit 500 \
    --json number,title,body,state,closedAt,createdAt,labels > "$issues" \
    || { echo "otel-anomaly-report: could not list the ${ISSUE_LABEL} issues" >&2; return 1; }
  gh pr list -R "$repo" --state open --limit 200 --json number,title,body > "$prs" \
    || { echo "otel-anomaly-report: could not list the open PRs" >&2; return 1; }
  [[ -s "$issues" ]] || echo '[]' > "$issues"
  [[ -s "$prs" ]] || echo '[]' > "$prs"
  # GitHub's issue body limit is 65,536 characters: the section gets what the
  # report leaves (bytes, so never more than the characters left).
  room=$(( 65000 - $(wc -c < "${dir}/report.md") ))
  (( room > 0 )) || room=0
  python3 "$REPORT_PY" plan --candidates "${dir}/candidates.json" --issues "$issues" \
    --reports "${dir}/gh-reports.json" --prs "$prs" --week "$week" --today "$TODAY" \
    --repo "$repo" --max-section-chars "$room" > "$plan" || return 1
  # The lifecycle markers in the section are read by next week's run and are never
  # cut. When the section still does not fit beside the report, the report is cut
  # at a line boundary instead.
  jq -r '.report_section' "$plan" > "${dir}/section.md"
  local budget=$(( 65000 - $(wc -c < "${dir}/section.md") ))
  (( budget > 0 )) || budget=0
  if (( $(wc -c < "${dir}/report-full.md") > budget )); then
    head -c "$budget" "${dir}/report-full.md" | sed '$d' > "${dir}/report-cut.md"
    printf '\n_The report was cut to keep the investigation markers within the issue body limit._\n' >> "${dir}/report-cut.md"
    mv "${dir}/report-cut.md" "${dir}/report-full.md"
    echo "::warning title=OTel anomaly issues::the report was cut to fit the investigation section in the issue body limit" >&2
  fi
  if (( $(wc -c < "${dir}/section.md") > 65000 )); then
    # The markers are never cut (next week's run reads them): say so loudly.
    echo "::warning title=OTel anomaly issues::the investigation section alone exceeds the issue body limit; the report issue update may fail" >&2
  fi
  cat "${dir}/section.md" >> "${dir}/report-full.md"

  if [[ "$mode" == dry-run ]]; then
    printf '\n**DRY-RUN**: nothing is written: no label, no issue, no body, no report.\n'
    print_plan "$plan" "would "
    return 0
  fi
  if [[ "$mode" == no-token ]]; then
    echo "::warning title=OTel anomaly issues::DEV_LEAD_TOKEN is not set: a dev-lead label added with GITHUB_TOKEN starts no run, so no investigation issue is opened, updated or closed" >&2
    printf '\nNot filed this week: the job had no dev-lead token, so the actions above were not taken.\n' \
      >> "${dir}/report-full.md"
    printf '\n**Not filed**: no dev-lead token. The plan:\n'
    print_plan "$plan" "would "
    return 0
  fi
  print_plan "$plan" ""

  ensure_label "$repo" "$ISSUE_LABEL" B60205 "OTel anomaly investigation issue (#2910)"
  for i in "${OUTCOMES[@]}"; do
    ensure_label "$repo" "${ISSUE_LABEL}:${i}" C5DEF5 "Outcome of an OTel anomaly investigation (#2910)"
  done
  ensure_label "$repo" "${ISSUE_LABEL}:duplicate" EDEDED "Closed as a duplicate OTel anomaly issue; not an outcome (#3041)"

  # Updates: the body only. The evidence lives there, so no comment is posted.
  # An open issue left without its dev-lead label by a failed earlier run gets
  # the label now (dev-lead's PAT) and is waited on like a new issue.
  local parent records="${dir}/dev-lead-records.tsv"
  : > "$records"
  parent="$(jq -r '.parent_issue' "$plan")"
  [[ "$parent" =~ ^[0-9]+$ ]] || die "plan: parent_issue is not a number"
  n="$(jq '.update | length' "$plan")"
  for ((i = 0; i < n; i++)); do
    num="$(jq -r ".update[$i].number" "$plan")"
    jq -r ".update[$i].body" "$plan" > "${dir}/body.md"
    gh issue edit "$num" -R "$repo" --body-file "${dir}/body.md" >/dev/null \
      || { note_failure "could not update #${num}"; rc=1; }
    # A re-flagged open issue must not keep an outcome label from a close that failed.
    if jq -e --argjson n "$num" --arg l "${ISSUE_LABEL}:not-seen-again" 'any(.[]; .number == $n and ((.labels // []) | any(.name == $l)))' "$issues" >/dev/null 2>&1; then
      gh issue edit "$num" -R "$repo" --remove-label "${ISSUE_LABEL}:not-seen-again" >/dev/null \
        || { note_failure "could not remove a stale ${ISSUE_LABEL}:not-seen-again from #${num}"; rc=1; }
    fi
  done

  # Every open investigation left without its dev-lead label by a failed earlier
  # run gets it now, whatever this week's keys are and outside the new-issue cap.
  # Issues about to be closed are left alone.
  # So are the daily surge check's issues (#3042): they carry their own
  # otel-surge label and are not listed here, but one labelled otel-anomaly by
  # hand is still skipped by its marker. A person decides on those.
  local skip
  skip="$(jq -c '[.close[].number]' "$plan")"
  while IFS= read -r num; do
    [[ "$num" =~ ^[0-9]+$ ]] || continue
    since="$(date -u -d '-2 minutes' +%Y-%m-%dT%H:%M:%SZ)"
    title="$(jq -r --argjson n "$num" '.[] | select(.number == $n) | .title' "$issues")"
    # It may also have missed its sub-issue link (the failed run left it
    # unlabelled on purpose): retry it. A failure can mean it is already linked.
    # A failed link is fine only when a read confirms the parent is already set;
    # otherwise it stays unlabelled (the recovery loop retries it next run).
    if ! link_sub_issue "$repo" "$parent" "$num" \
        && [[ "$(gh api "repos/${repo}/issues/${num}/parent" --jq .number 2>/dev/null || true)" != "$parent" ]]; then
      note_failure "#${num} could not be linked to parent #${parent}; it is left unlabelled and retried next run"; rc=1; continue
    fi
    if GH_TOKEN="$DEV_LEAD_TOKEN" gh issue edit "$num" -R "$repo" --add-label dev-lead >/dev/null; then
      printf '%s\t%s\t%s\n' "$num" "$since" "$title" >> "$records"
      printf -- '- #%s had no dev-lead label; added it\n' "$num"
    else
      note_failure "#${num}: could not add the dev-lead label; will retry next run"; rc=1
    fi
  done < <(jq -r --argjson skip "$skip" '.[] | select((.state // "" | ascii_upcase) == "OPEN")
      | select((.labels // []) | any(.name == "dev-lead") | not)
      | select((.body // "") | contains("<!-- otel-surge key=") | not)
      | select(.number as $n | $skip | index($n) | not) | .number' "$issues")

  n="$(jq '.close | length' "$plan")"
  for ((i = 0; i < n; i++)); do
    num="$(jq -r ".close[$i].number" "$plan")"
    # not-seen-again after the quiet weeks; duplicate for a second open issue on one key (#3041)
    outcome="$(jq -r ".close[$i].outcome // \"not-seen-again\"" "$plan")"
    if gh issue edit "$num" -R "$repo" --add-label "${ISSUE_LABEL}:${outcome}" >/dev/null \
        && gh issue close "$num" -R "$repo" --reason "not planned" --comment "$(jq -r ".close[$i].reason" "$plan")" >/dev/null; then
      :
    else
      # the outcome label must not stay on an issue that is still open
      gh issue edit "$num" -R "$repo" --remove-label "${ISSUE_LABEL}:${outcome}" >/dev/null 2>&1 || true
      note_failure "could not close #${num}"; rc=1
    fi
  done

  # New issues: created WITHOUT dev-lead, made a sub-issue of the parent, then
  # labelled dev-lead in a separate call with dev-lead's PAT. A label added at
  # creation together with others races and can be cancelled.
  n="$(jq '.create | length' "$plan")"
  for ((i = 0; i < n; i++)); do
    title="$(jq -r ".create[$i].title" "$plan")"
    key="$(jq -r ".create[$i].key" "$plan")"
    jq -r ".create[$i].body" "$plan" > "${dir}/body.md"
    if ! url="$(gh issue create -R "$repo" --title "$title" --label "$ISSUE_LABEL" --body-file "${dir}/body.md")" \
        || [[ ! "${url##*/}" =~ ^[0-9]+$ ]]; then
      note_failure "could not open the issue for ${key}"; rc=1; continue
    fi
    num="${url##*/}"
    if ! link_sub_issue "$repo" "$parent" "$num"; then
      # Leave it without the dev-lead label: the next run sees an unlabelled
      # open issue, retries the link, then labels it.
      note_failure "#${num} could not be added as a sub-issue of #${parent}; it is left unlabelled and retried next run"; rc=1; continue
    fi
    since="$(date -u -d '-2 minutes' +%Y-%m-%dT%H:%M:%SZ)"
    if GH_TOKEN="$DEV_LEAD_TOKEN" gh issue edit "$num" -R "$repo" --add-label dev-lead >/dev/null; then
      printf '%s\t%s\t%s\n' "$num" "$since" "$title" >> "$records"
      printf -- '- opened #%s (`%s`) and labelled it dev-lead\n' "$num" "$key"
    else
      # Queue it anyway: wait_for_dev_lead removes and re-adds the label once.
      printf '%s\t%s\t%s\n' "$num" "$since" "$title" >> "$records"
      note_failure "#${num}: could not add the dev-lead label; will retry"; rc=1
    fi
  done
  wait_for_dev_lead "$repo" "$records" || rc=1
  return "$rc"
}

# finish_report <dir> <repo> <week>: after live writes, the published report
# gets the precision table rendered from the issues as they now stand, and the
# list of writes that failed (the plan section states what was planned).
finish_report() {
  local dir="$1" repo="$2" week="$3"
  local fresh="${dir}/gh-anomaly-issues-after.json" tmp="${dir}/report-full.md.tmp"
  if gh issue list -R "$repo" --label "$ISSUE_LABEL" --state all --limit 500 \
      --json number,title,body,state,closedAt,createdAt,labels > "$fresh" \
      && python3 "$REPORT_PY" precision --issues "$fresh" --week "$week" > "${dir}/precision.md"; then
    awk '/^### Precision, last /{exit} {print}' "${dir}/report-full.md" > "$tmp"
    cat "${dir}/precision.md" >> "$tmp"
    mv "$tmp" "${dir}/report-full.md"
  else
    rm -f "$tmp"
    echo "::warning title=OTel anomaly issues::could not refresh the precision table after the writes" >&2
  fi
  if [[ -s "${dir}/failures.txt" ]]; then
    # The list is known only after the writes, so it gets what the body has left
    # under GitHub's 65,536-character limit; lines past that are counted, not dropped silently.
    local head_txt left kept total
    head_txt=$'\n### Actions that failed this run\n\nThe table above states what was planned. These writes failed:\n\n'
    left=$(( 65000 - $(wc -c < "${dir}/report-full.md") - ${#head_txt} ))
    total="$(wc -l < "${dir}/failures.txt")"
    if (( $(wc -c < "${dir}/failures.txt") <= left )); then
      cp "${dir}/failures.txt" "${dir}/failures-cut.txt"
    else
      # keep room for the omission note only when the list is cut
      left=$(( left - 120 ))
      (( left > 0 )) || left=0
      head -c "$left" "${dir}/failures.txt" | sed '$d' > "${dir}/failures-cut.txt" || true
    fi
    kept="$(wc -l < "${dir}/failures-cut.txt")"
    printf '%s' "$head_txt" >> "${dir}/report-full.md"
    cat "${dir}/failures-cut.txt" >> "${dir}/report-full.md"
    if (( kept < total )); then
      printf '\n_%s more failed writes left out to keep the issue body within its size limit; see the job log._\n' \
        "$(( total - kept ))" >> "${dir}/report-full.md"
      echo "::warning title=OTel anomaly issues::the failed-actions list was cut to fit the issue body limit" >&2
    fi
  fi
}

# enforce_body_limit <dir>: the final body (after finish_report added the precision
# table and the failed-actions list) must fit GitHub's limit. The investigation
# section, with the markers next week's run reads, is never cut: the report in
# front of it is cut at a line boundary. Returns 1 when the section alone is too big.
enforce_body_limit() {
  local dir="$1" size budget limit=65000 tail_size note_size
  local full="${dir}/report-full.md"
  local note=$'\n_The report was cut to keep the investigation markers within the issue body limit._\n'
  size="$(wc -c < "$full")"
  (( size <= limit )) && return 0
  awk '/^## Investigation issues \(#2910\)/{exit} {print}' "$full" > "${dir}/body-head.md"
  awk '/^## Investigation issues \(#2910\)/{f=1} f' "$full" > "${dir}/body-tail.md"
  tail_size="$(wc -c < "${dir}/body-tail.md")"
  note_size="$(printf '%s' "$note" | wc -c)"
  # The head may be cut to nothing: only a tail that cannot fit beside the note is too big.
  budget=$(( limit - tail_size - note_size ))
  if (( budget < 0 )); then
    budget=0
  fi
  if (( tail_size + note_size > limit )); then
    echo "::error title=OTel anomaly issues::the investigation section alone exceeds the issue body limit; the report issue is not updated so its lifecycle markers are kept" >&2
    return 1
  fi
  # head -c may cut mid-line; sed drops that partial last line (budget 0 leaves nothing)
  head -c "$budget" "${dir}/body-head.md" | sed '$d' > "$full"
  printf '%s' "$note" >> "$full"
  cat "${dir}/body-tail.md" >> "$full"
  echo "::warning title=OTel anomaly issues::the report was cut to fit the final issue body limit" >&2
}

cmd_publish() {
  local dir="${1:-}" repo="${GITHUB_REPOSITORY:-}" title number week mode=live rc=0
  [[ -n "$dir" && -s "${dir}/report.md" && -s "${dir}/title" ]] || die "publish: no built report in '${dir}'"
  [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "publish: GITHUB_REPOSITORY is not owner/repo"
  command -v gh >/dev/null 2>&1 || die "required tool missing: gh"
  title="$(head -n 1 "${dir}/title")"
  [[ "$title" =~ ^OTel\ anomaly\ report\ [0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "publish: unexpected title"
  week="${title##* }"
  if [[ "${ANOMALY_ISSUES_DRY_RUN:-false}" == true || "${GITHUB_EVENT_NAME:-}" == pull_request* ]]; then
    mode=dry-run
  elif [[ -z "${DEV_LEAD_TOKEN:-}" ]]; then
    mode=no-token
  fi
  cp "${dir}/report.md" "${dir}/report-full.md"

  [[ "$mode" == dry-run ]] || ensure_label "$repo" "$LABEL" 5319E7 "Weekly OTel anomaly report (#2889)"

  # The label's issues in any state, matched on the exact title: one report a
  # week, even when the first one was already closed. Last week's body carries
  # the cost-per-outcome streaks.
  gh issue list -R "$repo" --label "$LABEL" --state all --limit 200 --json number,title,body \
    > "${dir}/gh-reports.json" \
    || { echo "otel-anomaly-report: could not list the report issues" >&2; return 1; }
  [[ -s "${dir}/gh-reports.json" ]] || echo '[]' > "${dir}/gh-reports.json"
  number="$(jq -r --arg t "$title" '[.[] | select(.title == $t) | .number] | min // empty' "${dir}/gh-reports.json")" \
    || { echo "otel-anomaly-report: could not read the report issues" >&2; return 1; }

  if [[ -s "${dir}/candidates.json" ]]; then
    file_issues "$dir" "$repo" "$week" "$mode" || rc=1
    [[ "$mode" != live ]] || finish_report "$dir" "$repo" "$week"
    enforce_body_limit "$dir" || { rc=1; [[ "$mode" == dry-run ]] || return "$rc"; }
  else
    echo "::warning title=OTel anomaly issues::no candidates.json in the build: no investigation issue is filed" >&2
  fi

  if [[ "$mode" == dry-run ]]; then
    printf '\n<details><summary>The report it would publish as %s</summary>\n\n' "$title"
    cat "${dir}/report-full.md"
    printf '\n</details>\n'
    return "$rc"
  fi
  if [[ -n "$number" ]]; then
    gh issue edit "$number" -R "$repo" --body-file "${dir}/report-full.md" >/dev/null
    printf 'Updated #%s: %s\n' "$number" "$title"
  else
    gh issue create -R "$repo" --title "$title" --label "$LABEL" --body-file "${dir}/report-full.md"
    printf 'Opened: %s\n' "$title"
  fi
  return "$rc"
}

# Sourced by otel-daily-surge.sh (#3042) for the functions above: run no command.
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

case "${1:-}" in
  window) cmd_window ;;
  build) shift; cmd_build "$@" ;;
  publish) shift; cmd_publish "$@" ;;
  *) die "usage: otel-anomaly-report.sh window | build <dir> | publish <dir>" ;;
esac
