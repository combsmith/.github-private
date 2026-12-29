#!/usr/bin/env bash
set -euo pipefail
# scripts/model-price-pr.sh — price a model before its rollout, and check that price
# again before its promotion (#2126, epic #2113, stage "Price").
#
#   model-price-pr.sh open            for every started onboarding record whose model
#                                     has no price row of its own, open a pull request
#                                     that appends the rows and their test
#   model-price-pr.sh policy          print `kill_switch=<repository variable>` from the
#                                     policy file, for the workflow to look the value up
#   model-price-pr.sh verify <issue>  re-read the price source for one record and
#                                     compare it with the merged rows
#
# Rates come from cost.price_source in config/model-rollout-policy.yml. This file does
# the I/O; every decision is in scripts/lib/model-price-pr.sh. No model call. It does not
# merge the pull request or turn on auto-merge: the promotion stage owns merging.
#
# When the source gives no price, or a price that differs from the merged rows, the
# rollout pauses: a comment with the reason and the label model-onboarding:paused.
# `open` skips a paused record until someone removes the label.
#
# Environment:
#   GH_TOKEN            contents, pull requests and issues: write. A PAT: checks do not
#                       run on a pull request opened with the Actions token
#   GITHUB_REPOSITORY   owner/repo
#   KILL_SWITCH_VALUE   value of the kill-switch variable; `true` stops `open`
#   MODEL_ROLLOUT_POLICY, PRICING_TABLE, MODEL_PRICE_TODAY   overrides, for tests
#
# Exit: `open` 0, or 1 when any record could not be handled. `verify` 0 the price is
# unchanged, 3 the rollout was paused, anything else the price was NOT checked. Only 0
# may promote.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/model-price-pr.sh
source "$ROOT/scripts/lib/model-price-pr.sh"

POLICY="${MODEL_ROLLOUT_POLICY:-$ROOT/config/model-rollout-policy.yml}"
TODAY="${MODEL_PRICE_TODAY:-$(date -u +%Y-%m-%d)}"
TABLE_PATH="scripts/lib/model-pricing.tsv"
TEST_PATH="tests/model_pricing.bats"

error() { printf '::error::model-price-pr: %s\n' "$*" >&2; }
die() { error "$*"; exit 1; }

# say <text> — to the log and the step summary.
say() {
  printf '%s\n' "$*"
  [[ -z "${GITHUB_STEP_SUMMARY:-}" ]] || printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"
}

# source_url <provider> — the provider's price source in the policy file.
source_url() {
  local url
  url="$(yq -r ".cost.price_source.\"$1\"" "$POLICY")" || return 1
  [[ "$url" =~ ^https://[^[:space:]]+$ ]] || return 1
  printf '%s' "$url"
}

# read_tiers <provider> <model> — writes the model's tiers to $DIR/tiers.json and sets
# URL. The page is fetched once per provider.
read_tiers() {
  local code rates="$DIR/rates-$1.json"
  mv_in_pipeline "$1" || { error "there is no price source for the provider of $2"; return 1; }
  URL="$(source_url "$1")" || { error "$POLICY names no usable price source for $1"; return 1; }
  if [[ ! -e "$rates" ]]; then
    code="$(curl -sSL --proto '=https' --max-time 60 --retry 3 -o "$DIR/page" -w '%{http_code}' "$URL")" \
      || { error "the price source $URL could not be read"; return 1; }
    [[ "$code" = 200 ]] || { error "the price source $URL answered HTTP $code"; return 1; }
    case "$1" in
      gemini) mpp_rates_gemini "$TODAY" < "$DIR/page" > "$DIR/rates.new" ;;
      *)      mpp_rates_anthropic < "$DIR/page" > "$DIR/rates.new" ;;
    esac \
      || { error "the price source $URL could not be understood"; return 1; }
    mv "$DIR/rates.new" "$rates"
  fi
  mpp_tiers "$2" "$rates" > "$DIR/tiers.json" || { error "the price of $2 at $URL could not be understood"; return 1; }
}

