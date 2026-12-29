#!/usr/bin/env bats
# Tests for the providers of model onboarding other than Claude (#2131, epic #2113):
#   scripts/lib/model-provider.sh     what differs between providers
#   scripts/lib/model-detection.sh    Google's model list and deprecations page
#   scripts/lib/model-price-pr.sh     Google's pricing page
#   scripts/lib/model-preflight.sh    the results of the Gemini probes
#   and each stage script with a Gemini record, `gh`, `curl` and `gemini` stubbed.
# The suites of the stages (test_model_*.bats) cover Claude.
#
# The pages are cut from the real ones of 2026-12-29. Today is 2026-12-29.
#
# Run with: bats tests/test_model_provider.bats

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  T="$BATS_TEST_TMPDIR"; export T
  TODAY=2026-12-29
  # shellcheck source=/dev/null
  source "$ROOT/scripts/lib/model-gates.sh"
  # shellcheck source=/dev/null
  source "$ROOT/scripts/lib/model-retirement.sh"
  # shellcheck source=/dev/null
  source "$ROOT/scripts/lib/model-preflight.sh"
  cat > "$T/config.json" <<'JSON'
{
  "models": {
    "claude-a": {
      "provider": "claude",
      "status": "active",
      "rate_limit_group": "a"
    },
    "gemini-3.6-flash": {
      "provider": "gemini",
      "status": "active",
      "rate_limit_group": "gemini-3.6-flash"
    },
    "gemini-3.8-flash": {
      "provider": "gemini",
      "status": "active",
      "rate_limit_group": "gemini-3.8-flash"
    },
    "gemini-3.1-pro-preview": {
      "provider": "gemini",
      "status": "preview",
      "rate_limit_group": "gemini-3.1-pro-preview"
    }
  },
  "tasks": {
    "triage": {
      "claude": ["claude-a"],
      "gemini": ["gemini-3.8-flash", "gemini-3.1-pro-preview"],
      "copilot": ["openai/o4-mini"]
    },
    "deep": {
      "gemini": ["gemini-3.1-pro-preview", "gemini-3.6-flash"],
      "copilot": ["openai/o4-mini"]
    },
    "action": {
      "gemini": ["gemini-3.8-flash", "gemini-3.1-pro-preview"]
    }
  }
}
JSON
  : > "$T/dates"; : > "$T/names"
  _model gemini-3.8-flash "September 2, 2026"
  _model gemini-3.6-flash "July 21, 2026"
  _model gemini-3.1-pro-preview "February 19, 2026"
  echo '[]' > "$T/issues.json"
}

# _model <id> <release date|-> [shutdown text] — offered by the API, and on the page unless "-".
_model() {
  echo "$1" >> "$T/names"
  [ "$2" = - ] || _page_row "$1" "$2" "${3:-No shutdown date announced}"
}
_page_row() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$T/dates"; }
# _shutdown <id> <text> — change what the page says about a model.
_shutdown() { awk -F'\t' -v OFS='\t' -v id="$1" -v s="$2" '$1 == id { $3 = s } { print }' "$T/dates" > "$T/d" && mv "$T/d" "$T/dates"; }
_unlist() { grep -vxF "$1" "$T/names" > "$T/n" || true; mv "$T/n" "$T/names"; }
_unpage() { awk -F'\t' -v id="$1" '$1 != id' "$T/dates" > "$T/d" && mv "$T/d" "$T/dates"; }

_page() {
  printf '# Gemini deprecations\n\n<table>\n<thead>\n<tr>\n<th>\n\nModel\n\n</th>\n<th>\n\nRelease date\n\n</th>\n<th>\n\nShutdown date\n\n</th>\n<th>\n\nRecommended replacement\n\n</th>\n</tr>\n</thead>\n<tbody>\n'
  while IFS=$'\t' read -r id released shutdown; do
    printf '<tr>\n<td>\n\n`%s`\n\n</td>\n<td>\n\n%s\n\n</td>\n<td>\n\n%s\n\n</td>\n<td></td>\n</tr>\n' "$id" "$released" "$shutdown"
  done < "$T/dates"
  printf '</tbody>\n</table>\n\n### Deprecated fields\n\n<table>\n<tr>\n<th>Feature or field</th>\n<th>Deprecation date</th>\n<th>Removal date</th>\n<th>Recommended replacement</th>\n</tr>\n<tr>\n<td>`gemini-field`</td>\n<td>December 22, 2026</td>\n<td>January 15, 2027</td>\n<td></td>\n</tr>\n</table>\n'
}
_list() { jq -Rn '{models: [inputs | {name: "models/\(.)", supportedGenerationMethods: ["generateContent"]}]}' "$T/names"; }

_normalize() {
  _page | md_lifecycle_gemini > "$T/lifecycle.json" || return 1
  _list | md_normalize_gemini "$T/lifecycle.json" "$TODAY" '["gemini-3.8-flash","gemini-3.6-flash","gemini-3.1-pro-preview"]'
}
_detect() { _normalize > "$T/models.json" && md_detect gemini "$T/config.json" "$T/models.json"; }
_retiring() { _normalize > "$T/models.json" && mr_retiring gemini "$T/config.json" "$T/models.json"; }
_get() { jq -c "$1" <<<"$output"; }

# ── What differs between providers ───────────────────────────────────────────

@test "provider: the chain variable, price row name and rate group of each" {
  [ "$(for p in claude gemini copilot; do mv_override_var "$p"; done | xargs)" = "AI_MODELS_CLAUDE AI_MODELS_GEMINI AI_MODELS_COPILOT" ]
  [ "$(mv_price_glob claude claude-x-1-20270101 claude-x-1)" = 'claude-x-1*' ]
  [ "$(mv_price_glob gemini gemini-3.8-flash gemini-3.8-flash)" = gemini-3.8-flash ]
  [ "$(mv_rate_group gemini gemini-3.8-flash)" = gemini-3.8-flash ]
  [ -z "$(mv_rate_group claude claude-a)" ]
  run mv_override_var other
  [ "$status" -ne 0 ]
}

