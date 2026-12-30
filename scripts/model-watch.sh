#!/usr/bin/env bash
set -euo pipefail
# scripts/model-watch.sh — watch a promoted model on real traffic, and put the previous one
# back when it regresses (#2129, epic #2113, stage "Watch"; ADR-0025).
#
#   model-watch.sh          evaluate every promoted record that is due, and go on with rollbacks
#   model-watch.sh policy   print `kill_switch=<repository variable>` from the policy file
#
# This file does the I/O. The decisions are in scripts/lib/model-watch.sh. The state is the
# comments on the onboarding issue, as in scripts/model-promote.sh, plus the config each
# channel tag holds. It calls no model and writes no tag.
#
# A regression beyond the policy's tolerances does this, in one run:
#   1. pauses the record (label and reason; a closed issue is reopened), and every other
#      started rollout with a task in common. Queued ones wait behind the label anyway;
#   2. opens the pull request that restores the previous pairs, with auto-merge on. It needs
#      its review and green CI like any other;
#   3. asks the Release Manager to roll back every channel that runs the model: `Canary
#      Rollout` in combsmith/.github, `command=rollback`. Later runs look again, because
#      a release cut before step 2 is merged still holds the model.
# A rollback for a regression that scripts/model-promote.sh found in the rings starts at 2.
#
# Off unless the repository variable MODEL_ONBOARDING_WATCH is `true`. When it is off or the
# kill switch is set, nothing is read or done. A restore pull request that is already open
# is not held then: it only goes back to what ran before.
#
# Environment:
#   GH_TOKEN              issues: write. The Actions token: only its comments are read back
#                         as state
#   MODEL_PROMOTE_PAT     a PAT for the pull request and auto-merge, the token records of the
#                         org, and the dispatch in combsmith/.github
#   GITHUB_REPOSITORY     owner/repo
#   WATCH_SWITCH_VALUE    value of MODEL_ONBOARDING_WATCH
#   KILL_SWITCH_VALUE     value of the kill-switch variable; `true` stops everything here
#   DEFAULT_BRANCH        default: main
#   MODEL_WATCH_POLL_SECONDS, MODEL_WATCH_POLLS   how long to wait for one channel to move
#   AI_ENGINES_CONFIG, MODEL_ROLLOUT_POLICY, MODEL_GATES_NOW   overrides, for tests
#
# Exit 0, or 1 when any record could not be handled. A failed read is never a verdict.

# Brings the record, event, pause, pull-request and token-record functions.
# shellcheck source=scripts/model-promote.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/model-promote.sh"
# shellcheck source=scripts/lib/model-watch.sh
source "$ROOT/scripts/lib/model-watch.sh"

RESTORE_PREFIX="model-rollback/"
POLL_SECONDS="${MODEL_WATCH_POLL_SECONDS:-15}"
POLLS="${MODEL_WATCH_POLLS:-24}"

error() { printf '::error::model-watch: %s\n' "$*" >&2; }

# ── Evaluate ─────────────────────────────────────────────────────────────────

