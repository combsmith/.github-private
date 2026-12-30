#!/usr/bin/env bats
# Tests for the provider-specific parts of model onboarding (#2131, epic #2113):
#   scripts/lib/model-provider.sh   the pure functions, for each provider
#   the stages that take a provider: detection, retirement, price, preflight, A/B, gates,
#   promotion, queue. `curl`, `gh` and `gemini` are stubbed; no network, no tokens
#
# The Claude behaviour of each stage is in that stage's own suite.
#
# Run with: bats tests/test_model_provider.bats

bats_require_minimum_version 1.5.0

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  WORKFLOW="$ROOT/.github/workflows/model-detection.yml"
  T="$BATS_TEST_TMPDIR"
  TODAY=2027-01-10
  # shellcheck source=/dev/null
  source "$ROOT/scripts/lib/model-retirement.sh"
  cat > "$T/config.json" <<'JSON'
{
  "models": {
    "claude-a-1": {"provider": "claude", "status": "active", "rate_limit_group": "a"},
    "gemini-3.8-flash": {"provider": "gemini", "status": "active", "rate_limit_group": "gemini-3.8-flash"},
    "gemini-3.1-pro-preview": {"provider": "gemini", "status": "preview", "rate_limit_group": "gemini-3.1-pro-preview"},
    "gemini-3.6-flash": {"provider": "gemini", "status": "active", "rate_limit_group": "gemini-3.6-flash"}
  },
  "tasks": {
    "triage": {"claude": ["claude-a-1"], "gemini": ["gemini-3.8-flash", "gemini-3.1-pro-preview"], "copilot": ["openai/o4-mini"]},
    "deep": {"claude": ["claude-a-1"], "gemini": ["gemini-3.1-pro-preview", "gemini-3.8-flash"], "copilot": ["openai/o4-mini"]}
  }
}
JSON
  : > "$T/list" ; : > "$T/table" ; : > "$T/old"
  _gemini gemini-3.8-flash "September 2, 2026"
  _gemini gemini-3.1-pro-preview "February 19, 2026"
  _gemini gemini-3.6-flash "July 21, 2026"
  echo '[]' > "$T/issues.json"
}

# _row <file> <id> <released> <shutdown> — a row in the layout of Google's page.
_row() {
  printf '<tr>\n<td>\n\n`%s`\n\n</td>\n<td>\n\n%s\n\n</td>\n<td>\n\n%s\n\n</td>\n<td></td>\n</tr>\n' "$2" "$3" "$4" >> "$1"
}
_listed() {
  jq -cn --arg n "models/$1" --arg m "${2:-generateContent}" '{name: $n, supportedGenerationMethods: [$m]}' >> "$T/list"
}
# _gemini <id> <released> [shutdown] — a model in the list and on the page.
_gemini() { _listed "$1"; _row "$T/table" "$1" "$2" "${3:-No shutdown date announced}"; }

_HEAD=$'<table>\n<thead>\n<tr>\n<th>\n\nModel\n\n</th>\n<th>\n\nRelease date\n\n</th>\n<th>\n\nShutdown date\n\n</th>\n<th>\n\nRecommended replacement\n\n</th>\n</tr>\n</thead>\n<tbody>'
_dates_page() {
  printf '# Gemini deprecations\n\n## Gemini 3 models {#g3}\n\n%s\n' "$_HEAD"; cat "$T/table"
  printf '</tbody>\n</table>\n\n### Deprecated models {#g3-deprecated}\n\n%s\n' "$_HEAD"; cat "$T/old"
  printf '</tbody>\n</table>\n'
}
_list_page() { jq -s '{models: .}' "$T/list"; }
_models() {
  _dates_page | mv_dates_gemini > "$T/dates.json" || return 1
  _list_page | mv_normalize_gemini "$T/dates.json" "$TODAY" > "$T/models.json"
}
_detect() { _models && md_detect gemini "$T/config.json" "$T/models.json"; }
_is() { jq -e "$1" <<<"${2:-$output}" >/dev/null || { echo "not true: $1 in ${2:-$output}"; return 1; }; }

# ── Facts per provider ───────────────────────────────────────────────────────

@test "facts: each provider has its own variables, price glob and catalog status" {
  [ "$(mv_override_var claude) $(mv_override_var gemini)" = "AI_MODELS_CLAUDE AI_MODELS_GEMINI" ]
  [ "$(mv_triage_chain_var claude) $(mv_triage_chain_var gemini)" = "CLAUDE_TRIAGE_MODEL_CHAIN GEMINI_FLASH_MODEL_CHAIN" ]
  [ "$(mv_price_glob claude-a-1-20270101)" = "claude-a-1*" ]
  [ "$(mv_price_glob gemini-4-flash)" = "gemini-4-flash" ]
  [ "$(mv_catalog_status gemini gemini-4-pro-preview)" = preview ]
  [ "$(mv_catalog_status gemini gemini-4-flash)" = active ]
  [ "$(mv_catalog_status claude claude-a-1)" = active ]
  mv_has_shadow claude
  run ! mv_has_shadow gemini
  run ! mv_known copilot
  run ! mv_triage_chain_var copilot
}

@test "facts: the variable named for Gemini is the one that pins its triage model" {
  run env GEMINI_FLASH_MODEL_CHAIN=gemini-x bash -c 'source "$1"; ai_models_gemini_chain triage' _ "$ROOT/scripts/lib/engine-models.sh"
  [ "$output" = gemini-x ]
}