@test "provider: Claude and Gemini can be rolled out, Copilot cannot, and only Claude has a shadow" {
  mv_in_pipeline claude
  mv_in_pipeline gemini
  run mv_in_pipeline copilot
  [ "$status" -ne 0 ]
  mv_has_shadow claude
  run mv_has_shadow gemini
  [ "$status" -ne 0 ]
}

@test "provider: a promoted preview is catalogued as one, so it is never a fallback" {
  [ "$(mv_status gemini gemini-3.1-pro-preview)" = preview ]
  [ "$(mv_status gemini gemini-9-flash-preview-05-20)" = preview ]
  [ "$(mv_status gemini gemini-3.8-flash)" = active ]
  [ "$(mv_status claude claude-a)" = active ]
}

@test "plan: Gemini gets one A/B without an effort; Claude's plan is not touched" {
  local plan='[{"effort":"","tasks":["triage"],"sets":["triage"]},{"effort":"high","tasks":["deep","audit"],"sets":["deep-review","triage"]}]'
  [ "$(mv_plan gemini <<<"$plan")" = '[{"effort":"","tasks":["audit","deep","triage"],"sets":["triage","deep-review"]}]' ]
  [ "$(mv_plan claude <<<"$plan")" = "$plan" ]
}

@test "quota: a model without a row, or with a cap of 0 on every key, cannot be called" {
  printf '# c\n1\tgemini-3.8-flash\tpaid\t5\t10\t20\n1\tgemini-3.1-pro-preview\tpaid\t0\t0\t0\n2\tgemini-u\tunknown\tunknown\tunknown\tunknown\nsetting\tx\ty\n' > "$T/caps"
  [ -z "$(mv_without_quota "$T/caps" gemini-3.8-flash gemini-u)" ]
  [ "$(mv_without_quota "$T/caps" gemini-3.8-flash gemini-3.1-pro-preview)" = gemini-3.1-pro-preview ]
  [ "$(mv_without_quota "$T/caps" gemini-9-flash gemini-3.8-flash)" = gemini-9-flash ]
  run mv_without_quota "$T/none" gemini-3.8-flash
  [ "$status" -ne 0 ]
}

@test "policy: every provider of the config is either detected or disabled with a reason" {
  local p policy="$ROOT/config/model-rollout-policy.yml"
  for p in $(jq -r '.providers.fallback_order[]' "$ROOT/config/ai-engines.json"); do
    [ "$(P="$p" yq -r '[.detection.source[strenv(P)], .detection.disabled[strenv(P)]] | map(select(. != null)) | length' "$policy")" -eq 1 ]
  done
  [[ "$(yq -r .detection.disabled.copilot "$policy")" == *"GitHub Models"* ]]
}

# ── Detection ────────────────────────────────────────────────────────────────

@test "page: the three kinds of shutdown entry, a month as a release date, and other tables" {
  _page_row gemini-r "August 2026" N/A
  _page_row gemini-s "May 7, 2026" "May 7, 2027"
  run md_lifecycle_gemini < <(_page)
  [ "$status" -eq 0 ]
  [ "$(_get 'map(select(.id == "gemini-r" or .id == "gemini-s") | [.id, .state, (.released | strftime("%F")), .shutdown])')" = \
    '[["gemini-r","rerouted","2026-08-01",null],["gemini-s","date","2026-05-07",1809648000]]' ]
  [ "$(_get 'any(.[]; .id == "gemini-field")')" = false ]
}

@test "page: a page without the model table fails, and is not read as nothing retiring" {
  run md_lifecycle_gemini <<<'# Moved'
  [ "$status" -ne 0 ]
  run md_lifecycle_gemini < <(_page | sed 's/^Shutdown date$/Sunset/')
  [ "$status" -ne 0 ]
}

@test "normalise: the line is the word after the version" {
  _model gemini-4-carbon "November 10, 2026"
  _model gemini-helium "December 18, 2026"
  _model gemini-3.5-flash-lite "July 21, 2026"
  run _normalize
  [ "$status" -eq 0 ]
  [ "$(_get 'map([.id, .line])')" = '[["gemini-3.1-pro-preview","pro"],["gemini-3.5-flash-lite","flash-lite"],["gemini-3.6-flash","flash"],["gemini-3.8-flash","flash"],["gemini-4-carbon","carbon"],["gemini-helium","helium"]]' ]
}

@test "normalise: speech, image and moving names are left out; an unclear name is kept without a line" {
  local m
  for m in gemini-3.8-flash-tts gemini-4-live gemini-3-pro-image gemini-flash-latest gemini-omni-1.2-flash gemma-4-31b-it \
    gemini-3.1-pro-preview-customtools; do _model "$m" "December 1, 2026"; done
  _model gemini-5-ultra-max "December 1, 2026"
  run _normalize
  [ "$(_get 'map(.id) - ["gemini-3.1-pro-preview", "gemini-3.6-flash", "gemini-3.8-flash"]')" = '["gemini-5-ultra-max"]' ]
  run _detect
  [ "$(_get .candidates)" = '[]' ]
  [[ "$(_get .notes)" == *gemini-5-ultra-max* ]]
}

@test "normalise: a broken list, an empty one and an unsafe id fail" {
  _page | md_lifecycle_gemini > "$T/lifecycle.json"
  local bad
  for bad in '{"error":{}}' '{"models":[]}' '{"models":[{"name":"models/a b","supportedGenerationMethods":["generateContent"]}]}'; do
    run md_normalize_gemini "$T/lifecycle.json" "$TODAY" '[]' <<<"$bad"
    [ "$status" -ne 0 ]
  done
}

