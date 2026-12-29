#!/usr/bin/env bash
set -euo pipefail
# scripts/model-fallback-pr.sh — replace a fallback model the provider is retiring
# (#2130, epic #2113; rules in ADR-0023 and config/model-rollout-policy.yml).
#
#   model-fallback-pr.sh policy   print `kill_switch=<repository variable>` from the
#                                 policy file, for the workflow to look the value up
#   model-fallback-pr.sh open     open the pull requests
#
# With two models per chain, a retiring fallback leaves no spare. For each one, this opens
# one pull request that puts another fallback in every chain that has it, and writes its
# retirement date into the catalog of config/ai-engines.json. The new fallback is a model
# that already runs here, so nothing is onboarded.
#
# This file does the I/O; the decisions are in scripts/lib/model-retirement.sh, and
# mc_select_chains (#2948) chooses the model. No model call. It does not merge the pull
# request or turn on auto-merge. A pull request that was closed is not opened again;
# the run warns about it each day until the model has left the chains.
#
# Environment:
#   RETIRING            JSON [{model, deadline}]: the `retiring` output of
#                       scripts/model-detection.sh. Empty: it made no list
#   RETIRING_GEMINI     the same for the Gemini chains (`retiring_gemini`, #2131). Unset:
#                       they are not looked at
#   GH_TOKEN            contents and pull requests: write. A PAT: checks do not run on a
#                       pull request opened with the Actions token
#   GITHUB_REPOSITORY   owner/repo
#   KILL_SWITCH_VALUE   value of the kill-switch variable; `true` stops this
#   AI_ENGINES_CONFIG, MODEL_ROLLOUT_POLICY   overrides, for tests
#
# Exit 0, or 1 when any retiring fallback could not be handled, also when no other model
# qualifies: a person then has to choose, and the run stays red until one has.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/model-retirement.sh
source "$ROOT/scripts/lib/model-retirement.sh"
# shellcheck source=scripts/lib/model-provider.sh
source "$ROOT/scripts/lib/model-provider.sh"

CONFIG="${AI_ENGINES_CONFIG:-$ROOT/config/ai-engines.json}"
POLICY="${MODEL_ROLLOUT_POLICY:-$ROOT/config/model-rollout-policy.yml}"
CONFIG_PATH="config/ai-engines.json"

error() { printf '::error::model-fallback-pr: %s\n' "$*" >&2; }
die() { error "$*"; exit 1; }

# say <text> — to the log and the step summary.
say() {
  printf '%s\n' "$*"
  [[ -z "${GITHUB_STEP_SUMMARY:-}" ]] || printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"
}

# open_pr <entry of mr_fallbacks, json> — one commit on a new branch, through the API.
open_pr() {
  local e="$1" model branch prs pr title tree commit url stale head
  model="$(jq -r .model <<<"$e")"
  branch="model-fallback/$(printf '%s' "$model" | tr -c 'A-Za-z0-9._-' '-')"
  prs="$(gh pr list -R "$REPO" --head "$branch" --state all --json number,state,isCrossRepository)" \
    || { error "could not look for an existing pull request that replaces $model"; return 1; }
  pr="$(jq -r '[.[] | select(.isCrossRepository | not)] | sort_by(.state != "OPEN", -.number) | first // empty
    | "#\(.number) (\(.state | ascii_downcase))"' <<<"$prs")" || return 1
  if [[ -n "$pr" ]]; then
    say "- \`$model\`: its replacement is pull request $pr, and no second one is opened"
    if [[ "$pr" != *"(open)" ]]; then
      printf '::warning::model-fallback-pr: %s is retiring and is still a fallback, but pull request %s is no longer open. Replace it by hand, or reopen the pull request.\n' "$model" "$pr" >&2
      return 0
    fi
    # A person may have changed it, so it is never rewritten. But what it chose, or a chain
    # it left alone, can be retiring by now.
    gh api "repos/$REPO/contents/$CONFIG_PATH?ref=$branch" -H "Accept: application/vnd.github.raw+json" > "$DIR/pr-config.json" \
      && stale="$(jq -r --arg p "$PROVIDER" --argjson e "$e" --slurpfile r "$DIR/retiring.json" '
        [($e.chains | keys[]) as $t | .tasks[$t][$p][1]? as $m | select(any($r[0][]; .model == $m)) | "\($t) (\($m))"] | join(", ")' "$DIR/pr-config.json")" \
      || { error "could not read the chains of pull request $pr"; return 1; }
    [[ -z "$stale" ]] \
      || printf '::warning::model-fallback-pr: pull request %s still has a fallback that is retiring or not listed: %s. Correct it by hand.\n' "$pr" "$stale" >&2
    return 0
  fi

  mr_edit_config "$PROVIDER" "$CONFIG" "$e" > "$DIR/config.json" \
    || { error "could not write the chains that replace $model"; return 1; }
  title="fix(engine): replace the retiring fallback $model"
  tree="$(jq -n --arg base "$(git -C "$ROOT" rev-parse 'HEAD^{tree}')" --rawfile c "$DIR/config.json" --arg p "$CONFIG_PATH" \
      '{base_tree: $base, tree: [{path: $p, content: $c, mode: "100644", type: "blob"}]}' \
    | gh api "repos/$REPO/git/trees" -X POST --input - --jq .sha)" \
    && commit="$(jq -n --arg m "$title (#2130)" --arg t "$tree" --arg p "$(git -C "$ROOT" rev-parse HEAD)" \
      '{message: $m, tree: $t, parents: [$p]}' \
    | gh api "repos/$REPO/git/commits" -X POST --input - --jq .sha)" \
    || { error "could not write the commit that replaces $model"; return 1; }
  # No pull request, but the branch can be there: a run that could neither open the pull
  # request nor delete its branch leaves it. Only a commit of this script is replaced.
  head="$(gh api "repos/$REPO/commits/$branch" --jq .commit.message 2>/dev/null)" || head=""
  if [[ "$head" = "$title (#2130)" ]]; then
    gh api "repos/$REPO/git/refs/heads/$branch" -X PATCH -f sha="$commit" -F force=true >/dev/null
  else
    gh api "repos/$REPO/git/refs" -X POST -f ref="refs/heads/$branch" -f sha="$commit" >/dev/null
  fi || { error "could not create the branch $branch. If it exists without a pull request, delete it"; return 1; }

  # The sections are the ones PR triage requires: without them it escalates to a human.
  jq -r --arg path "$CONFIG_PATH" '
    def code: "`\(.)`";
    "## Summary\n",
    "Replaces the fallback \(.model | code) in \($path | code). The provider is retiring it "
      + (if .deadline then "on **\(.deadline)**." else "and has given no date yet." end) + " Refs #2130.\n",
    "| Task | Current (unchanged) | New fallback |", "|---|---|---|",
    (.chains | to_entries[] | "| \(.key | code) | \(.value[0] | code) | \(.value[1] | code) |"),
    (if .stops != [] then "\nNot changed, because no other model qualifies: \(.stops | map(.task | code) | join(", ")). A person has to choose there." else empty end),
    "\n## Problem\n",
    "A chain is a current and a fallback model. Once the fallback is retired, a rate-limited current model has no spare from this provider.\n",
    "## Risk\n",
    "Low: the current models do not change. `mc_select_chains` (#2948) chose the fallback. It is active, in another rate-limit group, and already in the catalog.\n",
    "## Test plan\n",
    "CI runs `scripts/validate-ai-engines.py` and the engine suites. Tests, `docs/engine-configuration.md` and the `notes` in the catalog that name the old fallback are not updated here; where CI fails on one, update it in this pull request.\n",
    "## Rollback\n", "Revert this pull request. That only helps until the model is retired.\n",
    "## Monitoring\n", "The daily model detection run checks the new fallback for a retirement date too."' <<<"$e" > "$DIR/pr.md"
  if ! url="$(gh pr create -R "$REPO" --head "$branch" --title "$title" --body-file "$DIR/pr.md")"; then
    error "could not open the pull request that replaces $model"
    # Left behind, the branch would block the next run.
    gh api "repos/$REPO/git/refs/heads/$branch" -X DELETE >/dev/null || error "could not delete the branch $branch"
    return 1
  fi
  say "- \`$model\`: opened $url"
}

