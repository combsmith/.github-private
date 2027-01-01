#!/usr/bin/env bash
set -euo pipefail
# scripts/model-promote.sh — make a model that passed every gate the current model of its
# tasks, follow it to `stable`, then close its record and start the next one (#2128, epic
# #2113, stages "Promote" and "Roll out").
#
#   model-promote.sh          take every started record as far as it can go now
#   model-promote.sh policy   print `kill_switch=<repository variable>` from the policy file
#
# This file does the I/O. The decisions are in scripts/lib/model-promote.sh and, for the
# queue, scripts/lib/model-queue.sh. The state is the comments on the onboarding issue.
# It calls no model, it moves no channel tag (the Release Manager in combsmith/.github
# does; this only watches), and it approves nothing: the pull request waits for pr-review
# and CI like any other.
#
# Off unless the repository variable MODEL_ONBOARDING_PROMOTION is `true`. When it is
# off, when the kill switch is set, or when a record is not active (paused, queued, closed, not
# labelled as one), any promotion pull request that is still open is held as a draft (see hold_prs), and nothing else happens.
#
# Environment:
#   GH_TOKEN              issues: write. The Actions token: only its comments are read
#                         back as state
#   MODEL_PROMOTE_PAT     a PAT for the pull request (checks do not run on one opened with
#                         the Actions token), auto-merge, and the token records of the org
#   ANTHROPIC_API_KEY     lists the models, only when a queued record is rechecked
#   GITHUB_REPOSITORY     owner/repo
#   PROMOTION_SWITCH_VALUE  value of MODEL_ONBOARDING_PROMOTION
#   KILL_SWITCH_VALUE     value of the kill-switch variable; `true` stops everything here
#   FULL_RUN              `false` between the daily runs: only pull requests that are open
#                         or merged are followed. No new promotion, and the queue is only
#                         looked at after a record was closed
#   DEFAULT_BRANCH        default: main
#   AI_ENGINES_CONFIG, MODEL_ROLLOUT_POLICY, MODEL_GATES_NOW   overrides, for tests
#
# Exit 0, or 1 when any record could not be handled. A failed read is never a verdict.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Brings post_event, run_url, epoch, the policy path, artifact collection and pricing.
# shellcheck source=scripts/model-gates.sh
source "$ROOT/scripts/model-gates.sh"
# canary_annotate: the validated, priced rows behind the canary report (#1951).
# shellcheck source=scripts/canary_report.sh
source "$ROOT/scripts/canary_report.sh"
# The merge-queue and base gates in front of auto-merge.
# shellcheck source=scripts/lib/auto-merge.sh
source "$ROOT/scripts/lib/auto-merge.sh"
# shellcheck source=scripts/lib/model-chain.sh
source "$ROOT/scripts/lib/model-chain.sh"
# shellcheck source=scripts/lib/model-promote.sh
source "$ROOT/scripts/lib/model-promote.sh"
# shellcheck source=scripts/lib/model-queue.sh
source "$ROOT/scripts/lib/model-queue.sh"

CONFIG="${AI_ENGINES_CONFIG:-$ROOT/config/ai-engines.json}"
CONFIG_PATH="config/ai-engines.json"
BRANCH_PREFIX="model-promotion/"
SWEEP_WORKFLOW="canary-rollout.yml"

error() { printf '::error::model-promote: %s\n' "$*" >&2; }
pat() { GH_TOKEN="$MODEL_PROMOTE_PAT" "$@"; }

# record_event <event json> <text> — post_event with a time.
record_event() {
  printf '%s\n' "$2" > "$D/text.md"
  post_event "$(jq -c --arg at "$NOW" '. + {at: $at}' <<<"$1")" "$D/text.md"
}

# has_event <jq condition> — is there such an event?
has_event() { jq -e "any(.[]; $1)" "$D/events.json" >/dev/null; }

# record_stage <stage json> [extra json] — on the issue, unless its last result there is
# the same, the extra fields included.
record_stage() {
  jq -e --argjson s "$1" --argjson x "${2:-{\}}" '[.[] | select(.step == "stage" and .stage == $s.stage)] | last
    | . != null and . + ({status: $s.status, reason: $s.reason} + $x) == .' "$D/events.json" >/dev/null && return 0
  record_event "$(jq -c --argjson x "${2:-{\}}" '{step: "stage"} + . + $x' <<<"$1")" "$(mo_stage_text "$1")"
}

# record_wait <reason> — once per reason, so a long wait does not fill the issue.
record_wait() {
  say "- \`$MODEL\` (#$ISSUE): WAIT, $1"
  jq -e --arg r "$1" '[.[] | select(.step == "decision" or .step == "pause")] | last | .decision == "WAIT" and .reason == $r' "$D/events.json" >/dev/null && return 0
  record_event "$(jq -nc --arg r "$1" '{step: "decision", decision: "WAIT", reason: $r}')" "**Promotion: WAIT.** $1."
}

# ── Pull requests ────────────────────────────────────────────────────────────