# pause <issue> <trigger> <model> [detail] — the comment first: a label without a reason
# would hide the record from the next run.
pause() {
  mpp_pause_comment "$2" "$3" "$URL" "${4:-}" > "$DIR/comment.md" || return 1
  gh label create "$MPP_PAUSED_LABEL" -R "$REPO" --color b60205 \
    --description "The rollout waits for a human; the reason is in a comment" >/dev/null 2>&1 || true
  if ! gh issue comment "$1" -R "$REPO" --body-file "$DIR/comment.md" >/dev/null \
     || ! gh issue edit "$1" -R "$REPO" --add-label "$MPP_PAUSED_LABEL" >/dev/null; then
    error "could not record the pause of $3 on #$1"
    return 1
  fi
  say "- \`$3\` (#$1): paused, $2"
}

# open_pr <issue> <model> <provider> — one commit on a new branch, through the API.
open_pr() {
  local issue="$1" model="$2" provider="$3" branch prs pr tree commit url
  branch="model-pricing/$(mpp_stem "$model" | tr -c 'A-Za-z0-9._\n-' '-')"
  prs="$(gh pr list -R "$REPO" --head "$branch" --state all --json number,state,isCrossRepository)" \
    || { error "could not look for an existing pricing pull request for $model"; return 1; }
  pr="$(jq -r '[.[] | select(.isCrossRepository | not)] | sort_by(.state != "OPEN", -.number) | first // empty
    | "#\(.number) (\(.state | ascii_downcase))"' <<<"$prs")" || return 1
  if [[ -n "$pr" ]]; then
    say "- \`$model\` (#$issue): not priced yet; its pricing pull request is $pr, and no second one is opened"
    return 0
  fi

  { cat "$PRICING_TABLE" && mpp_table_block "$model" "$TODAY" "$DIR/tiers.json" "$issue" "$URL" "$provider"; } > "$DIR/table" \
    && { cat "$ROOT/$TEST_PATH" && mpp_test_block "$model" "$TODAY" "$DIR/tiers.json" "$issue"; } > "$DIR/tests" \
    || { error "could not write the price rows of $model"; return 1; }
  mpp_append_only "$PRICING_TABLE" "$DIR/table" \
    && [[ "$(mpp_compare "$DIR/table" "$model" "$TODAY" "$DIR/tiers.json")" = same ]] \
    || { error "the generated price rows of $model are not a clean append; nothing was opened"; return 1; }

  tree="$(jq -n --arg base "$(git -C "$ROOT" rev-parse 'HEAD^{tree}')" --rawfile table "$DIR/table" --rawfile tests "$DIR/tests" \
      --arg tp "$TABLE_PATH" --arg bp "$TEST_PATH" \
      '{base_tree: $base, tree: [{path: $tp, content: $table}, {path: $bp, content: $tests} | . + {mode: "100644", type: "blob"}]}' \
    | gh api "repos/$REPO/git/trees" -X POST --input - --jq .sha)" \
    && commit="$(jq -n --arg m "feat(pricing): add the prices of $model (#$issue)" --arg t "$tree" \
      --arg p "$(git -C "$ROOT" rev-parse HEAD)" '{message: $m, tree: $t, parents: [$p]}' \
    | gh api "repos/$REPO/git/commits" -X POST --input - --jq .sha)" \
    || { error "could not write the pricing commit for $model"; return 1; }
  gh api "repos/$REPO/git/refs" -X POST -f ref="refs/heads/$branch" -f sha="$commit" >/dev/null \
    || { error "could not create the branch $branch. If it exists without a pull request, delete it"; return 1; }

  # The sections are the ones PR triage requires: without them it escalates to a human.
  {
    printf '## Summary\n\nAdds the prices of `%s` to `%s`, with a test that locks them. Refs #%s.\n\n' "$model" "$TABLE_PATH" "$issue"
    printf 'Rates read on %s from %s:\n\n```text\n' "$TODAY" "$URL"
    mpp_rows "$model" "$TODAY" "$DIR/tiers.json" "$provider"
    printf '```\n\n## Problem\n\nThe model has no price row of its own, so its evaluation and shadow runs would have no correct cost. Merge this before any run of the model.\n\n'
    printf '## Risk\n\nLow: it only appends rows and their test. No existing row changes, and no agent uses the model yet.\n\n'
    printf '## Test plan\n\nThe pipeline checked that the table is a clean append and matches the source. `%s` runs in CI.\n\n' "$TEST_PATH"
    printf '## Rollback\n\nRevert this pull request.\n\n'
    printf '## Monitoring\n\nThe price is read again before promotion, and a difference pauses the rollout. The weekly token report shows the cost.\n'
  } > "$DIR/pr.md"
  if ! url="$(gh pr create -R "$REPO" --head "$branch" --title "feat(pricing): add the prices of $model" --body-file "$DIR/pr.md")"; then
    error "could not open the pricing pull request for $model"
    # Left behind, the branch would block the next run.
    gh api "repos/$REPO/git/refs/heads/$branch" -X DELETE >/dev/null || error "could not delete the branch $branch"
    return 1
  fi
  say "- \`$model\` (#$issue): opened $url"
  printf 'Pricing pull request: %s\n' "$url" > "$DIR/comment.md"
  gh issue comment "$issue" -R "$REPO" --body-file "$DIR/comment.md" >/dev/null \
    || { error "opened $url but could not link it from #$issue"; return 1; }
}

