#!/usr/bin/env bash
# triage_shadow_report.sh — compare a shadow triage model with the incumbent on real
# PRs (#2122, epic #2113).
#
# Reads token-usage JSONL artifacts and prints Markdown, one section per candidate
# model and reasoning effort (#2127; no effort = the CLI default): shadow PR count,
# escalate/approve confusion matrix, agreement on `escalate`, refusal rate per model,
# agreement with the deep review where the PR was escalated, and every disagreement
# with its PR URL. --json also writes the same numbers for a pipeline step to read.
#
# It reports and decides nothing. The thresholds live on the epic and in
# config/model-rollout-policy.yml.
#
# Records read (written by pr-review, see scripts/lib/token-metrics.sh):
#   kind "triage_shadow"       both triage decisions for one shadow run
#   kind "triage_shadow_deep"  the deep tier's decision for a PR that had a shadow run
#   tier "triage" token calls  the incumbent's calls; `outcome` is "refusal" for a
#                              refused one and "ok" for an answered one (#2117)
#
# How the numbers are counted:
#   - A run is one shadow call. A PR reviewed again after a push is another run, so
#     PRs and runs are both reported. The matrix and the rates count runs.
#   - A run is compared only when both models gave a decision. A refused, failed or
#     timed-out candidate call is in `outcomes`, never in the matrix.
#   - A refusal rate is over ANSWERED calls: a rate-limited or failed call had no
#     chance to refuse.
#   - An incumbent refusal rate counts only calls that recorded an `outcome`, and is
#     null when none did. Before #2117 a refused triage failed the review and left no
#     record, so older calls cannot be read as calls that were not refused.
#   - The deep tier runs only when the incumbent escalated. Deep agreement therefore
#     says nothing about PRs the incumbent approved.
#
# Untrusted input: anyone can open a fork PR whose run uploads an artifact with this
# name. Records collected from GitHub count only when token_report.sh stamped them as
# coming from a trusted run ("Trusted runs" in its header). With --dir, records
# stamped untrusted are ignored and unstamped ones are accepted as your own files.
#
# Usage:
#   GH_TOKEN=<pat> bash scripts/triage_shadow_report.sh [--days 14] [--json out.json]
#   bash scripts/triage_shadow_report.sh --dir ./artifacts [--json out.json]
#
#   --dir PATH   read *.jsonl from a local directory; no network
#   --days N     collect artifacts uploaded in the last N days, org-wide (default 14;
#                artifacts are kept 30 days). ORG selects the organization.
#   --json PATH  also write the JSON summary to PATH
#
# Exit codes: 0 report written (also when there are no shadow records) · 3 the records
# could not be collected or read · 64 usage · 66 --dir is not readable.

set -euo pipefail

# Collection, the trusted-run stamp and ORG all come from token_report.sh; sourcing it
# does not run its main().
# shellcheck source=scripts/token_report.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/token_report.sh"