# hold_prs [issue | --except [issue...]] — stop the open promotion pull requests from merging:
# all, one issue's, or all but those of some issues.
# Auto-merge comes off, then the pull request leaves the merge queue (a queued one no
# longer has auto-merge), then it becomes a draft: dev-lead arms auto-merge after every
# approval, and only a draft is something GitHub never merges. follow_pr undoes it.
hold_prs() {
  local prs pr n state issues except=true rc=0
  case "${1:-}" in --except) shift ;; ?*) except=false ;; esac
  issues="$(jq -nc '$ARGS.positional' --args "$@")" || return 1
  prs="$(pat gh pr list -R "$REPO" --state open --limit 500 --json number,headRefName,isCrossRepository,isDraft,autoMergeRequest)" \
    || { error "could not list the open pull requests, so a promotion could still merge"; return 1; }
  while IFS= read -r pr; do
    n="$(jq -r .number <<<"$pr")"
    if [[ "$(jq -r '.autoMergeRequest != null' <<<"$pr")" = true ]]; then
      pat gh pr merge "$n" -R "$REPO" --disable-auto >/dev/null || { error "could not take auto-merge off #$n"; rc=1; }
    fi
    if [[ "$(jq -r .isDraft <<<"$pr")" != true ]]; then
      if ! state="$(GH_TOKEN="$MODEL_PROMOTE_PAT" mq_pr_state "$REPO" "$n")"; then
        error "could not read whether #$n is in the merge queue"; rc=1
      elif [[ "$(jq -r .queued <<<"$state")" = true ]]; then
        # shellcheck disable=SC2016  # GraphQL variables
        pat gh api graphql -f id="$(jq -r .id <<<"$state")" -f query='mutation($id: ID!) { dequeuePullRequest(input: {id: $id}) { mergeQueueEntry { id } } }' >/dev/null \
          || { error "could not take #$n out of the merge queue"; rc=1; }
      fi
      pat gh pr ready "$n" -R "$REPO" --undo >/dev/null || { error "could not make #$n a draft"; rc=1; continue; }
    fi
    say "- #$n: held as a draft, without auto-merge"
  done < <(jq -c --arg p "$BRANCH_PREFIX" --argjson i "$issues" --argjson x "$except" '
    .[] | select((.isCrossRepository | not) and (.headRefName | test("^" + $p + "[0-9]+-") and ((.[($p | length):] | split("-")[0] | IN($i[])) != $x)) and (.autoMergeRequest != null or (.isDraft | not)))' <<<"$prs")
  return "$rc"
}

# promote_pause <trigger> <reason> — the label first, as in model-gates.sh.
promote_pause() {
  local merged rc=0
  merged="$(jq -r '[.[] | select(.step == "promotion-merged") | .pr] | last // ""' "$D/events.json")" || return 1
  # A hold that fails must not keep the pause off the record: every run holds the pull
  # requests of paused records again.
  hold_prs "$ISSUE" || rc=1
  gh label create "$MPP_PAUSED_LABEL" -R "$REPO" --color b60205 \
    --description "The rollout waits for a human; the reason is in a comment" >/dev/null 2>&1 || true
  gh issue edit "$ISSUE" -R "$REPO" --add-label "$MPP_PAUSED_LABEL" >/dev/null || { error "could not label #$ISSUE as paused"; return 1; }
  if ! record_event "$(jq -nc --arg t "$1" --arg m "$merged" '{step: "pause", trigger: $t, merged: ($m != "")}')" \
      "$(mo_pause_text "$1" "$2" "$MODEL" "$merged")"; then
    gh issue edit "$ISSUE" -R "$REPO" --remove-label "$MPP_PAUSED_LABEL" >/dev/null || error "#$ISSUE is labelled as paused without a reason: $1"
    return 1
  fi
  say "- \`$MODEL\` (#$ISSUE): PAUSE, $1"
  return "$rc"
}

# arm_auto_merge <pr number> <pulls json> — the checks dev-lead makes before it does.
# Not being able to is not a failure of the rollout: the next run tries again.
arm_auto_merge() {
  local head
  [[ "$(jq -r '.auto_merge != null' <<<"$2")" = false ]] || return 0
  head="$(jq -r .head.sha <<<"$2")"
  auto_merge_base_gate "$2" "$1" || return 0
  GH_TOKEN="$MODEL_PROMOTE_PAT" mq_auto_merge_gate "$REPO" "$1" "$head" || return 0
  pat gh pr merge "$1" -R "$REPO" --auto --squash --match-head-commit "$head" >/dev/null \
    || echo "::warning::model-promote: could not turn on auto-merge for #$1"
}