# check_record <record json> <open|verify> — returns 0 done, 1 failed, 3 paused.
check_record() {
  local issue model provider result
  issue="$(jq -r .number <<<"$1")"; model="$(jq -r .model <<<"$1")"; provider="$(jq -r .provider <<<"$1")"
  md_is_model_id "$model" || { error "the record in #$issue does not name a usable model"; return 1; }
  read_tiers "$provider" "$model" || return 1
  result="$(mpp_compare "$PRICING_TABLE" "$model" "$TODAY" "$DIR/tiers.json")" \
    || { error "could not compare the price of $model"; return 1; }
  if [[ "$(cat "$DIR/tiers.json")" = "[]" ]]; then
    pause "$issue" price_missing_from_source "$model" || return 1
    return 3
  fi
  case "${result%%$'\n'*}" in
    same) say "- \`$model\` (#$issue): priced, and the source agrees" ;;
    missing)
      [[ "$2" = open ]] || { error "$model has no merged price row, so there is nothing to verify"; return 1; }
      open_pr "$issue" "$model" "$provider" ;;
    changed)
      pause "$issue" price_change_invalidates_cost_evidence "$model" "${result#*$'\n'}" || return 1
      return 3 ;;
    *) error "could not compare the price of $model"; return 1 ;;
  esac
}

cmd_open() {
  local record status rc=0 n=0
  say "## Model pricing"
  if md_switch_on "${KILL_SWITCH_VALUE:-}"; then
    say "Stopped: the rollout kill switch is set. Nothing was checked."
    return 0
  fi
  gh api --paginate --slurp "repos/$REPO/issues?labels=$MD_LABEL&state=open&per_page=100" > "$DIR/pages.json" \
    || die "could not read the onboarding issues"
  jq 'add // []' "$DIR/pages.json" | mpp_ready > "$DIR/records.json" || die "could not read the onboarding issues"
  while IFS= read -r record; do
    n=$((n + 1)); status=0
    check_record "$record" open || status=$?
    [[ "$status" -eq 0 || "$status" -eq 3 ]] || rc=1
  done < <(jq -c '.[]' "$DIR/records.json")
  [[ "$n" -gt 0 ]] || say "No started rollout to price."
  return "$rc"
}

cmd_verify() {
  local record
  [[ "${1:-}" =~ ^[1-9][0-9]*$ ]] || die "verify needs an issue number"
  gh api "repos/$REPO/issues/$1" > "$DIR/issue.json" || die "could not read #$1"
  record="$(jq '[.]' "$DIR/issue.json" | md_records | jq -c '.[0] // empty')" || die "could not read the record in #$1"
  [[ -n "$record" ]] || die "#$1 is not an onboarding record"
  check_record "$record" verify
}

if [[ "${1:-}" = policy ]]; then
  switch="$(yq -r .kill_switch.repository_variable "$POLICY")" || die "could not read $POLICY"
  [[ "$switch" =~ ^[A-Z][A-Z0-9_]*$ ]] || die "$POLICY has no usable kill switch"
  printf 'kill_switch=%s\n' "$switch"
  exit 0
fi

REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
: "${GH_TOKEN:?GH_TOKEN is not set}"
DIR="$(mktemp -d)"
trap 'rm -rf "$DIR"' EXIT
case "${1:-}" in
  open)   cmd_open ;;
  verify) cmd_verify "${2:-}" ;;
  *)      die "usage: model-price-pr.sh policy | open | verify <issue>" ;;
esac
