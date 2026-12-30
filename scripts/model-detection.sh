#!/usr/bin/env bash
set -euo pipefail
# scripts/model-detection.sh — find models released since the ones we run and open
# one onboarding issue for each (#2125, epic #2113, Stage 1 "Detect").
#
#   model-detection.sh policy   print `kill_switch=<repository variable>` from the
#                               policy file, for the workflow to look the value up
#   model-detection.sh models [provider]   print the provider's model list, normalised (#2128)
#   model-detection.sh [detect [provider]] run the detection
#
# The provider is claude (the default), gemini or copilot (#2131). Each run needs only its
# own provider's key. Copilot is off: its run says why, from the policy file, and names the
# models that are not watched.
#
# The daily run also looks for configured models that are retiring (#2130). For a current
# model it opens the successor's onboarding issue, or links the one that exists, with the
# deadline. For a fallback it only hands the list over (the output `retiring`):
# scripts/model-fallback-pr.sh opens the pull request.
#
# This file does the I/O; every decision is in scripts/lib/model-detection.sh and
# scripts/lib/model-retirement.sh.
# It makes no model call: one provider list request per page, Google's public deprecations
# page for Gemini, and GitHub issues.
#
# Environment:
#   ANTHROPIC_API_KEY   lists the Claude models; missing or refused fails the run
#   GOOGLE_API_KEY      the same for the Gemini models
#   GH_TOKEN            issues: write on GITHUB_REPOSITORY
#   KILL_SWITCH_VALUE   value of the kill-switch variable; `true` stops detection
#   MODEL_ID, INCUMBENT forced onboarding (workflow_dispatch); both optional. A forced
#                       run does not look for retiring models
#   AI_MODELS_CLAUDE, AI_MODELS_GEMINI   the break-glass override of the provider;
#                       recorded on a new issue when set
#   AI_ENGINES_CONFIG, MODEL_ROLLOUT_POLICY   file overrides, for tests
#   MODEL_DETECTION_TODAY   YYYY-MM-DD, for tests
#
# Exit 0 when the comparison was made (also when nothing is new, or the kill switch
# is on), 1 when any part of it could not be. "No new models" is printed only
# after a complete comparison.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/model-detection.sh
source "$ROOT/scripts/lib/model-detection.sh"
# shellcheck source=scripts/lib/model-retirement.sh
source "$ROOT/scripts/lib/model-retirement.sh"

CONFIG="${AI_ENGINES_CONFIG:-$ROOT/config/ai-engines.json}"
POLICY="${MODEL_ROLLOUT_POLICY:-$ROOT/config/model-rollout-policy.yml}"
TODAY="${MODEL_DETECTION_TODAY:-$(date -u +%Y-%m-%d)}"
# Checked against the live API reference on 2026-12-25.
ANTHROPIC_MODELS_URL="https://api.anthropic.com/v1/models"
ANTHROPIC_VERSION="2026-10-21"
# Checked against the live API reference on 2026-12-29.
GEMINI_MODELS_URL="https://generativelanguage.googleapis.com/v1beta/models"
MAX_PAGES=50

die() {
  printf '::error::model-detection: %s\n' "$*" >&2
  exit 1
}

# say <text> — to the log and the step summary.
say() {
  printf '%s\n' "$*"
  [[ -z "${GITHUB_STEP_SUMMARY:-}" ]] || printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"
}

# policy_value <yq path> <regex> — one value of the policy file, or die.
policy_value() {
  local v
  v="$(yq -r "$1" "$POLICY")" || die "could not read $POLICY"
  [[ "$v" =~ $2 ]] && [[ "$v" != null ]] || die "$POLICY has no usable $1"
  printf '%s' "$v"
}

kill_switch_name() {
  policy_value .kill_switch.repository_variable '^[A-Za-z_][A-Za-z0-9_]*$'
}