@test "diff: a newer Gemini model targets the tasks of its line, and Claude's chains are not read" {
  _model gemini-3.9-flash "December 20, 2026"
  run _detect
  [ "$status" -eq 0 ]
  [ "$(_get '.candidates | map([.provider, .model, .tasks, .incumbent])')" = \
    '[["gemini","gemini-3.9-flash",["triage","action"],"gemini-3.8-flash"]]' ]
  [ "$(_get .errors)" = '[]' ]
}

@test "diff: a newer model that is rerouted or shut down is not onboarded" {
  _model gemini-3.9-flash "December 20, 2026" N/A
  _model gemini-4-argon "October 13, 2026" "December 15, 2026"
  run _detect
  [ "$(_get .candidates)" = '[]' ]
}

@test "diff: a line that no task runs is recorded for a person to choose" {
  _model gemini-4-carbon "November 10, 2026"
  _detect > "$T/detected.json"
  run md_decide 1 "$T/detected.json" <(echo '[]')
  [ "$(_get '.candidates | map([.model, .action])')" = '[["gemini-4-carbon","needs-task"]]' ]
}

@test "diff: an open Claude rollout on the same task does not queue a Gemini one" {
  _model gemini-3.9-flash "December 20, 2026"
  _detect > "$T/detected.json"
  run md_decide 1 "$T/detected.json" <(echo '[{"number":5,"state":"open","provider":"claude","model":"claude-b","tasks":["triage"]}]')
  [ "$(_get '.candidates[0].action')" = '"start"' ]
}

# ── Retirement ───────────────────────────────────────────────────────────────

_plan() {
  _detect > "$T/detected.json" && mr_retiring gemini "$T/config.json" "$T/models.json" > "$T/retiring.json" \
    && mr_plan gemini "$TODAY" 30 "$T/retiring.json" "$T/models.json" "$T/detected.json"
}

@test "retirement: no shutdown date on the page means nothing is retiring" {
  run _retiring
  [ "$status" -eq 0 ]
  [ "$(_get .)" = '{"retiring":[],"unlisted":[],"errors":[]}' ]
}

@test "retirement: a retiring current model starts its successor, with the deadline" {
  _shutdown gemini-3.8-flash "June 1, 2027"
  _model gemini-3.9-flash "December 20, 2026"
  run _plan
  [ "$(_get '.candidates | map([.model, .incumbent, .tasks, .retirement.deadline, .retirement.pause])')" = \
    '[["gemini-3.9-flash","gemini-3.8-flash",["triage","action"],"2027-06-01",null]]' ]
  [ "$(_get .orphans)" = '[]' ]
}

@test "retirement: no successor, and a deadline that is too close, pause for the same reasons as Claude" {
  _shutdown gemini-3.1-pro-preview "June 1, 2027"
  run _plan
  [ "$(_get '.orphans | map([.model, .tasks, .retirement.pause])')" = '[["gemini-3.1-pro-preview",["deep"],"retirement_without_successor"]]' ]
  _shutdown gemini-3.8-flash "January 10, 2027"
  _model gemini-3.9-flash "December 20, 2026"
  run _plan
  [ "$(_get '.candidates[0].retirement.pause')" = '"retirement_deadline_too_close"' ]
}

@test "retirement: a retiring fallback is replaced, never by a preview or by another retiring model" {
  _shutdown gemini-3.6-flash "June 1, 2027"
  _retiring | jq '[.retiring[] | {model, deadline}]' > "$T/list.json"
  run mr_fallbacks gemini "$T/config.json" "$T/list.json"
  [ "$(_get 'map([.model, .chains, .stops])')" = '[["gemini-3.6-flash",{"deep":["gemini-3.1-pro-preview","gemini-3.8-flash"]},[]]]' ]
}

@test "retirement: a chain model without a row on the page is not watched, which is an error and never safe" {
  _unpage gemini-3.6-flash
  _unpage gemini-3.8-flash
  run _retiring
  [ "$(_get .unlisted)" = '["gemini-3.6-flash","gemini-3.8-flash"]' ]
  [ "$(_get '.errors | length')" -eq 2 ]
  [[ "$(_get .errors)" == *"gemini-3.8-flash, used by triage, action, has no entry"*"not watched"* ]]
}

@test "retirement: a date the page gives in a form that cannot be read fails" {
  _shutdown gemini-3.8-flash "Early 2027"
  run _normalize
  [ "$status" -ne 0 ]
  [[ "$output" == *"unusable shutdown date for gemini-3.8-flash"* ]]
}

@test "retirement: a chain model that was shut down and left the list is retiring, not unknown" {
  _shutdown gemini-3.8-flash "December 1, 2026"
  _unlist gemini-3.8-flash
  run _retiring
  [ "$(_get '.retiring | map([.model, .retired])')" = '[["gemini-3.8-flash",true]]' ]
}

# ── The detection and fallback scripts ───────────────────────────────────────

_stubs() {
  mkdir -p "$T/bin" "$T/sent"
  export GH_LOG="$T/gh.log"; : > "$GH_LOG"; : > "$T/curl.log"
  _page > "$T/deprecations.md"; _list > "$T/list-page.json"
  jq -n '{data: [{id: "claude-a", line: "a", created_at: "2026-01-01T00:00:00Z"}], has_more: false}' > "$T/claude-page.json"
  cat > "$T/bin/curl" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$T/curl.log"
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift ;; https://*) url="$1" ;; esac; shift; done
case "$url" in
  *anthropic*) f="$T/claude-page.json" ;;
  *generativelanguage*) f="$T/list-page.json" ;;
  *deprecations*) f="$T/deprecations.md" ;;
  *pricing*) f="$T/pricing.md" ;;