# select_chains — sets GROUP, writes $D/chains.json. Returns 3 when it stops for a human;
# then STOP is why.
select_chains() {
  local url code rc=0
  GROUP="$(jq -r --arg m "$MODEL" '.models[$m].rate_limit_group // ""' "$CONFIG")" || return 1
  if [[ -z "$GROUP" ]]; then
    url="$(jq -r --arg p "$PROVIDER" '.default.rate_limit_source[$p] // ""' "$P")"
    code="$(curl -sSL --proto '=https' --max-time 60 --retry 3 -o "$D/limits.md" -w '%{http_code}' "$url")" && [[ "$code" = 200 ]] \
      || { error "the rate-limit source $url could not be read"; return 1; }
    GROUP="$(mo_rate_group "$CONFIG" "$MODEL" "$PROVIDER" < "$D/limits.md")" \
      || { STOP="the rate-limit group of the model could not be worked out from $url; add the model with its rate_limit_group to \`$CONFIG_PATH\`"; return 3; }
  fi
  ENTRY="$(mo_catalog_entry "$PROVIDER" "$GROUP" "$ISSUE" "$(mv_catalog_status "$PROVIDER" "$MODEL")")"
  # Only for the choice: a model this rollout replaces because it retires is no fallback.
  mo_with_model "$CONFIG" "$MODEL" "$ENTRY" | jq --argjson r "$RETIREMENT" '
    reduce $r.models[]? as $m (.; if .models[$m] then .models[$m].retirement_date //= ($r.deadline // "not scheduled") else . end)' > "$D/catalog.json" || return 1
  local -a tasks
  mapfile -t tasks < <(jq -r '.[]' <<<"$TASKS")
  mc_select_chains "$D/catalog.json" "$MODEL" "${tasks[@]}" > "$D/chains.json" || rc=$?
  [[ "$rc" -ne 1 ]] || { STOP="$(jq -r '"no chain can be chosen: \(.stop)" + (if .task then " (\(.task))" else "" end)' "$D/chains.json")"; return 3; }
  [[ "$rc" -eq 0 ]] || { error "could not choose the chains of $MODEL"; return 1; }
}

# find_config_pr <branch> — sets PR to {number, url, createdAt} of the newest pull request on that
# branch, in any state; empty when there is none. One that is there but not on record: the
# comment failed. Never open a second one.
find_config_pr() {
  local prs
  prs="$(pat gh pr list -R "$REPO" --head "$1" --state all --json number,url,createdAt,isCrossRepository)" \
    || { error "could not look for an existing pull request on $1"; return 1; }
  PR="$(jq -c '[.[] | select(.isCrossRepository | not)] | max_by(.number) // empty' <<<"$prs")"
}

# create_config_pr <branch> <commit message> <title> — $D/config.json as the new
# config/ai-engines.json, with $D/pr.md as the text: one commit on a new branch, through the
# API, like model-price-pr.sh. Sets PR.
create_config_pr() {
  local base tree commit url
  python3 "$ROOT/scripts/validate-ai-engines.py" --config "$D/config.json" --pricing "$PRICING_TABLE" >&2 \
    || { error "the new chains are not valid; nothing was opened on $1"; return 1; }
  base="$(git -C "$ROOT" rev-parse HEAD)"
  tree="$(jq -n --arg base "$(git -C "$ROOT" rev-parse 'HEAD^{tree}')" --rawfile c "$D/config.json" --arg p "$CONFIG_PATH" \
      '{base_tree: $base, tree: [{path: $p, content: $c, mode: "100644", type: "blob"}]}' \
    | pat gh api "repos/$REPO/git/trees" -X POST --input - --jq .sha)" \
    && commit="$(jq -n --arg m "$2" --arg t "$tree" --arg p "$base" \
      '{message: $m, tree: $t, parents: [$p]}' | pat gh api "repos/$REPO/git/commits" -X POST --input - --jq .sha)" \
    || { error "could not write the commit for $1"; return 1; }
  if ! pat gh api "repos/$REPO/git/refs" -X POST -f ref="refs/heads/$1" -f sha="$commit" >/dev/null 2>&1; then
    # find_config_pr found no pull request on it, so a branch that is there is left over from a
    # run whose cleanup failed. Go on from it only when its head is a commit this step wrote. The
    # new commit has that head as a parent and nothing is forced, so a commit that somebody adds
    # in the meantime makes this fail and is not lost.
    local head msg
    head="$(pat gh api "repos/$REPO/git/ref/heads/$1" --jq .object.sha 2>/dev/null)" && [[ -n "$head" ]] \
      && msg="$(pat gh api "repos/$REPO/git/commits/$head" --jq .message 2>/dev/null)" && [[ "$msg" = "$2" ]] \
      && commit="$(jq -n --arg m "$2" --arg t "$tree" --arg p "$base" --arg h "$head" \
        '{message: $m, tree: $t, parents: [$h, $p]}' | pat gh api "repos/$REPO/git/commits" -X POST --input - --jq .sha)" \
      && pat gh api "repos/$REPO/git/refs/heads/$1" -X PATCH -f sha="$commit" -F force=false >/dev/null \
      || { error "could not create the branch $1, and it is not left over from this step. If it exists without a pull request, delete it"; return 1; }
  fi
  if ! url="$(pat gh pr create -R "$REPO" --base "$BRANCH" --head "$1" --title "$3" --body-file "$D/pr.md")"; then
    # A create that reports an error can still have worked. Deleting the branch would close that
    # pull request, which reads as a person's decision, so look before.
    find_config_pr "$1" || return 1
    [[ -z "$PR" ]] || return 0
    error "could not open the pull request on $1"
    pat gh api "repos/$REPO/git/refs/heads/$1" -X DELETE >/dev/null || error "could not delete the branch $1"
    return 1
  fi
  PR="$(jq -nc --arg u "$url" '{url: $u, number: ($u | split("/") | last | tonumber)}')"
}

# open_promotion_pr — the pull request with the new chains, on record.
open_promotion_pr() {
  local branch chains earlier
  branch="$BRANCH_PREFIX$ISSUE-$(tr -c 'A-Za-z0-9._\n-' '-' <<<"$MODEL")"
  # A reopened record has an older pull request, which must not be taken for this one.
  earlier="$(jq '[.[] | select(.step == "earlier" and .was == "promotion-pr")] | length' "$D/events.json")" || return 1
  [[ "$earlier" -eq 0 ]] || branch="$branch-$((earlier + 1))"
  find_config_pr "$branch" || return 1
  if [[ -z "$PR" ]]; then
    chains="$(jq -c .chains "$D/chains.json")"
    mo_edit_config "$CONFIG" "$MODEL" "$PROVIDER" "$ENTRY" "$chains" > "$D/config.json" \
      || { error "the new chains of $MODEL could not be written; nothing was opened"; return 1; }
    mo_pr_body "$MODEL" "$(mo_running "$CONFIG" "$PROVIDER" "$TASKS" "$INCUMBENT" | jq -r 'map(.model) | join("`, `")')" "$ISSUE" "$chains" "$(cat "$D/stages.json")" > "$D/pr.md"
    create_config_pr "$branch" "feat(models): make $MODEL the current model of $(jq -r 'keys | join(", ")' <<<"$chains") (#$ISSUE)" \
      "feat(models): make $MODEL the current model of its tasks" || return 1
  fi
  record_event "$(jq -c '{step: "promotion-pr", pr: .number, url}' <<<"$PR")" \
    "**Promotion: PROMOTE.** Every check passed. $(jq -r .url <<<"$PR") sets the new chains. It merges through normal review once CI is green." || return 1
  say "- \`$MODEL\` (#$ISSUE): PROMOTE, $(jq -r .url <<<"$PR")"
}

# ── Token records ────────────────────────────────────────────────────────────

# collect_rows <since> — the org's trusted token records from <since> on, as
# canary_annotate rows in $D/rows.tsv, and whether every read worked, in COMPLETE.
collect_rows() {
  local days
  rm -rf "$D/raw" "$D/trusted" "$D/stats"; mkdir "$D/trusted"
  days=$(( ($(epoch "${NOW:0:10}") - $(epoch "${1:0:10}")) / 86400 + 1 ))
  [[ "$days" -le "$RETENTION_DAYS" ]] || days="$RETENTION_DAYS"
  GH_TOKEN="$MODEL_PROMOTE_PAT" ORG="${REPO%%/*}" COLLECT_ATTEMPTS=3 LOOKBACK_DAYS="$days" COLLECT_STATS_FILE="$D/stats" \
    collect_org_jsonl "$D/raw" >/dev/null && trusted_records_dir "$D/raw" "$D/trusted" && canary_annotate "$D/trusted" > "$D/rows.tsv" \
    || { error "could not collect the token records"; return 1; }
  COMPLETE="$(awk 'NF == 5 { ok = ($2 + $3 + $4 + $5 == 0) } END { print ok ? "true" : "false" }' "$D/stats" 2>/dev/null)" || COMPLETE=false
}

# ── Before the pull request ──────────────────────────────────────────────────

# read_preflight — the newest preflight report of this model among the A/B runs, in
# $D/preflight.json. Leaves none when there is none.
read_preflight() {
  local id names
  rm -rf "$D/preflight.json" "$D/pf"
  ab_runs || return 1
  while IFS= read -r id; do
    names="$(gh api "repos/$REPO/actions/runs/$id/artifacts?per_page=100")" \
      && names="$(jq -r '.artifacts[] | select(.expired | not) | .name' <<<"$names")" || { error "could not list the artifacts of run $id"; return 1; }
    grep -qxF "model-preflight-$id" <<<"$names" || continue
    rm -rf "$D/pf"; mkdir "$D/pf"
    gh run download "$id" -R "$REPO" -n "model-preflight-$id" -D "$D/pf" >/dev/null || { error "could not read the preflight of run $id"; return 1; }
    jq . "$D/pf/model-preflight.json" >/dev/null 2>&1 || { error "corrupt preflight report from run $id"; return 1; }
    if jq -e --arg m "$MODEL" '.candidate == $m' "$D/pf/model-preflight.json" >/dev/null; then
      cp "$D/pf/model-preflight.json" "$D/preflight.json"
      return 0
    fi
  done < <(jq -r '[.workflow_runs[] | select(.status == "completed" and ((.display_title // "") | contains($m)))] | sort_by(.id) | reverse | .[].id' --arg m "$MODEL" "$D/runs.json")
}

# cost_stage — sets COST. The baseline goes on record with it: its calls are deleted
# after 30 days, and every ring is compared with it.
cost_stage() {
  local since streams group m rates
  COST="$(jq -c --argjson t "$TASKS" '([to_entries[] | select(.value.step == "pause") | .key] | last // -1) as $p
    | [.[$p + 1:][] | select(.step == "stage" and .stage == "cost" and .status == "pass" and .baseline != null and ($t - (.tasks // [])) == [])] | last | select(. != null)
    | {stage, status, reason, trigger}' "$D/events.json")" || return 1
  [[ -z "$COST" ]] || return 0
  since="$(date -u -d "$NOW - $(jq -r .baseline_days "$WORK/ring-meta.json") days" +%Y-%m-%dT%H:%M:%SZ)" || return 1
  collect_rows "$since" || return 1
  # Each stream is compared with the model that runs its task today.
  echo '{}' > "$D/baseline.json"
  while IFS= read -r group; do
    m="$(jq -r .model <<<"$group")"; rates=""
    streams="$(mo_traffic "$P" "$(jq -c .tasks <<<"$group")")" || { error "the policy names no traffic for a target task of #$ISSUE"; return 1; }
    if [[ "$m" != "$INCUMBENT" ]]; then
      rates="$(price_for "$m" "$TODAY")"
      [[ -n "$rates" ]] || { error "$m has no price"; return 1; }
    fi
    mo_stats "$m" "$streams" "$since" "$NOW" < "$D/rows.tsv" \
      | jq --arg r "$rates" --slurpfile b "$D/baseline.json" '$b[0] + map_values(if $r == "" then . else . + {rates: $r} end)' > "$D/baseline.new" \
      && mv "$D/baseline.new" "$D/baseline.json" || return 1
  done < <(mo_running "$CONFIG" "$PROVIDER" "$TASKS" "$INCUMBENT" | jq -c '.[]')
  COST="$(mo_cost_stage "$P" "$D/baseline.json" "$(price_for "$INCUMBENT" "$TODAY")" "$(price_for "$MODEL" "$TODAY")" "$COMPLETE")" || return 1
  # Only a pass keeps its baseline: it changes daily, and would repeat the comment of a wait.
  if [[ "$(jq -r .status <<<"$COST")" = pass ]]; then
    record_stage "$COST" "$(jq -c --argjson t "$TASKS" '{tasks: $t, baseline: map_values(del(.days))}' "$D/baseline.json")"
  else record_stage "$COST"; fi
}

# prepare — decide on the promotion of a record that has no pull request yet.
prepare() {
  local routing rc=0 pricing decision no_shadow=""
  mo_gates_passed "$D/events.json" "$TASKS" || return 0
  case "$(mo_current "$CONFIG" "$PROVIDER" "$TASKS" "$MODEL" "$INCUMBENT" "$RETIREMENT")" in
    incumbent) ;;
    model) record_wait "it is already the current model of its tasks, so there is nothing to promote; close this issue if that is right"; return ;;
    *) record_wait "a target task no longer runs the incumbent \`$INCUMBENT\`, so the evidence does not apply"; return ;;
  esac
  read_rings || return 1

  # Exit 0 unchanged, 3 it paused the record itself, anything else not checked.
  GH_TOKEN="$MODEL_PROMOTE_PAT" KILL_SWITCH_VALUE="" bash "$ROOT/scripts/model-price-pr.sh" verify "$ISSUE" >&2 || rc=$?
  [[ "$rc" -ne 3 ]] || { say "- \`$MODEL\` (#$ISSUE): PAUSE, its price changed"; return 0; }
  if [[ "$rc" -eq 0 ]]; then pricing="$(mo_stage pricing pass "the merged price still matches its source")"
  else pricing="$(mo_stage pricing insufficient "the price could not be read again")"; fi
  record_stage "$pricing" || return 1

  read_preflight || return 1
  local preflight; preflight="$(mo_preflight_stage "$MODEL" "$([[ ! -e "$D/preflight.json" ]] || echo "$D/preflight.json")")" || return 1
  # A report expires with its run; one that was read stays read.
  if [[ ! -e "$D/preflight.json" ]] && has_event '.step == "stage" and .stage == "preflight" and .status == "pass"'; then
    preflight="$(mo_stage preflight pass "every probe passed")"
  fi
  record_stage "$preflight" || return 1

  routing="$(jq --argjson t "$TASKS" '.quality_gate.routing_tiers - (.quality_gate.routing_tiers - $t) != []' "$P")" || return 1
  cost_stage || return 1
  mv_has_shadow "$PROVIDER" || no_shadow="$INCUMBENT"
  jq -nc --argjson g "$(mo_gate_stages "$D/events.json" "$TASKS" "$no_shadow")" --argjson a "$pricing" --argjson b "$preflight" --argjson c "$COST" --argjson r "$routing" \
    '[$a, $b, $g[], $c] | map(select($r or .stage != "shadow"))' > "$D/stages.json" || return 1
  decision="$(jq -c --argjson req "$(mo_required "$routing")" '{required: $req, stages: .}' "$D/stages.json" | mo_decide)" || return 1
  case "$(jq -r .decision <<<"$decision")" in
    PAUSE) promote_pause "$(jq -r .trigger <<<"$decision")" "$(jq -r .reason <<<"$decision")" ;;
    WAIT)  record_wait "$(jq -r .reason <<<"$decision")" ;;
    PROMOTE)
      rc=0; select_chains || rc=$?
      [[ "$rc" -ne 3 ]] || { promote_pause no_fallback_qualifies "$STOP"; return; }
      [[ "$rc" -eq 0 ]] || return 1
      open_promotion_pr && follow_pr ;;
    *) return 1 ;;
  esac
}

