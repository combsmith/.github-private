#!/usr/bin/env bats
# Tests for the OTel anomaly investigation issues (#2910, part of #2882, epic
# #2703): otel/anomaly-thresholds.json, scripts/otel/anomaly_issues.py (through
# anomaly_report.py detect / plan) and the publish step of
# scripts/otel-anomaly-report.sh.
#
# Covers:
#   - each threshold, just below (no candidate) and at or above (candidate),
#     over the fixtures in tests/fixtures/otel-anomaly-issues/ (window
#     2026-11-30 .. 2026-12-13, week 2026-12-21);
#   - Isolation Forest alone files nothing; its flag is listed as corroboration;
#   - the thresholds come from the config;
#   - publish against a gh stub: an issue per new key, created without dev-lead,
#     made a sub-issue of #2882, then labelled dev-lead in a separate call with
#     dev-lead's PAT, re-labelled once when no dev-lead run starts; an open key
#     gets its body updated with no comment; a recently closed key does nothing;
#     an old closed key opens a new issue linking it; the cap and its ranking;
#     auto-close; cost per outcome's consecutive weeks; the precision table;
#     dry run writes nothing;
#   - privacy: no private repository by name or link, no account ID, ARN,
#     bucket; costs labelled list-price estimates.
#
# No network: gh is a stub. Needs python3 and jq.
# Run:
#   scripts/test-local.sh tests/otel_anomaly_issues.bats

bats_require_minimum_version 1.5.0

setup() {
  REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SCRIPT="${REPO_ROOT}/scripts/otel-anomaly-report.sh"
  PY="${REPO_ROOT}/scripts/otel/anomaly_report.py"
  FIX="${REPO_ROOT}/tests/fixtures/otel-anomaly-issues"
  REAL_CONFIG="${REPO_ROOT}/otel/anomaly-thresholds.json"
  WORKFLOW="${REPO_ROOT}/.github/workflows/otel-anomaly-report.yml"
  T="$BATS_TEST_TMPDIR"
  IN="${T}/in"
  OUT="${T}/out"
  mkdir -p "$IN" "$OUT" "${T}/bin" "${T}/bodies"
  cp "$FIX"/* "$IN/"
  # The fixtures are 13 runs, so nearly any flag is over the committed
  # max_flag_share, and their MAD outliers cost cents, under the committed
  # mad.min_impact_usd; the guard and the gate have their own tests below.
  CONFIG="${T}/config-no-guard.json"
  jq '.max_flag_share = 1 | .detections.mad.min_impact_usd = 0' "$REAL_CONFIG" > "$CONFIG"

  export ANOMALY_TODAY=2026-12-21
  export GITHUB_REPOSITORY=combsmith/.github-private
  export GH_TOKEN=gt DEV_LEAD_TOKEN=pat
  export ANOMALY_DEV_LEAD_WAIT_SECONDS=0 ANOMALY_DEV_LEAD_POLL_SECONDS=0
  unset ANOMALY_ISSUES_DRY_RUN GITHUB_EVENT_NAME OTEL_GRAFANA_URL ANOMALY_INPUT_DIR ANOMALY_DRY_RUN
  export GH_LOG="${T}/gh.log" GH_SEQ="${T}/seq" GH_BODIES="${T}/bodies"
  export GH_REPORTS="${T}/reports.json" GH_ANOMALY="${T}/anomaly.json" GH_PRS="${T}/prs.json" GH_RUNS="${T}/runs.json"
  : > "$GH_LOG"
  echo 100 > "$GH_SEQ"
  for f in "$GH_REPORTS" "$GH_ANOMALY" "$GH_PRS" "$GH_RUNS"; do echo '[]' > "$f"; done

  # gh stub: every call logged as "<GH_TOKEN><TAB><args>"; a --body-file is
  # copied to $GH_BODIES/<create|edit>-<number>.md.
  cat > "${T}/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\t%s\n' "${GH_TOKEN:-}" "$*" >> "${GH_LOG:?}"
body=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  [[ "${args[$i]}" == --body-file ]] && body="${args[$((i + 1))]}"
done
case "$1 $2" in
  "issue list")
    if [[ "$*" == *"--label otel-anomaly-report"* ]]; then cat "$GH_REPORTS"; else cat "$GH_ANOMALY"; fi ;;
  "pr list") cat "$GH_PRS" ;;
  "run list") cat "$GH_RUNS" ;;
  "issue create")
    [[ -z "${GH_FAIL_CREATE:-}" ]] || exit 1
    n=$(( $(cat "$GH_SEQ") + 1 )); echo "$n" > "$GH_SEQ"
    [[ -n "$body" ]] && cp "$body" "${GH_BODIES}/create-${n}.md"
    echo "https://github.com/combsmith/.github-private/issues/${n}" ;;
  "issue close") [[ -z "${GH_FAIL_CLOSE:-}" ]] || exit 1 ;;
  "issue edit")
    [[ -z "${GH_FAIL_LABEL:-}" || "$*" != *"--add-label dev-lead"* ]] || exit 1
    [[ -n "$body" ]] && cp "$body" "${GH_BODIES}/edit-${3}.md"
    : ;;
  "api repos/combsmith/.github-private/labels/"*)
    [[ -z "${GH_LABELS_MISSING:-}" ]] || exit 1 ;;
  "api repos/combsmith/.github-private/issues/"*"/sub_issues") [[ -z "${GH_FAIL_SUB:-}" ]] || exit 1 ;;
  "api repos/combsmith/.github-private/issues/"*) echo "9${2##*/}" ;;
  *) : ;;
esac
EOF
  chmod +x "${T}/bin/gh"
  export PATH="${T}/bin:${PATH}"
}

# detect [dir] [config]: candidates over the fixtures.
detect() {
  run python3 "$PY" detect --dir "${1:-$IN}" --start 2026-11-30 --end 2026-12-13 --week 2026-12-21 \
    ${DETECT_TODAY:+--today "$DETECT_TODAY"} --config "${2:-$CONFIG}"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  KEYS="$(jq -r '.candidates[].key' <<< "$output")"
}

has_key() { grep -qxF -- "$1" <<< "$KEYS"; }

# set_cell <csv> <match column> <match value> <column> <value>
set_cell() {
  python3 - "$@" <<'PY'
import csv, sys
path, mcol, mval, col, val = sys.argv[1:]
rows = list(csv.DictReader(open(path, newline="")))
fields = list(rows[0].keys())
for r in rows:
    if r[mcol] == mval:
        r[col] = val
with open(path, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=fields, quoting=csv.QUOTE_ALL, lineterminator="\n")
    w.writeheader(); w.writerows(rows)
PY
}

# config_with <jq filter>: a copy of the config, changed.
config_with() {
  jq "$1" "$CONFIG" > "${T}/cfg.json"
  echo "${T}/cfg.json"
}

# built [config]: a build directory holding report.md, title and candidates.json.
built() {
  detect "$IN" "${1:-$CONFIG}"
  printf '%s\n' "$output" > "${OUT}/candidates.json"
  printf '<!-- otel-anomaly-report week-of=2026-12-21 -->\n\nthe report\n' > "${OUT}/report.md"
  printf 'OTel anomaly report 2026-12-21\n' > "${OUT}/title"
}

publish() { run bash "$SCRIPT" publish "$OUT"; }

# weekly_reports <monday>...: the weekly report issues for those weeks, with no
# quiet marker (a report from before the marker), as the gh list returns them.
weekly_reports() {
  local w n=10
  for w in "$@"; do
    n=$((n + 1))
    jq -n --argjson n "$n" --arg t "OTel anomaly report ${w}" '{number: $n, title: $t, body: "x"}'
  done | jq -s . > "$GH_REPORTS"
}
# The two weeks between a 2026-11-30 flag and this week, 2026-12-21, both reported.
reports_between() { weekly_reports 2026-12-07 2026-12-14; }

# add_runs <n> <persona>: n more settled runs of the persona in the window.
add_runs() {
  python3 - "${IN}/run-features-window.csv" "$1" "$2" <<'PY'
import csv, sys
path, n, persona = sys.argv[1], int(sys.argv[2]), sys.argv[3]
rows = list(csv.DictReader(open(path, newline="")))
fields = list(rows[0].keys())
for i in range(n):
    r = dict(rows[-1]); r["persona"] = persona; r["run_id"] = str(9000 + i)
    rows.append(r)
with open(path, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=fields, quoting=csv.QUOTE_ALL, lineterminator="\n")
    w.writeheader(); w.writerows(rows)
PY
}

# issue_json <number> <key> <last flagged> [state] [closedAt] [labels json]
issue_json() {
  local body labels='[{"name":"otel-anomaly"}]'
  [[ -z "${6:-}" ]] || labels="$6"
  body="<!-- otel-anomaly key=$2 -->
<!-- otel-anomaly-last-flagged $3 -->

intro
<!-- otel-anomaly-evidence:start -->
## Evidence (week of $3)

OLD EVIDENCE
<!-- otel-anomaly-evidence:end -->

## Flag history

<!-- otel-anomaly-history:start -->
- $3: first flagged
<!-- otel-anomaly-history:end -->
"
  jq -n --argjson n "$1" --arg b "$body" --arg s "${4:-OPEN}" --arg c "${5:-}" --arg d "${3}T08:00:00Z" \
    --argjson l "$labels" \
    '{number: $n, title: "OTel anomaly: x", body: $b, state: $s, closedAt: (if $c == "" then null else $c end), createdAt: $d, labels: $l}'
}

# ---------------------------------------------------------------------------
# config
# ---------------------------------------------------------------------------

@test "config: the committed thresholds" {
  CONFIG="$REAL_CONFIG"
  [ "$(jq '.max_flag_share' "$CONFIG")" = 0.05 ]
  [ "$(jq '.max_new_issues_per_week' "$CONFIG")" -eq 5 ]
  [ "$(jq '.auto_close_after_quiet_weeks' "$CONFIG")" -eq 3 ]
  [ "$(jq '.closed_cooldown_days' "$CONFIG")" -eq 14 ]
  [ "$(jq '.precision_weeks' "$CONFIG")" -eq 8 ]
  [ "$(jq '.parent_issue' "$CONFIG")" -eq 2882 ]
  [ "$(jq -c '.detections.changepoint' "$CONFIG")" = '{"series":["p90_cost_usd","hold_rate","failure_rate","fallback_rate","cache_write_cost_share","p50_turn1_write_tokens"],"min_relative_increase":0.25,"min_absolute_increase":{"fallback_rate":0.05,"cache_write_cost_share":0.05},"min_sustained_days":5}' ]
  [ "$(jq -c '.detections.mad' "$CONFIG")" = '{"min_runs":3,"within_days":7,"single_run_metric":"cost_usd","single_run_min_z":6,"min_impact_usd":5}' ]
  [ "$(jq -c '.detections.loop' "$CONFIG")" = '{"min_sessions":3,"within_days":7,"min_cost_usd":5}' ]
  [ "$(jq -c '.detections.cpo' "$CONFIG")" = '{"min_ratio_to_persona":2,"min_attempts":20,"consecutive_runs":2}' ]
  [ "$(jq -c '.detections.nosuccess' "$CONFIG")" = '{"min_cost_usd":5}' ]
  [ "$(jq -c '.detections.churn' "$CONFIG")" = '{"min_runs":10,"within_days":7,"min_cost_usd":5,"trigger_min_no_edit_share":0.8}' ]
  [ "$(jq -c '.detections.terminated' "$CONFIG")" = '{"min_runs":3,"within_days":7}' ]
  [ "$(jq -c '.detections.laptop' "$CONFIG")" = '{"enabled":false,"min_cost_usd":200,"min_ratio_to_median":3,"min_baseline_weeks":3,"min_baseline_sessions":20}' ]
  [ "$(jq '.detections.iforest.files_issues' "$CONFIG")" = false ]
}

@test "config: every key is documented in otel/athena/README.md" {
  CONFIG="$REAL_CONFIG"
  readme="${REPO_ROOT}/otel/athena/README.md"
  while IFS= read -r k; do
    grep -qF -- "\`${k}\`" "$readme" || { echo "undocumented: $k"; false; }
  done < <(jq -r 'paths | map(select(type == "string")) | last' "$CONFIG" | sort -u)
}

@test "config: the thresholds are read from it, not from code" {
  detect
  has_key 'mad:dev-lead:tool_failures'
  detect "$IN" "$(config_with '.detections.mad.min_runs = 4')"
  run ! has_key 'mad:dev-lead:tool_failures'
}