esac
[ -e "$f" ] || { echo '{"error":{"status":"UNAVAILABLE"}}' > "$out"; printf 503; exit 0; }
cp "$f" "$out"; printf 200
SH
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
body() { while [ $# -gt 0 ]; do [ "$1" != --body-file ] || cat "$2"; shift; done; }
case "$*" in
  *"/issues?labels="*) jq -c '[.]' "$T/issues.json" ;;
  "issue create"*) body "$@" > "$T/sent/issue.md"; echo https://github.com/o/r/issues/77 ;;
  "pr list"*) echo '[]' ;;
  *git/trees*) cat > "$T/sent/tree.json"; echo abc ;;
  *git/commits*) cat > /dev/null; echo abc ;;
  "pr create"*) body "$@" > "$T/sent/pr.md"; echo https://github.com/o/r/pull/88 ;;
esac
SH
  chmod +x "$T/bin/curl" "$T/bin/gh"
  export PATH="$T/bin:$PATH" AI_ENGINES_CONFIG="$T/config.json" GITHUB_REPOSITORY=o/r GH_TOKEN=x \
    GITHUB_STEP_SUMMARY="$T/summary.md" GITHUB_OUTPUT="$T/output" ANTHROPIC_API_KEY=k GEMINI_API_KEY=secret-key KILL_SWITCH_VALUE="" \
    MODEL_ID="" INCUMBENT="" AI_MODELS_CLAUDE="" AI_MODELS_GEMINI="" MODEL_DETECTION_TODAY="$TODAY" MODEL_PRICE_TODAY="$TODAY" \
    MODEL_PROVIDERS="claude gemini copilot"
  unset GOOGLE_API_KEY
}

@test "script: a new Gemini model gets a record, and Gemini's override is the one it shows" {
  _model gemini-3.9-flash "December 20, 2026"
  _stubs
  AI_MODELS_GEMINI="triage=gemini-x" AI_MODELS_CLAUDE="triage=claude-x" run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c '^issue create' "$GH_LOG")" -eq 1 ]
  grep -q '^| Provider | gemini |' "$T/sent/issue.md"
  grep -q 'AI_MODELS_GEMINI.*triage=gemini-x' "$T/sent/issue.md"
  ! grep -q 'claude-x' "$T/sent/issue.md" || false
  # the key is on no command line and in no URL
  ! grep -q secret-key "$T/curl.log" || false
}

@test "script: Copilot is reported as off, with its reason and its models as not watched" {
  _stubs
  MODEL_PROVIDERS=copilot run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Detection is off for Copilot: "*"GitHub Models"* ]]
  [[ "$output" == *"not watched for retirement"*'`openai/o4-mini`'* ]]
  [[ "$output" != *"No new models"* ]]
  [[ "$output" != *"has a retirement date"* ]]
  [ ! -s "$T/curl.log" ]
  MODEL_PROVIDERS=copilot MODEL_ID=openai/o9 run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 1 ]
}

@test "script: a Gemini source that cannot be read fails the run but does not stop Claude" {
  local gone
  for gone in list-page.json deprecations.md; do
    _stubs
    rm "${T:?}/${gone:?}"; rm -f "${T:?}/output"
    run bash "$ROOT/scripts/model-detection.sh"
    [ "$status" -eq 1 ]
    [ "$(grep -c 'No new models' <<<"$output")" -eq 1 ]
    grep -qx 'retiring=\[\]' "$T/output"
    ! grep -q '^retiring_gemini' "$T/output" || false
  done
}

@test "script: a missing Gemini key fails, and is not a quiet skip" {
  _stubs
  GEMINI_API_KEY="" run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"GEMINI_API_KEY secret is not set"* ]]
}

@test "script: every page of the Gemini list is read" {
  _stubs
  jq '.nextPageToken = "p2"' "$T/list-page.json" > "$T/l" && mv "$T/l" "$T/list-page.json"
  run bash "$ROOT/scripts/model-detection.sh" models gemini
  [ "$status" -eq 1 ]
  grep -q 'pageToken=p2' "$T/curl.log"
}

@test "script: a forced onboarding takes one provider" {
  _stubs
  MODEL_ID=gemini-3.6-flash INCUMBENT=gemini-3.8-flash MODEL_PROVIDERS=gemini run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^| Model | `gemini-3.6-flash` |' "$T/sent/issue.md"
  MODEL_ID=gemini-3.6-flash run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 1 ]
}

@test "fallback script: a retiring Gemini fallback gets a pull request for the Gemini chain only" {
  _shutdown gemini-3.6-flash "June 1, 2027"
  _stubs
  run bash "$ROOT/scripts/model-detection.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  RETIRING="$(sed -n 's/^retiring=//p' "$T/output")" RETIRING_GEMINI="$(sed -n 's/^retiring_gemini=//p' "$T/output")" \
    run bash "$ROOT/scripts/model-fallback-pr.sh" open
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  jq -r '.tree[0].content' "$T/sent/tree.json" > "$T/new.json"
  [ "$(jq -c .tasks.deep "$T/new.json")" = '{"gemini":["gemini-3.1-pro-preview","gemini-3.8-flash"],"copilot":["openai/o4-mini"]}' ]
  [ "$(jq -c .tasks.triage "$T/new.json")" = "$(jq -c .tasks.triage "$T/config.json")" ]
  [ "$(jq -r '.models["gemini-3.6-flash"].retirement_date' "$T/new.json")" = 2027-06-01 ]
}

@test "fallback script: a provider whose list was not made is said to be unchecked" {
  _stubs
  RETIRING='[]' RETIRING_GEMINI="" run bash "$ROOT/scripts/model-fallback-pr.sh" open
  [ "$status" -eq 0 ]
  [[ "$output" == *"no list of retiring Gemini models"* ]]
}

# ── Pricing ──────────────────────────────────────────────────────────────────

