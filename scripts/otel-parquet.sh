#!/usr/bin/env bash
set -euo pipefail
# otel-parquet.sh: the daily Parquet conversion for agent-session telemetry
# (#2710, epic #2703, ADR-0019 decision 10).
#
# The shipper (#2728) writes the redacted OTLP/JSON to raw/ in S3. Athena scans
# JSON poorly, so once a day this script rewrites the recent event-date
# partitions of three Parquet tables (otel/athena/ddl/) from the raw copy:
#
#   session_events   Claude Code events (skill_activated, tool_result, ...)
#   metrics          metric data points (cost.usage, token.usage, ...)
#   run_outcomes     the dev-lead job-end outcome records (#2709)
#
# For each table, in this order:
#   1. ALTER TABLE ... DROP IF EXISTS PARTITION for every event date in the window
#   2. aws s3 rm parquet/<table>/event_date=<date>/ for each of those dates
#   3. INSERT INTO ... (otel/athena/convert/<table>.sql) over the window
# So a re-run replaces the partitions rather than appending, and is idempotent:
# raw/ is the source of truth. Between steps 1 and 3 the window reads empty. If
# step 3 fails, it stays empty or partly written until the next run or a manual re-run. When step 1
# or 2 fails, the table's insert is skipped, so a partition is never doubled.
# Before step 1 the table's columns are compared with its DDL. When one is
# missing (the `ddl` command below was not run after a schema change) the insert
# could only fail, so the table is left untouched.
# A failure in one table does not stop the others. The run exits 1 at the end.
#
# The window (ADR-0019 decision 10, "Partitions and late data"):
#   daily        event dates TODAY-LOOKBACK .. TODAY-1 (default the previous 7)
#   named date   PARQUET_EVENT_DATE=<date> rewrites that one partition
#   raw dt read  first event date - 1 day .. last event date + LATE days. dt is the
#                date the data reached S3, which is on or after the event date
#                (one day earlier for clock skew). Projection stops at NOW.
#
# DRY-RUN is the default and makes no AWS call: it prints the window and the
# statements it would run. Live needs PARQUET_DRY_RUN=false AND OTEL_S3_BUCKET,
# plus AWS credentials in the environment (the workflow's
# configure-aws-credentials step, role otel-parquet).
#
# Usage:
#   otel-parquet.sh [convert]   the daily rewrite (stdout: markdown for
#                               $GITHUB_STEP_SUMMARY)
#   otel-parquet.sh ddl         create the database and the tables
#                               (otel/athena/ddl/*.sql, in name order). Run once
#                               by a maintainer, whose credentials can create
#                               Glue tables. The conversion role cannot. Run it
#                               again when a DDL file gains a column: it adds the
#                               columns an existing table lacks, and is otherwise
#                               a no-op.
#   otel-parquet.sh render <f>  print otel/athena/<f> with the comments removed
#                               and the placeholders filled in, for the Athena
#                               console or create-named-query
#
# Environment (names only; this repository is public):
#   OTEL_S3_BUCKET          telemetry bucket (an Environment secret, masked in logs)
#   OTEL_ATHENA_WORKGROUP   default otel (otel/aws/foundation.yaml AthenaWorkGroup)
#   PARQUET_DRY_RUN         "false" for live; anything else is dry-run (default true)
#   PARQUET_EVENT_DATE      YYYY-MM-DD: rewrite that one event-date partition
#   PARQUET_LOOKBACK_DAYS   event dates rewritten by a daily run (default 7, 1..31)
#   PARQUET_LATE_DAYS       raw days read after an event date (default 7, 0..31)
#   PARQUET_TODAY           YYYY-MM-DD, the current UTC date (tests)
#   ATHENA_POLL_SECONDS     seconds between status polls (default 5)
#   ATHENA_MAX_POLLS        polls before a query is stopped (default 360)
#
# Cost: every query's DataScannedInBytes is logged. The run's Athena cost is
# billed bytes (each INSERT rounded up to the MB, 10 MB minimum. DDL is free)
# times the rate in otel/athena/pricing.tsv, printed in cents
# (AGENTS.md#cost-reporting). The step summary is the measured figure.
#
# Exit codes: 0 every table converted (or a dry run); 1 a query or delete
# failed; 2 bad input or a required tool is missing.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ATHENA_DIR="$(cd "${SCRIPT_DIR}/../otel/athena" && pwd)"
PRICING_FILE="${ATHENA_DIR}/pricing.tsv"
DATABASE="otel_agent"
TABLES=(session_events metrics run_outcomes)
MIB=1048576