# fetch_anthropic <dir> — writes every page of GET /v1/models to <dir>/pages.json.
# Retired models are asked for too, so a chain that still names one is compared.
fetch_anthropic() {
  local dir="$1" after="" url code page next reason more
  [[ -n "${ANTHROPIC_API_KEY:-}" ]] \
    || die "the ANTHROPIC_API_KEY secret is not set, so the Anthropic model list cannot be read. Nothing was compared."
  : > "$dir/pages.json"
  for ((page = 1; page <= MAX_PAGES; page++)); do
    url="$ANTHROPIC_MODELS_URL?limit=1000&lifecycle%5B%5D=active&lifecycle%5B%5D=deprecated&lifecycle%5B%5D=retired${after:+&after_id=$after}"
    # The key goes in through a file descriptor, never the command line.
    code="$(curl -sS --max-time 60 --retry 3 -o "$dir/page.json" -w '%{http_code}' \
      -H "anthropic-version: $ANTHROPIC_VERSION" \
      -H @<(printf 'Authorization: Bearer %s\n' "$ANTHROPIC_API_KEY") "$url")" \
      || die "the Anthropic model list request did not complete. Nothing was compared."
    if [[ "$code" != 200 ]]; then
      reason="$(jq -r '.error.type // empty' "$dir/page.json" 2>/dev/null | tr -cd 'a-z_' || true)"
      die "Anthropic refused the model list request (HTTP $code${reason:+, $reason}). Check that the ANTHROPIC_API_KEY secret is valid and may list models. Nothing was compared."
    fi
    cat "$dir/page.json" >> "$dir/pages.json"
    more="$(jq -r 'if (.has_more | type) == "boolean" then (.has_more | tostring) else "invalid" end' "$dir/page.json")" \
      || die "could not read has_more from the Anthropic model list page. Nothing was compared."
    case "$more" in
      true) ;;
      false) return 0 ;;
      *) die "the Anthropic model list page has no boolean has_more. Nothing was compared." ;;
    esac
    next="$(jq -r '.last_id // empty' "$dir/page.json")"
    md_is_model_id "$next" && [[ "$next" != "$after" ]] \
      || die "the Anthropic model list has more pages but no usable cursor. Nothing was compared."
    after="$next"
  done
  die "the Anthropic model list did not end after $MAX_PAGES pages. Nothing was compared."
}

# fetch_gemini <dir> — writes every page of GET /v1beta/models to <dir>/pages.json, and the
# release and shutdown dates, which that list does not have, to <dir>/dates.json.
fetch_gemini() {
  local dir="$1" token="" url code page next reason source
  [[ -n "${GOOGLE_API_KEY:-}" ]] \
    || die "the GOOGLE_API_KEY secret is not set, so the Gemini model list cannot be read. Nothing was compared."
  source="$(policy_value .retirement.source.gemini '^https://[^[:space:]]+$')"
  code="$(curl -sSL --proto '=https' --max-time 60 --retry 3 -o "$dir/dates.md" -w '%{http_code}' "$source")" \
    && [[ "$code" = 200 ]] || die "the Gemini dates page $source could not be read. Nothing was compared."
  mv_dates_gemini < "$dir/dates.md" > "$dir/dates.json" \
    || die "the Gemini dates page $source could not be understood. Nothing was compared."
  : > "$dir/pages.json"
  for ((page = 1; page <= MAX_PAGES; page++)); do
    url="$GEMINI_MODELS_URL?pageSize=1000${token:+&pageToken=$token}"
    # The key goes in through a file descriptor, never the command line.
    code="$(curl -sS --max-time 60 --retry 3 -o "$dir/page.json" -w '%{http_code}' \
      -H @<(printf 'x-goog-api-key: %s\n' "$GOOGLE_API_KEY") "$url")" \
      || die "the Gemini model list request did not complete. Nothing was compared."
    if [[ "$code" != 200 ]]; then
      reason="$(jq -r '.error.status // empty' "$dir/page.json" 2>/dev/null | tr -cd 'A-Z_' || true)"
      die "Google refused the model list request (HTTP $code${reason:+, $reason}). Check that the GOOGLE_API_KEY secret is valid. Nothing was compared."
    fi
    cat "$dir/page.json" >> "$dir/pages.json"
    next="$(jq -r '.nextPageToken // empty' "$dir/page.json")" \
      || die "could not read the Gemini model list page. Nothing was compared."
    [[ -n "$next" ]] || return 0
    next="$(jq -rn --arg t "$next" '$t | @uri')"
    [[ "$next" != "$token" ]] \
      || die "the Gemini model list has more pages but no usable token. Nothing was compared."
    token="$next"
  done
  die "the Gemini model list did not end after $MAX_PAGES pages. Nothing was compared."
}