# _section <id> <input> <output> <cache> — one model of the pricing page. The Batch table
# that follows has other prices.
_section() {
  local name price
  printf '## Model %s {#%s}\n\n*[`%s`](/docs/models/%s)*\n\n> `gemini-other` is not in this section.\n' "$1" "$1" "$1" "$1"
  for name in Standard Batch; do
    printf '\n%s\n\n<table>\n<tr>\n<th>\n\nFeature\n\n</th>\n<th>\n\nFree Tier\n\n</th>\n<th>\n\nPaid Tier, per 1M tokens in USD\n\n</th>\n</tr>\n' "$name"
    for price in "Input price|$2" "Output price (including thinking tokens)|$3" "Context caching price|$4"; do
      [ "$name" = Standard ] || price="${price%%|*}|\$9.99"
      printf '<tr>\n<td>\n\n%s\n\n</td>\n<td>\n\nFree of charge\n\n</td>\n<td>\n\n%b\n\n</td>\n</tr>\n' "${price%%|*}" "${price#*|}"
    done
    printf '</table>\n'
  done
}
_pricing_page() {
  printf '# Gemini Developer API pricing\n\n'
  _section gemini-3.9-flash '$0.75 through December 31, 2026.   \n$1.50 starting January 1, 2027.' \
    '$3.75 through December 31, 2026.   \n$7.50 starting January 1, 2027.' \
    '$0.075 through December 31, 2026.   \n$0.15 starting January 1, 2027.   \n$0.50 / 1,000,000 tokens per hour (storage price) through December 31, 2026.'
  _section gemini-9-pro '$2.00, prompts <= 200k tokens    \n$4.00, prompts > 200k tokens' '$12.00, prompts <= 200k tokens    \n$18.00, prompts > 200k' \
    '$0.20, prompts <= 200k tokens    \n$0.40, prompts > 200k    \n$4.50 / 1,000,000 tokens per hour (storage price)'
  _section gemini-9-lite '$0.25 (text / image / video)   \n$0.50 (audio)' '$1.5' '$0.025 (text / image / video)   \n$0.05 (audio)'
  _section gemini-9-odd '$1.00 on weekends' '$2.00' '$0.10'
  _section gemini-9-uneven '$1.00' '$2.00, prompts <= 200k tokens   \n$3.00, prompts > 200k tokens' '$0.10'
}
_tiers() {
  _pricing_page | mpp_rates_gemini "${2:-$TODAY}" > "$T/rates.json" || return 1
  mpp_tiers "$1" "$T/rates.json" > "$T/tiers.json"
}

@test "price: the rate in force today, from the Standard table; a cache write costs the input price" {
  _tiers gemini-3.9-flash
  [ "$(mpp_rows gemini-3.9-flash "$TODAY" "$T/tiers.json" gemini)" = $'gemini-3.9-flash\t2026-12-29\t0.75\t0.075\t0.75\t3.75' ]
  _tiers gemini-3.9-flash 2027-01-01
  [ "$(mpp_rows gemini-3.9-flash 2027-01-01 "$T/tiers.json" gemini)" = $'gemini-3.9-flash\t2027-01-01\t1.50\t0.15\t1.50\t7.50' ]
}

@test "price: prompt-size prices become tiers, and audio prices are left out" {
  _tiers gemini-9-pro
  [ "$(mpp_rows gemini-9-pro "$TODAY" "$T/tiers.json" gemini)" = \
    $'gemini-9-pro\t2026-12-29\t2.00\t0.20\t2.00\t12.00\ngemini-9-pro\t2026-12-29\t4.00\t0.40\t4.00\t18.00\t200000' ]
  _tiers gemini-9-lite
  [ "$(jq -c 'map([.input, .cache_read, .output])' "$T/tiers.json")" = '[["0.25","0.025","1.50"]]' ]
}

@test "price: a price that is not understood fails for that model only; an unknown model has none" {
  run _tiers gemini-9-odd
  [ "$status" -ne 0 ]
  run _tiers gemini-9-uneven
  [ "$status" -ne 0 ]
  _tiers gemini-other
  [ "$(cat "$T/tiers.json")" = '[]' ]
  run mpp_rates_gemini "$TODAY" <<<'# Moved'
  [ "$status" -ne 0 ]
}

@test "price: a wide glob is no price of its own, and a Gemini row does not match a sibling (#1141)" {
  printf '*gemini*flash*\t2025-01-01\t0.50\t0.05\t0.50\t2.00\n' > "$T/table"
  _tiers gemini-3.9-flash
  [ "$(mpp_compare "$T/table" gemini-3.9-flash "$TODAY" "$T/tiers.json")" = missing ]
  mpp_table_block gemini-3.9-flash "$TODAY" "$T/tiers.json" 5 https://example.com gemini >> "$T/table"
  [ "$(mpp_compare "$T/table" gemini-3.9-flash "$TODAY" "$T/tiers.json")" = same ]
  [ "$(PRICING_TABLE="$T/table" price_for gemini-3.9-flash-tts "$TODAY")" = "0.50 0.05 0.50 2.00" ]
}

@test "price: every Gemini model in a chain has rows of its own" {
  local m
  for m in $(jq -r '[.tasks[].gemini[]?] | unique[]' "$ROOT/config/ai-engines.json"); do
    mpp_has_row "$ROOT/scripts/lib/model-pricing.tsv" "$m" "$TODAY" || { echo "no row for $m"; return 1; }
  done
  [ "$(price_for gemini-3.1-pro-preview "$TODAY" 200001)" = "4.00 0.40 4.00 18.00" ]
  [ "$(price_for gemini-3.8-flash 2027-01-01)" = "1.50 0.15 1.50 7.50" ]
}