WORKGROUP="${OTEL_ATHENA_WORKGROUP:-otel}"
BUCKET="${OTEL_S3_BUCKET:-}"
LOOKBACK="${PARQUET_LOOKBACK_DAYS:-7}"
LATE="${PARQUET_LATE_DAYS:-7}"
POLL="${ATHENA_POLL_SECONDS:-5}"
MAX_POLLS="${ATHENA_MAX_POLLS:-360}"

die() { printf 'otel-parquet: %s\n' "$*" >&2; exit 2; }

for tool in jq awk date; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool missing: $tool"
done

# ---------------------------------------------------------------------------
# input validation: everything spliced into SQL or an S3 key is checked here
# ---------------------------------------------------------------------------

valid_date() {
  [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 1
  [[ "$(date -u -d "$1" +%F 2>/dev/null)" == "$1" ]]
}

# date_add <YYYY-MM-DD> <days, may be negative>
date_add() { date -u -d "$1 $2 days" +%F; }

# Each check exits through die; normalised to base 10 so "08" is not read as octal.
[[ "$LOOKBACK" =~ ^[0-9]{1,2}$ ]] || die "PARQUET_LOOKBACK_DAYS must be 1..31 (got '${LOOKBACK}')"
LOOKBACK=$((10#$LOOKBACK))
(( LOOKBACK >= 1 && LOOKBACK <= 31 )) || die "PARQUET_LOOKBACK_DAYS must be 1..31 (got '${LOOKBACK}')"
[[ "$LATE" =~ ^[0-9]{1,2}$ ]] || die "PARQUET_LATE_DAYS must be 0..31 (got '${LATE}')"
LATE=$((10#$LATE))
(( LATE <= 31 )) || die "PARQUET_LATE_DAYS must be 0..31 (got '${LATE}')"
[[ "$POLL" =~ ^[0-9]{1,3}$ ]] || die "ATHENA_POLL_SECONDS must be a number of seconds"
[[ "$MAX_POLLS" =~ ^[0-9]{1,5}$ ]] || die "ATHENA_MAX_POLLS must be at least 1"
MAX_POLLS=$((10#$MAX_POLLS))
(( MAX_POLLS >= 1 )) || die "ATHENA_MAX_POLLS must be at least 1"
[[ "$WORKGROUP" =~ ^[A-Za-z0-9._-]{1,128}$ ]] || die "OTEL_ATHENA_WORKGROUP is not a workgroup name"
if [[ -n "$BUCKET" ]]; then
  # S3 bucket naming: 3-63 of lowercase letters, digits, dots and hyphens. Never
  # printed: it carries the account ID.
  [[ "$BUCKET" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || die "OTEL_S3_BUCKET is not a valid bucket name"
fi

TODAY="${PARQUET_TODAY:-$(date -u +%F)}"
valid_date "$TODAY" || die "PARQUET_TODAY must be a real YYYY-MM-DD date"
if [[ -n "${PARQUET_EVENT_DATE:-}" ]]; then
  valid_date "$PARQUET_EVENT_DATE" || die "PARQUET_EVENT_DATE must be a real YYYY-MM-DD date"
  START_DATE="$PARQUET_EVENT_DATE"
  END_DATE="$PARQUET_EVENT_DATE"
else
  START_DATE="$(date_add "$TODAY" "-${LOOKBACK}")"
  END_DATE="$(date_add "$TODAY" -1)"
fi
RAW_START="$(date_add "$START_DATE" -1)"
RAW_END="$(date_add "$END_DATE" "$LATE")"

DATES=()
d="$START_DATE"
while [[ ! "$d" > "$END_DATE" ]]; do
  DATES+=("$d")
  d="$(date_add "$d" 1)"
done

# ---------------------------------------------------------------------------
# SQL rendering
# ---------------------------------------------------------------------------

# render_sql <file>: the file without its full-line -- comments (Athena can
# misread a DDL statement that starts with one), with ${OTEL_S3_BUCKET},
# ${START_DATE}, ${END_DATE}, ${RAW_START} and ${RAW_END} filled in, and
# ${claude_prices} with the Claude rows of model-pricing.tsv (#3040). Any other lower-case
# ${...} (the partition-projection template) is left alone. Fails when an
# upper-case placeholder is left, for example the bucket when it is unset.
render_sql() {
  local file="$1" sql prices rc=0
  # grep exits 1 when every line was filtered out (not an error here) and 2 on a
  # read error: a missing or unreadable template must fail, not render empty.
  sql="$(grep -vE '^[[:space:]]*--' "$file")" || rc=$?
  if (( rc > 1 )); then
    printf 'otel-parquet: %s: cannot read the SQL file\n' "${file#"${ATHENA_DIR}/"}" >&2
    return 1
  fi
  sql="${sql//"\${START_DATE}"/"$START_DATE"}"
  sql="${sql//"\${END_DATE}"/"$END_DATE"}"
  sql="${sql//"\${RAW_START}"/"$RAW_START"}"
  sql="${sql//"\${RAW_END}"/"$RAW_END"}"
  if [[ -n "$BUCKET" ]]; then
    sql="${sql//"\${OTEL_S3_BUCKET}"/"$BUCKET"}"
  fi
  if [[ "$sql" == *"\${claude_prices}"* ]]; then
    prices="$(python3 "${SCRIPT_DIR}/otel-grafana-apply.py" --claude-prices)" || return 1
    sql="${sql//"\${claude_prices}"/"$prices"}"
  fi
  if grep -Eq '\$\{[A-Z_]+\}' <<< "$sql"; then
    printf 'otel-parquet: %s: unfilled placeholder %s\n' "${file#"${ATHENA_DIR}/"}" \
      "$(grep -Eo '\$\{[A-Z_]+\}' <<< "$sql" | sort -u | paste -sd' ' -)" >&2
    return 1
  fi
  if [[ -z "${sql//[[:space:]]/}" ]]; then
    printf 'otel-parquet: %s: renders to empty SQL\n' "${file#"${ATHENA_DIR}/"}" >&2
    return 1
  fi
  printf '%s\n' "$sql"
}

drop_sql() {
  local t="$1" d parts=()
  for d in "${DATES[@]}"; do
    parts+=("PARTITION (event_date = '${d}')")
  done
  local IFS=,
  local joined="${parts[*]}"
  printf 'ALTER TABLE %s.%s DROP IF EXISTS %s' "$DATABASE" "$t" "${joined//,/, }"
}

# ---------------------------------------------------------------------------
# Athena
# ---------------------------------------------------------------------------

# scrub_aws <text>: the job summary is public, and an AWS error can carry an
# account ID, an ARN or an S3 URI. Print the text with those replaced.
scrub_aws() {
  sed -E 's/[0-9]{12}/<acct>/g; s#arn:aws[a-z-]*:[^ "]+#<arn>#g; s#s3://[^ "]+#s3://<bucket>/...#g' <<< "$1"
}

# run_query <sql>: start it in the workgroup and wait. Sets Q_BYTES (bytes
# scanned) on success and Q_ERR on failure. Returns 0 or 1. A query still running
# after MAX_POLLS polls is stopped.
Q_BYTES=0
Q_ERR=""
Q_ID=""
Q_STATE=""
Q_STATS=false   # true when Athena reported DataScannedInBytes for the last query

# stop_inflight: stop the statement still running, if any, and wait briefly for
# it to reach a terminal state, so the next run never starts while this run's
# statement can still write. Runs on exit and on SIGINT/SIGTERM (job cancel or
# timeout).
stop_inflight() {
  local id="$Q_ID" state
  [[ -n "$id" ]] || return 0
  Q_ID=""
  aws athena stop-query-execution --query-execution-id "$id" >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    state="$(aws athena get-query-execution --query-execution-id "$id" \
      --query QueryExecution.Status.State --output text 2>/dev/null || true)"
    case "$state" in SUCCEEDED|FAILED|CANCELLED|"") return 0 ;; esac
    sleep 2
  done
}
trap stop_inflight EXIT
trap 'stop_inflight; exit 143' INT TERM

run_query() {
  local sql="$1" id out state polls=0
  Q_BYTES=0
  Q_ERR=""
  Q_STATE=""
  Q_STATS=false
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
        Q_STATE="$state"
        Q_BYTES="$(jq -r '.QueryExecution.Statistics.DataScannedInBytes // 0' <<< "$out")"
        [[ "$Q_BYTES" =~ ^[0-9]+$ ]] || Q_BYTES=0
        Q_STATS=true
        Q_ID=""
        return 0 ;;
      FAILED|CANCELLED)
        Q_ID=""
        Q_STATE="$state"
        # a cancelled query is billed for what it scanned
        Q_BYTES="$(jq -r '.QueryExecution.Statistics.DataScannedInBytes // empty' <<< "$out")"
        if [[ "$Q_BYTES" =~ ^[0-9]+$ ]]; then Q_STATS=true; else Q_BYTES=0; fi
        Q_ERR="${state}: $(scrub_aws "$(jq -r '.QueryExecution.Status.StateChangeReason // "no reason given"' <<< "$out" | head -c 500)")"
        return 1 ;;
    esac
    polls=$((polls + 1))
    if (( polls >= MAX_POLLS )); then
      stop_inflight
      Q_STATE="CANCELLED"
      Q_ERR="timed out after ${polls} polls (query ${id} stopped)"
      return 1
    fi
    sleep "$POLL"
  done
}

# billed_bytes <scanned>: Athena bills DML per query rounded up to the MB, 10 MB minimum.
billed_bytes() {
  local mb=$(( ($1 + MIB - 1) / MIB ))
  (( mb < 10 )) && mb=10
  echo $(( mb * MIB ))
}

# The newest athena_scan_per_tb rate in effect on TODAY (prices are data:
# AGENTS.md#cost-reporting). Empty when none.
scan_rate() {
  [[ -f "$PRICING_FILE" ]] || return 0
  awk -F'\t' -v today="$TODAY" '
    $1 ~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/ && $2 == "athena_scan_per_tb" && $1 <= today && $1 >= best { best = $1; rate = $3 }
    END { if (rate != "") print rate }' "$PRICING_FILE"
}

# ---------------------------------------------------------------------------
# table columns
# ---------------------------------------------------------------------------

# ddl_columns <table>: "name<TAB>type" for each column in the table's DDL file,
# without the partition column.
ddl_columns() {
  awk -v head="CREATE EXTERNAL TABLE IF NOT EXISTS ${DATABASE}.$1 (" '
    $0 == head { on = 1; next }
    on && /^\)/ { exit }
    on && !/^[ ]*--/ && NF {
      gsub(/`/, ""); sub(/^ +/, ""); sub(/,$/, "")
      name = $1; sub(/^[^ ]+ +/, ""); print name "\t" $0
    }' "${ATHENA_DIR}"/ddl/*.sql
}

# missing_columns <table>: sets MISSING to the ddl_columns lines the live table
# has no column for. Returns 1, with MISSING_ERR set, when either list cannot be
# read: that is never taken as "nothing is missing".
MISSING=""
MISSING_ERR=""
missing_columns() {
  local want have
  MISSING=""
  MISSING_ERR=""
  want="$(ddl_columns "$1")"
  if [[ -z "$want" ]]; then
    MISSING_ERR="no columns found in the DDL"
    return 1
  fi
  if ! have="$(aws glue get-table --database-name "$DATABASE" --name "$1" \
      --query 'Table.StorageDescriptor.Columns[].Name' --output text 2>&1)"; then
    MISSING_ERR="could not read the table's columns: $(scrub_aws "${have:0:300}")"
    return 1
  fi
  MISSING="$(awk -F'\t' 'NR == FNR { for (i = 1; i <= NF; i++) seen[$i] = 1; next } !($1 in seen)' \
    <(printf '%s\n' "$have") <(printf '%s\n' "$want"))"
}

# ---------------------------------------------------------------------------
# commands
# ---------------------------------------------------------------------------

LIVE=false
if [[ "${PARQUET_DRY_RUN:-true}" == "false" && -n "$BUCKET" ]]; then
  LIVE=true
fi

cmd_render() {
  local f="${1:-}" real
  [[ -n "$f" && -f "$f" ]] || die "render: no such file: ${f}"
  real="$(cd "$(dirname "$f")" && pwd)/$(basename "$f")"
  [[ "$real" == "${ATHENA_DIR}/"*.sql ]] || die "render: only SQL files under otel/athena are rendered"
  render_sql "$real" || exit 2
}

cmd_ddl() {
  [[ -n "$BUCKET" ]] || die "ddl: OTEL_S3_BUCKET is required (the table locations)"
  local f sql
  local files=()
  while IFS= read -r f; do files+=("$f"); done < <(find "${ATHENA_DIR}/ddl" -maxdepth 1 -name '*.sql' | LC_ALL=C sort)
  (( ${#files[@]} > 0 )) || die "ddl: no DDL files"
  for f in "${files[@]}"; do
    sql="$(render_sql "$f")" || exit 2
    if [[ "$LIVE" != true ]]; then
      printf -- '- DRY-RUN would run `%s`\n' "${f#"${ATHENA_DIR}/"}"
      continue
    fi
    if run_query "$sql"; then
      printf -- '- ran `%s`\n' "${f#"${ATHENA_DIR}/"}"
    else
      printf -- '- `%s`: FAILED: %s\n' "${f#"${ATHENA_DIR}/"}" "$Q_ERR"
      return 1
    fi
  done
  [[ "$LIVE" == true ]] || return 0
  # CREATE ... IF NOT EXISTS leaves an existing table as it is: add new columns.
  local t cols
  for t in "${TABLES[@]}"; do
    if ! missing_columns "$t"; then
      printf -- '- %s: FAILED: %s\n' "$t" "$MISSING_ERR"
      return 1
    fi
    [[ -n "$MISSING" ]] || continue
    cols="$(awk -F'\t' '{ printf "%s%s %s", (NR > 1 ? ", " : ""), $1, $2 }' <<< "$MISSING")"
    if ! run_query "ALTER TABLE ${DATABASE}.${t} ADD COLUMNS (${cols})"; then
      printf -- '- %s: FAILED (add columns): %s\n' "$t" "$Q_ERR"
      return 1
    fi
    printf -- '- %s: added columns %s\n' "$t" "$cols"
  done
}

cmd_convert() {
  local t d sql failed=0 billed_total=0 scanned_total=0 incomplete=false ok rate
  # render every insert first: a broken template fails before any partition is dropped
  declare -A insert_sql=()
  for t in "${TABLES[@]}"; do
    insert_sql[$t]="$(render_sql "${ATHENA_DIR}/convert/${t}.sql")" || exit 2
  done

  printf '## OTel Parquet conversion\n\n'
  if [[ "$LIVE" != true ]]; then
    printf '**DRY-RUN**: no AWS call is made.\n\n'
  fi
  printf -- '- event dates %s .. %s (%d partitions per table)\n' "$START_DATE" "$END_DATE" "${#DATES[@]}"
  printf -- '- raw dt %s .. %s\n' "$RAW_START" "$RAW_END"
  printf -- '- workgroup `%s`, database `%s`\n\n' "$WORKGROUP" "$DATABASE"

  for t in "${TABLES[@]}"; do
    if [[ "$LIVE" != true ]]; then
      printf -- '- %s: would run `%s`, delete parquet/%s/event_date=<each date>/, then INSERT INTO from convert/%s.sql\n' \
        "$t" "$(drop_sql "$t")" "$t" "$t"
      continue
    fi
    if ! missing_columns "$t"; then
      printf -- '- %s: FAILED: %s. Nothing dropped\n' "$t" "$MISSING_ERR"
      failed=1
      continue
    fi
    if [[ -n "$MISSING" ]]; then
      printf -- '- %s: FAILED: the table lacks columns (%s). Nothing dropped. A maintainer adds them with `scripts/otel-parquet.sh ddl`\n' \
        "$t" "$(cut -f1 <<< "$MISSING" | paste -sd' ' -)"
      failed=1
      continue
    fi
    if ! run_query "$(drop_sql "$t")"; then
      printf -- '- %s: FAILED (drop partitions): %s. Delete and insert skipped\n' "$t" "$Q_ERR"
      failed=1
      continue
    fi
    ok=true
    for d in "${DATES[@]}"; do
      if ! aws s3 rm "s3://${BUCKET}/parquet/${t}/event_date=${d}/" --recursive --only-show-errors >/dev/null 2>&1; then
        printf -- '- %s: FAILED (delete parquet/%s/event_date=%s/). Insert skipped\n' "$t" "$t" "$d"
        ok=false
        break
      fi
    done
    if [[ "$ok" != true ]]; then
      failed=1
      continue
    fi
    if ! run_query "${insert_sql[$t]}"; then
      printf -- '- %s: FAILED (insert): %s\n' "$t" "$Q_ERR"
      # Athena bills a cancelled query for the data it scanned: count it, or
      # flag the total as incomplete when no statistics came back
      if [[ "$Q_STATE" == CANCELLED ]]; then
        if [[ "$Q_STATS" == true ]]; then
          scanned_total=$(( scanned_total + Q_BYTES ))
          billed_total=$(( billed_total + $(billed_bytes "$Q_BYTES") ))
        else
          incomplete=true
        fi
      fi
      failed=1
      continue
    fi
    scanned_total=$(( scanned_total + Q_BYTES ))
    billed_total=$(( billed_total + $(billed_bytes "$Q_BYTES") ))
    printf -- '- %s: scanned %s bytes, rewrote %d partitions\n' "$t" "$Q_BYTES" "${#DATES[@]}"
  done

  if [[ "$LIVE" == true ]]; then
    rate="$(scan_rate)"
    printf '\n'
    if [[ -n "$rate" ]]; then
      awk -v b="$billed_total" -v s="$scanned_total" -v r="$rate" 'BEGIN {
        printf "Athena scan cost this run: $%.2f (scanned %.0f bytes, billed %.0f bytes at $%s per TB)\n",
          b / (1024 ^ 4) * r, s, b, r }'
    else
      printf 'Athena scan cost this run: unknown, no athena_scan_per_tb rate in otel/athena/pricing.tsv (scanned %d bytes, billed %d bytes)\n' \
        "$scanned_total" "$billed_total"
    fi
    if [[ "$incomplete" == true ]]; then
      printf 'The cost is incomplete: a cancelled INSERT returned no scan statistics, so its bytes are not counted.\n'
    fi
  fi
  return "$failed"
}

case "${1:-convert}" in
  convert) cmd_convert ;;
  ddl) cmd_ddl ;;
  render) shift; cmd_render "$@" ;;
  *) die "usage: otel-parquet.sh [convert | ddl | render <otel/athena/...sql>]" ;;
esac