# ── After the pull request ───────────────────────────────────────────────────

# read_rings — once per run: canary-rings.json of the Release Manager, in $WORK/rings.json.
read_rings() {
  [[ ! -e "$WORK/ring-meta.json" ]] || return 0
  local pointer
  pointer="$(jq -r '[.rings.dwell_and_sample_from[] | select(contains(":"))][0] // ""' "$P")"
  RINGS_REPO="${pointer%%:*}"
  pat gh api -H "Accept: application/vnd.github.raw" "repos/$RINGS_REPO/contents/${pointer#*:}" > "$WORK/rings.json" \
    && jq -e '{baseline_days: ([.agents[].gate.baseline_window_days | numbers] | max)} | select(.baseline_days > 0)' "$WORK/rings.json" > "$WORK/ring-meta.new" \
    || { error "could not read the ring registry $pointer"; return 1; }
  mv "$WORK/ring-meta.new" "$WORK/ring-meta.json"
}

# follow_pr — the pull request on record: arm it, or record its merge and go on.
follow_pr() {
  local n pr sha
  n="$(jq -r '[.[] | select(.step == "promotion-pr") | .pr] | last' "$D/events.json")"
  pr="$(pat gh api "repos/$REPO/pulls/$n")" || { error "could not read the pull request #$n"; return 1; }
  if [[ "$(jq -r .merged <<<"$pr")" = true ]]; then
    sha="$(jq -r .merge_commit_sha <<<"$pr")"
    record_event "$(jq -c '{step: "promotion-merged", pr: .number, sha: .merge_commit_sha, merged_at: .merged_at}' <<<"$pr")" \
      "**Merged.** #$n is on \`$BRANCH\` as $sha. The Release Manager now takes it through the rings; this pipeline watches." || return 1
    watch_rings
  elif [[ "$(jq -r .state <<<"$pr")" != open ]]; then
    record_wait "#$n was closed without a merge; reopen it, or close this issue"
  else
    # A hold that is over: the pause was lifted, or the switch is on again.
    if [[ "$(jq -r .draft <<<"$pr")" = true ]]; then
      pat gh pr ready "$n" -R "$REPO" >/dev/null || { error "could not take #$n out of draft"; return 1; }
    fi
    arm_auto_merge "$n" "$pr"
    say "- \`$MODEL\` (#$ISSUE): #$n waits for its review and CI"
  fi
}