# record_watch <result json> — in the one comment of this watch: a new one after the merge
# and after a lifted pause, else the last one is edited.
record_watch() {
  local event end seen id
  event="$(jq -c --arg i "$INCUMBENT" --arg at "$NOW" '{incumbent: $i, step: "watch", verdict, reason, at: $at}' <<<"$1")" || return 1
  end="$(jq -r --argjson d "$(jq .post_promotion_watch.days_after_stable "$P")" \
    '[.[] | select(.step == "promoted") | .at] | last // "" | if . == "" then "" else (fromdateiso8601 + $d * 86400 | strftime("%Y-%m-%d")) end' "$D/events.json")" || return 1
  mw_watch_text "$MODEL" "$INCUMBENT" "$1" "$D/candidate.json" "$NOW" "$end" > "$D/text.md" || return 1
  seen="$(jq -r '([to_entries[] | select(.value.step == "promotion-merged" or .value.step == "pause") | .key] | last) as $from
    | [.[$from:][] | select(.step == "watch") | .at] | last // ""' "$D/events.json")" || return 1
  if [[ -z "$seen" ]]; then post_event "$event" "$D/text.md"; return; fi
  id="$(jq -r --arg mark "$MG_MARK" --arg author "$MG_AUTHOR" --arg at "$seen" '
    [.[] | select(.user.login == $author and ((.body // "") | startswith($mark)))
     | select(.body | split("\n")[0] | rtrimstr("\r") | ltrimstr($mark) | rtrimstr(" -->") | fromjson | .step == "watch" and .at == $at) | .id] | last // empty' "$D/comments.json")" || return 1
  { mg_event_marker "$event"; printf '\n'; cat "$D/text.md"; } > "$D/comment.md" || return 1
  [[ -n "$id" ]] && gh api "repos/$REPO/issues/comments/$id" -X PATCH -F body=@"$D/comment.md" >/dev/null \
    || { error "could not update the watch comment on #$ISSUE"; return 1; }
}

# evaluate <from> <since> <until|""> <accepted triggers json> <latest> — returns 0 done, 1 failed, 3 a regression that is now paused.
# The calls from <latest> on are judged first. After missed runs, <since> is before that: then
# the missed span on its own as well, and both together, so neither hides a regression of the
# other. A regression in any of them counts. Too few calls in all of them: every call from
# <from> on, or a task with little traffic would never be judged.
evaluate() {
  local streams inc cand result verdict window end="${3:-$NOW}"
  local windows=("$5 $end") last i=0
  [[ ! "$2" < "$5" ]] || windows+=("$2 $5" "$2 $end")
  # The final cumulative fallback is told apart by position, not by its bounds: a queued
  # window can have the same ones.
  windows+=("$1 $end"); last=$(( ${#windows[@]} - 1 ))
  # Only the tasks that still run it: another change can have moved some on.
  streams="$(mo_traffic "$P" "${WATCH_TASKS:-$(mw_tasks_running "$CONFIG" "$PROVIDER" "$TASKS" "$MODEL")}")" \
    || { error "the policy names no traffic for a target task of #$ISSUE"; return 1; }
  read_baseline && collect_rows "$1" || return 1
  inc="$(price_for "$INCUMBENT" "$TODAY")" && cand="$(price_for "$MODEL" "$TODAY")" || return 1
  for window in "${windows[@]}"; do
    # The last window is only for too few calls in the others.
    [[ "$i" -ne "$last" || "${verdict:-insufficient}" = insufficient ]] || break
    i=$((i + 1))
    mo_stats "$MODEL" "$streams" "${window% *}" "${window#* }" <"$D/rows.tsv" > "$D/candidate.json" \
      && result="$(mw_evaluate "$P" "$D/baseline.json" "$D/candidate.json" "$inc" "$cand" "$COMPLETE" "$streams" "$4")" \
      || { error "could not evaluate $MODEL (#$ISSUE)"; return 1; }
    verdict="$(jq -r .verdict <<<"$result")"
    [[ "$verdict" != regression ]] || break
  done
  say "- \`$MODEL\` (#$ISSUE): $verdict. $(jq -r .reason <<<"$result")"
  if [[ "$verdict" != regression ]]; then record_watch "$result"; return; fi
  start_rollback "$(jq -r .trigger <<<"$result")" "$(jq -r .reason <<<"$result")" || return 1
  return 3
}

# start_rollback <trigger> <reason> — returns 0 once the pause is on record. What fails after
# that is an error of the run (RC), and must not keep the previous model from coming back.
start_rollback() {
  promote_pause "$1" "$2" || RC=1
  jq -e --arg at "$NOW" 'last | .step == "pause" and .at == $at' "$D/events.json" >/dev/null || return 1
  reopen_paused
  mark_for_analysis
  pause_family "$1" || RC=1
}

# RECORD_PENDING: a step on the record itself failed. The pause is on record already, so the
# rollback goes on, but "rolled-back" is not recorded: the next run retries the step.

# reopen_paused — a paused record is open: a closed one is reopened.
reopen_paused() {
  [[ "$STATE" != open ]] || return 0
  gh issue reopen "$ISSUE" -R "$REPO" >/dev/null || { error "could not reopen #$ISSUE, which is paused"; RC=1; RECORD_PENDING=1; return 0; }
  STATE=open
}

# mark_for_analysis — a regression record is for a person to look at (#2129).
mark_for_analysis() {
  [[ "$MARKED" != true ]] || return 0
  gh label create for-human-analysis -R "$REPO" --color d93f0b \
    --description "A person has to look at this" >/dev/null 2>&1 || true
  gh issue edit "$ISSUE" -R "$REPO" --add-label for-human-analysis >/dev/null || { error "could not label #$ISSUE for-human-analysis"; RC=1; RECORD_PENDING=1; return 0; }
  MARKED=true
}

# pause_family <trigger> — the other started rollouts that share a task with this one.
pause_family() {
  local other n given rc=0
  while IFS= read -r other; do
    n="$(jq -r .number <<<"$other")"
    hold_prs "$n" || rc=1
    # A record labelled by an earlier run is held again, on every run, and is not touched further.
    [[ "$(jq -r .paused <<<"$other")" != true ]] || continue
    # The reason first, the label last: the check above skips what is labelled, so a label
    # without a reason would never be retried.
    # A run whose label failed has left the reason already.
    given="$(gh api --paginate --slurp "repos/$REPO/issues/$n/comments?per_page=100" | jq 'add // []' | mg_events \
      | jq --argjson by "$ISSUE" --arg t "$1" 'last | .step == "pause" and .by == $by and .trigger == $t')" \
      || { error "could not read the steps on #$n"; rc=1; continue; }
    if [[ "$given" != true ]]; then
      { mg_event_marker "$(jq -c --arg t "$1" --arg at "$NOW" --argjson by "$ISSUE" '{incumbent, step: "pause", trigger: $t, merged: false, by: $by, at: $at}' <<<"$other")"
        printf '\n'; mw_family_text "$ISSUE" "$MODEL" "$1"; } > "$D/family.md"
      gh issue comment "$n" -R "$REPO" --body-file "$D/family.md" >/dev/null || { error "could not comment the reason on #$n; it is retried on the next run"; rc=1; continue; }
    fi
    gh issue edit "$n" -R "$REPO" --add-label "$MPP_PAUSED_LABEL" >/dev/null || { error "could not label #$n as paused"; rc=1; continue; }
    PAUSED_RUN+="$n "
    say "- #$n: paused, it shares a task with #$ISSUE"
  done < <(jq -c --argjson t "$TASKS" --arg p "$PROVIDER" --argjson n "$ISSUE" \
    '.[] | select(.state == "open" and (.queued | not) and .provider == $p and .number != $n and any((.tasks // [])[]; IN($t[])))' "$WORK/all.json")
  # While a family pause is unfinished, rollback does not record "rolled-back": that record
  # ends the retries of this step.
  FAMILY_PENDING="$rc"
  return "$rc"
}

# ── Roll back ────────────────────────────────────────────────────────────────

# stop_rollback <reason> [text] — what a person has to do, said once.
stop_rollback() {
  say "- \`$MODEL\` (#$ISSUE): the rollback needs a person, $1"
  jq -e --arg r "$1" '[.[] | select(.step == "rollback-stopped" or .step == "pause")] | last | .step == "rollback-stopped" and .reason == $r' "$D/events.json" >/dev/null && return 0
  record_event "$(jq -nc --arg r "$1" '{step: "rollback-stopped", reason: $r}')" "**The rollback needs a person.** ${1^}.${2:+$'\n\n'$2}"
}

# config_at <ref> <file> [may-lack] — config/ai-engines.json as it is at that ref. With may-lack,
# returns 4 when that ref has no such file.
config_at() {
  if ! pat gh api -H "Accept: application/vnd.github.raw" "repos/$REPO/contents/$CONFIG_PATH?ref=$1" > "$2" 2> "$D/config.err"; then
    [[ "${3:-}" != may-lack ]] || ! grep -q 'HTTP 404' "$D/config.err" || return 4
    cat "$D/config.err" >&2
  elif jq -e .tasks "$2" >/dev/null; then
    return 0
  fi
  error "could not read $CONFIG_PATH at $1"; return 1
}

# closed_unmerged <pull request json>
closed_unmerged() { jq -e '.merged != true and .state != "open"' <<<"$1" >/dev/null; }

# restore_chains — the pull request with the previous pairs: open it, or follow it. Returns
# 0 done or waiting, 1 failed, 3 a person decided or has to decide, so nothing is moved.
# CLOSED_UNREAD: a failure came before it was known whether a person closed it. In the run that
# paused, nobody can have. RESTORE_PR is its number.
restore_chains() {
  local running merged parent restore chains stop n pr earlier branch base entry at
  CLOSED_UNREAD=false; RESTORE_PR=""
  running="$(mw_tasks_running "$CONFIG" "$PROVIDER" "$TASKS" "$MODEL")" || return 1
  n="$(jq -r '([to_entries[] | select(.value.step == "pause") | .key] | last) as $p | [.[$p:][] | select(.step == "rollback-pr") | .pr] | last // ""' "$D/events.json")" || return 1
  at="$(jq -r '[.[] | select(.step == "pause") | .at] | last // ""' "$D/events.json")" || return 1
  [[ "$at" = "$NOW" ]] || CLOSED_UNREAD=true
  # With nothing to restore, an earlier run can still have opened one that is on no record.
  [[ "$running" != "[]" || -n "$n" || "$CLOSED_UNREAD" = true ]] || return 0
  if [[ -z "$n" ]]; then
    # A model that was kept after a lifted pause can regress again: that is a new pull request.
    earlier="$(jq '([to_entries[] | select(.value.step == "pause") | .key] | last) as $p | [.[:$p][] | select(.step == "rollback-pr" or .was == "rollback-pr")] | length' "$D/events.json")" || return 1
    base="$RESTORE_PREFIX$ISSUE-$(tr -c 'A-Za-z0-9._\n-' '-' <<<"$MODEL")"
    # One from before this pause answered an earlier regression, also when its comment failed and
    # it is on no record: what a person decided about it does not count for this one.
    while :; do
      branch="$base"
      [[ "$earlier" -eq 0 ]] || branch="$base-$((earlier + 1))"
      find_config_pr "$branch" || return 1
      [[ -n "$PR" ]] && jq -e --arg at "$at" '(.createdAt // $at) < $at' <<<"$PR" >/dev/null || break
      earlier=$((earlier + 1))
    done
    if [[ -z "$PR" ]]; then
      CLOSED_UNREAD=false
      [[ "$running" != "[]" ]] || return 0
      merged="$(jq -c '[.[] | select(.step == "promotion-merged")] | last' "$D/events.json")"
      parent="$(pat gh api "repos/$REPO/commits/$(jq -r .sha <<<"$merged")" --jq '.parents[0].sha')" && [[ -n "$parent" ]] \
        || { error "could not read the commit that promoted $MODEL"; return 1; }
      config_at "$parent" "$D/before.json" || return 1
      restore="$(mw_restore "$CONFIG" "$D/before.json" "$PROVIDER" "$TASKS" "$MODEL" "$RETIREMENT" "$TODAY")" || return 1
      stop="$(jq -r '.stop // ""' <<<"$restore")"
      [[ -z "$stop" ]] || { mark_for_analysis; stop_rollback "$stop" "Nothing was changed. Choose other models for these tasks in \`$CONFIG_PATH\`." || RC=1; return 3; }
      chains="$(jq -c .chains <<<"$restore")"
      entry="$(jq -c --arg m "$MODEL" '.models[$m]' "$CONFIG")"
      mo_edit_config "$CONFIG" "$MODEL" "$PROVIDER" "$entry" "$chains" > "$D/config.json" || { error "the previous chains could not be written"; return 1; }
      mw_pr_body "$MODEL" "$ISSUE" "$(jq -r .pr <<<"$merged")" "$chains" \
        "$(jq -r '[.[] | select(.step == "pause") | .trigger] | last | gsub("_"; " ")' "$D/events.json"), with the numbers on #$ISSUE" > "$D/pr.md" || return 1
      create_config_pr "$branch" "fix(models): restore the chains from before $MODEL on $(jq -r 'keys | join(", ")' <<<"$chains") (#$ISSUE)" \
        "fix(models): restore the chains from before $MODEL" || return 1
    fi
    n="$(jq -r .number <<<"$PR")"
    record_event "$(jq -c '{step: "rollback-pr", pr: .number, url}' <<<"$PR")" \
      "**Rollback: the previous chains.** $(jq -r .url <<<"$PR") puts both models of every pair back. It merges through normal review once CI is green." || return 1
  fi
  RESTORE_PR="$n"
  pr="$(pat gh api "repos/$REPO/pulls/$n")" || { error "could not read the pull request #$n"; return 1; }
  CLOSED_UNREAD=false
  # Closed without a merge is a person's decision, also when $BRANCH has moved on since.
  if closed_unmerged "$pr"; then
    say "- \`$MODEL\` (#$ISSUE): #$n was closed without a merge, so nothing is rolled back; reopen it, or remove the label \`$MPP_PAUSED_LABEL\` to keep the model"
    return 3
  fi
  [[ "$running" != "[]" ]] || return 0
  if [[ "$(jq -r .merged <<<"$pr")" = true ]]; then
    say "- \`$MODEL\` (#$ISSUE): #$n is merged"
  else
    # A draft is a person's hold: nothing here makes one of it.
    [[ "$(jq -r .draft <<<"$pr")" = true ]] || arm_auto_merge "$n" "$pr"
    say "- \`$MODEL\` (#$ISSUE): #$n waits for its review and CI"
  fi
}

# prior_release <agent> <channel tag> <sha> — the newest release without that commit, from
# $D/refs.json. Empty when there is none.
prior_release() {
  local release status
  while IFS= read -r release; do
    status="$(pat gh api "repos/$REPO/compare/$3...$1/$release?per_page=1" --jq .status)" || { error "could not compare $1/$release with $3"; return 1; }
    case "$status" in
      behind|diverged) printf '%s\n' "$release"; return 0 ;;
      ahead|identical) ;;
      *) error "could not compare $1/$release with $3"; return 1 ;;
    esac
  done < <(mw_releases "$1" "$2" < "$D/refs.json")
}

# channels_to_move — writes $D/moves.json: [{agent, channel, tag, to, tasks}] for every channel whose
# config still runs the model on a target task. The last channel comes first: it has the most
# consumers. `to` is null when no usable release from before the change exists. `channel` names the
# major (`v1-stable`): the Release Manager reads a bare `stable` as the newest major's.
channels_to_move() {
  local agent channel tag tags to sha major gone serves rc moves='[]' mine
  local -A target=()
  sha="$(jq -r '[.[] | select(.step == "promotion-merged") | .sha] | last' "$D/events.json")"
  read_rings || return 1
  mo_rings "$WORK/rings.json" "$REPO" "$(mo_agents "$(mo_traffic "$P" "$TASKS")")" > "$D/rings.json" \
    || { error "the ring registry does not describe the agents of #$ISSUE"; return 1; }
  while IFS= read -r agent; do
    target=()
    # Only the promotion's tasks this agent serves: another agent's task says nothing here.
    mine="$(jq -c --argjson t "$TASKS" --arg a "$agent" '.rings.traffic_by_task as $by | [$t[] | select(any($by[.][]?; startswith($a + "/")))]' "$P")" || return 1
    pat gh api --paginate --slurp "repos/$REPO/git/matching-refs/tags/$agent/v?per_page=100" | jq 'add // []' > "$D/refs.json" \
      || { error "could not read the tags of $agent"; return 1; }
    while IFS= read -r channel; do
      tags="$(mo_channel_tags "$agent" "$channel" < "$D/refs.json")" || return 1
      [[ -n "$tags" ]] || { error "$agent has no $channel channel tag"; return 1; }
      # Every major has its own tag of the channel, and callers pinned to any of them are served.
      while IFS= read -r tag; do
        rc=0; config_at "$tag" "$D/channel.json" may-lack || rc=$?
        # A release from before the config file cannot run the model from it.
        [[ "$rc" -ne 4 ]] || continue
        [[ "$rc" -eq 0 ]] || return 1
        serves="$(mw_tasks_running "$D/channel.json" "$PROVIDER" "$mine" "$MODEL")" || return 1
        [[ "$serves" != "[]" ]] || continue
        # The target is a release of the channel's own major: one per major, not one per agent.
        major="$(sed -E "s|^$agent/v([0-9]+)-.*|\\1|" <<<"$tag")"
        if [[ -z "${target[$major]+set}" ]]; then
          target[$major]="$(prior_release "$agent" "$tag" "$sha")" || return 1
        fi
        to="${target[$major]}"
        # The destination's own models must still be on offer, whether or not main needs a restore.
        gone="[]"
        if [[ -n "$to" ]]; then
          rc=0; config_at "$agent/$to" "$D/dest.json" may-lack || rc=$?
          case "$rc" in
            # Moving a channel restores the whole release: check every task and provider of it. A
            # chain the channel runs already is not changed by the move, so it is no reason to stop.
            0) jq --slurpfile on "$D/channel.json" '.tasks |= with_entries(.key as $t | .value |= with_entries(select(.value != $on[0].tasks[$t][.key])))' \
                 "$D/dest.json" > "$D/changed.json" || return 1
               gone="$(mw_unavailable "$CONFIG" "$D/changed.json" "" "$(jq -c '.tasks | keys' "$D/changed.json")" "$RETIREMENT" "$TODAY")" || return 1
               [[ "$gone" = "[]" ]] || to="" ;;
            # Its models cannot be checked: a person picks the release. The watch goes on.
            4) to="" ;;
            *) return 1 ;;
          esac
        fi
        moves="$(jq -c --arg a "$agent" --arg c "${tag#"$agent"/}" --arg tag "$tag" --arg to "$to" --argjson gone "$gone" --argjson tasks "$serves" \
          '. + [{agent: $a, channel: $c, tag: $tag, to: (if $to == "" then null else $to end), tasks: $tasks, gone: ($gone | map("`\(.)`") | join(", "))}]' <<<"$moves")" || return 1
      done <<<"$tags"
    done < <(jq -r --arg a "$agent" '.[] | select(.agent == $a) | .channels | reverse[]' "$D/rings.json")
  done < <(jq -r '.[].agent' "$D/rings.json")
  printf '%s\n' "$moves" > "$D/moves.json"
}