case "${1:-}" in
  policy)
    switch="$(yq -r .kill_switch.repository_variable "$POLICY")" || die "could not read $POLICY"
    [[ "$switch" =~ ^[A-Z][A-Z0-9_]*$ ]] || die "$POLICY has no usable kill switch"
    printf 'kill_switch=%s\n' "$switch"
    exit 0 ;;
  open) ;;
  *) die "usage: model-fallback-pr.sh policy | open" ;;
esac

say "## Retiring fallbacks"
if md_switch_on "${KILL_SWITCH_VALUE:-}"; then
  say "Stopped: the rollout kill switch is set. Nothing was checked."
  exit 0
fi
if [[ -z "${RETIRING:-}${RETIRING_GEMINI:-}" ]]; then
  say "The detection run made no list of retiring models, so nothing was checked."
  exit 0
fi
REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
: "${GH_TOKEN:?GH_TOKEN is not set}"
DIR="$(mktemp -d)"
trap 'rm -rf "$DIR"' EXIT

# replace_fallbacks <retiring json> — every retiring fallback of $PROVIDER.
replace_fallbacks() {
  local entry line rc=0
  printf '%s' "$1" > "$DIR/retiring.json"
  mr_fallbacks "$PROVIDER" "$CONFIG" "$DIR/retiring.json" > "$DIR/plan.json" \
    || { error "could not choose replacements for the retiring fallbacks"; return 1; }
  while IFS= read -r entry; do
    if [[ "$(jq '.chains | length' <<<"$entry")" -gt 0 ]]; then
      open_pr "$entry" || rc=1
    fi
    while IFS= read -r line; do
      error "$line"
      say "- **Error:** $line"
      rc=1
    done < <(jq -r '.model as $m | .stops[] | "no model can replace \($m) as the fallback of \(.task) (\(.stop)); a person has to choose"' <<<"$entry")
  done < <(jq -c '.[]' "$DIR/plan.json")
  [[ "$(jq length "$DIR/plan.json")" -gt 0 ]] || say "No fallback is retiring."
  return "$rc"
}

rc=0
for PROVIDER in claude gemini; do
  if [[ "$PROVIDER" = claude ]]; then list="${RETIRING:-}"; else list="${RETIRING_GEMINI-unset}"; fi
  [[ "$list" != unset ]] || continue
  [[ -z "${RETIRING_GEMINI+set}" ]] || say "### $(mv_name "$PROVIDER")"
  if [[ -z "$list" ]]; then
    say "The detection run made no list of retiring $(mv_name "$PROVIDER") models, so none was checked."
    continue
  fi
  replace_fallbacks "$list" || rc=1
done
exit "$rc"