# channel_state <sha> — writes $D/agents.json: mo_rings, with the channels that hold <sha>.
channel_state() {
  local agent channel tag status on out='[]'
  mo_rings "$WORK/rings.json" "$REPO" "$(mo_agents "$(mo_traffic "$P" "$TASKS")")" > "$D/rings.json" \
    || { error "the ring registry does not describe the agents of #$ISSUE"; return 1; }
  while IFS= read -r agent; do
    on='[]'
    pat gh api --paginate --slurp "repos/$REPO/git/matching-refs/tags/$agent/v?per_page=100" | jq 'add // []' > "$D/refs.json" \
      || { error "could not read the channel tags of $agent"; return 1; }
    while IFS= read -r channel; do
      tag="$(mo_channel_tag "$agent" "$channel" < "$D/refs.json")" || return 1
      [[ -n "$tag" ]] || { error "$agent has no $channel channel tag"; return 1; }
      status="$(pat gh api "repos/$REPO/compare/$1...$tag?per_page=1" --jq .status)" || { error "could not compare $tag with $1"; return 1; }
      case "$status" in
        ahead|identical) on="$(jq -c --arg c "$channel" '. + [$c]' <<<"$on")" ;;
        behind|diverged) ;;
        *) error "could not compare $tag with $1"; return 1 ;;
      esac
    done < <(jq -r --arg a "$agent" '.[] | select(.agent == $a) | .channels[]' "$D/rings.json")
    out="$(jq -c --arg a "$agent" --argjson on "$on" --slurpfile r "$D/rings.json" '. + [$r[0][] | select(.agent == $a) + {on: $on}]' <<<"$out")" || return 1
  done < <(jq -r '.[].agent' "$D/rings.json")
  printf '%s\n' "$out" > "$D/agents.json"
}