# move_channel <move json> — returns 0 moved, 1 not in time, 2 the dispatch was refused. One
# at a time: the runs of one agent share a concurrency group there, and a second waiting run
# replaces the first.
move_channel() {
  local agent channel tag to status i
  agent="$(jq -r .agent <<<"$1")"; channel="$(jq -r .channel <<<"$1")"; tag="$(jq -r .tag <<<"$1")"; to="$(jq -r .to <<<"$1")"
  pat gh workflow run "$SWEEP_WORKFLOW" -R "$RINGS_REPO" -f command=rollback -f agent="$agent" -f ring="$channel" -f to="$to" -f dry_run=false >/dev/null \
    || { error "could not dispatch the rollback of $tag in $RINGS_REPO"; return 2; }
  for ((i = 0; i < POLLS; i++)); do
    sleep "$POLL_SECONDS"
    # a read that fails is only another round
    status="$(pat gh api "repos/$REPO/compare/$agent/$to...$tag?per_page=1" --jq .status)" || continue
    [[ "$status" != identical ]] || return 0
  done
  error "$tag is not on $to yet, so the rest of $agent waits for the next run; see the rollback run in $RINGS_REPO"
  return 1
}

# rollback_channels — returns 0 when no channel runs the model any more, 3 when a person closed the
# restore pull request while the channels were moved.
rollback_channels() {
  local move agent rc=0 moved='[]' refused=false skip="" one started=false closed=false pr
  channels_to_move || return 1
  if jq -e 'any(.[]; .to == null and .gone == "")' "$D/moves.json" >/dev/null; then
    rc=1
    stop_rollback "no release from before the change with a model config was found for $(jq -r '[.[] | select(.to == null and .gone == "") | .agent] | unique | join(", ")' "$D/moves.json")" || true
  fi
  if jq -e 'any(.[]; .gone != "")' "$D/moves.json" >/dev/null; then
    rc=1
    stop_rollback "the release before the change runs a model that is no longer available: $(jq -r '[.[] | select(.gone != "") | "\(.agent)/\(.channel) (\(.gone))"] | join(", ")' "$D/moves.json")" || true
  fi
  while IFS= read -r move; do
    agent="$(jq -r .agent <<<"$move")"
    [[ "$agent" != "$skip" ]] || continue
    # A move takes minutes, so closing the pull request has to stop the ones that are left.
    if [[ "$started" = true && -n "$RESTORE_PR" ]]; then
      pr="$(pat gh api "repos/$REPO/pulls/$RESTORE_PR")" || { error "could not read the pull request #$RESTORE_PR, so the other channels wait for the next run"; rc=1; break; }
      if closed_unmerged "$pr"; then closed=true; break; fi
    fi
    started=true
    one=0; move_channel "$move" || one=$?
    case "$one" in
      0) moved="$(jq -c --argjson m "$move" '. + [$m | {agent, channel, to}]' <<<"$moved")" ;;
      2) refused=true; rc=1; break ;;
      *) rc=1; skip="$agent" ;;
    esac
  done < <(jq -c '.[] | select(.to != null)' "$D/moves.json")
  if [[ "$moved" != "[]" ]]; then
    say "- \`$MODEL\` (#$ISSUE): $(jq length <<<"$moved") channel(s) rolled back"
    record_event "$(jq -nc --argjson m "$moved" '{step: "channel-rollback", moves: $m}')" \
      "**Rollback: the channels.** The Release Manager moved these back to the last release before the change:"$'\n\n'"$(mw_moves_table "$moved")" || rc=1
  fi
  if [[ "$closed" = true ]]; then
    say "- \`$MODEL\` (#$ISSUE): #$RESTORE_PR was closed without a merge, so no other channel is moved"
    return 3
  fi
  if [[ "$refused" = true ]]; then
    stop_rollback "the Release Manager could not be asked to roll the channels back: no token here may start \`$SWEEP_WORKFLOW\` in $RINGS_REPO, or it refused" \
      "A maintainer runs **Canary Rollout** there, once per line and one after the other, with \`command\` rollback and \`dry_run\` off:"$'\n\n'"$(mw_moves_table "$(jq -c --argjson m "$moved" 'map(select(.to != null) | {agent, channel, to}) - $m' "$D/moves.json")")" || true
  fi
  return "$rc"
}