@test "quota: a Gemini model without a cap above 0 is blocked, and Claude never is" {
  printf '# caps\n1\tgemini-a\tpaid\t5\t100\t20\n1\tgemini-b\tpaid\t0\t0\t0\n1\tgemini-c\tpaid\tunknown\tunknown\tunknown\nsetting\tx\ty\n' > "$T/caps"
  [ -z "$(mv_quota_block gemini "$T/caps" gemini-a)" ]
  [[ "$(mv_quota_block gemini "$T/caps" gemini-a gemini-b)" == "gemini-b may not be called"* ]]
  [[ "$(mv_quota_block gemini "$T/caps" gemini-c)" == "gemini-c may not be called"* ]]
  [[ "$(mv_quota_block gemini "$T/caps" gemini-new gemini-a)" == "gemini-new has no row"* ]]
  [ -z "$(mv_quota_block claude "$T/caps" claude-new)" ]
  run ! mv_quota_block gemini "$T/none" gemini-a
}

@test "quota: rows are globs, the most specific one of a key counts, and none is no cap" {
  printf '1\tgemini-9*\tpaid\t5\tnone\t20\n1\tgemini-9-pro\tpaid\t0\t0\t0\n' > "$T/caps"
  [ -z "$(mv_quota_block gemini "$T/caps" gemini-9-flash)" ]
  [[ "$(mv_quota_block gemini "$T/caps" gemini-9-pro)" == "gemini-9-pro may not be called"* ]]
  [[ "$(mv_quota_block gemini "$T/caps" gemini-8)" == "gemini-8 has no row"* ]]
  # another key may still call it
  printf '2\tgemini-9-pro\tpaid\tnone\tnone\tnone\n' >> "$T/caps"
  [ -z "$(mv_quota_block gemini "$T/caps" gemini-9-pro)" ]
}

@test "A/B: a model of the other provider is refused before anything is paid for" {
  local pair
  for pair in "claude gemini-x claude-y" "claude claude-x gemini-y" "gemini claude-x gemini-y"; do
    read -r p c i <<<"$pair"
    run bash "$ROOT/scripts/evals/model-ab-dispatch.sh" --validate-only --provider "$p" --candidate "$c" --incumbent "$i" --sets triage
    echo "$pair: $output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--provider $p "* ]]
  done
}

# ── Gemini: the list and the dates page ──────────────────────────────────────

@test "dates: a date, none, N/A, the deprecated section and unreadable text are told apart" {
  _row "$T/table" gemini-d "May 7, 2026" "May 7, 2027"
  _row "$T/table" gemini-n "May 19, 2026" "N/A"
  _row "$T/table" gemini-u "May 19, 2026" "Soon"
  _row "$T/old" gemini-o "" "No shutdown date announced"
  run mv_dates_gemini < <(_dates_page)
  [ "$status" -eq 0 ]
  _is '.["gemini-3.8-flash"] == {released: 1788307200, state: "none", retires: null}'
  _is '.["gemini-d"] | .state == "date" and .retires == "2027-05-07"'
  _is '[.["gemini-n", "gemini-u", "gemini-o"].state] == ["deprecated", "unreadable", "deprecated"]'
}

@test "dates: two rows that disagree are unreadable, and a page without the table fails" {
  _row "$T/old" gemini-3.6-flash "July 21, 2026" "May 7, 2027"
  run mv_dates_gemini < <(_dates_page)
  _is '.["gemini-3.6-flash"].state == "unreadable"'
  run ! mv_dates_gemini <<<"# Gemini deprecations"
  run ! mv_dates_gemini < <(_dates_page | sed 's/Shutdown date/End of life/')
}

@test "normalise: the line comes from the id, and only text models are kept" {
  _gemini gemini-4-carbon "January 2, 2027"
  _gemini gemini-3.5-flash-lite "July 21, 2026"
  _gemini gemini-4-flash-preview-01-2027 "January 2, 2027"
  _gemini gemini-3.8-flash-tts "September 22, 2026"
  _gemini gemini-4-live "December 2, 2026"
  _listed gemini-flash-latest; _listed gemma-4; _listed gemini-embedding-2 embedContent
  _models
  _is '[.[] | {(.id): .line}] | add == {"gemini-3.1-pro-preview": "pro", "gemini-3.5-flash-lite": "flash-lite", "gemini-3.6-flash": "flash",
    "gemini-3.8-flash": "flash", "gemini-4-carbon": "carbon", "gemini-4-flash-preview-01-2027": "flash"}' "$(cat "$T/models.json")"
}

@test "normalise: a damaged list, an unsafe name and an empty list fail" {
  echo '{}' > "$T/dates.json"
  run ! mv_normalize_gemini "$T/dates.json" "$TODAY" <<<'{"error": {"code": 403}}'
  run ! mv_normalize_gemini "$T/dates.json" "$TODAY" <<<'{"models": [{"name": "models/x y", "supportedGenerationMethods": ["generateContent"]}]}'
  run ! mv_normalize_gemini "$T/dates.json" "$TODAY" <<<'{"models": []}'
}

@test "detect: a newer Flash targets the Gemini tasks its line runs, and Claude's are left alone" {
  _gemini gemini-4-flash "January 2, 2027"
  run _detect
  [ "$status" -eq 0 ]
  _is '.candidates == [{provider: "gemini", model: "gemini-4-flash", line: "flash", tasks: ["triage"], incumbent: "gemini-3.8-flash", forced: false}]'
  _is '.errors == []'
}

