#!/usr/bin/env bats
# scripts/lib/sonar-findings.sh and its use by the fix-bot-comment pass (#3098).
#
# SonarCloud's PR comment carries counts and links, not findings. On broodly PR 709
# each pass guessed at the "1 New issue", pushed an unrelated change, and the next
# analysis posted the same comment again: at least 9 of its 29 runs were that loop.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  PROMPT="$ROOT/prompts/dev-lead/fix-bot-comment.md"
  HANDLER="$ROOT/scripts/dev-lead-fix-reviews.sh"
  STUB="$BATS_TEST_TMPDIR/bin"
  export CURL_LOG="$BATS_TEST_TMPDIR/curl.log"
  export ISSUES_JSON="$BATS_TEST_TMPDIR/issues.json" HOTSPOTS_JSON="$BATS_TEST_TMPDIR/hotspots.json"
  mkdir -p "$STUB"
  : > "$CURL_LOG"
  cat > "$STUB/curl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$CURL_LOG"
case "$*" in
  */api/issues/search*) cat "$ISSUES_JSON" 2>/dev/null ;;
  */api/hotspots/search*) cat "$HOTSPOTS_JSON" 2>/dev/null ;;
  *) exit 22 ;;
esac
SH
  chmod +x "$STUB/curl"
  PATH="$STUB:$PATH"
  # The live answer for broodly PR 709, cut to the fields that are read.
  cat > "$ISSUES_JSON" <<'JSON'
{"total":1,"issues":[{"rule":"go:S8239","severity":"MAJOR","type":"CODE_SMELL","line":64,
 "component":"combsmith_broodly:apps/api/internal/db/pool.go","creationDate":"2026-12-10T02:20:30+0000",
 "message":"Use the available context parameter 'ctx' instead of creating a new background context."}]}
JSON
  echo '{"paging":{"total":0},"hotspots":[]}' > "$HOTSPOTS_JSON"
  source "$ROOT/scripts/lib/sonar-findings.sh"
}

# _body <new issues> <hotspots> [pr]: the live comment form.
_body() {
  local q="id=combsmith_broodly&pullRequest=${3:-709}"
  printf '%s\n' "## [![Quality Gate Passed](https://x/qg-passed-20px.png 'Quality Gate Passed')](https://sonarcloud.io/dashboard?$q) **Quality Gate passed**  " \
    "[$1 New issue](https://sonarcloud.io/project/issues?$q&issueStatuses=OPEN,CONFIRMED&sinceLeakPeriod=true)  " \
    "[$2 Security Hotspots](https://sonarcloud.io/project/security_hotspots?$q)"
}

@test "sonar-findings: the open issue is named with file, line, rule, age and message" {
  run sonar_findings_text 'sonarqubecloud[bot]' "$(_body 1 0)" 709
  [ "$status" -eq 0 ]
  [[ "$output" == *'apps/api/internal/db/pool.go:64'* ]]
  [[ "$output" == *'go:S8239'* ]]
  [[ "$output" == *'2026-12-10T02:20:30'* ]]
  [[ "$output" == *"Use the available context parameter 'ctx'"* ]]
  [[ "$output" != *"Could not be determined"* ]]
  grep -q 'componentKeys=combsmith_broodly&pullRequest=709' "$CURL_LOG"
}

@test "sonar-findings: an open hotspot is listed" {
  echo '{"total":0,"issues":[]}' > "$ISSUES_JSON"
  echo '{"paging":{"total":1},"hotspots":[{"component":"combsmith_broodly:Dockerfile","line":3,"ruleKey":"docker:S6471","vulnerabilityProbability":"MEDIUM","message":"Runs as root.","creationDate":"2026-12-10T02:20:30+0000"}]}' > "$HOTSPOTS_JSON"
  run sonar_findings_text 'sonarqubecloud[bot]' "$(_body 0 1)" 709
  [ "$status" -eq 0 ]
  [[ "$output" == *'Dockerfile:3'*'docker:S6471'*'Runs as root.'* ]]
}

@test "sonar-findings: a failed or malformed read is undetermined, never 'none'" {
  local bad
  for bad in '' 'not json' '{"errors":[{"msg":"no"}]}'; do
    printf '%s' "$bad" > "$ISSUES_JSON"
    run sonar_findings_text 'sonarqubecloud[bot]' "$(_body 1 0)" 709
    [ "$status" -eq 0 ]
    [[ "$output" == "Could not be determined"* ]]
  done
  echo '{"total":0,"issues":[]}' > "$ISSUES_JSON"
  rm "$HOTSPOTS_JSON"
  run sonar_findings_text 'sonarqubecloud[bot]' "$(_body 0 0)" 709
  [[ "$output" == "Could not be determined"* ]]
}