# rollback — take it as far as it can go now.
rollback() {
  local rc=0
  restore_chains || rc=$?
  [[ "$rc" -ne 3 ]] || return 0
  # Closing that pull request keeps the model, so a failed read must not move the channels.
  [[ "$rc" -eq 0 || "$CLOSED_UNREAD" = false ]] || { error "no channel is moved for #$ISSUE: a person can have closed its restore pull request; the next run retries"; return 1; }
  mark_for_analysis
  # Also when the pull request failed: the consumers need the previous model now.
  rollback_channels || { [[ $? -ne 3 ]] || return 0; rc=1; }
  [[ "$rc" -eq 0 ]] || return 1
  [[ "$(mw_tasks_running "$CONFIG" "$PROVIDER" "$TASKS" "$MODEL")" = "[]" ]] || return 0
  # This record ends the retries. A channel can have been moved forward again while the others
  # were moved, so look at all of them once more. The next run goes on with what is left.
  channels_to_move || return 1
  [[ "$(jq length "$D/moves.json")" -eq 0 ]] || { say "- \`$MODEL\` (#$ISSUE): a channel runs it again, so the next run goes on"; return 0; }
  [[ "${FAMILY_PENDING:-0}" -eq 0 ]] || { error "#$ISSUE is not recorded as rolled back: a family pause is unfinished, so the next run retries it"; return 1; }
  [[ "${RECORD_PENDING:-0}" -eq 0 ]] || { error "#$ISSUE is not recorded as rolled back: it could not be reopened or labelled, so the next run retries it"; return 1; }
  record_event '{"step":"rolled-back"}' "**Rolled back.** Neither \`$BRANCH\` nor a channel has \`$MODEL\` as the current model of $(jq -r 'map("`\(.)`") | join(", ")' <<<"$TASKS") any more."$'\n\n'"This issue stays open and labelled, so no other rollout starts on these tasks. Look at the numbers above. When newer models may go on, remove the label \`$MPP_PAUSED_LABEL\` and close this issue." || return 1
  say "- \`$MODEL\` (#$ISSUE): rolled back"
}