@test "detect: nothing new, and a line no task runs waits for a maintainer" {
  run _detect
  _is '.candidates == [] and .errors == []'
  _gemini gemini-4-carbon "January 2, 2027"
  run _detect
  _is '.candidates | length == 1 and .[0].line == "carbon" and .[0].tasks == [] and .[0].incumbent == null'
}

@test "detect: a model the dates page does not describe is noted; as a current model it is an error" {
  _listed gemini-4-flash
  run _detect
  _is '.candidates == [] and (.notes | length == 1 and (.[0] | contains("gemini-4-flash")))'
  jq '.tasks.triage.gemini[0] = "gemini-4-flash" | .models["gemini-4-flash"] = {}' "$T/config.json" > "$T/c" && mv "$T/c" "$T/config.json"
  run _detect
  _is '.errors | length == 1 and (.[0] | contains("gemini-4-flash"))'
}

# ── Gemini: retirement ───────────────────────────────────────────────────────

# _sed_date <id> <shutdown> — the page announces an end for a model already on it.
_announce() {
  python3 - "$T/table" "$1" "$2" <<'PY'
import re, sys
path, model, end = sys.argv[1:]
text = open(path).read()
new = re.sub(r"(`%s`\n\n</td>\n<td>\n\n[^\n]*\n\n</td>\n<td>\n\n)[^\n]*" % re.escape(model), lambda m: m.group(1) + end, text)
assert new != text
open(path, "w").write(new)
PY
}
_retiring() { _models && mr_retiring gemini "$T/config.json" "$T/models.json"; }
_plan() {
  _models && md_detect gemini "$T/config.json" "$T/models.json" > "$T/detected.json" \
    && mr_retiring gemini "$T/config.json" "$T/models.json" > "$T/retiring.json" \
    && mr_plan gemini "$TODAY" 30 "$T/retiring.json" "$T/models.json" "$T/detected.json"
}

@test "retirement: a retiring current Gemini model starts its successor, with the same pause reasons" {
  _gemini gemini-4-flash "January 2, 2027"
  _announce gemini-3.8-flash "June 1, 2027"
  run _plan
  _is '.candidates | length == 1 and .[0].model == "gemini-4-flash" and .[0].retirement.deadline == "2027-06-01" and .[0].retirement.pause == null'
  _announce gemini-3.8-flash "January 20, 2027"
  run _plan
  _is '.candidates[0].retirement.pause == "retirement_deadline_too_close"'
  _announce gemini-3.1-pro-preview "June 1, 2027"
  run _plan
  _is '.orphans | length == 1 and .[0].model == "gemini-3.1-pro-preview" and .[0].retirement.pause == "retirement_without_successor"'
}

@test "retirement: a retiring Gemini fallback is replaced in the Gemini chains only" {
  _announce gemini-3.8-flash "June 1, 2027"
  jq '.tasks.triage.gemini = ["gemini-3.6-flash", "gemini-3.1-pro-preview"]' "$T/config.json" > "$T/c" && mv "$T/c" "$T/config.json"
  _retiring > "$T/retiring.json"
  _is '.retiring | length == 1 and .[0].fallback == ["deep"] and .[0].deadline == "2027-06-01"' "$(cat "$T/retiring.json")"
  jq '.retiring' "$T/retiring.json" > "$T/handed.json"
  run mr_fallbacks gemini "$T/config.json" "$T/handed.json"
  _is '.[0].chains == {deep: ["gemini-3.1-pro-preview", "gemini-3.6-flash"]} and .[0].stops == []'
}

@test "retirement: without a readable row a model is not watched, and is never the replacement" {
  _row "$T/old" gemini-3.8-flash "September 2, 2026" "Soon"
  run _retiring
  _is '.retiring == [] and .unwatched == ["gemini-3.8-flash"] and (.unlisted | index("gemini-3.8-flash"))'
  # Claude's list carries the dates itself, so nothing there is unwatched.
  echo '[{"id": "claude-a-1", "line": "a", "lifecycle": "active", "released": 1, "retiring": false, "retires": null}]' > "$T/models.json"
  run mr_retiring claude "$T/config.json" "$T/models.json"
  _is '.unwatched == [] and .unlisted == []'
}

# ── The detection script ─────────────────────────────────────────────────────

_stubs() {
  mkdir -p "$T/bin"
  export T CURL_LOG="$T/curl.log" GH_LOG="$T/gh.log"
  : > "$CURL_LOG"; : > "$GH_LOG"; echo 200 > "$T/http"; echo 200 > "$T/http-dates"
  _dates_page > "$T/dates.md"; _list_page > "$T/list1.json"
  cat > "$T/bin/curl" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$CURL_LOG"
out="" src="" code="$T/http"
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    -H) case "$2" in @*) cat "${2#@}" >> "$T/headers" ;; esac; shift ;;
    *deprecations*) src="$T/dates.md" code="$T/http-dates" ;;
    *pageToken=*) src="$T/list2.json" ;;
    *generativelanguage*) src="$T/list1.json" ;;
    *pricing*) src="$T/pricing.md" ;;
  esac
  shift
