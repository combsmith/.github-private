#!/usr/bin/env bash
set -euo pipefail
# scripts/model-detection.sh — find models released since the ones we run and open
# one onboarding issue for each (#2125, epic #2113, Stage 1 "Detect").
#
#   model-detection.sh policy   print `kill_switch=<repository variable>` from the
#                               policy file, for the workflow to look the value up
#   model-detection.sh models   print the provider's model list, normalised (#2128)
#   model-detection.sh          run the detection
#
# This file does the I/O; every decision is in scripts/lib/model-detection.sh.
# It makes no model call: one provider list request per page, and GitHub issues.
#
# Environment:
#   ANTHROPIC_API_KEY   lists the models; missing or refused fails the run
#   GH_TOKEN            issues: write on GITHUB_REPOSITORY
#   KILL_SWITCH_VALUE   value of the kill-switch variable; `true` stops detection
#   MODEL_ID, INCUMBENT forced onboarding (workflow_dispatch); both optional
#   AI_MODELS_CLAUDE    the break-glass override; recorded on a new issue when set
#   AI_ENGINES_CONFIG, MODEL_ROLLOUT_POLICY   file overrides, for tests
#
# Exit 0 when the comparison was made (also when nothing is new, or the kill switch
# is on), 1 when any part of it could not be. "No new models" is printed only
# after a complete comparison.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/model-detection.sh
source "$ROOT/scripts/lib/model-detection.sh"

CONFIG="${AI_ENGINES_CONFIG:-$ROOT/config/ai-engines.json}"
POLICY="${MODEL_ROLLOUT_POLICY:-$ROOT/config/model-rollout-policy.yml}"
# Checked against the live API reference on 2026-12-25.
ANTHROPIC_MODELS_URL="https://api.anthropic.com/v1/models"
ANTHROPIC_VERSION="2026-10-21"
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

ensure_labels() {
  local name description
  while IFS='|' read -r name description; do
    # Fails when the label exists. A label that is really missing fails the create.
    gh label create "$name" -R "$REPO" --color 5319e7 --description "$description" >/dev/null 2>&1 || true
  done <<EOL
$MD_LABEL|One record per new model (#2125)
$MD_LABEL:queued|Waits for an open rollout on the same task
$MD_LABEL:needs-task|No task runs this model line; a maintainer chooses
EOL
}

# open_record <dir> <decided candidate json> — prints the new issue's number.
open_record() {
  local dir="$1" c="$2" url label
  local -a labels=()
  while IFS= read -r label; do
    labels+=(--label "$label")
  done < <(md_labels "$(jq -r .action <<<"$c")")
  md_issue_body "$c" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" AI_MODELS_CLAUDE "${AI_MODELS_CLAUDE:-}" > "$dir/body.md" || return 1
  url="$(gh issue create -R "$REPO" --title "$(md_issue_title "$c")" "${labels[@]}" --body-file "$dir/body.md")" || return 1
  [[ "${url##*/}" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "${url##*/}"
}

main() {
  local switch max dir provider=claude c line num rc=0
  REPO="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"
  switch="$(kill_switch_name)"
  say "## Model detection"
  if md_switch_on "${KILL_SWITCH_VALUE:-}"; then
    say "Stopped: the kill switch \`$switch\` is set. Nothing was checked and no issue was opened."
    return 0
  fi
  max="$(policy_value .concurrency.max_rollouts_in_flight_per_family_tier '^[1-9][0-9]*$')"
  [[ -z "${INCUMBENT:-}" ]] || [[ -n "${MODEL_ID:-}" ]] || die "incumbent is only used together with model_id"
  [[ -z "${MODEL_ID:-}" ]] || md_is_model_id "$MODEL_ID" || die "model_id is not a model id"
  [[ -z "${INCUMBENT:-}" ]] || md_is_model_id "$INCUMBENT" || die "incumbent is not a model id"

  dir="$(mktemp -d)"
  # shellcheck disable=SC2064  # expand now: $dir is local
  trap "rm -rf '$dir'" EXIT
  fetch_anthropic "$dir"
  md_normalize_anthropic < "$dir/pages.json" > "$dir/models.json" \
    || die "the Anthropic model list could not be understood. Nothing was compared."
  if [[ -n "${MODEL_ID:-}" ]]; then
    md_forced "$provider" "$CONFIG" "$dir/models.json" "$MODEL_ID" "${INCUMBENT:-}" > "$dir/detected.json" \
      || die "could not compare the model list with $CONFIG"
  else
    md_detect "$provider" "$CONFIG" "$dir/models.json" > "$dir/detected.json" \
      || die "could not compare the model list with $CONFIG"
  fi

  # Without the existing records a new issue could be a duplicate, so stop.
  gh api --paginate --slurp "repos/$REPO/issues?labels=$MD_LABEL&state=all&per_page=100" > "$dir/pages-issues.json" \
    || die "could not read the existing onboarding issues, so none was opened"
  jq 'add // []' "$dir/pages-issues.json" | md_records > "$dir/records.json" \
    || die "could not read the existing onboarding issues, so none was opened"
  md_decide "$max" "$dir/detected.json" "$dir/records.json" > "$dir/decided.json" \
    || die "could not decide what to do with the detected models"

  if jq -e 'any(.candidates[]; .action != "exists")' "$dir/decided.json" >/dev/null; then
    ensure_labels
  fi
  while IFS= read -r c; do
    num=""
    if [[ "$(jq -r .action <<<"$c")" != exists ]]; then
      if ! num="$(open_record "$dir" "$c")"; then
        printf '::error::model-detection: could not open the onboarding issue for %s\n' "$(jq -r .model <<<"$c")" >&2
        rc=1
        continue
      fi
    fi
    say "$(md_summary_line "$c" "$num")"
  done < <(jq -c '.candidates[]' "$dir/decided.json")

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

# print_models — the list as md_normalize_anthropic gives it.
print_models() {
  local dir rc=0
  dir="$(mktemp -d)"
  # shellcheck disable=SC2064  # expand now: $dir is local
  trap "rm -rf '$dir'" EXIT
  fetch_anthropic "$dir"
  md_normalize_anthropic < "$dir/pages.json" || rc=$?
  [[ "$rc" -eq 0 ]] || die "the Anthropic model list could not be understood."
}

case "${1:-}" in
  models) print_models ;;
  policy) name="$(kill_switch_name)"; printf 'kill_switch=%s\n' "$name" ;;
  "")     main ;;
  *)      die "unknown argument: $1" ;;
esac