# ── Every record ─────────────────────────────────────────────────────────────

# watch_record <record json>
watch_record() {
  local next rc=0 running trigger paused
  load_record "$1" || return 1
  # The snapshot of the run start is stale for a record an earlier one has paused since.
  paused="$(jq -c .paused <<<"$1")"
  [[ "${PAUSED_RUN:-}" != *" $ISSUE "* ]] || paused=true
  STATE="$(jq -r .state <<<"$1")"
  MARKED="$(jq --argjson n "$ISSUE" 'any(.[] | select(.number == $n) | .labels[]; .name == "for-human-analysis")' "$WORK/issues.json")" || return 1
  running="$(mw_tasks_running "$CONFIG" "$PROVIDER" "$TASKS" "$MODEL")"; WATCH_TASKS=""; FAMILY_PENDING=0; RECORD_PENDING=0
  # Another promotion on main does not end the watch of a task while a channel still serves
  # the model on it.
  # Only after the merge: before it there is nothing to watch and no channel has to be read.
  if [[ "$running" != "$TASKS" && "$paused" != true ]] \
    && jq -e 'any(.[]; .step == "promotion-merged")' "$D/events.json" >/dev/null; then
    channels_to_move || return 1
    running="$(jq -c --argjson t "$TASKS" --argjson on "$running" '[$on[], .[].tasks[]] as $served | $t | map(select(IN($served[])))' "$D/moves.json")" || return 1
    WATCH_TASKS="$running"
  fi
  next="$(jq -nc --slurpfile e "$D/events.json" --slurpfile p "$P" --arg now "$NOW" --argjson paused "$paused" \
    --argjson running "$running" \
    '{events: $e[0], paused: $paused, runs: ($running != []), now: $now} + $p[0].post_promotion_watch' | mw_next)" \
    || { error "could not decide the next step of $MODEL (#$ISSUE)"; return 1; }
  case "$(jq -r .action <<<"$next")" in
    none) return 0 ;;
    wait) say "- \`$MODEL\` (#$ISSUE): not due, $(jq -r .reason <<<"$next")" ;;
    rollback)
      # What failed earlier is retried here.
      trigger="$(jq -r '[.[] | select(.step == "pause")] | last | .trigger' "$D/events.json")"
      pause_family "$trigger" || RC=1
      reopen_paused
      rollback ;;
    evaluate)
      evaluate "$(jq -r .from <<<"$next")" "$(jq -r .since <<<"$next")" "$(jq -r '.until // empty' <<<"$next")" "$(jq -c .accepted <<<"$next")" "$(jq -r .latest <<<"$next")" || rc=$?
      [[ "$rc" -ne 3 ]] || { rc=0; rollback || rc=1; }
      return "$rc" ;;
    *) return 1 ;;
  esac
}

