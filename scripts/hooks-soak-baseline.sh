#!/usr/bin/env bash
# scripts/hooks-soak-baseline.sh — re-runnable figures for the hooks soak baseline
# (#2821, epic #2812). The frozen pre-canary figures and the definitions behind
# them are in docs/initiatives/hooks-soak-baseline-2026-12-15.md; run this on the
# soak window to get the same four figures the same way.
#
# Usage (bash 5, GNU date/awk on PATH; on macOS see the PATH prefix in the doc):
#   scripts/hooks-soak-baseline.sh collect <dir> <since> <until>
#   scripts/hooks-soak-baseline.sh report  <dir> <since> <until>
#   <since>/<until>  ISO-8601 UTC, e.g. 2026-12-01T00:00:00Z 2026-12-15T00:00:00Z.
#                    The window is [since, until): until is excluded.
#
# collect  READ-ONLY GitHub calls, paced at about one a second (the REST quota is
#          shared with the fleet). For every non-archived, non-fork repository
#          of $ORG (default combsmith) it saves, under <dir>:
#            <repo>.issues.jsonl    issue + PR conversation comments updated since <since>
#                                   less the breaker's evidence window
#                                   (BUDGET_BREAKER_WINDOW_MIN, default 30 min), so
#                                   the Figure 3 replay sees pre-window markers
#            <repo>.pulls.jsonl     PR review (thread) comments updated since <since>
#            <repo>.runs.jsonl      Dev-Lead Agent (dev-lead.yml) runs created in the window
#            <repo>.artifacts.jsonl token-usage-<run_id> artifacts, newest back to <since>
#          Any API error stops the run (exit 1): an error is never read as "none".
#          A repository whose dev-lead.yml does not exist is recorded as having no runs,
#          and one with issues or PRs disabled (404) as having no such comments.
#          <dir> must be empty or absent, so no earlier collection's files mix in.
#          <dir>/collect.meta records the lookback collected (lookback_min=N).
#          token-usage artifacts expire 30 days after upload, so collect within
#          30 days of <since>.
# report   No network. Prints the four figures for the window from <dir>.
#          Figure 3 replays scripts/lib/budget-breaker.sh's own bb_decide, and
#          refuses to run when BUDGET_BREAKER_WINDOW_MIN exceeds the lookback
#          that collect.meta records.
#          Figures 1 and 2 count only markers posted by $DEV_LEAD_LOGIN (default
#          don-petry, the identity dev-lead posts as), so other commenters
#          cannot add markers.
#
# Comments are read as they stand at collection time: a marker deleted or
# edited before collection is not seen (see the doc's caveats).

set -euo pipefail

ORG="${ORG:-combsmith}"
DEV_LEAD_LOGIN="${DEV_LEAD_LOGIN:-don-petry}"
PACE_SEC="${PACE_SEC:-1}"
_HSB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null && pwd)"

die() { echo "hooks-soak-baseline: $*" >&2; exit 1; }

_gh_get() { # <path> -> body on stdout; returns 4 on HTTP 404, 1 on any other error
  local out err
  err="$(mktemp)"
  if ! out="$(gh api "$1" 2>"$err" </dev/null)"; then
    if grep -q "HTTP 404" "$err"; then rm -f "$err"; return 4; fi
    echo "gh api $1 failed: $(cat "$err")" >&2
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
  printf '%s' "$out"
}

_list_repos() {
  gh repo list "$ORG" --limit 1000 --no-archived --json name,isFork \
    --jq '.[] | select(.isFork == false) | .name' </dev/null || die "cannot list repositories of $ORG"
}