# shadow_summary <jsonl_dir> <require_trust_stamp: true|false>
# Prints the JSON summary. Pure: no network. Non-zero when a file is not valid JSONL.
shadow_summary() {
  local dir="$1" strict="$2"
  # Files are read recursively, so a downloaded-artifacts tree
  # (artifacts/<name>/records.jsonl) is not mistaken for an empty one. -H follows
  # $dir itself when it is a symlink, but no symlink inside it.
  local files=() f
  while IFS= read -r -d '' f; do
    files+=("$f")
  done < <(find -H "$dir" -type f -name '*.jsonl' -print0 | sort -z)
  [[ "${#files[@]}" -gt 0 ]] || files=(/dev/null)
  jq -n --argjson strict "$strict" '
    def rate($n; $d): if $d > 0 then $n / $d else null end;
    def is_shadow: .kind == "triage_shadow" or .kind == "triage_shadow_deep";
    def is_triage_call: (.kind // "token_usage") == "token_usage" and .tier == "triage";
    def trusted: if .provenance == null then ($strict | not)
                 else (.provenance | type) == "object" and .provenance.trusted == true end;
    def str($re): type == "string" and test($re);
    def risk_ok: . == null or . == "LOW" or . == "MEDIUM" or . == "HIGH";
    def bool_ok: . == null or type == "boolean";
    # Every field that is printed or joined on is checked, so artifact text can
    # reach neither the Markdown nor a workflow log.
    def well_formed:
      (.ts | str("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z"))
      and (.context | str("\\Ahttps://github\\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+\\z"))
      and (.run_id | str("\\A[0-9]*\\z"))
      and (.risk | risk_ok)
      and if .kind == "triage_shadow_deep" then (.decision == "approve" or .decision == "escalate")
          else (.model | str("\\A[A-Za-z0-9._-]+\\z"))
            and (.incumbent_model | str("\\A[A-Za-z0-9._-]*\\z"))
            and (.outcome | IN("ok", "refusal", "rate-limited", "timeout", "error", "invalid-json"))
            and (.effort | . == null or IN("low", "medium", "high", "xhigh", "max"))
            and (.escalate | bool_ok) and (.incumbent_escalate | bool_ok)
            and (.incumbent_risk | risk_ok)
            and (.outcome != "ok" or .escalate != null)
          end;

    [inputs | select(type == "object") | {f: input_filename, r: .}
             | select(.r | is_shadow or is_triage_call)] as $wrapped
    | [$wrapped[].r] as $all
    | [$all[] | select(trusted)] as $kept
    | ([$kept[] | select(is_shadow)] | unique) as $audit
    | [$audit[] | select(well_formed)] as $good
    # Incumbent token records carry no call id, so overlapping input files are
    # collapsed by multiplicity: a record counts as many times as its largest
    # per-file count. A copy in another file adds nothing; two identical calls
    # inside one file are both kept.
    | ([$wrapped[] | select((.r | is_triage_call) and (.r | trusted))]
       | group_by(.r)
       | map(. as $g | ($g | group_by(.f) | map(length) | max) as $n
             | range($n) | $g[0].r)) as $triage_calls

    # A deep result belongs to the last shadow run before it in the same workflow run
    # and PR (an engine fallback can review one PR twice in one workflow run).
    # A record without an effort key predates the setting: its effort is unknown, not the
    # CLI default (an explicit null).
    | ([$good[] | . + {join: "\(.run_id) \(.context)", effort_unknown: (has("effort") | not)}] | group_by(.join)
       | map(sort_by(.ts, (.kind == "triage_shadow_deep"))
             | reduce .[] as $r ([];
                 if $r.kind == "triage_shadow" then . + [$r]
                 elif length > 0 then .[-1].deep = {decision: $r.decision, risk: $r.risk}
                 else . end))
       | add // []) as $runs

    | {
        input: {
          untrusted_records_ignored: ([$all[] | select(is_shadow and (trusted | not))] | unique | length),
          malformed_records_ignored: (($audit | length) - ($good | length))
        },
        candidates: ($runs | group_by([.model, .effort, .effort_unknown]) | map(
          . as $mine
          | [$mine[] | select(.outcome == "ok" and .incumbent_escalate != null)] as $cmp
          | [$cmp[] | select(.incumbent_escalate and .deep != null)] as $deep
          | def cell($c; $i): [$cmp[] | select(.escalate == $c and .incumbent_escalate == $i)] | length;
            ([$cmp[] | select(.escalate == .incumbent_escalate)] | length) as $agree
          | ([$deep[] | select(.escalate == (.deep.decision == "escalate"))] | length) as $deep_agree
          | ([$deep[] | select(.deep.decision == "escalate")] | length) as $deep_escalated
          | ([$mine[] | select(.outcome == "refusal")] | length) as $refused
          | ([$mine[] | select(.outcome | IN("ok", "refusal", "invalid-json"))] | length) as $answered
          | {
              model: $mine[0].model,
              effort: $mine[0].effort,
              effort_unknown: $mine[0].effort_unknown,
              first_run: ([$mine[].ts] | min),
              last_run: ([$mine[].ts] | max),
              shadow_prs: ([$mine[].context] | unique | length),
              shadow_runs: ($mine | length),
              compared_prs: ([$cmp[].context] | unique | length),
              compared_runs: ($cmp | length),
              outcomes: ($mine | group_by(.outcome) | map({key: .[0].outcome, value: length}) | from_entries),
              confusion_matrix: {
                both_escalate: cell(true; true),
                candidate_approve_incumbent_escalate: cell(false; true),
                candidate_escalate_incumbent_approve: cell(true; false),
                both_approve: cell(false; false)
              },
              escalate_agreement: {agree: $agree, total: ($cmp | length), rate: rate($agree; $cmp | length)},
              refusals: {refused: $refused, answered: $answered, rate: rate($refused; $answered)},
              incumbents: ($mine | group_by(.incumbent_model) | map(
                .[0].incumbent_model as $m
                | ([.[].workflow] | unique) as $workflows
                | [$triage_calls[] | select(.model == $m and (.workflow | IN($workflows[]))
                                            and (.outcome | IN("ok", "refusal")))] as $calls
                | ([$calls[] | select(.outcome == "refusal")] | length) as $r
                | {
                    model: (if $m == "" then "unknown" else $m end),
                    shadow_runs: length,
                    refusals: {
                      refused: $r,
                      answered: ($calls | length),
                      rate: rate($r; $calls | length),
                      recorded: ($calls != [])
                    }
                  })),
              deep_agreement: {
                agree: $deep_agree,
                total: ($deep | length),
                rate: rate($deep_agree; $deep | length),
                candidate_approve_deep_escalate: ([$deep[] | select((.escalate | not) and .deep.decision == "escalate")] | length),
                candidate_escalate_deep_approve: ([$deep[] | select(.escalate and .deep.decision == "approve")] | length),
                incumbent_agree: $deep_escalated,
                incumbent_rate: rate($deep_escalated; $deep | length),
                without_deep_result: ([$cmp[] | select(.incumbent_escalate and .deep == null)] | length)
              },
              disagreements: ([$cmp[]
                | select(.escalate != .incumbent_escalate or .risk != .incumbent_risk)
                | {
                    type: (if .escalate == .incumbent_escalate then "risk-only"
                           elif .escalate then "candidate-escalate" else "candidate-approve" end),
                    pr_url: .context,
                    candidate: {escalate, risk},
                    incumbent: {model: .incumbent_model, escalate: .incumbent_escalate, risk: .incumbent_risk},
                    deep: (.deep // null),
                    ts, run_id
                  }] | sort_by(.type, .pr_url, .ts))
            }))
      }' "${files[@]}"
}

# render_shadow_report — the summary JSON on stdin, Markdown on stdout. Pure.
render_shadow_report() {
  jq -r '
    def pct: if . == null then "n/a" else "\((. * 1000 | round) / 10 | tostring | if test("\\.") then . else . + ".0" end)%" end;
    def share($n; $d): "\(.rate | pct) (\($n) of \($d))";
    def word: if . then "escalate" else "approve" end;
    def decision_cell: "\(.escalate | word) / \(.risk // "-")";
    .input as $in
    | "# Shadow triage report", "",
      "Numbers only: this report makes no promotion decision. The matrix and the rates count shadow runs; a PR reviewed again after a push is another run.", "",
      (if $in.complete == false then
        "> **The collection is incomplete:** \($in.failed_reads) read(s) from GitHub failed, so shadow runs may be missing below.", "" else empty end),
      (if $in.source == "org-artifacts" then
        "> Coverage is unverified: only repositories the token can list were read. A repository outside that list is missing without a warning, and `complete` does not cover it. Compare the repositories you expect to run shadow triage with the ones the token sees.", "" else empty end),
      (if $in.untrusted_records_ignored > 0 then
        "> Ignored \($in.untrusted_records_ignored) shadow record(s) that could not be traced to a trusted run.", "" else empty end),
      (if $in.malformed_records_ignored > 0 then
        "> Ignored \($in.malformed_records_ignored) malformed shadow record(s).", "" else empty end),
      (if (.candidates | length) == 0 then "No shadow triage records found.", "" else empty end),
      (.candidates[]
        | .confusion_matrix as $m
        | "## Candidate `\(.model)`\(if .effort then " at effort `\(.effort)`" elif .effort_unknown then " (effort not recorded)" else "" end)", "",
          "Runs from \(.first_run) to \(.last_run).", "",
          "| Measure | Value |", "|---|---|",
          "| Shadow PRs (runs) | \(.shadow_prs) (\(.shadow_runs)) |",
          "| Compared PRs (runs) | \(.compared_prs) (\(.compared_runs)) |",
          "| Candidate call outcomes | \(.outcomes | to_entries | map("\(.key) \(.value)") | join(", ")) |",
          "| Agreement on `escalate` | \(.escalate_agreement | share(.agree; .total)) |",
          "| Refusal rate, candidate | \(.refusals | share(.refused; .answered)) |",
          (.incumbents[]
            | "| Refusal rate, incumbent `\(.model)` | \(if .refusals.recorded then (.refusals | share(.refused; .answered))
                else "not measured (no call recorded an outcome, see #2117)" end) |"),
          "| Agreement with deep review, candidate | \(.deep_agreement | share(.agree; .total)) |",
          "| Agreement with deep review, incumbent | \(.deep_agreement | "\(.incumbent_rate | pct) (\(.incumbent_agree) of \(.total))") |",
          "| Escalated runs with no deep result on record | \(.deep_agreement.without_deep_result) |", "",
          "### Confusion matrix", "",
          "| | Incumbent escalate | Incumbent approve |", "|---|---:|---:|",
          "| **Candidate escalate** | \($m.both_escalate) | \($m.candidate_escalate_incumbent_approve) |",
          "| **Candidate approve** | \($m.candidate_approve_incumbent_escalate) | \($m.both_approve) |", "",
          "Candidate approve with incumbent escalate is a would-be false approve. In \(.deep_agreement.candidate_approve_deep_escalate) of those runs the deep review escalated too.", "",
          "### Disagreements (\(.disagreements | length))", "",
          (if (.disagreements | length) == 0 then "None." else
            "Neither decision is a label. A person decides which of these become held-out cases, and labels them: see `docs/evals/model-ab-regression.md`.", "",
            "| Type | PR | Candidate | Incumbent | Deep review | Time |", "|---|---|---|---|---|---|",
            (.disagreements[]
              | "| \(.type) | \(.pr_url) | \(.candidate | decision_cell) | \(.incumbent | decision_cell) | \(if .deep then "\(.deep.decision) / \(.deep.risk // "-")" else "-" end) | \(.ts) |") end), "")
  '
}

_shadow_usage() { sed -n '/^# Usage:/,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

# The body runs in a subshell: its EXIT trap and the variables it sets for
# collect_org_jsonl never reach a caller that sourced this file.
main() (
  local dir="" days=14 json_out=""
  while [[ "$#" -gt 0 ]]; do
    case "$1" in
      --dir|--days|--json)
        [[ -n "${2:-}" ]] || { echo "ERROR: $1 requires a value." >&2; return 64; } ;;
    esac
    case "$1" in
      --dir)     dir="$2"; shift 2 ;;
      --days)    days="$2"; shift 2 ;;
      --json)    json_out="$2"; shift 2 ;;
      -h|--help) _shadow_usage; return 0 ;;
      *) echo "ERROR: unknown argument: $1" >&2; _shadow_usage >&2; return 64 ;;
    esac
  done
  [[ "$days" =~ ^[1-9][0-9]{0,2}$ ]] || { echo "ERROR: --days must be a positive integer." >&2; return 64; }
  if [[ -n "$dir" ]] && { [[ ! -d "$dir" ]] || [[ ! -r "$dir" ]] || [[ ! -x "$dir" ]]; }; then
    echo "ERROR: --dir is not a readable directory: $dir" >&2
    return 66
  fi

  local source=local-directory strict=false failed_reads=0
  if [[ -z "$dir" ]]; then
    local tmp stats
    tmp="$(mktemp -d)" || { echo "ERROR: could not create a temporary directory." >&2; return 3; }
    # shellcheck disable=SC2064
    trap "rm -rf '$tmp'" EXIT
    source=org-artifacts; strict=true; dir="$tmp/jsonl"
    # LOOKBACK_DAYS and COLLECT_STATS_FILE are read by collect_org_jsonl.
    # shellcheck disable=SC2034
    LOOKBACK_DAYS="$days"
    COLLECT_STATS_FILE="$tmp/stats"
    echo "Collecting token-usage artifacts for ${ORG} (last ${days} days)..." >&2
    if ! collect_org_jsonl "$dir" >&2; then
      echo "ERROR: artifact collection failed." >&2
      return 3
    fi
    # "<listed> <listings failed> <artifacts failed> <look-ups failed> <files malformed>";
    # no file means no repositories were visible, which is not a complete read.
    stats="$(cat "$COLLECT_STATS_FILE" 2>/dev/null || true)"
    failed_reads="$(awk 'NF == 5 { n = $2 + $3 + $4 + $5; ok = 1 } END { print ok ? n : 1 }' <<<"$stats")"
  fi

  local summary
  if ! summary="$(shadow_summary "$dir" "$strict")"; then
    echo "ERROR: the token-usage records could not be read (invalid JSONL?)." >&2
    return 3
  fi
  summary="$(jq --arg source "$source" --argjson failed "$failed_reads" \
    '.input = {source: $source, complete: ($failed == 0), failed_reads: $failed, repository_coverage_verified: false} + .input' <<<"$summary")"

  if [[ -n "$json_out" ]] && ! printf '%s\n' "$summary" > "$json_out"; then
    echo "ERROR: could not write the JSON summary to $json_out" >&2
    return 3
  fi
  render_shadow_report <<<"$summary"
)

# Only run main when executed directly (not when sourced by tests).
if [[ "${BASH_SOURCE[0]}" = "${0}" ]]; then
  main "$@"
fi