@test "config: a bad config exits 2; Isolation Forest may not file" {
  run python3 "$PY" detect --dir "$IN" --start 2026-11-30 --end 2026-12-13 --week 2026-12-21 \
    --config "$(config_with 'del(.max_new_issues_per_week)')"
  [ "$status" -eq 2 ]
  run python3 "$PY" detect --dir "$IN" --start 2026-11-30 --end 2026-12-13 --week 2026-12-21 \
    --config "$(config_with '.detections.iforest.files_issues = true')"
  [ "$status" -eq 2 ]
}

@test "flag-rate guard: a detection over max_flag_share files nothing and is listed under Needs tuning" {
  # 13 runs; MAD flags 1 of them (8%) above mad.min_impact_usd, over 5%
  built "$REAL_CONFIG"
  run ! has_key 'mad:dev-lead:tool_failures'
  [ "$(jq -r '.needs_tuning[] | select(.detection == "mad") | .flagged' "${OUT}/candidates.json")" -gt 0 ]
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q 'otel-anomaly key=mad:' "${GH_BODIES}"/create-*.md
  grep -q '^### Needs tuning' "${OUT}/report-full.md"
  grep -Eq '^- Median/MAD outlier: [0-9.]+% \([0-9]+ of 13 runs\)' "${OUT}/report-full.md"
  detect "$IN" "$CONFIG"
  has_key 'mad:dev-lead:tool_failures'
  [ "$(jq '.needs_tuning | length' <<< "$output")" -eq 0 ]
}

@test "flag-rate guard: flags under the impact floor do not count towards the share (#3041)" {
  # MAD flags 5 of the 13 runs (38%), but only cost_usd's one run (8%) is on a key worth \$5 a week
  detect "$IN" "$(config_with '.max_flag_share = 0.1 | .detections.mad.min_impact_usd = 5')"
  [ "$(jq '[.needs_tuning[] | select(.detection == "mad")] | length' <<< "$output")" -eq 0 ]
  has_key 'mad:dev-lead:cost_usd'
  # with no floor every flag counts, and the same share silences it
  detect "$IN" "$(config_with '.max_flag_share = 0.1')"
  [ "$(jq '.needs_tuning[] | select(.detection == "mad") | .flagged' <<< "$output")" -eq 5 ]
  run ! has_key 'mad:dev-lead:cost_usd'
}

@test "flag-rate guard: loop sessions under loop.min_cost_usd do not count towards the share (#3041)" {
  detect "$IN" "$(config_with '.max_flag_share = 0.1')"
  jq -e '.needs_tuning | any(.detection == "loop")' <<< "$output"
  detect "$IN" "$(config_with '.max_flag_share = 0.1 | .detections.loop.min_cost_usd = 1000')"
  jq -e '.needs_tuning | any(.detection == "loop") | not' <<< "$output"
}

# ---------------------------------------------------------------------------
# detections: at the threshold and just below it
# ---------------------------------------------------------------------------