done
cp "$src" "$out"; cat "$code"
SH
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
case "$1 $2" in
  "api "*) jq -c '[.]' "$T/issues.json" ;;
  "issue create") while [ $# -gt 0 ]; do [ "$1" != --body-file ] || cat "$2" >> "$T/bodies"; shift; done; echo https://github.com/o/r/issues/77 ;;
esac
SH
  chmod +x "$T/bin/curl" "$T/bin/gh"
  export PATH="$T/bin:$PATH" AI_ENGINES_CONFIG="$T/config.json" GITHUB_REPOSITORY=o/r GITHUB_STEP_SUMMARY="$T/summary.md" \
    GITHUB_OUTPUT="$T/output" GOOGLE_API_KEY=g-test-key KILL_SWITCH_VALUE="" MODEL_ID="" INCUMBENT="" AI_MODELS_GEMINI="" \
    AI_MODELS_CLAUDE="" MODEL_DETECTION_TODAY="$TODAY"
  unset ANTHROPIC_API_KEY
}

@test "script: a new Gemini model gets a record like Claude's, without the Claude key" {
  _gemini gemini-4-flash "January 2, 2027"
  _stubs
  AI_MODELS_GEMINI="triage=gemini-x" run bash "$ROOT/scripts/model-detection.sh" detect gemini
  [ "$status" -eq 0 ]
  grep -q '^issue create .*Model onboarding: gemini-4-flash' "$GH_LOG"
  grep -qF '"provider":"gemini","model":"gemini-4-flash"' "$T/bodies"
  grep -qF 'AI_MODELS_GEMINI' "$T/bodies"
  grep -qi 'x-goog-api-key: g-test-key' "$T/headers"
  run ! grep -q 'g-test-key' "$CURL_LOG"
  run ! grep -q 'anthropic' "$CURL_LOG"
}

@test "script: every page of the Gemini list is read, and a token that does not move fails" {
  _stubs
  jq '.nextPageToken = "p2"' "$T/list1.json" > "$T/l" && mv "$T/l" "$T/list1.json"
  echo '{"models": [{"name": "models/gemini-4-flash", "supportedGenerationMethods": ["generateContent"]}]}' > "$T/list2.json"
  run bash "$ROOT/scripts/model-detection.sh" models gemini
  [ "$status" -eq 0 ]
  _is 'any(.[]; .id == "gemini-4-flash") and any(.[]; .id == "gemini-3.8-flash")'
  jq '.nextPageToken = "p2"' "$T/list2.json" > "$T/l" && mv "$T/l" "$T/list2.json"
  run bash "$ROOT/scripts/model-detection.sh" models gemini
  [ "$status" -ne 0 ]
}

@test "script: a missing key, a refused list and an unreadable dates page fail, and never say nothing is new" {
  _stubs
  echo 403 > "$T/http"
  run bash "$ROOT/scripts/model-detection.sh" detect gemini
  [ "$status" -ne 0 ]
  [[ "$output" == *"GOOGLE_API_KEY"* && "$output" != *"No new models"* ]]
  echo 200 > "$T/http"; echo 404 > "$T/http-dates"
  run bash "$ROOT/scripts/model-detection.sh" detect gemini
  [ "$status" -ne 0 ]
  [[ "$output" != *"No new models"* && "$output" != *"retirement date."* ]]
  unset GOOGLE_API_KEY; : > "$CURL_LOG"
  run bash "$ROOT/scripts/model-detection.sh" detect gemini
  [ "$status" -ne 0 ]
  [ ! -s "$CURL_LOG" ]
}

@test "script: an unwatched fallback is reported, and the run does not say that nothing retires" {
  jq '.tasks.triage.gemini[1] = "gemini-3.6-flash"' "$T/config.json" > "$T/c" && mv "$T/c" "$T/config.json"
  _row "$T/old" gemini-3.6-flash "July 21, 2026" "Soon"
  _stubs
  run bash "$ROOT/scripts/model-detection.sh" detect gemini
  [ "$status" -eq 0 ]
  [[ "$output" == *'Not watched for retirement: `gemini-3.6-flash`'* ]]
  [[ "$output" != *"No configured model has a retirement date"* ]]
  grep -qF '{"model":"gemini-3.6-flash","unlisted":true}' "$T/output"
}

@test "script: Copilot is off, and says why and what is not watched, without a call" {
  _stubs
  run bash "$ROOT/scripts/model-detection.sh" detect copilot
  [ "$status" -eq 0 ]
  [[ "$output" == *"$(yq -r .detection.disabled.copilot "$ROOT/config/model-rollout-policy.yml")"* ]]
  [[ "$output" == *'Not watched for retirement: `openai/o4-mini`'* ]]
  [[ "$output" != *"No new models"* && "$output" != *"No configured model"* ]]
  [ ! -s "$CURL_LOG" ] && [ ! -s "$GH_LOG" ]
  run bash "$ROOT/scripts/model-detection.sh" detect other
  [ "$status" -ne 0 ]
}

@test "workflow: each provider's step holds its own key only, and the lists reach the fallback job" {
  step() { yq ".jobs.detect.steps[] | select(.id == \"$1\")" "$WORKFLOW"; }
  [ "$(step gemini | yq .run)" = 'bash scripts/model-detection.sh detect gemini' ]
  [ "$(step gemini | yq .env.GOOGLE_API_KEY)" = '${{ secrets.GOOGLE_API_KEY }}' ]
  [ "$(step gemini | yq '.env | has("ANTHROPIC_API_KEY")')" = false ]
  [ "$(step detect | yq '.env | has("GOOGLE_API_KEY")')" = false ]
  [[ "$(step gemini | yq .if)" == *'!cancelled()'* ]]
  [ "$(yq .jobs.detect.outputs.retiring_gemini "$WORKFLOW")" = '${{ steps.gemini.outputs.retiring }}' ]
  [ "$(yq '.jobs.fallback.steps[] | select(.run == "bash scripts/model-fallback-pr.sh open gemini") | .env.RETIRING' "$WORKFLOW")" = '${{ needs.detect.outputs.retiring_gemini }}' ]
  [ "$(yq '[.jobs.detect.steps[] | select(.run == "bash scripts/model-detection.sh detect copilot")] | length' "$WORKFLOW")" -eq 1 ]
}