# sweeps_since <time> — finished Release Manager sweeps that began after it. Only the
# scheduled ones: a dispatched run can be a single command that cuts nothing.
sweeps_since() {
  pat gh api "repos/$RINGS_REPO/actions/workflows/$SWEEP_WORKFLOW/runs?event=schedule&status=completed&per_page=100" \
    | jq --arg t "$1" '[.workflow_runs[] | select(.created_at > $t and .conclusion == "success")] | length'
}

# judge_ring <agent> <channel> <since> — compare the candidate's calls so far. Returns 0
# recorded, 1 failed, 3 paused. The rows are collected once per record and run.
judge_ring() {
  local streams stages decision status
  streams="$(mo_traffic "$P" "$TASKS" "$1")" || return 1
  [[ -e "$D/rows.tsv" ]] || collect_rows "$3" || return 1
  mo_stats "$MODEL" "$streams" "$3" "$NOW" < "$D/rows.tsv" > "$D/candidate.json" || return 1
  stages="$(mo_canary_stages "$P" "$D/baseline.json" "$D/candidate.json" "$(price_for "$INCUMBENT" "$TODAY")" "$(price_for "$MODEL" "$TODAY")" "$COMPLETE" "$streams")" || return 1
  # A measure a person accepted, by lifting its pause after the merge, passes here as it does
  # in the watch (ADR-0025): the same regression must not pause the model again.
  stages="$(jq -c --slurpfile e "$D/events.json" '
    ($e[0] | reduce .[] as $x ([];
       if $x.step == "rolled-back" or $x.step == "promotion-merged" then []
       elif $x.step == "pause" and $x.merged == true and ($x.trigger | IN("cost_beyond_tolerance", "latency_beyond_tolerance", "spike_cap_breach", "refusal_or_error_rate_spike")) then . + [$x.trigger]
       else . end)) as $ok
    | map(if .status == "fail" and (.trigger | IN($ok[])) then . + {status: "pass", trigger: null, reason: "\(.reason). A person kept the model with this"} else . end)' <<<"$stages")" || return 1
  decision="$(jq -c '{required: ["cost", "latency", "spike"], stages: .}' <<<"$stages" | mo_decide)" || return 1
  status="$(jq -r '{PROMOTE: "pass", PAUSE: "fail", WAIT: "insufficient"}[.decision]' <<<"$decision")"
  say "- \`$MODEL\` (#$ISSUE): canary of $1 on $2: $status. $(jq -r .reason <<<"$decision")"
  # An insufficient result is put on the issue once per channel.
  if [[ "$status" != insufficient ]] || ! has_event ".step == \"canary\" and .agent == \"$1\" and .channel == \"$2\""; then
    record_event "$(jq -nc --arg a "$1" --arg c "$2" --arg s "$status" '{step: "canary", agent: $a, channel: $c, status: $s}')" \
      "$(mo_canary_text "$1" "$2" "$MODEL" "$stages" "$D/candidate.json")" || return 1
  fi
  [[ "$status" = fail ]] || return 0
  promote_pause "$(jq -r .trigger <<<"$decision")" "$1 on $2: $(jq -r .reason <<<"$decision")" || return 1
  return 3
}

watch_state() {
  jq -nc --slurpfile a "$D/agents.json" --slurpfile e "$D/events.json" --argjson s "$SWEEPS" --slurpfile p "$P" \
    '{agents: $a[0], events: $e[0], sweeps: $s, max_sweeps: $p[0].rings.max_sweeps_to_next}' | mo_watch
}

# read_baseline — the previous default's figures from the cost stage, in $D/baseline.json.
read_baseline() {
  jq -e '[.[] | select(.step == "stage" and .stage == "cost" and .baseline != null) | .baseline] | last | select(. != null)' "$D/events.json" > "$D/baseline.json" \
    || { error "#$ISSUE has no baseline on record"; return 1; }
}

# start_sweeps — sets SWEEPS_FROM, the time the sweeps for `next` count from. A lifted pause
# starts the count again, at the first run after it: when it was lifted is not on record, and the
# sweeps during the pause must not count (#3194). Only while a `next` lacks the change:
# otherwise nothing depends on the count.
start_sweeps() {
  local start
  start="$(mo_sweep_start < "$D/events.json")" || return 1
  SWEEPS_FROM="$(jq -r .from <<<"$start")"
  [[ "$(jq -r .resume <<<"$start")" = true ]] || return 0
  jq -e 'any(.[]; .on == [])' "$D/agents.json" >/dev/null || return 0
  record_event '{"step": "resumed"}' "**Resumed.** The pause was lifted. The \`next\` channels get $(jq .rings.max_sweeps_to_next "$P") further sweeps of the Release Manager, from now on, to take the merged change." || return 1
  SWEEPS_FROM="$NOW"
}