_collect_comments() { # <repo> <kind: issues|pulls> <since> <file>
  local repo="$1" kind="$2" since="$3" f="$4" page=1 resp n rc
  : > "$f"
  while :; do
    rc=0
    resp="$(_gh_get "repos/${ORG}/${repo}/${kind}/comments?since=${since}&sort=updated&direction=asc&per_page=100&page=${page}")" || rc=$?
    [[ "$rc" -eq 4 ]] && return 0 # issues or PRs disabled: no comments of this kind
    [[ "$rc" -eq 0 ]] || die "${repo}: could not read ${kind} comments (page ${page})"
    n="$(jq 'length' <<<"$resp")"
    jq -c --arg repo "$repo" --arg kind "$kind" '.[] | {repo: $repo, kind: $kind, id,
        created_at, updated_at, login: .user.login, assoc: .author_association,
        url: (.issue_url // .pull_request_url), body}' <<<"$resp" >> "$f"
    [[ "$n" -lt 100 ]] && break
    page=$((page + 1)); sleep "$PACE_SEC"
  done
}

# _runs_range <repo> <created-filter> <file> -> prints "ok", "split" or "none"
_runs_range() {
  local repo="$1" rng="$2" f="$3" page=1 resp n tc rc
  while :; do
    rc=0
    resp="$(_gh_get "repos/${ORG}/${repo}/actions/workflows/dev-lead.yml/runs?created=${rng}&per_page=100&page=${page}")" || rc=$?
    [[ "$rc" -eq 4 ]] && { echo none; return 0; }
    [[ "$rc" -eq 0 ]] || die "${repo}: could not read dev-lead runs for ${rng}"
    tc="$(jq '.total_count' <<<"$resp")"
    # The list API serves at most 1000 runs per filter: split the range instead.
    if [[ "$page" -eq 1 && "$tc" -gt 1000 ]]; then echo split; return 0; fi
    n="$(jq '.workflow_runs | length' <<<"$resp")"
    jq -c --arg repo "$repo" '.workflow_runs[] | {repo: $repo, id, run_attempt, event,
        status, conclusion, created_at, run_started_at, updated_at}' <<<"$resp" >> "$f"
    [[ "$n" -lt 100 ]] && break
    page=$((page + 1)); sleep "$PACE_SEC"
  done
  echo ok
}

# _collect_runs_hour <repo> <day> <hour> <file>: an hour with over 1000 runs (a run storm)
# is read in 10-minute slices, and a slice still over 1000 in single minutes. Only a
# minute with over 1000 runs stops the run. The slices do not overlap, so no run is
# read twice.
_collect_runs_hour() {
  local repo="$1" d="$2" h="$3" f="$4" t m r
  for t in 0 1 2 3 4 5; do
    r="$(_runs_range "$repo" "${d}T${h}:${t}0:00Z..${d}T${h}:${t}9:59Z" "$f")"
    if [[ "$r" == split ]]; then
      for m in 0 1 2 3 4 5 6 7 8 9; do
        r="$(_runs_range "$repo" "${d}T${h}:${t}${m}:00Z..${d}T${h}:${t}${m}:59Z" "$f")"
        [[ "$r" == split ]] && die "${repo}: over 1000 runs in minute ${d}T${h}:${t}${m}"
        sleep "$PACE_SEC"
      done
    fi
    sleep "$PACE_SEC"
  done
}

_collect_runs() { # <repo> <since> <until> <file>
  local repo="$1" since="$2" until="$3" f="$4" d end_day r h
  : > "$f"
  d="$(date -u -d "$since" +%F)"
  end_day="$(date -u -d "$until - 1 second" +%F)"
  while [[ ! "$d" > "$end_day" ]]; do
    r="$(_runs_range "$repo" "${d}T00:00:00Z..${d}T23:59:59Z" "$f")"
    [[ "$r" == none ]] && return 0
    if [[ "$r" == split ]]; then
      for h in $(seq -w 0 23); do
        r="$(_runs_range "$repo" "${d}T${h}:00:00Z..${d}T${h}:59:59Z" "$f")"
        [[ "$r" == split ]] && _collect_runs_hour "$repo" "$d" "$h" "$f"
        sleep "$PACE_SEC"
      done
    fi
    sleep "$PACE_SEC"
    d="$(date -u -d "$d + 1 day" +%F)"
  done
}