# fetch_models <provider> <dir> — the provider's normalised list in <dir>/models.json.
fetch_models() {
  case "$1" in
    claude)
      fetch_anthropic "$2"
      md_normalize_anthropic < "$2/pages.json" > "$2/models.json" \
        || die "the Anthropic model list could not be understood. Nothing was compared." ;;
    gemini)
      fetch_gemini "$2"
      mv_normalize_gemini "$2/dates.json" "$TODAY" < "$2/pages.json" > "$2/models.json" \
        || die "the Gemini model list could not be understood. Nothing was compared." ;;
    *) die "there is no model list for the provider $1" ;;
  esac
}

# report_disabled <provider> — a provider that is off is said to be off, on every run, and
# its models are named as not watched: nothing was checked, so nothing may look safe.
report_disabled() {
  local why unwatched
  why="$(policy_value ".detection.disabled.\"$1\"" '[^[:space:]]')"
  unwatched="$(policy_value ".retirement.not_watched.\"$1\"" '[^[:space:]]')"
  say "New $1 models are not detected: $why"
  say "- Not watched for retirement: $(jq -r --arg p "$1" '[.tasks[][$p][]?] | unique | map("`\(.)`") | join(", ")' "$CONFIG"). $unwatched"
}

ensure_labels() {
  local name description
  while IFS='|' read -r name description; do
    # Fails when the label exists. A label that is really missing fails the create.
    gh label create "$name" -R "$REPO" --color 5319e7 --description "$description" >/dev/null 2>&1 || true
  done <<EOL
$MD_LABEL|One record per new model (#2125)
$MD_LABEL:queued|Waits for an open rollout on the same task
$MD_LABEL:needs-task|No task runs this model line; a maintainer chooses
$MD_LABEL:paused|The rollout waits for a human; the reason is in a comment
EOL
}

# open_record <dir> <decided entry json> [marker kind] — prints the new issue's number.
open_record() {
  local dir="$1" c="$2" url label title override
  local kind="${3:-$MD_LABEL}"
  local -a labels=()
  while IFS= read -r label; do
    labels+=(--label "$label")
  done < <(md_labels "$(jq -r .action <<<"$c")")
  [[ "$(jq -r '.retirement.pause // empty' <<<"$c")" = "" ]] || labels+=(--label "$MD_LABEL:paused")
  : > "$dir/body.md"
  if [[ "$(jq -r 'has("retirement")' <<<"$c")" = true ]]; then
    { mr_text "$c" "$MIN_LEAD" && echo; } > "$dir/body.md" || return 1
  fi
  if [[ "$kind" = "$MR_KIND" ]]; then
    title="$(mr_issue_title "$c")" || return 1
    md_record_marker "$c" "$kind" >> "$dir/body.md" || return 1
  else
    title="$(md_issue_title "$c")" || return 1
    override="$(mv_override_var "$(jq -r .provider <<<"$c")")" || return 1
    md_issue_body "$c" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$override" "${!override:-}" >> "$dir/body.md" || return 1
  fi
  url="$(gh issue create -R "$REPO" --title "$title" "${labels[@]}" --body-file "$dir/body.md")" || return 1
  [[ "${url##*/}" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "${url##*/}"
}

# link_record <dir> <decided entry json> <marker kind> — puts the retirement on the issue
# that exists. The marker goes last: until it is written, the next run does this again.
link_record() {
  local dir="$1" c="$2" kind="$3" n
  local -a edit=()
  n="$(jq -r .issue <<<"$c")"
  jq -j --argjson n "$n" 'add[] | select(.number == $n) | .body' "$dir/pages-issues.json" \
    | mr_patch_body "$kind" "$(jq -c .link.patch <<<"$c")" > "$dir/body.md" || return 1
  mr_text "$c" "$MIN_LEAD" > "$dir/comment.md" || return 1
  [[ "$(jq -r '.retirement.pause // empty' <<<"$c")" = "" ]] || edit+=(--add-label "$MD_LABEL:paused")
  [[ "$(jq '.link.behind | length' <<<"$c")" -eq 0 ]] || edit+=(--add-label "$MD_LABEL:queued")
  [[ "$kind" = "$MR_KIND" || "$(jq -r .link.had_no_task <<<"$c")" != true ]] || edit+=(--remove-label "$MD_LABEL:needs-task")
  if [[ "${#edit[@]}" -gt 0 ]]; then
    gh issue edit "$n" -R "$REPO" "${edit[@]}" >/dev/null || return 1
  fi
  gh issue comment "$n" -R "$REPO" --body-file "$dir/comment.md" >/dev/null || return 1
  # Open with its old marker, the record would be ready for the tasks it was closed for.
  # So its labels come first, and it is closed again when the marker cannot be written.
  if [[ "$(jq -r .link.reopen <<<"$c")" = true ]]; then
    gh issue reopen "$n" -R "$REPO" >/dev/null || return 1
  fi
  if ! gh issue edit "$n" -R "$REPO" --body-file "$dir/body.md" >/dev/null; then
    [[ "$(jq -r .link.reopen <<<"$c")" != true ]] || gh issue close "$n" -R "$REPO" >/dev/null \
      || printf '::error::model-detection: #%s was reopened with its old tasks; close it\n' "$n" >&2
    return 1
  fi
}

# find_retiring <dir> <provider> — adds the retirement needs to detected.json, and hands
# the retiring models over to the fallback job.
find_retiring() {
  local dir="$1" line
  mr_retiring "$2" "$CONFIG" "$dir/models.json" > "$dir/retiring.json" \
    && mr_plan "$2" "$TODAY" "$MIN_LEAD" "$dir/retiring.json" "$dir/models.json" "$dir/detected.json" > "$dir/planned.json" \
    && jq --slurpfile r "$dir/retiring.json" '.errors += $r[0].errors' "$dir/planned.json" > "$dir/detected.json" \
    || die "could not check the configured models for a retirement date"
  [[ -z "${GITHUB_OUTPUT:-}" ]] \
    || printf 'retiring=%s\n' "$(jq -c '[.retiring[] | {model, deadline}] + [.unlisted[] | {model: ., unlisted: true}]' "$dir/retiring.json")" >> "$GITHUB_OUTPUT"
  while IFS= read -r line; do
    say "- $line"
  done < <(jq -r '.retiring[] | "Retiring: `\(.model)`, " + (if .deadline then "on \(.deadline)" else "no date given yet" end)
    + (if .current != [] then "; current model of \(.current | join(", "))" else "" end)
    + (if .fallback != [] then "; fallback of \(.fallback | join(", "))" else "" end)' "$dir/retiring.json")
  while IFS= read -r line; do
    say "- $line"
    printf '::warning::model-detection: %s\n' "$line" >&2
  done < <(jq -r '.unwatched[] | "Not watched for retirement: `\(.)`. The retirement source has no readable row for it."' "$dir/retiring.json")
  if jq -e '.retiring == [] and .unwatched == [] and .errors == []' "$dir/retiring.json" >/dev/null; then
    say "No configured model has a retirement date."
  fi
}

# main <provider>
main() {
  local switch max dir provider="$1" c line num kind rc=0
  REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
  switch="$(kill_switch_name)"
  if [[ "$provider" = claude ]]; then say "## Model detection"; else say "## Model detection: $provider"; fi
  if md_switch_on "${KILL_SWITCH_VALUE:-}"; then
    say "Stopped: the kill switch \`$switch\` is set. Nothing was checked and no issue was opened."
    return 0
  fi
  if ! mv_known "$provider"; then
    report_disabled "$provider"
    return 0
  fi
  max="$(policy_value .concurrency.max_rollouts_in_flight_per_family_tier '^[1-9][0-9]*$')"
  MIN_LEAD="$(policy_value .retirement.min_lead_days '^(0|[1-9][0-9]*)$')"
  [[ -z "${INCUMBENT:-}" ]] || [[ -n "${MODEL_ID:-}" ]] || die "incumbent is only used together with model_id"
  [[ -z "${MODEL_ID:-}" ]] || md_is_model_id "$MODEL_ID" || die "model_id is not a model id"
  [[ -z "${INCUMBENT:-}" ]] || md_is_model_id "$INCUMBENT" || die "incumbent is not a model id"

  dir="$(mktemp -d)"
  # shellcheck disable=SC2064  # expand now: $dir is local
  trap "rm -rf '$dir'" EXIT
  fetch_models "$provider" "$dir"
  if [[ -n "${MODEL_ID:-}" ]]; then
    md_forced "$provider" "$CONFIG" "$dir/models.json" "$MODEL_ID" "${INCUMBENT:-}" > "$dir/detected.json" \
      || die "could not compare the model list with $CONFIG"
  else
    md_detect "$provider" "$CONFIG" "$dir/models.json" > "$dir/detected.json" \
      || die "could not compare the model list with $CONFIG"
    find_retiring "$dir" "$provider"
  fi

  # Without the existing records a new issue could be a duplicate, so stop.
  gh api --paginate --slurp "repos/$REPO/issues?labels=$MD_LABEL&state=all&per_page=100" > "$dir/pages-issues.json" \
    || die "could not read the existing onboarding issues, so none was opened"
  jq 'add // []' "$dir/pages-issues.json" | md_records > "$dir/records.json" \
    && jq 'add // []' "$dir/pages-issues.json" | md_records "$MR_KIND" > "$dir/orphans.json" \
    || die "could not read the existing onboarding issues, so none was opened"
  md_decide "$max" "$dir/detected.json" "$dir/records.json" > "$dir/matched.json" \
    && mr_decide "$max" "$dir/matched.json" "$dir/records.json" "$dir/orphans.json" > "$dir/decided.json" \
    || die "could not decide what to do with the detected models"

  if jq -e 'any(.candidates[], .orphans[]; .action != "exists" or .link)' "$dir/decided.json" >/dev/null; then
    ensure_labels
  fi
  while IFS=$'\t' read -r kind c; do
    num=""
    if [[ "$(jq -r .action <<<"$c")" != exists ]]; then
      if ! num="$(open_record "$dir" "$c" "$kind")"; then
        printf '::error::model-detection: could not open the onboarding issue for %s\n' "$(jq -r .model <<<"$c")" >&2
        rc=1
        continue
      fi
    elif [[ "$(jq -r 'has("link")' <<<"$c")" = true ]] && ! link_record "$dir" "$c" "$kind"; then
      printf '::error::model-detection: could not put the retirement on #%s\n' "$(jq -r .issue <<<"$c")" >&2
      rc=1
      continue
    fi
    if [[ "$kind" = "$MR_KIND" ]]; then
      say "- \`$(jq -r .model <<<"$c")\` has no successor: paused in #${num:-$(jq -r .issue <<<"$c")}"
    else
      say "$(md_summary_line "$c" "$num")$(mr_summary "$c")"
    fi
  done < <(jq -r --arg o "$MD_LABEL" --arg r "$MR_KIND" \
    '(.candidates[] | [$o, tojson]), (.orphans[] | [$r, tojson]) | join("\t")' "$dir/decided.json")

  while IFS= read -r line; do
    say "- Note: $line"
  done < <(jq -r '.notes[]' "$dir/decided.json")
  while IFS= read -r line; do
    printf '::error::model-detection: %s\n' "$line" >&2
    say "- **Error:** $line"
    rc=1
  done < <(jq -r '.errors[]' "$dir/decided.json")

  if [[ "$rc" -eq 0 ]] && jq -e '.candidates == [] and .notes == []' "$dir/decided.json" >/dev/null; then
    say "No new models: no active model is newer than the current one of its line."
  fi
  return "$rc"
}

# print_models <provider> — the normalised list.
print_models() {
  local dir
  dir="$(mktemp -d)"
  # shellcheck disable=SC2064  # expand now: $dir is local
  trap "rm -rf '$dir'" EXIT
  fetch_models "$1" "$dir"
  cat "$dir/models.json"
}

case "${1:-}" in
  models) print_models "${2:-claude}" ;;
  policy) name="$(kill_switch_name)"; printf 'kill_switch=%s\n' "$name" ;;
  ""|detect) main "${2:-claude}" ;;
  *)      die "unknown argument: $1" ;;
esac