# ── Price ────────────────────────────────────────────────────────────────────

# _prices <id> <input> <cached> <output> — a section in the layout of Google's page.
_prices() {
  cat <<MD

## Some name {#$1}

*[\`$1\`](/docs/models/$1)*

Standard

<table>
<thead>
<tr>
<th>

Feature

</th>
<th>

Free Tier

</th>
<th>

Paid Tier, per 1M tokens in USD

</th>
</tr>
</thead>
<tbody>
<tr>
<th>

Input price

</th>
<th>

Free of charge

</th>
<th>

$2

</th>
</tr>
<tr>
<td>

Output price (including thinking tokens)

</td>
<td>

Free of charge

</td>
<td>

$4

</td>
</tr>
<tr>
<td>

Context caching price

</td>
<td>

Free of charge

</td>
<td>

$3

</td>
</tr>
</tbody>
</table>

Batch

<table>
<tr>
<td>Input price</td>
<td>x</td>
<td>\$0.01</td>
</tr>
</table>
MD
}

@test "price: the standard paid rates, without storage, audio or the batch table" {
  { printf '# Pricing\n'; _prices gemini-a '$0.25 (text / image / video)
$0.5 (audio)' '$0.025 (text / image / video)
$0.05 (audio)
$1.00 / 1,000,000 tokens per hour (storage price)' '$1.50'
    _prices gemini-b '$4.00' '$0.20
Implicit caching only (explicit caching is not supported).' '$20'; } > "$T/pricing.md"
  run mv_rates_gemini "$TODAY" < "$T/pricing.md"
  _is '. == [{stem: "gemini-a", over: 0, upto: null, readable: true, input: "0.25", cache_read: "0.025", cache_write: "0.25", output: "1.50"},
             {stem: "gemini-b", over: 0, upto: null, readable: true, input: "4.00", cache_read: "0.20", cache_write: "4.00", output: "20.00"}]'
}

@test "price: tiers by prompt size, and a dated price that depends on today" {
  source "$ROOT/scripts/lib/model-price-pr.sh"
  { printf '# Pricing\n'
    _prices gemini-t '$2.00, prompts <= 200k tokens
$4.00, prompts > 200k tokens' '$0.20, prompts <= 200k tokens
$0.40, prompts > 200k
$4.50 / 1,000,000 tokens per hour (storage price)' '$12.00, prompts <= 200k tokens
$18.00, prompts > 200k'
    _prices gemini-d '$0.75 through December 31, 2026.
$1.50 starting January 1, 2027.' '$0.075 through December 31, 2026.
$0.15 starting January 1, 2027.
$0.50 / 1,000,000 tokens per hour (storage price) through December 31, 2026.
$1.00 / 1,000,000 tokens per hour (storage price) starting January 1, 2027.' '$3.75 through December 31, 2026.
$7.50 starting January 1, 2027.'; } > "$T/pricing.md"
  mv_rates_gemini 2026-12-31 < "$T/pricing.md" > "$T/before.json"
  mv_rates_gemini 2027-01-01 < "$T/pricing.md" > "$T/after.json"
  mpp_tiers gemini-t "$T/after.json" > "$T/tiers.json"
  run mpp_rows gemini-t 2027-01-10 "$T/tiers.json"
  [ "$output" = $'gemini-t\t2027-01-10\t2.00\t0.20\t2.00\t12.00\ngemini-t\t2027-01-10\t4.00\t0.40\t4.00\t18.00\t200000' ]
  _is '.[0].input == "0.75" and .[0].output == "3.75"' "$(mpp_tiers gemini-d "$T/before.json")"
  _is '.[0].input == "1.50" and .[0].cache_read == "0.15" and .[0].output == "7.50"' "$(mpp_tiers gemini-d "$T/after.json")"
}

@test "price: tiers whose bounds leave a gap or an overlap are unreadable" {
  source "$ROOT/scripts/lib/model-price-pr.sh"
  { printf '# Pricing\n'; _prices gemini-g '$2.00, prompts <= 100k tokens
$4.00, prompts > 200k tokens' '$0.20, prompts <= 100k tokens
$0.40, prompts > 200k tokens' '$12.00, prompts <= 100k tokens
$18.00, prompts > 200k tokens'; } | mv_rates_gemini "$TODAY" > "$T/rates.json"
  run ! mpp_tiers gemini-g "$T/rates.json"
}

@test "price: unknown text is unreadable, not a price; a page without a table fails" {
  source "$ROOT/scripts/lib/model-price-pr.sh"
  { printf '# Pricing\n'; _prices gemini-a '$1.00 on weekdays' '$0.10' '$2.00'; } | mv_rates_gemini "$TODAY" > "$T/rates.json"
  run ! mpp_tiers gemini-a "$T/rates.json"
  [ "$(mpp_tiers gemini-other "$T/rates.json")" = "[]" ]
  run ! mv_rates_gemini "$TODAY" <<<"# Pricing"
}

@test "price: a Gemini row is exact, and a wildcard of its family does not count as its own" {
  source "$ROOT/scripts/lib/model-price-pr.sh"
  printf '*gemini*flash*\t2025-01-01\t0.50\t0.05\t0.50\t2.00\ngemini-4-flash\t2027-01-01\t1\t1\t1\t1\n' > "$T/table.tsv"
  mpp_has_row "$T/table.tsv" gemini-4-flash "$TODAY"
  run ! mpp_has_row "$T/table.tsv" gemini-4-flash-lite "$TODAY"
}

@test "price: the Gemini models in service have rows of their own" {
  source "$ROOT/scripts/lib/model-price-pr.sh"
  while IFS= read -r m; do
    mpp_has_row "$ROOT/scripts/lib/model-pricing.tsv" "$m" 2027-01-01 || { echo "no row: $m"; return 1; }
  done < <(jq -r '[.tasks[].gemini[]?] | unique[]' "$ROOT/config/ai-engines.json")
  [ "$(price_for gemini-3.8-flash 2026-12-31)" = "0.75 0.075 0.75 3.75" ]
  [ "$(price_for gemini-3.8-flash 2027-01-01)" = "1.50 0.15 1.50 7.50" ]
  [ "$(price_for gemini-3.1-pro-preview 2027-01-01 200000)" = "2.00 0.20 2.00 12.00" ]
  [ "$(price_for gemini-3.1-pro-preview 2027-01-01 200001)" = "4.00 0.40 4.00 18.00" ]
}

# ── Preflight ────────────────────────────────────────────────────────────────

_gemini_cli() {
  mkdir -p "$T/bin"
  export CALLS="$T/calls" PATH="$T/bin:$PATH"
  : > "$CALLS"
  cat > "$T/bin/gemini" <<'SH'
#!/usr/bin/env bash
in="$(cat)"
echo "gemini $*" >> "$CALLS"
if [ -n "${GEMINI_FAILS:-}" ]; then echo "$GEMINI_FAILS" >&2; exit 1; fi
case "$in" in *"Pre-fetched PR context"*) echo '{"escalate":false,"risk":"LOW","reason":"typo"}' ;; *) echo pong ;; esac
SH
  cat > "$T/bin/claude" <<'SH'
#!/usr/bin/env bash
echo "claude $*" >> "$CALLS"; exit 1
SH
  cat > "$T/bin/curl" <<'SH'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do [ "$1" != -o ] || out="$2"; shift; done
printf '%s' "${RECORD:-{\"name\":\"models/gemini-4-flash\",\"supportedGenerationMethods\":[\"generateContent\"]\}}" > "$out"; echo 200
SH
  chmod +x "$T/bin/"*
  export GEMINI_API_KEY=g GOOGLE_API_KEY=g GITHUB_STEP_SUMMARY="$T/summary.md" PROBE_TIMEOUT_SECS=20
  export GEMINI_QUOTA_CAPS="$T/caps"
  printf '1\tgemini-4-flash\tpaid\t50\t1000000\t500\n' > "$T/caps"
  unset ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN GITHUB_OUTPUT AI_ENGINES REVIEW_ENGINE GOOGLE_API_KEY_2 GOOGLE_API_KEY_3 GOOGLE_API_KEY_4
}
_preflight() { bash "$ROOT/scripts/model-preflight.sh" gemini-4-flash "$T/report.json" gemini > "$T/pf.log" 2>&1; }

@test "preflight: a Gemini candidate answers through the engine, and Claude is not called" {
  source "$ROOT/scripts/lib/model-promote.sh"
  _gemini_cli
  _preflight
  _is '.overall == "pass" and .checks.liveness.status == "PASS" and .checks.triage.decision.escalate == false' "$(cat "$T/report.json")"
  _is '.checks.effort.high.status == "NOT_USED" and .checks.headroom.status == "NOT_USED"' "$(cat "$T/report.json")"
  _is '.status == "pass"' "$(mo_preflight_stage gemini-4-flash "$T/report.json")"
  run ! grep '^claude' "$CALLS"
  run ! grep -v -- '--model gemini-4-flash' "$CALLS"
}

@test "preflight: a throttle or a bad key says nothing about the model, a rejection does" {
  _gemini_cli
  GEMINI_FAILS="RESOURCE_EXHAUSTED: 429" _preflight
  _is '.overall == "inconclusive" and .checks.liveness == {status: "INCONCLUSIVE", reason: "rate_limit"}' "$(cat "$T/report.json")"
  GEMINI_FAILS="API key not valid. Please pass a valid API key." _preflight
  _is '.overall == "inconclusive" and .checks.liveness.reason == "credential"' "$(cat "$T/report.json")"
  GEMINI_FAILS="models/gemini-4-flash is not found (404)" _preflight
  _is '.overall == "fail" and .checks.liveness.status == "FAIL"' "$(cat "$T/report.json")"
  RECORD='{"name":"models/gemini-4-flash","supportedGenerationMethods":["embedContent"]}' _preflight
  _is '.overall == "fail" and .checks.compatibility.status == "MISMATCH"' "$(cat "$T/report.json")"
}

@test "preflight: a model whose cap is 0 on every key is never called, also not by hand" {
  _gemini_cli
  printf '1\tgemini-4-flash\tpaid\t0\t0\t0\n' > "$T/caps"
  _preflight
  [ ! -s "$CALLS" ]
  _is '.overall == "inconclusive" and .checks.liveness.status == "INCONCLUSIVE"' "$(cat "$T/report.json")"
}

# ── A/B ──────────────────────────────────────────────────────────────────────

@test "A/B: a Gemini arm pins Gemini alone, and the judge stays the fixed Claude model" {
  mkdir -p "$T/evals/triage/holdout" "$T/evals/deep-review/holdout"
  echo '{"id": "a", "input": "x", "expected": {"escalate": false, "risk": "LOW"}}' > "$T/evals/triage/holdout/cases.jsonl"
  echo '{"mode": "llm-judge", "judge_prompt": "judge.md", "pass_threshold": 0.7}' > "$T/evals/deep-review/scorer.json"
  echo judge > "$T/evals/judge.md"
  cp "$T/evals/triage/holdout/cases.jsonl" "$T/evals/deep-review/holdout/cases.jsonl"
  export SEEN="$T/seen" JUDGED="$T/judged"
  cat > "$T/gen" <<'SH'
#!/usr/bin/env bash
echo "$REVIEW_ENGINE $AI_ENGINES ${GEMINI_FLASH_MODEL_CHAIN:-}" >> "$SEEN"
echo '{"escalate": false, "risk": "LOW"}'
SH
  cat > "$T/judge" <<'SH'
#!/usr/bin/env bash
echo "$REVIEW_ENGINE $AI_ENGINES $CLAUDE_TRIAGE_MODEL_CHAIN" >> "$JUDGED"
echo '{"score": 1, "reason": "ok"}'
SH
  chmod +x "$T/gen" "$T/judge"
  EVALS_DIR="$T/evals" EVAL_ENGINE_CMD="$T/gen" EVAL_JUDGE_CMD="$T/judge" AB_JUDGE_MODEL=the-judge \
    run --separate-stderr bash "$ROOT/scripts/evals/model-ab-dispatch.sh" --provider gemini --candidate gemini-new --incumbent gemini-old --sets "triage deep-review"
  [ "$status" -eq 0 ]
  _is '.verdict == "accept"'
  [ "$(sort -u "$SEEN")" = $'gemini gemini gemini-new\ngemini gemini gemini-old' ]
  [ "$(sort -u "$JUDGED")" = "claude claude the-judge" ]
  # called directly with an effort: Gemini gets none, so the evidence names none
  AB_PROVIDER=gemini AB_CANDIDATE_EFFORT=high AB_INCUMBENT_EFFORT=low EVALS_DIR="$T/evals" EVAL_ENGINE_CMD="$T/gen" EVAL_JUDGE_CMD="$T/judge" AB_JUDGE_MODEL=the-judge \
    run --separate-stderr bash "$ROOT/scripts/evals/model-ab.sh" gemini-new gemini-old triage
  [ "$status" -eq 0 ]
  _is '.candidate_effort == null and .incumbent_effort == null'
}

@test "A/B: a provider that the engine config turns off is refused before any arm runs" {
  mkdir -p "$T/evals/triage/holdout"
  echo '{"id": "a", "input": "x", "expected": {"escalate": false, "risk": "LOW"}}' > "$T/evals/triage/holdout/cases.jsonl"
  export SEEN="$T/seen"
  printf '#!/usr/bin/env bash\necho ran >> "$SEEN"\necho %s\n' "'{\"escalate\": false, \"risk\": \"LOW\"}'" > "$T/gen"
  chmod +x "$T/gen"
  jq '.providers.gemini.enabled = false' "$ROOT/config/ai-engines.json" > "$T/engines.json"
  AI_ENGINES_CONFIG="$T/engines.json" AB_PROVIDER=gemini EVALS_DIR="$T/evals" EVAL_ENGINE_CMD="$T/gen" \
    run bash "$ROOT/scripts/evals/model-ab.sh" gemini-new gemini-old triage
  [ "$status" -eq 2 ]
  [[ "$output" == *"provider 'gemini' is not enabled"* ]]
  [ ! -e "$SEEN" ]
}

@test "A/B: a model of another provider, an effort for Gemini and an unknown provider are refused" {
  local d="$ROOT/scripts/evals/model-ab-dispatch.sh"
  run bash "$d" --validate-only --provider gemini --candidate claude-a --incumbent gemini-b --sets triage
  [ "$status" -eq 2 ]
  run bash "$d" --validate-only --provider gemini --candidate gemini-a --incumbent gemini-b --candidate-effort high --sets triage
  [ "$status" -eq 2 ]
  run bash "$d" --validate-only --provider copilot --candidate a --incumbent b --sets triage
  [ "$status" -eq 2 ]
  run bash "$d" --validate-only --provider gemini --candidate gemini-a --incumbent gemini-b --sets triage
  [ "$status" -eq 0 ]
}

@test "A/B workflow: only a Gemini run gets the Gemini key and client" {
  local w="$ROOT/.github/workflows/model-ab.yml"
  [ "$(yq '.on.workflow_dispatch.inputs.provider.default' "$w")" = claude ]
  [ "$(yq '.jobs.model-ab.steps[] | select(.name == "Install Gemini CLI") | .if' "$w")" = "inputs.provider == 'gemini'" ]
  while IFS= read -r v; do
    [[ "$v" == '${{ inputs.provider == '"'gemini'"' && secrets.GOOGLE_API_KEY'*" || '' }}" ]] || { echo "$v"; return 1; }
  done < <(yq '.jobs.model-ab.env | with_entries(select(.key | test("GOOGLE_API_KEY|GEMINI_API_KEY"))) | .[]' "$w")
  grep -qF 'GOOGLE_API_KEY' "$w"
}

# ── Gates ────────────────────────────────────────────────────────────────────

# _next <jq edit> — the next action of a Gemini triage record with no history, edited.
_next() {
  source "$ROOT/scripts/lib/model-gates.sh"
  jq -n '{incumbent: "i", paused: false, routing: true, has_shadow: false, quota_block: "", cap: 25, max_infra_retries: 2, max_insufficient_windows: 2,
      live_spend_usd: 0, today: "2027-01-10", plan: [{effort: "", tasks: ["triage"], sets: ["triage"]}], events: []}' \
    | jq "def pass: [{step: \"ab-dispatch\", request: \"a\", incumbent: \"i\"}, {step: \"ab-result\", request: \"a\", incumbent: \"i\", result: \"pass\", effort: \"\", sets: [\"triage\"]}]; $1" \
    | mg_next | jq -c '[.action, .trigger]'
}

@test "gates: the quota caps are checked before the A/B is paid for" {
  [ "$(_next '.')" = '["ab-dispatch",null]' ]
  [ "$(_next '.quota_block = "gemini-x has no row"')" = '["pause","provider_cannot_be_evaluated"]' ]
  # a lifted pause does not lift the caps
  [ "$(_next '.quota_block = "x" | .events = [{step: "pause", trigger: "provider_cannot_be_evaluated", incumbent: "i"}]')" = '["pause","provider_cannot_be_evaluated"]' ]
}

@test "gates: a routing tier without a shadow waits for a person, who can accept the A/B alone" {
  [ "$(_next '.events = pass')" = '["pause","provider_cannot_be_evaluated"]' ]
  [ "$(_next '.events = pass + [{step: "pause", trigger: "provider_cannot_be_evaluated", about: "shadow", incumbent: "i"}]')" = '["done",null]' ]
  # a pause for another reason, or against another incumbent, accepts nothing
  [ "$(_next '.events = pass + [{step: "pause", trigger: "budget_exhausted", incumbent: "i"}]')" = '["pause","provider_cannot_be_evaluated"]' ]
  [ "$(_next '.events = pass + [{step: "pause", trigger: "provider_cannot_be_evaluated", about: "shadow", incumbent: "other"}]')" = '["pause","provider_cannot_be_evaluated"]' ]
  # Claude, and a Gemini rollout that routes nothing
  [ "$(_next '.has_shadow = true | .events = pass')" = '["shadow-start",null]' ]
  [ "$(_next '.routing = false | .events = pass')" = '["done",null]' ]
}

@test "gates: Gemini has one A/B for all efforts, Claude one per effort" {
  source "$ROOT/scripts/lib/model-gates.sh"
  yq -o=json . "$ROOT/config/model-rollout-policy.yml" > "$T/policy.json"
  _is 'map(.effort) == ["", "high"]' "$(mg_plan "$T/policy.json" '["triage","deep"]')"
  _is 'length == 1 and .[0].effort == "" and .[0].sets == ["triage", "deep-review"]' "$(mg_plan "$T/policy.json" '["triage","deep"]' gemini)"
}

# ── Promotion, queue and watch ───────────────────────────────────────────────

@test "promotion: a Gemini model has its own rate-limit group, when the page still says so" {
  source "$ROOT/scripts/lib/model-promote.sh"
  local page=$'Limits vary depending on the specific model being used, and some limits only\napply to specific models.'
  [ "$(mo_rate_group "$T/config.json" gemini-4-flash gemini <<<"$page")" = gemini-4-flash ]
  run ! mo_rate_group "$T/config.json" gemini-4-flash gemini <<<"All models share one limit."
  jq '.models["gemini-3.6-flash"].rate_limit_group = "gemini-4-flash"' "$T/config.json" > "$T/c"
  run ! mo_rate_group "$T/c" gemini-4-flash gemini <<<"$page"
}

@test "promotion: a Gemini chain gets the new model and the previous one, and stays valid" {
  source "$ROOT/scripts/lib/model-promote.sh"
  local entry c="$ROOT/config/ai-engines.json"
  entry="$(mo_catalog_entry gemini gemini-9-flash 7 "$(mv_catalog_status gemini gemini-9-flash)")"
  mo_with_model "$c" gemini-9-flash "$entry" > "$T/catalog.json"
  run mc_select_chains "$T/catalog.json" gemini-9-flash triage action
  [ "$status" -eq 0 ]
  _is '.chains.triage == ["gemini-9-flash", "gemini-3.8-flash"]'
  mo_edit_config "$c" gemini-9-flash gemini "$entry" "$(jq -c .chains <<<"$output")" > "$T/new.json"
  _is '.tasks.triage.gemini[0] == "gemini-9-flash"' "$(cat "$T/new.json")"
  [ "$(jq -c '[.tasks[].claude]' "$T/new.json")" = "$(jq -c '[.tasks[].claude]' "$c")" ]
  _is '.status == "preview"' "$(mo_catalog_entry gemini g 7 "$(mv_catalog_status gemini gemini-9-pro-preview)")"
}

@test "queue: a queued Gemini record is rechecked against the Gemini list" {
  source "$ROOT/scripts/lib/model-queue.sh"
  _gemini gemini-4-flash "January 2, 2027"
  _models
  run mqu_recheck "$T/config.json" "$T/models.json" '{"number": 5, "provider": "gemini", "model": "gemini-4-flash", "line": "flash", "tasks": ["deep"], "incumbent": "x"}'
  _is '.action == "start" and .record.tasks == ["triage"] and .record.incumbent == "gemini-3.8-flash"'
}