# watch_rings — a merged promotion: record each move, judge it, and finish.
watch_rings() {
  local merged sha at since state item new=false rc
  merged="$(jq -c '[.[] | select(.step == "promotion-merged")] | last' "$D/events.json")"
  sha="$(jq -r .sha <<<"$merged")"; at="$(jq -r .merged_at <<<"$merged")"
  if [[ "$(mo_current "$CONFIG" "$PROVIDER" "$TASKS" "$MODEL" "$INCUMBENT")" != model ]]; then
    record_wait "\`$BRANCH\` no longer runs it on every target task, so the merged change was undone or replaced"
    return
  fi
  read_rings && channel_state "$sha" || return 1
  start_sweeps || return 1
  SWEEPS="$(sweeps_since "$SWEEPS_FROM")" || { error "could not read the sweeps of the Release Manager"; return 1; }
  state="$(watch_state)" || return 1
  while IFS= read -r item; do
    new=true
    record_event "$(jq -c '{step: "ring"} + .' <<<"$item")" "$(jq -r '"**`\(.agent)` is on `\(.channel)`** with this change."' <<<"$item")" || return 1
  done < <(jq -c '.arrived[]' <<<"$state")
  if [[ "$(jq -r '.lost | length' <<<"$state")" -gt 0 ]]; then
    promote_pause infra_failure_after_retries "the \`next\` channel of $(jq -r '.lost | join(", ")' <<<"$state") does not hold the merged change after $SWEEPS sweeps of the Release Manager"
    return
  fi
  # Reading the records of the whole org is slow: at a move, and once a day until the
  # sample is full.
  if [[ "$new" = true || "$FULL_RUN" = true ]]; then
    read_baseline || return 1
    # After a lifted pause only new calls count, or the same ones would pause it again.
    since="$(jq -r --arg at "$at" '[.[] | select(.step == "pause") | .at // empty] + [$at] | max' "$D/events.json")"
    rm -f "$D/rows.tsv"
    while IFS= read -r item; do
      rc=0; judge_ring "$(jq -r .agent <<<"$item")" "$(jq -r .channel <<<"$item")" "$since" || rc=$?
      [[ "$rc" -ne 3 ]] || return 0
      [[ "$rc" -eq 0 ]] || return 1
    done < <(jq -c '.judge[]' <<<"$state")
    state="$(watch_state)" || return 1
  fi
  if [[ "$(jq -r .finished <<<"$state")" = true ]]; then finish "$sha"; else record_wait "$(jq -r .reason <<<"$state")"; fi
}

# finish <sha> — the closing summary, then the close (AC 7).
finish() {
  has_event '.step == "promoted"' || record_event "$(jq -nc --argjson t "$TASKS" '{step: "promoted", tasks: $t}')" "$(
    printf '**Finished.** `%s` is the current model of %s, on the last channel of %s, and passed its canary there.\n\n%s Change: %s.\n\nThe watch after promotion (#2129) goes on for some days when `MODEL_ONBOARDING_WATCH` is `true`, and finds this record by its hidden line.' \
      "$MODEL" "$(jq -r 'map("`\(.)`") | join(", ")' <<<"$TASKS")" "$(jq -r 'map("`\(.agent)`") | join(", ")' "$D/agents.json")" "$(CAP="$(mg_cap "$P" "$TASKS")" spend_line)" "$1")" || return 1
  gh issue close "$ISSUE" -R "$REPO" --reason completed >/dev/null || { error "could not close #$ISSUE"; return 1; }
  CLOSED=true
  say "- \`$MODEL\` (#$ISSUE): finished and closed"
}

# load_record <record json> — sets the record's globals and reads its steps.
load_record() {
  ISSUE="$(jq -r .number <<<"$1")"; MODEL="$(jq -r .model <<<"$1")"; INCUMBENT="$(jq -r '.incumbent // ""' <<<"$1")"
  PROVIDER="$(jq -r .provider <<<"$1")"; TASKS="$(jq -c '.tasks // []' <<<"$1")"
  RETIREMENT="$(jq -c '.retirement // {}' <<<"$1")"
  if ! mv_known "$PROVIDER" || [[ "$TASKS" = "[]" ]] || ! md_is_model_id "$MODEL" || ! md_is_model_id "$INCUMBENT"; then
    error "the record in #$ISSUE has no usable provider, model, incumbent and tasks"
    return 1
  fi
  rm -rf "$D"; mkdir "$D"
  gh api --paginate --slurp "repos/$REPO/issues/$ISSUE/comments?per_page=100" | jq 'add // []' > "$D/comments.json" \
    && mg_events < "$D/comments.json" | mo_rollout_events "$INCUMBENT" "$TASKS" > "$D/events.json" \
    || { error "could not read the steps on #$ISSUE"; return 1; }
}

# promote_record <record json>
promote_record() {
  load_record "$1" || return 1
  if has_event '.step == "promotion-merged"'; then watch_rings
  elif has_event '.step == "promotion-pr"'; then follow_pr
  elif [[ "$FULL_RUN" = true ]]; then prepare
  fi
}

# ── The queue ────────────────────────────────────────────────────────────────

read_issues() {
  gh api --paginate --slurp "repos/$REPO/issues?labels=$MD_LABEL&state=all&per_page=100" | jq 'add // []' > "$WORK/issues.json" \
    || { error "could not read the onboarding issues"; return 1; }
}