run_watch() {
  local record oldest
  say "## Watch after promotion"
  if [[ "${WATCH_SWITCH_VALUE:-}" != true ]]; then
    say "Off: the repository variable \`MODEL_ONBOARDING_WATCH\` is not \`true\`. Nothing is evaluated or rolled back."
    return 0
  elif md_switch_on "${KILL_SWITCH_VALUE:-}"; then
    say "Stopped: the rollout kill switch is set. Nothing is evaluated or rolled back."
    return 0
  fi
  REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
  : "${GH_TOKEN:?GH_TOKEN is not set}" "${MODEL_PROMOTE_PAT:?MODEL_PROMOTE_PAT is not set}"
  BRANCH="${DEFAULT_BRANCH:-main}"; RC=0; PAUSED_RUN=" "
  WORK="$(mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT
  D="$WORK/record"; P="$WORK/policy.json"
  yq -o=json . "$POLICY" > "$P" || die "could not read $POLICY"
  read_issues && mqu_records < "$WORK/issues.json" > "$WORK/all.json" || die "could not read the onboarding issues"
  # A record is closed when it reaches `stable`, which is also when its last days of watching
  # begin. The extra week is for a close that came late and for runs that were missed at the
  # end: the final evaluation is still made then. After it, `mw_next` finds nothing to do.
  oldest="$(date -u -d "$NOW - $(( $(jq .post_promotion_watch.days_after_stable "$P") + 7 )) days" +%Y-%m-%dT%H:%M:%SZ)" || return 1
  jq -c --arg o "$oldest" --slurpfile i "$WORK/issues.json" '
    ([$i[0][] | select(.state == "open" or (.closed_at // "") >= $o) | .number]) as $recent
    | [.[] | select((.number | IN($recent[])) and (.queued | not) and (.provider | IN("claude", "gemini")) and .incumbent != null and (.tasks // []) != [])] | sort_by(.number)[]' \
    "$WORK/all.json" > "$WORK/watched.json" || return 1
  while IFS= read -r record; do
    watch_record "$record" || RC=1
  done < "$WORK/watched.json"
  return "$RC"
}

# Only run when executed directly (not when sourced by tests).
[[ "${BASH_SOURCE[0]}" = "$0" ]] || return 0
case "${1:-}" in
  policy)
    switch="$(yq -r .kill_switch.repository_variable "$POLICY")" || die "could not read $POLICY"
    [[ "$switch" =~ ^[A-Z][A-Z0-9_]*$ ]] || die "$POLICY has no usable kill switch"
    printf 'kill_switch=%s\n' "$switch" ;;
  "") run_watch ;;
  *)  die "unknown argument: $1" ;;
esac