@test "detect: the fixtures give one candidate per key, largest impact first" {
  detect
  [ "$KEYS" = "mad:dev-lead:cost_usd
loop:dev-lead:Bash:failure-streak
changepoint:dev-lead:p90_cost_usd
cpo:dev-lead:combsmith/markets
mad:dev-lead:tool_failures
nosuccess:combsmith/broodly:pr-51" ]
  jq -e '.candidates | all(.title | startswith("OTel anomaly: "))' <<< "$output"
}

@test "change point: +25% sustained 5 days files; +24.5%, 4 days, a downward shift or another series does not" {
  detect
  has_key 'changepoint:dev-lead:p90_cost_usd'
  run ! has_key 'changepoint:dev-lead:hold_rate'      # downward
  run ! has_key 'changepoint:dev-lead:p50_cost_usd'   # not a watched series
  sed -i 's/\t2\.00\t2\.50\t/\t2.00\t2.49\t/' "${IN}/changepoints.tsv"
  detect
  run ! has_key 'changepoint:dev-lead:p90_cost_usd'
  cp "${FIX}/changepoints.tsv" "${IN}/"
  sed -i 's/p90_cost_usd\t2026-12-09/p90_cost_usd\t2026-12-10/' "${IN}/changepoints.tsv"
  detect
  run ! has_key 'changepoint:dev-lead:p90_cost_usd'
}

# cp_impact <key>: the candidate's impact, from the last detect.
cp_impact() { jq --arg k "$1" '.candidates[] | select(.key == $k) | .impact_usd' <<< "$output"; }

@test "change point: a rate series' impact is its absolute change times the weekly spend (#3041)" {
  # dev-lead spends \$21.83 over the two weeks: \$10.915 a week
  printf 'change\tdev-lead\tfailure_rate\t2026-12-05\t0.010\t0.030\t\n' >> "${IN}/changepoints.tsv"
  detect
  [ "$(cp_impact changepoint:dev-lead:failure_rate)" = 0.22 ]   # not +200% = \$21.83
  # a cost series keeps the relative change: +25%
  [ "$(cp_impact changepoint:dev-lead:p90_cost_usd)" = 2.73 ]
}

@test "change point: a rate rising from 0 has a finite impact, its absolute change (#3041)" {
  printf 'change\tdev-lead\tfailure_rate\t2026-12-05\t0.000\t0.100\t\n' >> "${IN}/changepoints.tsv"
  detect
  [ "$(cp_impact changepoint:dev-lead:failure_rate)" = 1.09 ]   # not 10x = \$109.15
  jq -e '.candidates[] | select(.key == "changepoint:dev-lead:failure_rate") | .title | contains("up new") | not' <<< "$output"
}

@test "change point: fallback_rate files at its minimum absolute change, not below it (#3041)" {
  printf 'change\tdev-lead\tfallback_rate\t2026-12-05\t0.010\t0.060\t\n' >> "${IN}/changepoints.tsv"
  detect
  has_key 'changepoint:dev-lead:fallback_rate'
  sed -i 's/\t0\.010\t0\.060\t/\t0.010\t0.059\t/' "${IN}/changepoints.tsv"
  detect
  run ! has_key 'changepoint:dev-lead:fallback_rate'
  # the minimum is per series: the same change on failure_rate files
  sed -i 's/fallback_rate/failure_rate/' "${IN}/changepoints.tsv"
  detect
  has_key 'changepoint:dev-lead:failure_rate'
}

@test "config: a minimum absolute change for a series that cannot file exits 2 (#3041)" {
  run python3 "$PY" detect --dir "$IN" --start 2026-11-30 --end 2026-12-13 --week 2026-12-21 \
    --config "$(config_with '.detections.changepoint.min_absolute_increase = {"fallbck_rate": 0.05}')"
  [ "$status" -eq 2 ]
}

@test "change point: a later change point ends the new level" {
  printf 'change\tdev-lead\tp90_cost_usd\t2026-12-12\t2.50\t1.00\t\n' >> "${IN}/changepoints.tsv"
  detect
  run ! has_key 'changepoint:dev-lead:p90_cost_usd'
}

@test "change point: days after the persona's last observed run do not count as sustained" {
  # dev-lead's runs end 2026-12-10; the 2026-12-09 shift has two observed days, not five.
  python3 - "${IN}/run-features-window.csv" <<'PY'
import csv, sys
p = sys.argv[1]
rows = list(csv.reader(open(p, newline="")))
h = rows[0]
i, t = h.index("persona"), h.index("first_event_ts")
keep = [r for r in rows[1:] if not (r[i] == "dev-lead" and r[t][:10] > "2026-12-10")]
with open(p, "w", newline="") as f:
    w = csv.writer(f, quoting=csv.QUOTE_ALL)
    w.writerow(h)
    w.writerows(keep)
PY
  detect
  run ! has_key 'changepoint:dev-lead:p90_cost_usd'
}

@test "MAD: 3 runs on one metric within 7 days files; 3 runs over 8 days does not" {
  detect
  has_key 'mad:dev-lead:tool_failures'
  set_cell "${IN}/run-features-window.csv" run_id 8003 first_event_ts '2026-12-08 09:00:00.000'
  detect
  run ! has_key 'mad:dev-lead:tool_failures'
}

@test "MAD: one run with z = 6 on cost_usd files; z = 5.99 does not" {
  detect
  has_key 'mad:dev-lead:cost_usd'
  run ! has_key 'mad:pr-review:cost_usd'   # z = 5
  set_cell "${IN}/run-outliers-mad.csv" run_id 8004 z_score 5.99
  detect
  run ! has_key 'mad:dev-lead:cost_usd'
}

@test "tool loop: 3 sessions with one tool within 7 days costing \$5 files; \$4.99 or 2 sessions does not" {
  detect
  has_key 'loop:dev-lead:Bash:failure-streak'
  run ! has_key 'loop:pr-review:Read:same-tool'   # one session
  set_cell "${IN}/tool-loops.csv" session_id s8 cost_usd 0.99
  detect
  run ! has_key 'loop:dev-lead:Bash:failure-streak'
  cp "${FIX}/tool-loops.csv" "${IN}/"
  set_cell "${IN}/tool-loops.csv" session_id s8 raw_source laptop
  detect
  run ! has_key 'loop:dev-lead:Bash:failure-streak'
}

@test "tool loop: a measure below the persona p99 does not group, even when the session qualified through another" {
  detect
  has_key 'loop:dev-lead:Bash:failure-streak'
  awk 'NR==1{print $0 ",\"longest_failure_streak_p99\""; next} {print $0 ",\"100\""}' \
    "${FIX}/tool-loops.csv" > "${IN}/tool-loops.csv"
  detect
  run ! has_key 'loop:dev-lead:Bash:failure-streak'
}

@test "cost per outcome: 2x the persona's figure over 20 attempts is a candidate needing 2 weeks; below is not" {
  detect
  has_key 'cpo:dev-lead:combsmith/markets'
  [ "$(jq '.candidates[] | select(.key == "cpo:dev-lead:combsmith/markets") | .streak_required' <<< "$output")" -eq 2 ]
  run ! has_key 'cpo:dev-lead:private'   # 1.5x
  set_cell "${IN}/cost-per-outcome.csv" cost_per_success_usd 4.00 cost_per_success_usd 3.99
  detect
  run ! has_key 'cpo:dev-lead:combsmith/markets'
  cp "${FIX}/cost-per-outcome.csv" "${IN}/"
  set_cell "${IN}/cost-per-outcome.csv" cost_per_success_usd 4.00 attempts 19
  detect
  run ! has_key 'cpo:dev-lead:combsmith/markets'
}

@test "no success: \$5 with no successful attempt files for that work item; \$4.99 does not (#3041)" {
  detect
  has_key 'nosuccess:combsmith/broodly:pr-51'
  ev="$(jq -r '.candidates[] | select(.key == "nosuccess:combsmith/broodly:pr-51") | .evidence' <<< "$output")"
  [[ "$ev" == *"https://github.com/combsmith/broodly/pull/51"* ]]
  [[ "$ev" != *"pull/61"* ]]   # $1.00
  # one candidate per work item: the $1.00 item has none of its own
  run ! has_key 'nosuccess:combsmith/markets:pr-61'
  [ "$(grep -c '^nosuccess:' <<< "$KEYS")" -eq 1 ]
  set_cell "${IN}/cost-per-outcome.csv" cost_usd 5.00 cost_usd 4.99
  detect
  run ! has_key 'nosuccess:combsmith/broodly:pr-51'
}

@test "no success: held-only attempts file; zero failed and zero held does not" {
  set_cell "${IN}/cost-per-outcome.csv" work_item_number 51 failed_attempts 0
  set_cell "${IN}/cost-per-outcome.csv" work_item_number 51 held_attempts 2
  detect
  has_key 'nosuccess:combsmith/broodly:pr-51'
  set_cell "${IN}/cost-per-outcome.csv" work_item_number 51 held_attempts 0
  detect
  run ! has_key 'nosuccess:combsmith/broodly:pr-51'
}

@test "no success: next week's run updates the work item's open issue instead of filing again (#3041)" {
  issue_json 40 'nosuccess:combsmith/broodly:pr-51' 2026-12-14 | jq -s . > "$GH_ANOMALY"
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q 'broodly/pull/51' "${GH_BODIES}/edit-40.md"
  grep -q '^- 2026-12-21: re-flagged' "${GH_BODIES}/edit-40.md"
  run ! grep -q 'key=nosuccess:' "${GH_BODIES}"/create-*.md
}

@test "no success: a closed item's cooldown holds back only that item, not another (#3041)" {
  # a second item over the floor
  set_cell "${IN}/cost-per-outcome.csv" work_item_number 61 cost_usd 6.00
  issue_json 40 'nosuccess:combsmith/broodly:pr-51' 2026-12-14 CLOSED 2026-12-15T10:00:00Z | jq -s . > "$GH_ANOMALY"
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # PR 51 is in its cooldown: no new issue for it; PR 61 files its own
  run ! grep -q 'key=nosuccess:combsmith/broodly:pr-51 -->' "${GH_BODIES}"/create-*.md
  grep -q 'key=nosuccess:combsmith/markets:pr-61 -->' "${GH_BODIES}"/create-*.md
}

@test "no success: an issue filed under an old weekly roll-up key stands for the items it links (#3041)" {
  old_issue() {
    issue_json 40 'nosuccess:2026-W51' 2026-12-14 "$@" \
      | jq '.body |= sub("OLD EVIDENCE"; "| [combsmith/broodly PR #51](https://github.com/combsmith/broodly/pull/51) | 2 |")' \
      | jq -s .
  }
  old_issue > "$GH_ANOMALY"
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -qx '<!-- otel-anomaly key=nosuccess:combsmith/broodly:pr-51 -->' "${GH_BODIES}/edit-40.md"
  run ! grep -q 'key=nosuccess:' "${GH_BODIES}"/create-*.md
  # closed under 14 days ago: the cooldown holds for the item it linked
  old_issue CLOSED 2026-12-15T10:00:00Z > "$GH_ANOMALY"
  rm -f "${GH_BODIES}"/*
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q 'key=nosuccess:' "${GH_BODIES}"/create-*.md
}

@test "no success: duplicate open legacy weekly issues for one item collapse to one, the extras are closed (#3041)" {
  link='| [combsmith/broodly PR #51](https://github.com/combsmith/broodly/pull/51) | 2 |'
  other='| [combsmith/markets PR #61](https://github.com/combsmith/markets/pull/61) | 1 |'
  { issue_json 40 'nosuccess:2026-W50' 2026-12-07 | jq --arg l "$link" '.body |= sub("OLD EVIDENCE"; $l)'
    issue_json 41 'nosuccess:2026-W51' 2026-12-14 | jq --arg l "$link" '.body |= sub("OLD EVIDENCE"; $l)'
    issue_json 42 'nosuccess:2026-W51' 2026-12-14 | jq --arg l "$link"$'\n'"$other" '.body |= sub("OLD EVIDENCE"; $l)'
  } | jq -s . > "$GH_ANOMALY"
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -qx '<!-- otel-anomaly key=nosuccess:combsmith/broodly:pr-51 -->' "${GH_BODIES}/edit-40.md"
  run ! grep -q "key=nosuccess:" "${GH_BODIES}"/create-*.md
  # 41 linked only this item: a duplicate, closed. 42 also links PR 61: kept open.
  grep -q 'issue close 41' "$GH_LOG"
  # a duplicate is not an outcome: labelled duplicate, never not-seen-again
  grep -q 'issue edit 41 -R combsmith/.github-private --add-label otel-anomaly:duplicate' "$GH_LOG"
  ! grep -q 'issue edit 41 .*otel-anomaly:not-seen-again' "$GH_LOG" || false
  run ! grep -q 'issue close 42' "$GH_LOG"
}

@test "no success: a legacy roll-up linking two flagged items is taken over by one; the other files its own (#3041)" {
  set_cell "${IN}/cost-per-outcome.csv" work_item_number 61 cost_usd 6.00
  link=$'| [combsmith/broodly PR #51](https://github.com/combsmith/broodly/pull/51) | 2 |\n| [combsmith/markets PR #61](https://github.com/combsmith/markets/pull/61) | 1 |'
  issue_json 40 'nosuccess:2026-W51' 2026-12-14 | jq --arg l "$link" '.body |= sub("OLD EVIDENCE"; $l)' | jq -s . > "$GH_ANOMALY"
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # one item takes #40 over; the other lost it to that rewrite and is filed now, not a week later
  taker="$(sed -n 's/^<!-- otel-anomaly key=\(nosuccess:[^ ]*\) -->$/\1/p' "${GH_BODIES}/edit-40.md")"
  case "$taker" in
    nosuccess:combsmith/broodly:pr-51) other=nosuccess:combsmith/markets:pr-61 ;;
    nosuccess:combsmith/markets:pr-61) other=nosuccess:combsmith/broodly:pr-51 ;;
    *) echo "edit-40 key: '$taker'"; false ;;
  esac
  grep -q "key=${other} -->" "${GH_BODIES}"/create-*.md
}

@test "no success: a legacy roll-up stays open while one of its items is flagged, and closes once when all are quiet (#3041)" {
  reports_between
  rollup() {
    issue_json 40 'nosuccess:2026-W48' 2026-11-30 | jq --arg l "$1" '.body |= sub("OLD EVIDENCE"; $l)' | jq -s . > "$GH_ANOMALY"
  }
  # PR 51 is flagged this week, PR 52 has been quiet since 2026-11-30
  rollup $'| [combsmith/broodly PR #51](https://github.com/combsmith/broodly/pull/51) | 2 |\n| [combsmith/broodly PR #52](https://github.com/combsmith/broodly/pull/52) | 1 |'
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -qx '<!-- otel-anomaly key=nosuccess:combsmith/broodly:pr-51 -->' "${GH_BODIES}/edit-40.md"
  run ! grep -q 'issue close 40' "$GH_LOG"
  # PRs 52 and 53, both quiet for three weeks: closed, once
  : > "$GH_LOG"
  rollup $'| [combsmith/broodly PR #52](https://github.com/combsmith/broodly/pull/52) | 2 |\n| [combsmith/broodly PR #53](https://github.com/combsmith/broodly/pull/53) | 1 |'
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(grep -c 'issue close 40' "$GH_LOG")" -eq 1 ]
}

@test "precision: an issue closed as a duplicate is filed but not decided (#3041)" {
  issue_json 50 'nosuccess:2026-W51' 2026-12-14 CLOSED "" '[{"name":"otel-anomaly"},{"name":"otel-anomaly:duplicate"}]' | jq -s . > "$GH_ANOMALY"
  run python3 "$PY" precision --issues "$GH_ANOMALY" --week 2026-12-21
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'| Work items with no success | 1 | 0 | 0 | 0 | 0 | 0 | n/a |'* ]] || { echo "$output"; false; }
}

@test "MAD: a key under mad.min_impact_usd a week files nothing; at it, it files (#3026)" {
  detect
  impact="$(jq '.candidates[] | select(.key == "mad:dev-lead:tool_failures") | .impact_usd' <<< "$output")"
  [ -n "$impact" ]
  jq --argjson m "$impact" '.detections.mad.min_impact_usd = $m' "$CONFIG" > "${T}/at.json"
  detect "$IN" "${T}/at.json"
  has_key 'mad:dev-lead:tool_failures'
  jq --argjson m "$impact" '.detections.mad.min_impact_usd = ($m + 0.01)' "$CONFIG" > "${T}/over.json"
  detect "$IN" "${T}/over.json"
  run ! has_key 'mad:dev-lead:tool_failures'
  # the gate is per key: the costlier cost_usd key still files
  has_key 'mad:dev-lead:cost_usd'
}

@test "MAD: the committed min_impact_usd drops the fixtures' cent-sized outliers (#3026)" {
  detect "$IN" <(jq '.max_flag_share = 1' "$REAL_CONFIG")
  run ! has_key 'mad:dev-lead:tool_failures'
  has_key 'mad:dev-lead:cost_usd'   # $5.50 a week
}

@test "mad: the impact is a weekly figure (the window is two weeks)" {
  detect
  [ "$(jq '.candidates[] | select(.key == "mad:dev-lead:cost_usd") | .impact_usd' <<< "$output")" = 5.5 ]
}

@test "auto-close: a markdown-emphasised or host-suffixed PR reference" {
  issue_json 50 'loop:dev-lead:Read:same-tool' 2026-11-30 | jq -s . > "$GH_ANOMALY"
  reports_between   # both weeks since the flag were reported
  built
  echo '[{"number": 7, "title": "fix", "body": "Closes _#50_"}]' > "$GH_PRS"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q $'\tissue close 50' "$GH_LOG"
  echo '[{"number": 7, "title": "fix", "body": "see https://notgithub.com/combsmith/.github-private/issues/50"}]' > "$GH_PRS"
  : > "$GH_LOG"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q $'\tissue close 50' "$GH_LOG"
}

@test "precision: an open issue with a stale not-seen-again label is not counted as decided" {
  issue_json 50 'loop:dev-lead:Read:same-tool' 2026-12-14 OPEN "" '[{"name":"otel-anomaly"},{"name":"otel-anomaly:not-seen-again"}]' | jq -s . > "$GH_ANOMALY"
  run python3 "$PY" precision --issues "$GH_ANOMALY" --week 2026-12-21
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'| Tool loop | 1 | 1 | 0 | 0 | 0 | 0 | n/a |'* ]]
}

@test "Isolation Forest alone files nothing" {
  for f in run-outliers-mad tool-loops cost-per-outcome; do
    head -n 1 "${FIX}/${f}.csv" > "${IN}/${f}.csv"
  done
  head -n 1 "${FIX}/changepoints.tsv" > "${IN}/changepoints.tsv"
  detect
  [ -z "$KEYS" ]
  # and the flagged runs are in the window
  grep -q $'\t8001\t' "${IN}/iforest.tsv"
}

@test "Isolation Forest corroboration is listed in the other detection's evidence" {
  detect
  ev="$(jq -r '.candidates[] | select(.key == "mad:dev-lead:tool_failures") | .evidence' <<< "$output")"
  block="$(awk '/^### Isolation Forest/{p=1; next} /^### /{p=0} p' <<< "$ev")"
  [[ "$block" == *"actions/runs/8001/attempts/1"*"anomaly score 0.712"* ]]
}

@test "an analysis that did not run is reported as not run, not as quiet" {
  echo "FAILED: x" > "${IN}/tool-loops.error"
  detect
  [ "$(jq '.ran.loop' <<< "$output")" = false ]
  run ! has_key 'loop:dev-lead:Bash:failure-streak'
}

@test "the body is self-contained: threshold, numbers, links, corroboration, version, hypothesis" {
  detect
  ev="$(jq -r '.candidates[] | select(.key == "mad:dev-lead:tool_failures") | .evidence' <<< "$output")"
  [[ "$ev" == *"**Threshold crossed:** 3 runs of dev-lead flagged on tool_failures within 7 days"* ]]
  [[ "$ev" == *"| 13.49 |"* ]]
  [[ "$ev" == *"https://github.com/combsmith/broodly/pull/51"* ]]
  [[ "$ev" == *"### Isolation Forest corroboration"* ]]
  [[ "$ev" == *"Claude Code version of these runs: 2.1.41 (3 runs)"* ]]
  [[ "$ev" == *"### Hypothesis"* ]]
  ev="$(jq -r '.candidates[] | select(.key == "changepoint:dev-lead:p90_cost_usd") | .evidence' <<< "$output")"
  [[ "$ev" == *"| dev-lead | p90_cost_usd | 2026-12-09 | 2 | 2.5 | +25% | 5 |"* ]]
  [[ "$ev" == *"ring next -> stable on 2026-12-08"* ]]
}

# ---------------------------------------------------------------------------
# publish: filing
# ---------------------------------------------------------------------------

@test "publish: one issue per new key, created without dev-lead, sub-issue of #2882, then labelled by dev-lead's PAT" {
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; cat "$GH_LOG"; false; }
  # five new keys (cpo waits for its second week)
  [ "$(grep -c $'\tissue create .*--title OTel anomaly: ' "$GH_LOG")" -eq 5 ]
  run ! grep -E $'\tissue create .*--label ([^ ]*,)?dev-lead( |,|$)' "$GH_LOG"
  grep $'\tissue create .*--title OTel anomaly: ' "$GH_LOG" | grep -q -- '--label otel-anomaly --body-file'
  for n in 101 102 103 104 105; do
    grep -qx $'gt\tapi repos/combsmith/.github-private/issues/2882/sub_issues -X POST -F sub_issue_id=9'"$n" "$GH_LOG"
    grep -qx $'pat\tissue edit '"$n"$' -R combsmith/.github-private --add-label dev-lead' "$GH_LOG"
    # the label call comes after the create, as its own call
    c="$(grep -n $'\tissue create' "$GH_LOG" | sed -n "$((n - 100))p" | cut -d: -f1)"
    l="$(grep -n $'\tissue edit '"$n"' .*--add-label dev-lead' "$GH_LOG" | head -n 1 | cut -d: -f1)"
    [ "$l" -gt "$c" ]
    grep -q '^<!-- otel-anomaly key=[^ ]* -->$' "${GH_BODIES}/create-${n}.md"
  done
  # only the label calls use the PAT
  [ "$(grep -c '^pat' "$GH_LOG")" -eq "$(grep -c $'^pat\tissue edit [0-9]* -R combsmith/.github-private --\\(add\\|remove\\)-label dev-lead$' "$GH_LOG")" ]
  run ! grep -q $'\tissue comment' "$GH_LOG"
}

@test "publish: issues opened in order of impact, the report lists them" {
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q 'key=mad:dev-lead:cost_usd -->' "${GH_BODIES}/create-101.md"
  grep -q 'key=loop:dev-lead:Bash:failure-streak -->' "${GH_BODIES}/create-102.md"
  grep -q 'key=nosuccess:combsmith/broodly:pr-51 -->' "${GH_BODIES}/create-105.md"
  r="${GH_BODIES}/edit-17.md"
  [ ! -e "$r" ]
  grep -q '^## Investigation issues (#2910)' "${OUT}/report-full.md"
  grep -q '^| `mad:dev-lead:cost_usd` | new issue | \$5.50 |' "${OUT}/report-full.md"
  grep -q '^| `cpo:dev-lead:combsmith/markets` | waiting: crossed in 1 of 2 consecutive weekly runs |' "${OUT}/report-full.md"
}

@test "publish: the dev-lead label is not re-added when a dev-lead run started" {
  built
  jq -r '.candidates[].title' "${OUT}/candidates.json" \
    | jq -R '{displayTitle: ., createdAt: "2099-01-01T00:00:00Z"}' | jq -s . > "$GH_RUNS"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q $'\trun list -R combsmith/.github-private --workflow dev-lead.yml --event issues' "$GH_LOG"
  run ! grep -q -- '--remove-label dev-lead' "$GH_LOG"
  [ "$(grep -c $'^pat\tissue edit 101 .*--add-label dev-lead' "$GH_LOG")" -eq 1 ]
}

@test "publish: with no dev-lead run, the label is removed and re-added once" {
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(grep -c $'^pat\tissue edit 101 -R combsmith/.github-private --remove-label dev-lead$' "$GH_LOG")" -eq 1 ]
  [ "$(grep -c $'^pat\tissue edit 101 -R combsmith/.github-private --add-label dev-lead$' "$GH_LOG")" -eq 2 ]
  [[ "$output" == *"#101: no dev-lead run within 0s; the dev-lead label was removed and re-added once"* ]]
}

@test "publish: a failed issue create, sub-issue POST or dev-lead label exits 1" {
  built
  GH_FAIL_CREATE=1 publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not open the issue for"* ]]
  built
  GH_FAIL_SUB=1 publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not be added as a sub-issue of #2882"* ]]
  built
  GH_FAIL_LABEL=1 publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"could not add the dev-lead label"* ]]
}

@test "publish: an open issue left without its dev-lead label gets it on the next run" {
  issue_json 40 'mad:dev-lead:cost_usd' 2026-12-07 | jq -s . > "$GH_ANOMALY"
  built
  GH_FAIL_LABEL=1 publish
  [ "$status" -eq 1 ]
  : > "$GH_LOG"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q $'^pat\tissue edit 40 -R combsmith/.github-private --add-label dev-lead$' "$GH_LOG"
  # an issue that already has the label is not touched
  : > "$GH_LOG"
  issue_json 40 'mad:dev-lead:cost_usd' 2026-12-07 OPEN "" '[{"name":"otel-anomaly"},{"name":"dev-lead"}]' | jq -s . > "$GH_ANOMALY"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q $'issue edit 40 .*--add-label dev-lead' "$GH_LOG"
}

@test "publish: a daily surge issue shares the label but is left alone (#3042)" {
  jq -n '[{number: 60, title: "OTel surge: x", state: "OPEN", closedAt: null, createdAt: "2026-12-21T09:00:00Z",
    body: "<!-- otel-surge key=surge:2026-12-21:dev-lead -->", labels: [{name: "otel-anomaly"}]}]' > "$GH_ANOMALY"
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -Eq 'issue (edit|close) 60 |issues/60' "$GH_LOG"
}

@test "publish: a failed sub-issue link leaves the issue unlabelled and the next run retries the link" {
  built
  GH_FAIL_SUB=1 publish
  [ "$status" -eq 1 ]
  run ! grep -q $'^pat\tissue edit 101 .*--add-label dev-lead' "$GH_LOG"
  issue_json 40 'mad:dev-lead:cost_usd' 2026-12-07 | jq -s . > "$GH_ANOMALY"
  : > "$GH_LOG"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q $'^gt\tapi repos/combsmith/.github-private/issues/2882/sub_issues -X POST -F sub_issue_id=940' "$GH_LOG"
  grep -q $'^pat\tissue edit 40 -R combsmith/.github-private --add-label dev-lead$' "$GH_LOG"
}

@test "publish: a dev-lead run with the same title from before the label does not count as started" {
  built
  jq -r '.candidates[].title' "${OUT}/candidates.json" \
    | jq -R '{displayTitle: ., createdAt: "2000-01-01T00:00:00Z"}' | jq -s . > "$GH_RUNS"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(grep -c $'^pat\tissue edit 101 -R combsmith/.github-private --remove-label dev-lead$' "$GH_LOG")" -eq 1 ]
  [ "$(grep -c $'^pat\tissue edit 101 -R combsmith/.github-private --add-label dev-lead$' "$GH_LOG")" -eq 2 ]
}

@test "publish: an open issue with the key gets its body updated, history kept, and no comment" {
  issue_json 40 'mad:dev-lead:cost_usd' 2026-12-07 | jq -s . > "$GH_ANOMALY"
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q $'^gt\tissue edit 40 -R combsmith/.github-private --body-file ' "$GH_LOG"
  b="${GH_BODIES}/edit-40.md"
  run ! grep -q 'OLD EVIDENCE' "$b"
  grep -q '^## Evidence (week of 2026-12-21)' "$b"
  grep -q '^- 2026-12-07: first flagged$' "$b"
  grep -q '^- 2026-12-21: re-flagged' "$b"
  grep -q '^<!-- otel-anomaly-last-flagged 2026-12-21 -->$' "$b"
  run ! grep -q 'key=mad:dev-lead:cost_usd' "${GH_BODIES}"/create-*.md
  run ! grep -q $'\tissue comment' "$GH_LOG"
  [ "$(grep -c $'\tissue create .*--title OTel anomaly: ' "$GH_LOG")" -eq 4 ]
}

@test "publish: a key closed under 14 days ago does nothing" {
  issue_json 41 'mad:dev-lead:cost_usd' 2026-12-07 CLOSED 2026-12-08T10:00:00Z \
    '[{"name":"otel-anomaly"},{"name":"otel-anomaly:fixed"}]' | jq -s . > "$GH_ANOMALY"
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q 'key=mad:dev-lead:cost_usd' "${GH_BODIES}"/create-*.md
  run ! grep -q $'\tissue edit 41' "$GH_LOG"
  grep -q '^| `mad:dev-lead:cost_usd` | none: #41 closed on 2026-12-08, under 14 days ago |' "${OUT}/report-full.md"
}

@test "publish: a key closed 14 or more days ago opens a new issue linking the old one" {
  issue_json 41 'mad:dev-lead:cost_usd' 2026-11-30 CLOSED 2026-12-07T10:00:00Z | jq -s . > "$GH_ANOMALY"
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q 'key=mad:dev-lead:cost_usd' "${GH_BODIES}/create-101.md"
  grep -q 'An earlier issue for this key, #41, was closed on 2026-12-07' "${GH_BODIES}/create-101.md"
}

@test "publish: the cap keeps the largest impacts; the rest are listed under Over the cap" {
  built "$(config_with '.max_new_issues_per_week = 2')"
  cp "${T}/cfg.json" "${T}/cap.json"
  # plan reads the committed config: run it through the CLI with the capped one
  run python3 "$PY" plan --candidates "${OUT}/candidates.json" --issues "$GH_ANOMALY" --reports "$GH_REPORTS" \
    --prs "$GH_PRS" --week 2026-12-21 --today 2026-12-21 --repo combsmith/.github-private --config "${T}/cap.json"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(jq -r '[.create[].key] | join(" ")' <<< "$output")" = "mad:dev-lead:cost_usd loop:dev-lead:Bash:failure-streak" ]
  [ "$(jq -r '[.over_cap[].key] | join(" ")' <<< "$output")" = "changepoint:dev-lead:p90_cost_usd mad:dev-lead:tool_failures nosuccess:combsmith/broodly:pr-51" ]
  sec="$(jq -r '.report_section' <<< "$output")"
  over="$(awk '/^### Over the cap/{p=1; next} /^### /{p=0} p' <<< "$sec")"
  [[ "$over" == *'- `mad:dev-lead:tool_failures` ($1.90 a week)'* ]]
  [[ "$over" == *'- `nosuccess:combsmith/broodly:pr-51`'* ]]
  [[ "$over" != *'mad:dev-lead:cost_usd'* ]]
}

@test "publish: an updated open issue does not count against the cap" {
  issue_json 40 'mad:dev-lead:cost_usd' 2026-12-07 | jq -s . > "$GH_ANOMALY"
  built
  run python3 "$PY" plan --candidates "${OUT}/candidates.json" --issues "$GH_ANOMALY" --reports "$GH_REPORTS" \
    --prs "$GH_PRS" --week 2026-12-21 --today 2026-12-21 --repo combsmith/.github-private \
    --config "$(config_with '.max_new_issues_per_week = 1')"
  [ "$(jq '.update | length' <<< "$output")" -eq 1 ]
  [ "$(jq -r '.create[0].key' <<< "$output")" = "loop:dev-lead:Bash:failure-streak" ]
}

@test "publish: issues already opened this week use up the cap, closed or not" {
  { issue_json 60 'mad:dev-lead:cost_usd' 2026-12-21; issue_json 61 'loop:dev-lead:Bash:failure-streak' 2026-12-21; } | jq -s . > "$GH_ANOMALY"
  jq '.[0].createdAt = "2026-12-21T01:00:00Z" | .[1].createdAt = "2026-12-22T01:00:00Z" | .[1].state = "CLOSED" | .[1].closedAt = "2026-12-22T02:00:00Z"' "$GH_ANOMALY" > "${T}/a.json"
  built
  run python3 "$PY" plan --candidates "${OUT}/candidates.json" --issues "${T}/a.json" --reports "$GH_REPORTS" \
    --prs "$GH_PRS" --week 2026-12-21 --today 2026-12-23 --repo combsmith/.github-private \
    --config "$(config_with '.max_new_issues_per_week = 2')"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$(jq '.create | length' <<< "$output")" -eq 0 ]
}

@test "auto-close: an open key not flagged for 3 weekly runs is closed as not-seen-again" {
  issue_json 50 'loop:dev-lead:Read:same-tool' 2026-11-30 | jq -s . > "$GH_ANOMALY"
  reports_between   # both weeks since the flag were reported
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -qx $'gt\tissue edit 50 -R combsmith/.github-private --add-label otel-anomaly:not-seen-again' "$GH_LOG"
  grep -q $'^gt\tissue close 50 -R combsmith/.github-private --reason not planned --comment Closed by the weekly OTel anomaly report: `loop:dev-lead:Read:same-tool` was not flagged again for 3 weekly runs' "$GH_LOG"
}

@test "auto-close: not after 2 quiet weeks, not with an open PR, not when its analysis did not run" {
  issue_json 50 'loop:dev-lead:Read:same-tool' 2026-12-07 | jq -s . > "$GH_ANOMALY"
  reports_between   # both weeks since the flag were reported
  built
  publish
  run ! grep -q $'\tissue close 50' "$GH_LOG"

  : > "$GH_LOG"
  issue_json 50 'loop:dev-lead:Read:same-tool' 2026-11-30 | jq -s . > "$GH_ANOMALY"
  echo '[{"number": 7, "title": "fix loops", "body": "Closes #50"}]' > "$GH_PRS"
  publish
  run ! grep -q $'\tissue close 50' "$GH_LOG"
  grep -q '#50 kept open: an open PR references it' "${OUT}/report-full.md"

  : > "$GH_LOG"
  echo '[]' > "$GH_PRS"
  jq '.ran.loop = false' "${OUT}/candidates.json" > "${T}/c.json" && mv "${T}/c.json" "${OUT}/candidates.json"
  publish
  run ! grep -q $'\tissue close 50' "$GH_LOG"
}

@test "auto-close: an open PR for another repository's issue with the same number does not keep it open" {
  issue_json 50 'loop:dev-lead:Read:same-tool' 2026-11-30 | jq -s . > "$GH_ANOMALY"
  reports_between   # both weeks since the flag were reported
  built
  echo '[{"number": 7, "title": "fix", "body": "Fixes https://github.com/combsmith/ContentTwin/issues/50 and other/repo#50"}]' > "$GH_PRS"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q $'\tissue close 50' "$GH_LOG"
  echo '[{"number": 7, "title": "fix", "body": "Fixes https://github.com/combsmith/.github-private/issues/50"}]' > "$GH_PRS"
  : > "$GH_LOG"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q $'\tissue close 50' "$GH_LOG"
}

@test "auto-close: weeks whose analysis failed do not count as quiet (last report's quiet marker)" {
  issue_json 50 'loop:dev-lead:Read:same-tool' 2026-11-30 | jq -s . > "$GH_ANOMALY"
  printf '[{"number": 16, "title": "OTel anomaly report 2026-12-14", "body": "x\\n<!-- otel-anomaly-quiet loop:dev-lead:Read:same-tool=1 -->\\n"}]' > "$GH_REPORTS"
  built
  publish
  run ! grep -q $'\tissue close 50' "$GH_LOG"
  grep -q '^<!-- otel-anomaly-quiet loop:dev-lead:Read:same-tool=2 -->$' "${OUT}/report-full.md"
}

@test "cost per outcome: files in the second consecutive week, from last week's report marker" {
  printf '[{"number": 16, "title": "OTel anomaly report 2026-12-14", "body": "x\\n<!-- otel-anomaly-streaks cpo:dev-lead:combsmith/markets=1 -->\\n"}]' > "$GH_REPORTS"
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -l 'key=cpo:dev-lead:combsmith/markets' "${GH_BODIES}"/create-*.md
  grep -q '^<!-- otel-anomaly-streaks cpo:dev-lead:combsmith/markets=2 -->$' "${OUT}/report-full.md"
  # and the weekly report is updated with the section
  grep -q $'\tissue create .*--title OTel anomaly report 2026-12-21' "$GH_LOG"
}

@test "cost per outcome: one week alone files nothing and starts the streak" {
  built
  publish
  run ! grep -q 'key=cpo:' "${GH_BODIES}"/create-*.md
  grep -q '^<!-- otel-anomaly-streaks cpo:dev-lead:combsmith/markets=1 -->$' "${OUT}/report-full.md"
}

@test "labels: otel-anomaly and the four outcome labels are created when missing" {
  built
  GH_LABELS_MISSING=1 run bash "$SCRIPT" publish "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  for l in otel-anomaly otel-anomaly:fixed otel-anomaly:wont-fix otel-anomaly:false-positive otel-anomaly:not-seen-again; do
    grep -q $'\tlabel create '"$l"' -R combsmith/.github-private ' "$GH_LOG" || { echo "missing $l"; false; }
  done
}

@test "precision: issues filed and outcomes per detection over the last 8 weeks" {
  {
    issue_json 60 'mad:dev-lead:a' 2026-12-01 CLOSED 2026-12-05T00:00:00Z '[{"name":"otel-anomaly"},{"name":"otel-anomaly:fixed"}]'
    issue_json 61 'mad:dev-lead:b' 2026-12-01 CLOSED 2026-12-05T00:00:00Z '[{"name":"otel-anomaly"},{"name":"otel-anomaly:false-positive"}]'
    issue_json 62 'mad:dev-lead:c' 2026-12-14
    issue_json 63 'loop:x:y:retries' 2026-12-01 CLOSED 2026-12-05T00:00:00Z '[{"name":"otel-anomaly"},{"name":"otel-anomaly:wont-fix"}]'
    issue_json 64 'mad:dev-lead:old' 2026-10-01 CLOSED 2026-10-05T00:00:00Z '[{"name":"otel-anomaly"},{"name":"otel-anomaly:fixed"}]'
  } | jq -s . > "$GH_ANOMALY"
  built
  publish
  r="${OUT}/report-full.md"
  grep -q '^### Precision, last 8 weeks' "$r"
  grep -qx '| Median/MAD outlier | 3 | 1 | 1 | 0 | 1 | 0 | 50% |' "$r"
  grep -qx '| Tool loop | 1 | 0 | 0 | 1 | 0 | 0 | 100% |' "$r"
  grep -qx '| Change point | 0 | 0 | 0 | 0 | 0 | 0 | n/a |' "$r"
}

# ---------------------------------------------------------------------------
# dry run and missing token
# ---------------------------------------------------------------------------

@test "dry run: prints the issues and bodies, writes nothing" {
  issue_json 40 'mad:dev-lead:cost_usd' 2026-12-07 | jq -s . > "$GH_ANOMALY"
  built
  ANOMALY_ISSUES_DRY_RUN=true run bash "$SCRIPT" publish "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"DRY-RUN"* ]]
  [[ "$output" == *"### would open: OTel anomaly: dev-lead Bash failure-streak loops in 3 sessions"* ]]
  [[ "$output" == *"### would update #40"*"## Evidence (week of 2026-12-21)"* ]]
  [[ "$output" == *"The report it would publish"*"## Investigation issues (#2910)"* ]]
  run ! grep -Eq $'\t(issue (create|edit|close|comment)|label create|api .* -X POST)' "$GH_LOG"
  run ! grep -q '^pat' "$GH_LOG"
}

@test "dry run: the default on pull requests" {
  built
  GITHUB_EVENT_NAME=pull_request run bash "$SCRIPT" publish "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"DRY-RUN"* ]]
  run ! grep -Eq $'\t(issue (create|edit|close)|label create|api .* -X POST)' "$GH_LOG"
}

@test "no dev-lead token: the plan is printed, no investigation issue is written, the report is published" {
  built
  DEV_LEAD_TOKEN='' run bash "$SCRIPT" publish "$OUT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"DEV_LEAD_TOKEN is not set"* ]]
  run ! grep -q $'\tissue create .*OTel anomaly: ' "$GH_LOG"
  grep -q $'\tissue create .*--title OTel anomaly report 2026-12-21' "$GH_LOG"
  grep -q '^Not filed this week: the job had no dev-lead token' "${OUT}/report-full.md"
}

@test "report section: shortened to the room the report leaves, the streak marker kept" {
  built
  plan_with() {
    run python3 "$PY" plan --candidates "${OUT}/candidates.json" --issues "$GH_ANOMALY" --reports "$GH_REPORTS" \
      --prs "$GH_PRS" --week 2026-12-21 --today 2026-12-21 --repo combsmith/.github-private \
      --config "$(config_with '.max_new_issues_per_week = 0')" "$@"
  }
  plan_with
  full="$(jq -r '.report_section' <<< "$output")"
  plan_with --max-section-chars 1000
  short="$(jq -r '.report_section' <<< "$output")"
  [ "${#short}" -lt "${#full}" ]
  [[ "$short" == *"<!-- otel-anomaly-streaks cpo:dev-lead:combsmith/markets=1 -->"* ]]
  [[ "$short" == *"left out for length"* || "$short" == *"and 5 more"* ]]
  # the publish step passes the room the report leaves
  grep -q -- '--max-section-chars "\$room"' "$SCRIPT"
}

# ---------------------------------------------------------------------------
# privacy
# ---------------------------------------------------------------------------

@test "privacy: no private repository by name or link, no account ID, ARN or bucket; costs are estimates" {
  # a tool name carrying an ARN, in three loop sessions
  set_cell "${IN}/tool-loops.csv" session_id s6 failure_streak_tool_names '[mcp__aws__arn:aws:s3:::otel-agent-telemetry-210987654321-us-east-1]'
  set_cell "${IN}/tool-loops.csv" session_id s7 failure_streak_tool_names '[mcp__aws__arn:aws:s3:::otel-agent-telemetry-210987654321-us-east-1]'
  set_cell "${IN}/tool-loops.csv" session_id s8 failure_streak_tool_names '[mcp__aws__arn:aws:s3:::otel-agent-telemetry-210987654321-us-east-1]'
  printf '<!-- otel-anomaly-report week-of=2026-12-21 -->\n' > "${OUT}/report.md"
  printf 'OTel anomaly report 2026-12-21\n' > "${OUT}/title"
  detect
  printf '%s\n' "$output" > "${OUT}/candidates.json"
  [ "$(grep -c '^loop:dev-lead:' <<< "$KEYS")" -eq 1 ]
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  for f in "${OUT}/candidates.json" "${OUT}/report-full.md" "${GH_BODIES}"/create-*.md; do
    for bad in secret-app ghsa 'runs/8003' 'runs/8008' 'pull/9)' 'pull/3)' 210987654321 'arn:aws' 's3://' otel-agent-telemetry; do
      if grep -qF -- "$bad" "$f"; then
        echo "$f contains '$bad':"; grep -nF -- "$bad" "$f"; false
      fi
    done
    # every repository link is to a public repository
    while IFS= read -r repo; do
      [[ "$repo" =~ ^combsmith/(broodly|markets|incubator|TalkTerm|\.github-private)$ ]] || { echo "link to $repo in $f"; false; }
    done < <(grep -Eo 'https://github\.com/[^/ )]+/[^/ )]+' "$f" | sed 's#https://github.com/##' | sort -u)
  done
  for f in "${GH_BODIES}"/create-*.md; do
    grep -q 'list-price estimate' "$f"
  done
  # the private run is a count
  grep -l 'Plus 1 run in a private repository' "${GH_BODIES}"/create-*.md
}

# ---------------------------------------------------------------------------
# build, workflow, docs, CI
# ---------------------------------------------------------------------------

@test "build: writes candidates.json beside the report" {
  mkdir -p "${T}/q"
  cp "${REPO_ROOT}/tests/fixtures/otel-anomaly-report/"* "${T}/q/"
  ANOMALY_INPUT_DIR="${T}/q" run bash "$SCRIPT" build "${T}/b"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  jq -e '.candidates | type == "array"' "${T}/b/candidates.json"
  [[ "$output" == *"investigation candidates: "* ]]
}

@test "workflow: candidates travel in the artifact; publish holds the PAT for the label only, actions: read, a dry-run input" {
  run python3 - "$WORKFLOW" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
on = wf.get("on", wf.get(True))
assert on["workflow_dispatch"]["inputs"]["issues_dry_run"]["type"] == "boolean"
a, p = wf["jobs"]["analyse"], wf["jobs"]["publish"]
up = [s for s in a["steps"] if "upload-artifact" in s.get("uses", "")][0]
assert "candidates.json" in up["with"]["path"], up
# the churn lookups (#3103) read public repositories with the job's own token
build = [s for s in a["steps"] if "otel-anomaly-report.sh build" in s.get("run", "")][0]
assert build["env"]["GH_TOKEN"] == "${{ github.token }}", build["env"]
assert p["permissions"] == {"contents": "read", "issues": "write", "pull-requests": "read", "actions": "read"}, p["permissions"]
assert p["timeout-minutes"] >= 25, p["timeout-minutes"]
step = [s for s in p["steps"] if "publish" in s.get("run", "")][0]
env = step["env"]
assert env["GH_TOKEN"] == "${{ github.token }}", env
assert env["DEV_LEAD_TOKEN"] == "${{ secrets.GH_PAT_DON_PETRY }}", env
assert "inputs.issues_dry_run" in env["ANOMALY_ISSUES_DRY_RUN"], env
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "docs: the investigation issues are described" {
  readme="${REPO_ROOT}/otel/athena/README.md"
  grep -q '^## Investigation issues' "$readme"
  for w in otel-anomaly:fixed otel-anomaly:wont-fix otel-anomaly:false-positive otel-anomaly:not-seen-again \
           'otel/anomaly-thresholds.json' 'DEV_LEAD_TOKEN' 'ANOMALY_ISSUES_DRY_RUN'; do
    grep -qF -- "$w" "$readme" || { echo "missing $w"; false; }
  done
}

@test "ci: the OTel job runs this suite" {
  grep -q 'tests/otel_anomaly_issues.bats' "${REPO_ROOT}/.github/workflows/lint.yml"
}

@test "auto-close: a detection the flag-rate guard suppressed does not count a quiet week" {
  issue_json 50 'loop:dev-lead:Read:same-tool' 2026-11-30 | jq -s . > "$GH_ANOMALY"
  built
  jq '.needs_tuning = [{"detection": "loop", "share": 0.5, "flagged": 5, "runs": 10}] | .candidates |= map(select(.detection != "loop"))' \
    "${OUT}/candidates.json" > "${T}/c.json" && mv "${T}/c.json" "${OUT}/candidates.json"
  publish
  run ! grep -q $'\tissue close 50' "$GH_LOG" || false
}

@test "auto-close: a change point series with insufficient data is not a quiet week" {
  issue_json 50 'changepoint:dev-lead:p90_cost_usd' 2026-11-30 | jq -s . > "$GH_ANOMALY"
  built
  jq '.ran.changepoint = true | .unevaluated_keys = ["changepoint:dev-lead:p90_cost_usd"]
      | .candidates |= map(select(.key != "changepoint:dev-lead:p90_cost_usd"))' \
    "${OUT}/candidates.json" > "${T}/c.json" && mv "${T}/c.json" "${OUT}/candidates.json"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q $'\tissue close 50' "$GH_LOG" || false
}

@test "auto-close: a change point series with no row at all is not a quiet week" {
  issue_json 50 'changepoint:dev-lead:hold_rate' 2026-11-30 | jq -s . > "$GH_ANOMALY"
  built
  jq '.ran.changepoint = true | .evaluated_keys = [] | .unevaluated_keys = []
      | .candidates |= map(select(.detection != "changepoint"))' \
    "${OUT}/candidates.json" > "${T}/c.json" && mv "${T}/c.json" "${OUT}/candidates.json"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q $'\tissue close 50' "$GH_LOG" || false
}

@test "auto-close: a MAD persona with too few baseline runs is not a quiet week" {
  issue_json 50 'mad:dev-lead:cost_usd' 2026-11-30 | jq -s . > "$GH_ANOMALY"
  built
  jq '.ran.mad = true | .unevaluated_prefixes = ["mad:dev-lead:"]
      | .candidates |= map(select(.detection != "mad"))' \
    "${OUT}/candidates.json" > "${T}/c.json" && mv "${T}/c.json" "${OUT}/candidates.json"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q $'\tissue close 50' "$GH_LOG" || false
}

@test "detect: a persona too_few_runs row is listed as an unevaluated MAD prefix" {
  built
  jq -e '.unevaluated_prefixes | index("mad:docs-writer:")' "${OUT}/candidates.json" >/dev/null
}

@test "precision: renders the table from the given issues" {
  issue_json 50 'loop:dev-lead:Read:same-tool' 2026-12-14 | jq -s . > "$GH_ANOMALY"
  run python3 "$PY" precision --issues "$GH_ANOMALY" --week 2026-12-21
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'### Precision, last'* ]]
  [[ "$output" == *'| Tool loop | 1 | 1 |'* ]]
}

@test "body limit: a section that fits beside the cut note is kept and the report is cut to nothing" {
  d="${T}/lim"; mkdir -p "$d"
  { printf 'report line\n%.0s' $(seq 1 100); printf '## Investigation issues (#2910)\n'; head -c 64800 /dev/zero | tr '\0' 'x'; printf '\n'; } > "${d}/report-full.md"
  # extract the function: the script dispatches on $1 when sourced
  fn="$(sed -n '/^enforce_body_limit() {/,/^}/p' "$SCRIPT")"
  run bash -c "$fn"$'\n'"enforce_body_limit '$d'"
  [ "$status" -eq 0 ]
  [ "$(wc -c < "${d}/report-full.md")" -le 65000 ]
  grep -q '^## Investigation issues (#2910)' "${d}/report-full.md"
}

@test "body limit: a section alone over the limit fails and leaves the body alone" {
  d="${T}/lim2"; mkdir -p "$d"
  { printf 'report line\n'; printf '## Investigation issues (#2910)\n'; head -c 65100 /dev/zero | tr '\0' 'x'; printf '\n'; } > "${d}/report-full.md"
  fn="$(sed -n '/^enforce_body_limit() {/,/^}/p' "$SCRIPT")"
  cp "${d}/report-full.md" "${d}/before.md"
  run bash -c "$fn"$'\n'"enforce_body_limit '$d'"
  [ "$status" -eq 1 ]
  cmp -s "${d}/before.md" "${d}/report-full.md"
}

# ---------------------------------------------------------------------------
# deferred edge cases from #2912 (#2937)
# ---------------------------------------------------------------------------

@test "auto-close: a re-flagged open issue loses a not-seen-again label left by a failed close (#2937)" {
  issue_json 40 'mad:dev-lead:cost_usd' 2026-12-07 OPEN "" \
    '[{"name":"otel-anomaly"},{"name":"otel-anomaly:not-seen-again"},{"name":"dev-lead"}]' | jq -s . > "$GH_ANOMALY"
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q $'^gt\tissue edit 40 -R combsmith/.github-private --body-file ' "$GH_LOG"
  grep -qx $'gt\tissue edit 40 -R combsmith/.github-private --remove-label otel-anomaly:not-seen-again' "$GH_LOG"
  # without the label, nothing is removed
  issue_json 40 'mad:dev-lead:cost_usd' 2026-12-07 OPEN "" '[{"name":"otel-anomaly"},{"name":"dev-lead"}]' | jq -s . > "$GH_ANOMALY"
  : > "$GH_LOG"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q -- '--remove-label otel-anomaly:not-seen-again' "$GH_LOG"
}

@test "auto-close: a failed close takes the outcome label off again and exits 1 (#2937)" {
  issue_json 50 'loop:dev-lead:Read:same-tool' 2026-11-30 | jq -s . > "$GH_ANOMALY"
  reports_between
  built
  GH_FAIL_CLOSE=1 publish
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  grep -qx $'gt\tissue edit 50 -R combsmith/.github-private --add-label otel-anomaly:not-seen-again' "$GH_LOG"
  grep -q $'^gt\tissue close 50 ' "$GH_LOG"
  grep -qx $'gt\tissue edit 50 -R combsmith/.github-private --remove-label otel-anomaly:not-seen-again' "$GH_LOG"
}

@test "auto-close: without last week's quiet marker, a week with no report is not a quiet week (#2937)" {
  issue_json 50 'loop:dev-lead:Read:same-tool' 2026-11-30 | jq -s . > "$GH_ANOMALY"
  built
  # no report since the flag: only this week was observed quiet
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q $'\tissue close 50' "$GH_LOG" || false
  grep -q '^<!-- otel-anomaly-quiet loop:dev-lead:Read:same-tool=1 -->$' "${OUT}/report-full.md"
  # one of the two weeks between was reported (the last, without a marker): two quiet weeks
  weekly_reports 2026-12-14
  : > "$GH_LOG"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q $'\tissue close 50' "$GH_LOG" || false
  grep -q '^<!-- otel-anomaly-quiet loop:dev-lead:Read:same-tool=2 -->$' "${OUT}/report-full.md"
  # both reported: three quiet weeks, closed
  reports_between
  : > "$GH_LOG"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q $'\tissue close 50' "$GH_LOG"
}

@test "detect: a too_few_runs row with no persona gives the prefix the candidate keys use (#2937)" {
  printf '"too_few_runs","persona","","","6","","","","","","","","","","","","","","",""\n' >> "${IN}/run-outliers-mad.csv"
  for id in 8001 8002 8003; do
    set_cell "${IN}/run-features-window.csv" run_id "$id" persona ""
    set_cell "${IN}/run-outliers-mad.csv" run_id "$id" persona ""
  done
  built
  jq -e '.candidates | any(.key == "mad:_no_persona_:tool_failures")' "${OUT}/candidates.json" >/dev/null
  jq -e '.unevaluated_prefixes | index("mad:_no_persona_:")' "${OUT}/candidates.json" >/dev/null
  run ! jq -e '.unevaluated_prefixes | index("mad:none:")' "${OUT}/candidates.json" || false
}

@test "auto-close: a MAD persona under 20 settled runs in the window is not a quiet week, whatever the query's baseline (#2937)" {
  issue_json 50 'mad:dev-lead:model_turns' 2026-11-30 | jq -s . > "$GH_ANOMALY"
  reports_between
  # dev-lead has 11 settled runs in the window; its rows say 40 runs in the query's baseline
  built
  jq -e '.unevaluated_prefixes | index("mad:dev-lead:")' "${OUT}/candidates.json" >/dev/null
  jq -e '.unevaluated_prefixes | index("mad:pr-review:")' "${OUT}/candidates.json" >/dev/null
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q $'\tissue close 50' "$GH_LOG" || false
  # 20 settled runs of one run kind (the 3 existing "none" runs plus 17): evaluated, and quiet
  add_runs 17 dev-lead
  built
  run ! jq -e '.unevaluated_prefixes | index("mad:dev-lead:")' "${OUT}/candidates.json" || false
  : > "$GH_LOG"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q $'\tissue close 50' "$GH_LOG"
}

@test "auto-close: a cost-per-outcome key with no cost per success, or too few attempts, is not a quiet week (#2937)" {
  issue_json 50 'cpo:dev-lead:combsmith/broodly' 2026-11-30 | jq -s . > "$GH_ANOMALY"
  reports_between
  # evaluated at 0.75x: quiet, so closed
  built
  run ! jq -e '.unevaluated_keys | index("cpo:dev-lead:combsmith/broodly")' "${OUT}/candidates.json" || false
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q $'\tissue close 50' "$GH_LOG"
  # no success in the 30 days: no ratio, so not a quiet week
  set_cell "${IN}/cost-per-outcome.csv" cost_per_success_usd 1.50 cost_per_success_usd ""
  built
  jq -e '.unevaluated_keys | index("cpo:dev-lead:combsmith/broodly")' "${OUT}/candidates.json" >/dev/null
  : > "$GH_LOG"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q $'\tissue close 50' "$GH_LOG" || false
  # under min_attempts: not judged either
  cp "${FIX}/cost-per-outcome.csv" "${IN}/"
  set_cell "${IN}/cost-per-outcome.csv" cost_per_success_usd 1.50 attempts 19
  built
  jq -e '.unevaluated_keys | index("cpo:dev-lead:combsmith/broodly")' "${OUT}/candidates.json" >/dev/null
}

@test "auto-close: a MAD persona with no runs in the window is not a quiet week (#2938)" {
  issue_json 51 'mad:ghost-persona:model_turns' 2026-11-30 | jq -s . > "$GH_ANOMALY"
  reports_between
  built
  jq -e '.evaluated_keys | index("mad:dev-lead:") == null' "${OUT}/candidates.json" >/dev/null
  run ! jq -e '.evaluated_keys | index("mad:ghost-persona:")' "${OUT}/candidates.json" || false
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -q $'\tissue close 51' "$GH_LOG" || false
}

# ---------------------------------------------------------------------------
# churn (#3037)
# ---------------------------------------------------------------------------

# churn_runs <n> <repository> <pr> <issue> <cost each> [first day]: n settled
# dev-lead runs on one work item, spread over 7 days from <first day> (default
# 2026-12-02). Every fourth run made an edit; every other one took 2 turns.
churn_runs() {
  python3 - "${IN}/run-features-window.csv" "$@" <<'PY'
import csv, datetime, sys
path, n, repo, pr, issue, cost = sys.argv[1:7]
day = datetime.date.fromisoformat(sys.argv[7] if len(sys.argv) > 7 else "2026-12-02")
rows = list(csv.DictReader(open(path, newline="")))
fields = list(rows[0].keys())
if "edit_calls" not in fields:
    fields.append("edit_calls")
    for r in rows:
        r["edit_calls"] = "0"
base = 50000 + len(rows)
for i in range(int(n)):
    r = dict(rows[0])
    r.update(persona="dev-lead", repository=repo, run_id=str(base + i), run_attempt="1", pr_number=pr,
             issue_number=issue, cost_usd=cost, unsettled="false",
             model_turns="2" if i % 2 == 0 else "3", edit_calls="1" if i % 4 == 0 else "0",
             first_event_ts=f"{day + datetime.timedelta(days=i % 7)} 09:00:00.000")
    rows.append(r)
with open(path, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=fields, quoting=csv.QUOTE_ALL, lineterminator="\n")
    w.writeheader(); w.writerows(rows)
PY
}

@test "churn: 10 runs on one PR within 7 days costing \$5 files; 9 runs or \$4.90 does not (#3037)" {
  churn_runs 10 combsmith/broodly 77 "" 0.50
  churn_runs 9 combsmith/broodly 78 "" 5.00
  churn_runs 10 combsmith/broodly 79 "" 0.49
  detect
  has_key 'churn:combsmith/broodly:pr-77'
  [ "$(grep -c '^churn:' <<< "$KEYS")" -eq 1 ]
}

@test "churn: runs count only inside within_days (#3037)" {
  # 5 runs in the first week and 5 in the second, never 10 in 7 days
  churn_runs 5 combsmith/broodly 77 "" 2.00 2026-11-30
  churn_runs 5 combsmith/broodly 77 "" 2.00 2026-12-07
  detect
  run ! has_key 'churn:combsmith/broodly:pr-77'
  detect "$IN" "$(config_with '.detections.churn.within_days = 14')"
  has_key 'churn:combsmith/broodly:pr-77'
}

@test "churn: the thresholds come from the config, and a missing one exits 2 (#3037)" {
  churn_runs 10 combsmith/broodly 77 "" 0.50
  detect "$IN" "$(config_with '.detections.churn.min_runs = 11')"
  run ! has_key 'churn:combsmith/broodly:pr-77'
  detect "$IN" "$(config_with '.detections.churn.min_cost_usd = 5.01')"
  run ! has_key 'churn:combsmith/broodly:pr-77'
  run python3 "$PY" detect --dir "$IN" --start 2026-11-30 --end 2026-12-13 --week 2026-12-21 \
    --config "$(config_with 'del(.detections.churn)')"
  [ "$status" -eq 2 ]
}

@test "churn: an issue is a work item of its own; the evidence gives runs, cost and both shares (#3037)" {
  churn_runs 12 combsmith/broodly "" 77 1.00
  detect
  has_key 'churn:combsmith/broodly:issue-77'
  c="$(jq '.candidates[] | select(.key == "churn:combsmith/broodly:issue-77")' <<< "$output")"
  [ "$(jq '.impact_usd' <<< "$c")" = 12.0 ]
  ev="$(jq -r '.evidence' <<< "$c")"
  [[ "$ev" == *"https://github.com/combsmith/broodly/issues/77"* ]]
  # 3 of 12 runs edited, 6 of 12 took 2 turns
  [[ "$ev" == *"| 12 | \$12.00 | 75% | 50% |"* ]] || { echo "$ev"; false; }
  [[ "$ev" == *"list-price estimate"* ]]
}

@test "churn: features from before edit_calls give no no-edit share, not 100% (#3037)" {
  churn_runs 10 combsmith/broodly 77 "" 1.00
  python3 - "${IN}/run-features-window.csv" <<'PY'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1], newline="")))
fields = [c for c in rows[0] if c != "edit_calls"]
with open(sys.argv[1], "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=fields, extrasaction="ignore"); w.writeheader(); w.writerows(rows)
PY
  detect
  ev="$(jq -r '.candidates[] | select(.key == "churn:combsmith/broodly:pr-77") | .evidence' <<< "$output")"
  [[ "$ev" == *"| 10 | \$10.00 | n/a | 50% |"* ]] || { echo "$ev"; false; }
}

@test "churn: a private work item never files and is never named (#3037)" {
  churn_runs 20 combsmith/secret-app 9 "" 2.00
  detect
  run ! grep -q '^churn:' <<< "$KEYS"
  run ! grep -q 'secret-app' <<< "$(jq -r '.candidates[] | select(.detection == "churn")' <<< "$output")"
}

@test "churn: not held back by the flag-rate guard, which churning items would always trip (#3037)" {
  churn_runs 10 combsmith/broodly 77 "" 1.00
  detect "$IN" "$REAL_CONFIG"
  has_key 'churn:combsmith/broodly:pr-77'
  [ "$(jq '[.needs_tuning[] | select(.detection == "churn")] | length' <<< "$output")" -eq 0 ]
}

@test "churn: a later week updates the same issue instead of opening another (#3037)" {
  churn_runs 10 combsmith/broodly 77 "" 1.00
  issue_json 40 'churn:combsmith/broodly:pr-77' 2026-12-14 | jq -s . > "$GH_ANOMALY"
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q '^- 2026-12-21: re-flagged' "${GH_BODIES}/edit-40.md"
  run ! grep -l 'otel-anomaly key=churn:' "${GH_BODIES}"/create-*.md
}

@test "churn: an open issue whose work item went quiet for 3 weeks is closed (#3037)" {
  issue_json 40 'churn:combsmith/broodly:pr-77' 2026-11-30 | jq -s . > "$GH_ANOMALY"
  reports_between
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -q 'issue close 40 ' "$GH_LOG"
}

# ---------------------------------------------------------------------------
# churn: the current week, the item's state, the triggers (#3103)
# ---------------------------------------------------------------------------

# current_runs <n> <repository> <pr> <cost each> <first day> <edits>: the runs
# of the window plus n unsettled ones on one PR, over 7 days from <first day>,
# in run-features-churn.csv, as `window --include-unsettled` writes it. The
# first <edits> runs made an edit. Run IDs are 60000 and up. A second call adds
# to the first's rows.
current_runs() {
  [[ -f "${IN}/run-features-churn.csv" ]] || cp "${IN}/run-features-window.csv" "${IN}/run-features-churn.csv"
  python3 - "${IN}/run-features-churn.csv" "$@" <<'PY'
import csv, datetime, sys
path, n, repo, pr, cost, day, edits = sys.argv[1:8]
day = datetime.date.fromisoformat(day)
rows = list(csv.DictReader(open(path, newline="")))
fields = list(rows[0].keys())
if "edit_calls" not in fields:
    fields.append("edit_calls")
base = 60000 + sum(r["run_id"].startswith("6") for r in rows)
for i in range(int(n)):
    r = dict(rows[0])
    r.update(persona="dev-lead", repository=repo, run_id=str(base + i), run_attempt="1", pr_number=pr, issue_number="",
             cost_usd=cost, unsettled="true", model_turns="3", edit_calls="1" if i < int(edits) else "0",
             first_event_ts=f"{day + datetime.timedelta(days=i % 7)} 09:00:00.000")
    rows.append(r)
with open(path, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=fields, quoting=csv.QUOTE_ALL, lineterminator="\n")
    w.writeheader(); w.writerows(rows)
PY
}

# item_state <repository> <kind> <number> <state>: the state the build looked up
item_state() { printf '%s\t%s\t%s\t%s\n' "$@" >> "${IN}/work-item-states.tsv"; }

# churn_of <key>: that candidate; its evidence in $EV
churn_of() {
  C="$(jq --arg k "$1" '.candidates[] | select(.key == $k)' <<< "$output")"
  [ -n "$C" ] || { echo "no candidate $1 in: $KEYS"; return 1; }
  EV="$(jq -r '.evidence' <<< "$C")"
}

@test "churn: an open item churning in the current week files, and the issue says the week is not settled (#3103)" {
  current_runs 12 combsmith/broodly 77 1.00 2026-12-14 6
  item_state combsmith/broodly pr 77 open
  detect
  churn_of 'churn:combsmith/broodly:pr-77'
  [ "$(jq '.impact_usd' <<< "$C")" = 12.0 ]
  [[ "$EV" == *"The current week is not settled"* ]] || { echo "$EV"; false; }
  [[ "$EV" == *"12 of these runs"* ]] || { echo "$EV"; false; }
  [[ "$EV" == *"The work item is **open**"* ]] || { echo "$EV"; false; }
  [[ "$EV" == *"| 12 | \$12.00 | 50% | 0% | open |"* ]] || { echo "$EV"; false; }
  [[ "$EV" == *"actions/runs/60006/attempts/1"* ]]
  [[ "$EV" != *"Window: settled CI runs"* ]]
}

@test "churn: the current week joins the settled window's runs, and only for churn (#3103)" {
  detect
  before="$(jq -c '[.candidates[] | select(.detection != "churn")]' <<< "$output")"
  churn_runs 5 combsmith/broodly 77 "" 1.00 2026-12-10
  # 5 settled runs on 2026-12-10..14 and 5 unsettled from 2026-12-14: no 10 without both
  detect
  run ! has_key 'churn:combsmith/broodly:pr-77'
  current_runs 5 combsmith/broodly 77 1.00 2026-12-12 0
  cp "$FIX/run-features-window.csv" "${IN}/run-features-window.csv"
  detect
  has_key 'churn:combsmith/broodly:pr-77'
  [ "$(jq -c '[.candidates[] | select(.detection != "churn")]' <<< "$output")" = "$before" ]
}

@test "churn: settled runs alone do not call the week unsettled (#3103)" {
  churn_runs 10 combsmith/broodly 77 "" 1.00
  current_runs 1 combsmith/broodly 78 1.00 2026-12-14 0
  detect
  churn_of 'churn:combsmith/broodly:pr-77'
  [[ "$EV" != *"not settled"* ]] || { echo "$EV"; false; }
}

@test "churn: a merged item with no run in the last 7 days still files, with no impact and ranked last (#3103)" {
  churn_runs 10 combsmith/broodly 77 "" 9.00
  churn_runs 10 combsmith/broodly 78 "" 0.50
  churn_runs 10 combsmith/broodly "" 79 9.00
  item_state combsmith/broodly pr 77 merged
  item_state combsmith/broodly pr 78 open
  item_state combsmith/broodly issue 79 closed
  detect
  churn_of 'churn:combsmith/broodly:pr-77'
  [ "$(jq '.impact_usd' <<< "$C")" = 0.0 ]
  [[ "$EV" == *"The work item is **merged**"* && "$EV" == *"no runs in the last 7 days"* ]] || { echo "$EV"; false; }
  [[ "$EV" == *"| 10 | \$90.00 |"*"| merged |"* ]] || { echo "$EV"; false; }
  churn_of 'churn:combsmith/broodly:issue-79'
  [ "$(jq '.impact_usd' <<< "$C")" = 0.0 ]
  [[ "$EV" == *"The work item is **closed**"* ]]
  churn_of 'churn:combsmith/broodly:pr-78'
  [ "$(jq '.impact_usd' <<< "$C")" = 5.0 ]
  [ "$(grep '^churn:' <<< "$KEYS" | head -n 1)" = 'churn:combsmith/broodly:pr-78' ]
  # it still gets an issue (the churn candidates alone, so the weekly cap has room)
  built
  jq '.candidates |= map(select(.detection == "churn"))' "${OUT}/candidates.json" > "${T}/c.json"
  mv "${T}/c.json" "${OUT}/candidates.json"
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -lq 'otel-anomaly key=churn:combsmith/broodly:pr-77 ' "${GH_BODIES}"/create-*.md
}

@test "churn: a merged item with a run in the last 7 days keeps its impact (#3103)" {
  churn_runs 10 combsmith/broodly 77 "" 1.00
  # one later run, outside the 7 days that hold the ten
  current_runs 1 combsmith/broodly 77 1.00 2026-12-16 0
  item_state combsmith/broodly pr 77 merged
  detect
  churn_of 'churn:combsmith/broodly:pr-77'
  [ "$(jq '.impact_usd' <<< "$C")" = 10.0 ]
  [[ "$EV" == *"The work item is **merged**"* && "$EV" == *"1 run in the last 7 days"* ]] || { echo "$EV"; false; }
}

@test "churn: the last 7 days are the 7 dates ending on the report date (boundaries)" {
  churn_runs 10 combsmith/broodly 77 "" 1.00
  # 2026-12-14 is the eighth date back from the 2026-12-21 report: not recent
  current_runs 1 combsmith/broodly 77 1.00 2026-12-14 0
  item_state combsmith/broodly pr 77 merged
  detect
  churn_of 'churn:combsmith/broodly:pr-77'
  [[ "$EV" == *"no runs in the last 7 days"* ]] || { echo "$EV"; false; }
  [ "$(jq '.impact_usd' <<< "$C")" = 0.0 ]
}

@test "churn: a run on the first of the 7 dates counts as recent" {
  churn_runs 10 combsmith/broodly 77 "" 1.00
  current_runs 1 combsmith/broodly 77 1.00 2026-12-15 0
  item_state combsmith/broodly pr 77 merged
  detect
  churn_of 'churn:combsmith/broodly:pr-77'
  [[ "$EV" == *"1 run in the last 7 days"* ]] || { echo "$EV"; false; }
}

@test "churn: a build later in the week counts the 7 dates ending on the build date, not the Monday (#3103)" {
  churn_runs 10 combsmith/broodly 77 "" 1.00
  # 2026-12-16 is within 7 days of the 2026-12-21 Monday, but not of a 2026-12-27 build
  current_runs 1 combsmith/broodly 77 1.00 2026-12-16 0
  item_state combsmith/broodly pr 77 merged
  DETECT_TODAY=2026-12-27 detect
  churn_of 'churn:combsmith/broodly:pr-77'
  [[ "$EV" == *"no runs in the last 7 days"* ]] || { echo "$EV"; false; }
  [ "$(jq '.impact_usd' <<< "$C")" = 0.0 ]
}

@test "churn: a state that could not be read is unknown and counts in full (#3103)" {
  churn_runs 10 combsmith/broodly 77 "" 1.00
  item_state combsmith/broodly pr 77 'merged) @someone'
  detect
  churn_of 'churn:combsmith/broodly:pr-77'
  [ "$(jq '.impact_usd' <<< "$C")" = 10.0 ]
  [[ "$EV" == *"could not be read"* && "$EV" == *"| unknown |"* && "$EV" != *"@someone"* ]] || { echo "$EV"; false; }
}

@test "churn: a no-edit share of 0.8 lists the triggers by event and reason; under it, none (#3103)" {
  current_runs 10 combsmith/broodly 77 1.00 2026-12-14 2
  current_runs 10 combsmith/broodly 78 1.00 2026-12-14 3
  for i in 0 1 2 3 4 5; do
    printf 'combsmith/broodly\t6000%s\t1\tpull_request_review\tbot-review-commented\n' "$i"
  done > "${IN}/run-triggers.tsv"
  {
    printf 'combsmith/broodly\t60006\t1\tcheck_run\t\n'
    printf 'combsmith/broodly\t60007\t1\tissue_comment\t@don-petry [x](http://evil.example) `rm`\n'
    printf 'combsmith/broodly\t60010\t1\tpush\tnot-this-item\n'
  } >> "${IN}/run-triggers.tsv"
  detect
  churn_of 'churn:combsmith/broodly:pr-77'
  [[ "$EV" == *"### Triggers"* ]] || { echo "$EV"; false; }
  grep -qxF '| `pull_request_review` | bot-review-commented | 6 | 4 |' <<< "$EV" || { echo "$EV"; false; }
  grep -qxF '| `check_run` | not recorded | 1 | 1 |' <<< "$EV" || { echo "$EV"; false; }
  # 8 of the 10 runs were read
  [[ "$EV" == *"8 of the 10 runs"* ]] || { echo "$EV"; false; }
  [[ "$EV" != *"@don-petry"* && "$EV" != *"http://evil"* && "$EV" != *"not-this-item"* ]]
  churn_of 'churn:combsmith/broodly:pr-78'
  [[ "$EV" != *"### Triggers"* ]]
  # the cut is the config's
  detect "$IN" "$(config_with '.detections.churn.trigger_min_no_edit_share = 0.7')"
  churn_of 'churn:combsmith/broodly:pr-78'
  [[ "$EV" == *"### Triggers"* ]]
}

@test "churn: triggers that could not be read are said to be missing, not left out (#3103)" {
  current_runs 10 combsmith/broodly 77 1.00 2026-12-14 0
  detect
  churn_of 'churn:combsmith/broodly:pr-77'
  [[ "$EV" == *"### Triggers"*"could not be read"* ]] || { echo "$EV"; false; }
}

@test "churn lookups: public items and the runs of the no-edit ones, never a private repository (#3103)" {
  current_runs 10 combsmith/broodly 77 1.00 2026-12-14 2
  current_runs 10 combsmith/broodly 78 1.00 2026-12-14 5
  current_runs 20 combsmith/secret-app 9 2.00 2026-12-14 0
  run python3 "$PY" lookups --dir "$IN" --start 2026-11-30 --end 2026-12-13 --week 2026-12-21 --config "$CONFIG"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -qxF $'item\tcombsmith/broodly\tpr\t77' <<< "$output"
  grep -qxF $'item\tcombsmith/broodly\tpr\t78' <<< "$output"
  [ "$(grep -c $'^run\t' <<< "$output")" -eq 10 ]
  grep -qxF $'run\tcombsmith/broodly\t60000\t1' <<< "$output"
  run ! grep -q 'secret-app' <<< "$output"
}

@test "churn: a closed issue's key is not filed again on the runs it was closed on (#3103)" {
  # closed the day it was filed, 14 days ago: the cooldown is over, the runs are still in the window
  churn_runs 10 combsmith/broodly 77 "" 1.00 2026-12-01
  issue_json 40 'churn:combsmith/broodly:pr-77' 2026-12-07 CLOSED 2026-12-07T12:00:00Z | jq -s . > "$GH_ANOMALY"
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run ! grep -l 'otel-anomaly key=churn:' "${GH_BODIES}"/create-*.md
  grep -qF 'none: 0 runs since #40 closed on 2026-12-07, under 10' "${OUT}/report-full.md"
  # with later runs it does file
  current_runs 10 combsmith/broodly 77 1.00 2026-12-14 0
  built
  publish
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -l 'otel-anomaly key=churn:' "${GH_BODIES}"/create-*.md
}

# ---------------------------------------------------------------------------
# terminated runs (#3151)
# ---------------------------------------------------------------------------

# ended_runs <n> <persona> <tier> <termination> <cost each> <first day> [repository] [conclusion]:
# n settled runs, one a day from <first day>, that ended that way. The runs
# already in the fixture completed.
ended_runs() {
  python3 - "${IN}/run-features-window.csv" "$@" <<'PY'
import csv, datetime, sys
path, n, persona, tier, how, cost, day = sys.argv[1:8]
repo = sys.argv[8] if len(sys.argv) > 8 else "combsmith/broodly"
conclusion = sys.argv[9] if len(sys.argv) > 9 else "success"
day = datetime.date.fromisoformat(day)
rows = list(csv.DictReader(open(path, newline="")))
new = ["termination", "stage_tier", "stage_budget_sec", "stage_elapsed_sec"]
fields = list(rows[0].keys())
if "termination" not in fields:
    fields += new
    for r in rows:
        r.update(zip(new, ["completed", "action", "2700", "60"]))
base = 70000 + len(rows)
for i in range(int(n)):
    r = dict(rows[0])
    r.update(persona=persona, repository=repo, run_id=str(base + i), run_attempt="1", pr_number="", issue_number="77",
             cost_usd=cost, unsettled="false", conclusion=conclusion, termination=how, stage_tier=tier,
             stage_budget_sec="2700", stage_elapsed_sec="2701",
             first_event_ts=f"{day + datetime.timedelta(days=i)} 09:00:00.000")
    rows.append(r)
with open(path, "w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=fields, quoting=csv.QUOTE_ALL, lineterminator="\n")
    w.writeheader(); w.writerows(rows)
PY
}

@test "terminated: 3 runs of one persona and tier within 7 days file, with cost and run links; 2 do not (#3151)" {
  ended_runs 2 dev-lead action timeout 3.00 2026-12-02
  detect
  run ! has_key 'terminated:dev-lead:action'
  ended_runs 1 dev-lead action killed 2.50 2026-12-05
  detect
  has_key 'terminated:dev-lead:action'
  churn_of 'terminated:dev-lead:action'
  [ "$(jq '.impact_usd' <<< "$C")" = 8.5 ]
  [[ "$(jq -r '.title' <<< "$C")" == *"dev-lead"*"action"*"3 runs"* ]]
  grep -qF '| timeout | 2 | $6.00 |' <<< "$EV"
  grep -qF '| killed | 1 | $2.50 |' <<< "$EV"
  # the runs that concluded success are still counted, and the issue says so
  grep -qF '3 of the 3 runs concluded `success`' <<< "$EV"
  [ "$(grep -c 'https://github.com/combsmith/broodly/actions/runs/700' <<< "$EV")" -eq 3 ]
}

@test "terminated: job_timeout counts; completed and error runs do not (#3151)" {
  ended_runs 3 dev-lead action error 9.00 2026-12-02
  ended_runs 3 dev-lead action completed 9.00 2026-12-02
  detect
  run ! has_key 'terminated:dev-lead:action'
  ended_runs 3 dev-lead action job_timeout 1.00 2026-12-02 combsmith/broodly cancelled
  detect
  has_key 'terminated:dev-lead:action'
}

@test "terminated: each persona and tier is its own key, and 3 runs over 8 days do not file (#3151)" {
  ended_runs 2 dev-lead action timeout 3.00 2026-12-02
  ended_runs 2 dev-lead deep timeout 3.00 2026-12-02
  ended_runs 2 qa-lead action timeout 3.00 2026-12-02
  detect
  run ! grep -q '^terminated:' <<< "$KEYS"
  ended_runs 1 dev-lead deep timeout 3.00 2026-12-09
  detect
  run ! grep -q '^terminated:' <<< "$KEYS"   # 2, 3 and 9 December: 8 days
  ended_runs 1 dev-lead deep timeout 3.00 2026-12-08
  detect
  [ "$(grep '^terminated:' <<< "$KEYS")" = 'terminated:dev-lead:deep' ]
}

@test "terminated: the threshold comes from the config (#3151)" {
  ended_runs 3 dev-lead action timeout 3.00 2026-12-02
  detect "$IN" "$(config_with '.detections.terminated.min_runs = 4')"
  run ! has_key 'terminated:dev-lead:action'
}

@test "terminated: a wave of them is not suppressed by the flag-rate guard (#3151)" {
  ended_runs 7 dev-lead action timeout 3.00 2026-12-02
  detect "$IN" "$REAL_CONFIG"
  has_key 'terminated:dev-lead:action'
}

@test "terminated: private runs are counted, never named (#3151)" {
  ended_runs 3 dev-lead action timeout 3.00 2026-12-02 combsmith/secret-thing
  detect
  has_key 'terminated:dev-lead:action'
  run ! grep -q 'secret-thing' <<< "$output"
}

@test "terminated: an issue closed under 14 days ago holds the key back (#3151)" {
  ended_runs 3 dev-lead action timeout 9.00 2026-12-02
  issue_json 50 'terminated:dev-lead:action' 2026-12-14 CLOSED 2026-12-15T00:00:00Z | jq -s . > "$GH_ANOMALY"
  built
  publish
  grep -q '`terminated:dev-lead:action` | none: #50 closed' "${OUT}/report-full.md"
  run ! grep -rq 'key=terminated:dev-lead:action' "$GH_BODIES"
}

@test "terminated: run features without the column are not evaluated, so an open key does not go quiet (#3151)" {
  detect
  [ "$(jq '.ran.terminated' <<< "$output")" = false ]
  # an old header with no rows in the window is not evaluated either
  cp "${IN}/run-features-window.csv" "${BATS_TEST_TMPDIR}/features.bak"
  head -n 1 "${BATS_TEST_TMPDIR}/features.bak" > "${IN}/run-features-window.csv"
  detect
  [ "$(jq '.ran.terminated' <<< "$output")" = false ]
  cp "${BATS_TEST_TMPDIR}/features.bak" "${IN}/run-features-window.csv"
  ended_runs 1 dev-lead action timeout 3.00 2026-12-02
  detect
  [ "$(jq '.ran.terminated' <<< "$output")" = true ]
  # a new header with the column but no rows is evaluated
  cp "${IN}/run-features-window.csv" "${BATS_TEST_TMPDIR}/features-with-col.bak"
  head -n 1 "${BATS_TEST_TMPDIR}/features-with-col.bak" > "${IN}/run-features-window.csv"
  detect
  [ "$(jq '.ran.terminated' <<< "$output")" = true ]
  cp "${BATS_TEST_TMPDIR}/features-with-col.bak" "${IN}/run-features-window.csv"
}