_collect_artifacts() { # <repo> <since> <file>
  local repo="$1" since="$2" f="$3" page=1 resp n oldest
  : > "$f"
  while :; do
    resp="$(_gh_get "repos/${ORG}/${repo}/actions/artifacts?per_page=100&page=${page}")" \
      || die "${repo}: could not read artifacts (page ${page})"
    n="$(jq '.artifacts | length' <<<"$resp")"
    jq -c --arg repo "$repo" '.artifacts[] | select(.name | startswith("token-usage-"))
        | {repo: $repo, name, expired, created_at, run_id: .workflow_run.id}' <<<"$resp" >> "$f"
    oldest="$(jq -r '[.artifacts[].created_at] | min // ""' <<<"$resp")"
    [[ "$n" -lt 100 ]] && break
    [[ -n "$oldest" && "$oldest" < "$since" ]] && break
    page=$((page + 1)); sleep "$PACE_SEC"
  done
}

cmd_collect() {
  local dir="$1" since="$2" until="$3" repo repos lookback
  [[ ! -e "$dir" || -z "$(ls -A "$dir")" ]] || die "${dir} is not empty: collect into a new directory"
  mkdir -p "$dir"
  # Issue comments start at the breaker's lookback, so the replay at a marker
  # just after <since> sees the markers bb_decide would count before it.
  lookback="$(date -u -d "$since - ${BUDGET_BREAKER_WINDOW_MIN:-30} minutes" +%FT%TZ)"
  echo "lookback_min=${BUDGET_BREAKER_WINDOW_MIN:-30}" > "${dir}/collect.meta"
  # Captured first: a failure inside <(...) would end the loop as if the list were empty.
  repos="$(_list_repos)" || exit 1
  [[ -n "$repos" ]] || die "no repositories listed for $ORG"
  while read -r repo; do
    [[ -n "$repo" ]] || continue
    echo "collecting ${repo}" >&2
    _collect_comments "$repo" issues "$lookback" "${dir}/${repo}.issues.jsonl"; sleep "$PACE_SEC"
    _collect_comments "$repo" pulls "$since" "${dir}/${repo}.pulls.jsonl"; sleep "$PACE_SEC"
    _collect_runs "$repo" "$since" "$until" "${dir}/${repo}.runs.jsonl"; sleep "$PACE_SEC"
    # Artifacts only matter for a repository with dev-lead runs to join them to.
    if [[ -s "${dir}/${repo}.runs.jsonl" ]]; then
      _collect_artifacts "$repo" "$since" "${dir}/${repo}.artifacts.jsonl"; sleep "$PACE_SEC"
    fi
  done <<<"$repos"
}

_cat() { # <dir> <suffix> -> every collected record of that kind (dot-files included)
  find "$1" -maxdepth 1 -name "*.$2.jsonl" -exec cat {} +
}