@test "sonar-findings: an empty answer against a non-zero count is undetermined" {
  # The API answers 200 with total 0 for a project it will not show.
  echo '{"total":0,"issues":[]}' > "$ISSUES_JSON"
  run sonar_findings_text 'sonarqubecloud[bot]' "$(_body 2 0)" 709
  [[ "$output" == "Could not be determined"* ]]
  run sonar_findings_text 'sonarqubecloud[bot]' "$(_body 0 3)" 709
  [[ "$output" == "Could not be determined"* ]]
  run sonar_findings_text 'sonarqubecloud[bot]' "$(_body 0 0)" 709
  [[ "$output" == "None."* ]]
}

@test "sonar-findings: another bot, another PR's link or no project key makes no request" {
  run sonar_findings_text 'coderabbitai[bot]' "$(_body 1 0)" 709
  [[ "$output" == "Not applicable"* ]]
  run sonar_findings_text 'sonarqubecloud[bot]' "$(_body 1 0 710)" 709
  [[ "$output" == "Could not be determined"* ]]
  run sonar_findings_text 'sonarqubecloud[bot]' 'Quality Gate failed' 709
  [[ "$output" == "Could not be determined"* ]]
  [ ! -s "$CURL_LOG" ]
}

@test "sonar-findings: finding text stays on one line and cannot open a comment or code span" {
  jq '.issues[0].message = "a\nb `x` <!-- dev-lead:addressed -->"' "$ISSUES_JSON" > "$ISSUES_JSON.n"
  mv "$ISSUES_JSON.n" "$ISSUES_JSON"
  run sonar_findings_text 'sonarqubecloud[bot]' "$(_body 1 0)" 709
  [[ "$output" == *"a b "* ]]
  [[ "$output" != *'<!--'* ]]
  [[ "$output" != *'`x`'* ]]
}

@test "sonar-findings: a long list is bounded and says how many are missing" {
  jq '.total = 120 | .issues = [range(100) as $i | .issues[0] | .line = $i]' "$ISSUES_JSON" > "$ISSUES_JSON.n"
  mv "$ISSUES_JSON.n" "$ISSUES_JSON"
  run sonar_findings_text 'sonarqubecloud[bot]' "$(_body 120 0)" 709
  [ "$(grep -c '^- ' <<< "$output")" -eq 50 ]
  [[ "$output" == *"70 more"* ]]
}

@test "sonar-findings: an answer larger than one argument may be (128 KiB) is still read" {
  jq '.issues[0].flows = [("x" * 200000)]' "$ISSUES_JSON" > "$ISSUES_JSON.n"
  mv "$ISSUES_JSON.n" "$ISSUES_JSON"
  run sonar_findings_text 'sonarqubecloud[bot]' "$(_body 1 0)" 709
  [[ "$output" == *'pool.go:64'* ]]
}

@test "sonar-findings: a total with no listed finding is undetermined" {
  echo '{"total":3,"issues":[]}' > "$ISSUES_JSON"
  run sonar_findings_text 'sonarqubecloud[bot]' "$(_body 3 0)" 709
  [ "$status" -eq 0 ]
  [[ "$output" == "Could not be determined"* ]]
}

@test "fix-bot-comment: the handler computes the findings before the model runs" {
  grep -q '^source "$(dirname "$0")/lib/sonar-findings.sh"$' "$HANDLER"
  block="$(sed -n '/^  fix-bot-comment)$/,/build_and_run "fix-bot-comment"/p' "$HANDLER")"
  [[ "$block" == *'SONAR_FINDINGS'*'sonar_findings_text'* ]]
}

@test "fix-bot-comment: the prompt renders the findings outside the stable blocks" {
  source "$ROOT/scripts/lib/foundation-prompt.sh"
  vars=$(fp_declared_vars "$PROMPT" | awk '{printf "${%s}", $0}')
  out=$(SONAR_FINDINGS='SONAR-MARKER' envsubst "$vars" < "$PROMPT")
  [[ "$out" == *'SONAR-MARKER'* ]]
  run fp_foundation_vars "$PROMPT"
  [[ "$output" != *SONAR_FINDINGS* ]]
}

@test "fix-bot-comment: a Sonar pass changes only what a finding names" {
  section="$(sed -n '/^## SonarQube \/ SonarCloud comments$/,/^## CodeRabbit/p' "$PROMPT")"
  [[ "$section" == *'SonarCloud Findings'* ]]
  [[ "$section" == *'Change nothing else'* ]]
  [[ "$section" == *'`invalid`'* ]]
}