@test "price script: a Gemini record gets a pull request with its exact row" {
  _stubs
  _pricing_page > "$T/pricing.md"
  jq -n '[{number: 41, state: "open", labels: [{name: "model-onboarding"}],
    body: ("<!-- model-onboarding-record: " + ({provider: "gemini", model: "gemini-3.9-flash", line: "flash", tasks: ["triage"], incumbent: "gemini-3.8-flash"} | tojson) + " -->")}]' > "$T/issues.json"
  run bash "$ROOT/scripts/model-price-pr.sh" open
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  jq -r '.tree[0].content' "$T/sent/tree.json" | grep -qx $'gemini-3.9-flash\t2026-12-29\t0.75\t0.075\t0.75\t3.75'
  grep -q 'ai.google.dev' "$T/curl.log"
}

# ── Preflight ────────────────────────────────────────────────────────────────

@test "preflight: the Gemini record passes when the model generates content" {
  echo '{"name":"models/x","supportedGenerationMethods":["generateContent"]}' > "$T/r"
  [ "$(mp_gemini_compatibility "$T/r" | jq -r .status)" = PASS ]
  echo '{"name":"models/x","supportedGenerationMethods":["embedContent"]}' > "$T/r"
  [ "$(mp_gemini_compatibility "$T/r" | jq -r .status)" = MISMATCH ]
  echo null > "$T/r"
  [ "$(mp_gemini_compatibility "$T/r" | jq -r .status)" = NOT_RUN ]
}

@test "preflight: each kind of Gemini result; a throttle or a bad key says nothing about the model" {
  _r() { printf '%s' "$2" > "$T/o"; printf '%s' "$3" > "$T/e"; mp_gemini_result "$1" "$T/o" "$T/e" | tr '\t' ' '; }
  [ "$(_r 0 pong '')" = "PASS ok" ]
  [ "$(_r 0 ' ' '')" = "FAIL empty-result" ]
  [ "$(_r 2 '' '')" = "INCONCLUSIVE rate_limit" ]
  [ "$(_r 124 '' '')" = "INCONCLUSIVE timeout" ]
  [ "$(_r 1 '' 'API key not valid. Please pass a valid API key.')" = "INCONCLUSIVE credential" ]
  [ "$(_r 1 '' 'got status: 503 UNAVAILABLE')" = "INCONCLUSIVE server_error" ]
  [ "$(_r 1 '' 'ModelNotFoundError: NOT_FOUND')" = "FAIL model_not_found" ]
  [ "$(_r 1 '' 'blockReason: PROHIBITED_CONTENT')" = "REFUSAL refusal" ]
  [ "$(_r 1 '' boom)" = "FAIL error" ]
}

_gemini_cli() {
  _stubs
  cat > "$T/bin/gemini" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$T/gemini.log"
p="$(cat)"
[ -z "${GEMINI_FAIL:-}" ] || { echo "$GEMINI_FAIL" >&2; exit 1; }
case "$p" in *"single word"*) echo pong ;; *) echo '{"escalate": false, "risk": "LOW"}' ;; esac
SH
  printf '#!/usr/bin/env bash\necho claude >> "$T/claude.log"\nexit 1\n' > "$T/bin/claude"
  chmod +x "$T/bin/gemini" "$T/bin/claude"
  echo '{"name":"models/gemini-3.8-flash","supportedGenerationMethods":["generateContent"]}' > "$T/list-page.json"
  unset AI_ENGINES_CONFIG AI_ENGINES REVIEW_ENGINE GEMINI_FLASH_MODEL GEMINI_PRO_MODEL TOKEN_LOG_FILE RUNNER_TEMP
}

@test "preflight script: a healthy Gemini model passes on Gemini calls only, and promotion accepts the report" {
  _gemini_cli
  run bash "$ROOT/scripts/model-preflight.sh" gemini-3.8-flash "$T/report.json" gemini
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  jq -e '.overall == "pass" and .checks.triage.decision == {escalate: false, risk: "LOW"}
    and .checks.effort.high.status == "NOT_APPLICABLE" and .checks.headroom.status == "NOT_APPLICABLE"' "$T/report.json" || { cat "$T/report.json"; return 1; }
  [ "$(grep -c -- '--model gemini-3.8-flash' "$T/gemini.log")" -eq 2 ]
  [ ! -e "$T/claude.log" ]
  # shellcheck source=/dev/null
  source "$ROOT/scripts/lib/model-promote.sh"
  [ "$(mo_preflight_stage gemini-3.8-flash "$T/report.json" | jq -r .status)" = pass ]
}

@test "preflight script: a Gemini model that is gone fails; an unknown provider is refused" {
  _gemini_cli
  GEMINI_FAIL="NOT_FOUND: model is not found for API version v1beta" run bash "$ROOT/scripts/model-preflight.sh" gemini-3.8-flash "$T/report.json" gemini
  [ "$status" -eq 0 ]
  jq -e '.overall == "fail" and .checks.liveness == {status: "FAIL", reason: "model_not_found"}' "$T/report.json"
  run bash "$ROOT/scripts/model-preflight.sh" openai-x "$T/report.json" copilot
  [ "$status" -eq 2 ]
}

# ── A/B and gates ────────────────────────────────────────────────────────────

@test "A/B: Gemini arms pin Gemini, and the judge stays on Claude" {
  mkdir -p "$T/evals/deep-review/holdout"
  echo '{"id":"a","input":"x","expected":{"decision":"approve"}}' > "$T/evals/deep-review/holdout/cases.jsonl"
  echo '{"mode":"llm-judge","judge_prompt":"judge.md","pass_threshold":0.7}' > "$T/evals/deep-review/scorer.json"
  echo judge > "$T/evals/judge.md"
  printf '#!/usr/bin/env bash\necho "arm $REVIEW_ENGINE $AI_ENGINES $GEMINI_FLASH_MODEL_CHAIN" >> "$T/calls"\necho "{}"\n' > "$T/gen"
  printf '#!/usr/bin/env bash\necho "judge $REVIEW_ENGINE $AI_ENGINES $CLAUDE_TRIAGE_MODEL_CHAIN" >> "$T/calls"\necho "{\\"score\\": 1}"\n' > "$T/judge"
  chmod +x "$T/gen" "$T/judge"
  AB_PROVIDER=gemini AB_JUDGE_MODEL=claude-judge EVALS_DIR="$T/evals" EVAL_ENGINE_CMD="$T/gen" EVAL_JUDGE_CMD="$T/judge" \
    run --separate-stderr bash "$ROOT/scripts/evals/model-ab.sh" gemini-new gemini-old deep-review
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$T/calls")" = $'arm gemini gemini gemini-new\njudge claude claude claude-judge\narm gemini gemini gemini-old\njudge claude claude claude-judge' ]
}