# Figure 1: not-applied share of the claim-gated fix-reviews passes.
report_fig1() {
  local dir="$1" since="$2" until="$3"
  _cat "$dir" issues | jq -s -r --arg s "$since" --arg u "$until" --arg who "$DEV_LEAD_LOGIN" '
    map(select((.created_at >= $s and .created_at < $u and .login == $who)
        and (.body | startswith("<!-- dev-lead-fix-reviews pr="))))
    | map(. + ((.body | split("\n")[0]
                | capture(" intent=(?<intent>[a-z-]+) status=(?<status>[a-z-]+)")) // {}))
    | map(select(.intent == "fix-reviews" or .intent == "review-changes"))
    | (map(select(.status == "applied" or .status == "partial" or .status == "not-applied"))) as $g
    | ($g | map(select(.status == "not-applied")) | length) as $na
    | "Figure 1  not-applied share of gated fix-reviews passes (surviving markers)",
      "  not-applied \($na) / gated passes \($g | length) = \(if ($g | length) > 0 then ($na * 1000 / ($g | length) | round / 10) else "n/a" end)%",
      "  by status: \($g | group_by(.status) | map("\(.[0].status)=\(length)") | join(" "))",
      "  distinct PRs: \($g | map("\(.repo)#\(.url | sub(".*/"; ""))") | unique | length); repos: \($g | map(.repo) | unique | length)",
      "  all fix-reviews/review-changes terminal markers by status: \(group_by(.status) | map("\(.[0].status)=\(length)") | join(" "))"'
}

# Figure 2: "Fixed" claims retracted by the harness (the claimed commit is not on the PR branch).
report_fig2() {
  local dir="$1" since="$2" until="$3"
  { _cat "$dir" issues; _cat "$dir" pulls; } | jq -s -r --arg s "$since" --arg u "$until" --arg who "$DEV_LEAD_LOGIN" '
    map(select(.created_at >= $s and .created_at < $u and .login == $who))
    | map(. + {
        retr: ((.body | capture("<!-- dev-lead:retracted reason=(?<r>[a-z-]+)") | .r) // null),
        claim: (.body | test("<!-- dev-lead:claim ")),
        fixed: (.body | test("<!-- dev-lead:comment-disposition [^\n]*disposition=fixed\\s")) })
    | map(select(.claim or .fixed or .retr != null))
    | (map(select(.retr != null))) as $r
    | "Figure 2  Fixed claims retracted by the dev-lead harness (claimed commit not on the PR branch)",
      "  retracted \($r | length) / Fixed claims \(length) = \(if length > 0 then (($r | length) * 1000 / length | round / 10) else "n/a" end)%",
      "  by reason: \($r | group_by(.retr) | map("\(.[0].retr)=\(length)") | join(" "))",
      "  by surface: \($r | group_by(.kind) | map("\(.[0].kind)=\(length)") | join(" "))",
      "  distinct PRs with a retraction: \($r | map("\(.repo)#\(.url | sub(".*/"; ""))") | unique | length)",
      "  authors of the claims: \(group_by(.login) | map("\(.[0].login)=\(length)") | join(" "))"'
}

# Figure 3: breaker trips, and what an armed breaker would have done (replay).
report_fig3() {
  local dir="$1" since="$2" until="$3" f repo arr o obs='[]' inwin have want
  # The replay needs every marker in the breaker's window before <since>.
  have="$(sed -n 's/^lookback_min=\([0-9][0-9]*\)$/\1/p' "${dir}/collect.meta" 2>/dev/null)" || have=""
  want="${BUDGET_BREAKER_WINDOW_MIN:-30}"
  [[ -n "$have" ]] || die "Figure 3 refused: ${dir}/collect.meta records no lookback_min"
  [[ "$want" =~ ^[0-9]+$ && "$want" -le "$have" ]] \
    || die "Figure 3 refused: breaker window ${want} min exceeds the ${have} min lookback collected"
  # shellcheck source=scripts/lib/budget-breaker.sh
  source "${_HSB_DIR}/lib/budget-breaker.sh"
  while IFS= read -r f; do
    repo="${ORG}/$(basename "$f" .issues.jsonl)"
    arr="$(jq -s '[.[] | {body, created_at, issue_url: .url, author_association: .assoc}]' "$f")"
    o="$(bb_observations_from_comments "$repo" <<<"$arr")" || die "cannot parse ${f}"
    obs="$(jq -c --argjson o "$o" '. + $o' <<<"$obs")"
  done < <(find "$dir" -maxdepth 1 -name '*.issues.jsonl')
  inwin="$(jq -c --arg s "$since" --arg u "$until" '[.[] | select(.created >= $s and .created < $u)]' <<<"$obs")"
  echo "Figure 3  regex-only budget-breaker trips (replay of bb_decide over the quota markers)"
  echo "  quota markers in window: $(jq length <<<"$inwin"); distinct items: $(jq '[.[] | "\(.repo)#\(.item)"] | unique | length' <<<"$inwin")"
  # Armed replay: decide at every marker time and at every resume time, as the
  # breaker would when a run that posted a marker wakes it.
  # The window end is excluded, so the last marker is followed by a sentinel at
  # <until> that only drains the resume checks due strictly before it.
  local paused=false until_ep=0 trips=0 t ep d at end_ep
  end_ep="$(date -u -d "$until" +%s)"
  while IFS= read -r t; do
    if [[ "$t" == END ]]; then ep="$end_ep"; else ep="$(date -u -d "$t" +%s)"; fi
    while [[ "$paused" == true && "$ep" -ge "$until_ep" && "$until_ep" -lt "$end_ep" ]]; do
      paused=false
      at="$until_ep"
      d="$(bb_decide "$obs" false "" "" "$at")"
      if [[ "$(jq -r .action <<<"$d")" == trip ]]; then
        trips=$((trips + 1)); paused=true
        until_ep="$(date -u -d "$(jq -r .until <<<"$d")" +%s)"
        echo "  trip at resume $(date -u -d "@${at}" +%FT%TZ) until $(jq -r .until <<<"$d"): $(jq -r .reason <<<"$d")"
      fi
    done
    [[ "$t" == END || "$paused" == true ]] && continue
    d="$(bb_decide "$obs" false "" "" "$ep")"
    if [[ "$(jq -r .action <<<"$d")" == trip ]]; then
      trips=$((trips + 1)); paused=true
      until_ep="$(date -u -d "$(jq -r .until <<<"$d")" +%s)"
      echo "  trip at ${t} until $(jq -r .until <<<"$d"): $(jq -r .reason <<<"$d")"
    fi
  done < <(jq -r '.[].created' <<<"$inwin" | sort -u; echo END)
  echo "  replayed (armed) trips: ${trips}"
}

# Figure 4: p95 run time of Dev-Lead Agent runs that called an engine.
report_fig4() {
  local dir="$1" since="$2" until="$3" runs arts
  # Staged through checked reads: a failure inside <(...) would read as no data.
  runs="$(mktemp)"; arts="$(mktemp)"
  _cat "$dir" runs > "$runs" || { rm -f "$runs" "$arts"; die "cannot read the runs files in ${dir}"; }
  _cat "$dir" artifacts > "$arts" || { rm -f "$runs" "$arts"; die "cannot read the artifacts files in ${dir}"; }
  jq -n -r --arg s "$since" --arg u "$until" \
    --slurpfile runs "$runs" --slurpfile arts "$arts" '
    def pct($p): sort | .[((length * $p) | ceil) - 1];
    def secs: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    ($arts | map("\(.repo)/\(.run_id)") | unique) as $withtok
    | ($runs | unique_by("\(.repo)/\(.id)")
        | map(select(.created_at >= $s and .created_at < $u and .status == "completed"))) as $done
    | ($done | map(select(("\(.repo)/\(.id)") as $k | $withtok | bsearch($k) >= 0))) as $eng
    | ($eng | map(select(.conclusion == "success" or .conclusion == "failure"))
        | map((.updated_at | secs) - (.run_started_at | secs))) as $dur
    | "Figure 4  p95 Dev-Lead Agent run time (runs with a token-usage artifact, success or failure)",
      "  runs in window: \($runs | unique_by("\(.repo)/\(.id)") | map(select(.created_at >= $s and .created_at < $u)) | length); completed: \($done | length); with a token-usage artifact: \($eng | length)",
      "  measured (success|failure): n=\($dur | length)  p50=\($dur | pct(0.5))s  p95=\($dur | pct(0.95))s  max=\($dur | max)s",
      "  conclusions of engine runs: \($eng | group_by(.conclusion) | map("\(.[0].conclusion)=\(length)") | join(" "))"' \
    || { rm -f "$runs" "$arts"; die "Figure 4 could not be computed"; }
  rm -f "$runs" "$arts"
}

cmd_report() {
  local dir="$1" since="$2" until="$3"
  [[ -d "$dir" ]] || die "no such directory: $dir"
  echo "Window: [${since}, ${until})  data: ${dir}"
  report_fig1 "$dir" "$since" "$until"
  report_fig2 "$dir" "$since" "$until"
  report_fig3 "$dir" "$since" "$until"
  report_fig4 "$dir" "$since" "$until"
}

main() {
  [[ "${BASH_VERSINFO[0]}" -ge 5 ]] || die "needs bash 5"
  date -u -d "2026-01-01T00:00:00Z" +%s >/dev/null 2>&1 || die "needs GNU date on PATH"
  [[ $# -eq 4 ]] || die "usage: $0 collect|report <dir> <since> <until>"
  case "$1" in
    collect) cmd_collect "$2" "$3" "$4" ;;
    report) cmd_report "$2" "$3" "$4" ;;
    *) die "unknown command: $1" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