# apply_queue <plan entry json> — a crash part-way leaves the record queued.
apply_queue() {
  local n act reason
  n="$(jq -r .number <<<"$1")"; act="$(jq -r .do <<<"$1")"; reason="$(jq -r '.reason // ""' <<<"$1")"
  case "$act" in
    error) error "#$n could not be rechecked and stays queued: $reason"; return 1 ;;
    stay)  say "- #$n stays queued: $reason" ;;
    supersede)
      gh issue comment "$n" -R "$REPO" --body "**Superseded.** This queued model does not start: $reason." >/dev/null \
        && gh issue close "$n" -R "$REPO" --reason "not planned" >/dev/null || { error "could not close #$n as superseded"; return 1; }
      say "- #$n closed as superseded: $reason" ;;
    start|needs-task)
      jq -r --argjson n "$n" '.[] | select(.number == $n) | .body' "$WORK/issues.json" | mqu_body "$(jq -c .record <<<"$1")" "$act" > "$WORK/body.md" \
        && gh issue edit "$n" -R "$REPO" --body-file "$WORK/body.md" >/dev/null || { error "could not update the record in #$n"; return 1; }
      gh issue comment "$n" -R "$REPO" --body "$(jq -r '"**Rechecked against today'\''s configuration.** Target tasks: \(if .record.tasks == [] then "none" else (.record.tasks | join(", ")) end). Incumbent: \(.record.incumbent // "none"). " + (if .do == "start" then "The rollout starts." else "No task runs this line any more, so a maintainer chooses one." end)' <<<"$1")" >/dev/null \
        || { error "could not note the recheck on #$n"; return 1; }
      [[ "$act" = start ]] || gh issue edit "$n" -R "$REPO" --add-label "$MD_LABEL:needs-task" >/dev/null || { error "could not label #$n"; return 1; }
      gh issue edit "$n" -R "$REPO" --remove-label "$MD_LABEL:queued" >/dev/null || { error "could not take the queued label off #$n"; return 1; }
      say "- #$n: $act" ;;
    *) error "unknown queue action $act"; return 1 ;;
  esac
}

run_queue() {
  local queued record rc=0 max p
  read_issues && mqu_records < "$WORK/issues.json" > "$WORK/all.json" || { error "could not read the queue"; return 1; }
  queued="$(jq -c '.[] | select(.state == "open" and .queued)' "$WORK/all.json")" || return 1
  [[ -n "$queued" ]] || return 0
  # One provider's list that cannot be read must not hold up the other's queue. An `error`
  # record stays queued, and fails the run.
  while IFS= read -r p; do
    bash "$ROOT/scripts/model-detection.sh" models "$p" > "$WORK/models-$p.json" || rm -f "$WORK/models-$p.json"
  done < <(jq -r .provider <<<"$queued" | sort -u)
  : > "$WORK/rechecked.json"
  while IFS= read -r record; do
    p="$(jq -r .provider <<<"$record")"
    if [[ ! -e "$WORK/models-$p.json" ]]; then
      jq -c '{number, action: "error", reason: "the \(.provider) model list could not be read", released: null, record: null}' <<<"$record" >> "$WORK/rechecked.json"
      continue
    fi
    mqu_recheck "$CONFIG" "$WORK/models-$p.json" "$record" >> "$WORK/rechecked.json" || { error "could not recheck #$(jq -r .number <<<"$record")"; return 1; }
  done <<<"$queued"
  max="$(jq .concurrency.max_rollouts_in_flight_per_family_tier "$P")"
  jq -n --slurpfile r "$WORK/all.json" --slurpfile c "$WORK/rechecked.json" '{records: $r[0], rechecked: $c}' | mqu_plan "$max" > "$WORK/plan.json" \
    || { error "could not decide which queued record starts"; return 1; }
  while IFS= read -r record; do
    apply_queue "$record" || rc=1
  done < <(jq -c '.[]' "$WORK/plan.json")
  return "$rc"
}

run_promotion() {
  local record rc=0 off=""
  local -a active
  say "## Model promotion"
  REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
  : "${GH_TOKEN:?GH_TOKEN is not set}" "${MODEL_PROMOTE_PAT:?MODEL_PROMOTE_PAT is not set}"
  if [[ "${PROMOTION_SWITCH_VALUE:-}" != true ]]; then
    off="Off: the repository variable \`MODEL_ONBOARDING_PROMOTION\` is not \`true\`."
  elif md_switch_on "${KILL_SWITCH_VALUE:-}"; then
    off="Stopped: the rollout kill switch is set."
  fi
  if [[ -n "$off" ]]; then
    say "$off Nothing is promoted, closed or started."
    hold_prs
    return
  fi
  FULL_RUN="${FULL_RUN:-true}"; BRANCH="${DEFAULT_BRANCH:-main}"; CLOSED=false
  WORK="$(mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT
  D="$WORK/record"; P="$WORK/policy.json"
  yq -o=json . "$POLICY" > "$P" || die "could not read $POLICY"
  read_issues || return 1
  # Hold every promotion pull request that belongs to no active record: nothing follows it, also
  # when the issue was closed or lost its label. Before the records are read, because a damaged
  # one stops the run.
  # Only an issue that carries a record marker is active: mg_records skips one without it.
  mpp_ready_issues < "$WORK/issues.json" | jq --arg label "$MD_LABEL" '
    .[] | select(.pull_request == null and ((.body // "") | contains("<!-- \($label)-record:"))) | .number' > "$WORK/active" || die "could not read the onboarding issues"
  mapfile -t active < "$WORK/active"
  hold_prs --except "${active[@]}" || rc=1
  mg_records ready < "$WORK/issues.json" > "$WORK/ready.json" || die "could not read the onboarding issues"
  while IFS= read -r record; do
    promote_record "$record" || rc=1
  done < <(jq -c 'sort_by(.number)[]' "$WORK/ready.json")
  if [[ "$FULL_RUN" = true || "$CLOSED" = true ]]; then run_queue || rc=1; fi
  return "$rc"
}

# Only run when executed directly (not when sourced by tests).
[[ "${BASH_SOURCE[0]}" = "$0" ]] || return 0
case "${1:-}" in
  policy)
    switch="$(yq -r .kill_switch.repository_variable "$POLICY")" || die "could not read $POLICY"
    [[ "$switch" =~ ^[A-Z][A-Z0-9_]*$ ]] || die "$POLICY has no usable kill switch"
    printf 'kill_switch=%s\n' "$switch" ;;
  "") run_promotion ;;
  *)  die "unknown argument: $1" ;;
esac