@test "A/B: an effort with Gemini, and an unknown provider, are refused" {
  AB_PROVIDER=gemini AB_CANDIDATE_EFFORT=high run bash "$ROOT/scripts/evals/model-ab.sh" gemini-new gemini-old triage
  [ "$status" -eq 2 ]
  AB_PROVIDER=copilot run bash "$ROOT/scripts/evals/model-ab.sh" a b triage
  [ "$status" -eq 2 ]
}

# _gates <tasks json> — gemini-3.9-flash against gemini-3.8-flash, issue 41, both callable.
_gates() {
  mkdir -p "$T/bin"
  export GH_LOG="$T/gh.log"; : > "$GH_LOG"
  echo '[]' > "$T/comments.json"
  jq -n --argjson t "$1" '[{number: 41, state: "open", labels: [{name: "model-onboarding"}],
    body: ("<!-- model-onboarding-record: " + ({provider: "gemini", model: "gemini-3.9-flash", line: "flash", tasks: $t, incumbent: "gemini-3.8-flash"} | tojson) + " -->")}]' > "$T/issues.json"
  printf '1\tgemini-3.8-flash\tpaid\t5\t100\t20\n1\tgemini-3.9-flash\tpaid\t5\t100\t20\n' > "$T/caps"
  printf 'gemini-3.8-flash\t2026-01-01\t1.00\t0.10\t1.00\t2.00\ngemini-3.9-flash\t2026-01-01\t1.00\t0.10\t1.00\t2.00\n' > "$T/prices"
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
arg() { local k="$1"; shift; while [ $# -gt 0 ]; do [ "$1" != "$k" ] || { echo "$2"; return; }; shift; done; }
case "$*" in
  *"/issues?labels="*) jq -c '[.]' "$T/issues.json" ;;
  *"/issues/41/comments"*) jq -c '[.]' "$T/comments.json" ;;
  *"/workflows/model-ab.yml/runs"*) echo '{"workflow_runs":[]}' ;;
  "variable list"*) echo '[]' ;;
  "issue comment"*) jq --rawfile b "$(arg --body-file "$@")" '. + [{user: {login: "github-actions[bot]"}, body: $b}]' "$T/comments.json" > "$T/c" && mv "$T/c" "$T/comments.json" ;;
  "issue edit"*"--add-label"*) jq --arg l "$(arg --add-label "$@")" '.[0].labels += [{name: $l}]' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json" ;;
esac
SH
  chmod +x "$T/bin/gh"
  export PATH="$T/bin:$PATH" GITHUB_REPOSITORY=o/r GH_TOKEN=x MODEL_GATES_PAT=pat GATES_SWITCH_VALUE=true KILL_SWITCH_VALUE="" AGENTS_PAUSED="" \
    MODEL_GATES_NOW=2027-01-06T08:30:00Z PRICING_TABLE="$T/prices" GEMINI_QUOTA_CAPS="$T/caps"
}
_paused() { jq -e 'any(.[0].labels[]; .name == "model-onboarding:paused")' "$T/issues.json" >/dev/null; }
_steps() { mg_events < "$T/comments.json" | jq -r '[.[] | .step + (if .trigger then ":" + .trigger elif .result then ":" + .result else "" end)] | join(" ")'; }

@test "gates: a Gemini A/B is dispatched once for all tasks, with the provider and no effort" {
  _gates '["deep","action"]'
  run bash "$ROOT/scripts/model-gates.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c '^workflow run' "$GH_LOG")" -eq 1 ]
  grep '^workflow run' "$GH_LOG" | grep -q -- '-f candidate_effort= -f incumbent_effort= .*-f provider=gemini'
}

@test "gates: a model the quota caps let no key call pauses the rollout before any paid run" {
  _gates '["action"]'
  sed -i '/3.9/d' "$T/caps"
  run bash "$ROOT/scripts/model-gates.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _paused
  [ "$(_steps)" = "pause:provider_quota_missing" ]
  ! grep -q '^workflow run' "$GH_LOG" || false
}

@test "gates: a Gemini triage rollout pauses once instead of a shadow, and goes on when a person lifts it" {
  _gates '["triage"]'
  jq -n --arg b "$(mg_event_marker '{"incumbent":"gemini-3.8-flash","step":"ab-dispatch","request":"r","effort":"","sets":["triage"],"at":"2027-01-05T00:00:00Z"}')" \
    --arg c "$(mg_event_marker '{"incumbent":"gemini-3.8-flash","step":"ab-result","request":"r","effort":"","sets":["triage"],"result":"pass","reason":"ok","spend_usd":1}')" \
    '[$b, $c] | map({user: {login: "github-actions[bot]"}, body: .})' > "$T/comments.json"
  run bash "$ROOT/scripts/model-gates.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _paused
  [ "$(_steps)" = "ab-dispatch ab-result:pass pause:shadow_not_available" ]
  # held: nothing more happens
  run bash "$ROOT/scripts/model-gates.sh"
  [ "$(_steps)" = "ab-dispatch ab-result:pass pause:shadow_not_available" ]
  jq '.[0].labels |= map(select(.name != "model-onboarding:paused"))' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  run bash "$ROOT/scripts/model-gates.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(_steps)" = "ab-dispatch ab-result:pass pause:shadow_not_available shadow-result:pass gates-passed" ]
  ! grep -q '^variable set' "$GH_LOG" || false
}

@test "gates: a Copilot record is refused" {
  _gates '["action"]'
  sed -i 's/\\"provider\\":\\"gemini\\"/\\"provider\\":\\"copilot\\"/' "$T/issues.json"
  run bash "$ROOT/scripts/model-gates.sh"
  [ "$status" -eq 1 ]
  ! grep -q '^workflow run' "$GH_LOG" || false
}

# ── Promotion, queue and watch ───────────────────────────────────────────────

@test "promotion: a Gemini model gets its own rate group and a valid chain, without a page request" {
  _stubs
  # shellcheck source=/dev/null
  source "$ROOT/scripts/model-promote.sh"
  D="$T/d"; mkdir "$D"; P="$T/p.json"; echo '{"default":{"rate_limit_source":{}}}' > "$P"; CONFIG="$T/config.json"
  PROVIDER=gemini MODEL=gemini-3.9-flash INCUMBENT=gemini-3.8-flash ISSUE=41 TASKS='["triage","action"]' RETIREMENT='{}'
  select_chains
  [ "$GROUP" = gemini-3.9-flash ]
  [ "$(jq -c .chains "$D/chains.json")" = '{"triage":["gemini-3.9-flash","gemini-3.8-flash"],"action":["gemini-3.9-flash","gemini-3.8-flash"]}' ]
  mo_edit_config "$CONFIG" "$MODEL" "$PROVIDER" "$ENTRY" "$(jq -c .chains "$D/chains.json")" > "$T/new.json"
  [ "$(jq -c '.tasks.triage' "$T/new.json")" = '{"claude":["claude-a"],"gemini":["gemini-3.9-flash","gemini-3.8-flash"],"copilot":["openai/o4-mini"]}' ]
  [ "$(jq -c '.models["gemini-3.9-flash"] | [.provider, .status]' "$T/new.json")" = '["gemini","active"]' ]
  [ ! -s "$T/curl.log" ]
}

@test "queue: a provider whose list cannot be read holds back its own records only" {
  _model gemini-3.9-flash "December 20, 2026"
  _stubs
  rm "${T:?}/claude-page.json"
  # shellcheck source=/dev/null
  source "$ROOT/scripts/model-promote.sh"
  WORK="$T/w"; mkdir "$WORK"; P="$T/p.json"; CONFIG="$T/config.json"; REPO=o/r
  yq -o=json . "$ROOT/config/model-rollout-policy.yml" > "$P" 2>/dev/null || yq . "$ROOT/config/model-rollout-policy.yml" > "$P"
  jq -n 'def rec($n; $p; $m; $i): {number: $n, state: "open", labels: [{name: "model-onboarding"}, {name: "model-onboarding:queued"}],
      body: ("**Queued.**\n| Line | x |\n| Target tasks | x |\n| Incumbent | x |\n<!-- model-onboarding-record: " + ({provider: $p, model: $m, line: "flash", tasks: ["triage"], incumbent: $i} | tojson) + " -->")};
    [rec(41; "claude"; "claude-b"; "claude-a"), rec(42; "gemini"; "gemini-3.9-flash"; "gemini-3.6-flash")]' > "$T/issues.json"
  run run_queue
  [ "$status" -eq 1 ]
  [[ "$output" == *"claude model list could not be read"* ]]
  [[ "$output" == *"#42: start"* ]]
  ! grep -qE '^issue (edit|comment|close) 41' "$GH_LOG" || false
}

@test "watch: promoted Gemini records are watched, Copilot ones are not" {
  # shellcheck source=/dev/null
  source "$ROOT/scripts/model-watch.sh"
  watch_record() { jq -r .provider <<<"$1" >> "$T/watched"; }
  _stubs
  jq -n '["claude", "gemini", "copilot"] | to_entries | map({number: (.key + 1), state: "open", labels: [{name: "model-onboarding"}],
    body: ("<!-- model-onboarding-record: " + ({provider: .value, model: "m", line: "x", tasks: ["triage"], incumbent: "i"} | tojson) + " -->")})' > "$T/issues.json"
  export WATCH_SWITCH_VALUE=true MODEL_PROMOTE_PAT=pat
  run run_watch
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(xargs < "$T/watched")" = "claude gemini" ]
}

# ── Wiring ───────────────────────────────────────────────────────────────────

@test "workflow: the daily run covers every provider, and hands Gemini's list to the fallback job" {
  local w="$ROOT/.github/workflows/model-detection.yml"
  [[ "$(yq '.jobs.detect.steps[-1].env.MODEL_PROVIDERS' "$w")" == *"claude gemini copilot"* ]]
  [[ "$(yq '.jobs.detect.steps[-1].env.GEMINI_API_KEY' "$w")" == *secrets.GEMINI_API_KEY* ]]
  [[ "$(yq '.jobs.promote.steps[-1].env.GEMINI_API_KEY' "$w")" == *secrets.GEMINI_API_KEY* ]]
  [[ "$(yq '.jobs.detect.outputs.retiring_gemini' "$w")" == *steps.detect.outputs.retiring_gemini* ]]
  [[ "$(yq '.jobs.fallback.steps[-1].env.RETIRING_GEMINI' "$w")" == *needs.detect.outputs.retiring_gemini* ]]
}

@test "workflow: an A/B gets the Gemini keys only when it is a Gemini one" {
  local w="$ROOT/.github/workflows/model-ab.yml"
  ! grep -E '^ +(GEMINI|GOOGLE)_API_KEY' "$w" | grep -vF "inputs.provider == 'gemini' &&" || false
  grep -qF 'model-preflight.sh "$CANDIDATE" model-preflight.json "$AB_PROVIDER"' "$w"
}
