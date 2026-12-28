#!/usr/bin/env bats
# Tests for scripts/triage_shadow_report.sh (#2122): the shadow-vs-incumbent triage
# report. Everything runs on fixture JSONL; the one collection test stubs the
# network function.
# Run locally: bats tests/triage_shadow_report.bats

setup() {
  REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
  SCRIPT="$REPO_ROOT/scripts/triage_shadow_report.sh"
  DIR="$BATS_TEST_TMPDIR/records"; mkdir -p "$DIR"
  FILE="$DIR/a.jsonl"
  JSON="$BATS_TEST_TMPDIR/summary.json"
  CAND="claude-cand"; INC="claude-inc"
}

url() { printf 'https://github.com/combsmith/demo/pull/%s' "$1"; }

# shadow <pr> <outcome> <escalate|null> <risk|null> <inc_escalate|null> <inc_risk|null> [run_id] [minute] [model]
shadow() {
  jq -cn --arg pr "$(url "$1")" --arg o "$2" --argjson e "$3" --arg r "$4" --argjson ie "$5" --arg ir "$6" \
    --arg run "${7:-1}" --arg m "${8:-00}" --arg model "${9:-$CAND}" --arg inc "$INC" '
    def n: if . == "null" then null else . end;
    {kind:"triage_shadow", ts:"2026-12-20T10:\($m):00Z", workflow:"pr-review", tier:"triage-shadow",
     engine:"claude", model:$model, outcome:$o, escalate:$e, risk:($r|n), incumbent_model:$inc,
     incumbent_escalate:$ie, incumbent_risk:($ir|n), comparison:"MATCH", duration_ms:5,
     run_id:$run, context:$pr}' >> "$FILE"
}

# deep <pr> <decision> [run_id] [minute]
deep() {
  jq -cn --arg pr "$(url "$1")" --arg d "$2" --arg run "${3:-1}" --arg m "${4:-01}" '
    {kind:"triage_shadow_deep", ts:"2026-12-20T10:\($m):00Z", workflow:"pr-review", tier:"deep",
     decision:$d, risk:"HIGH", run_id:$run, context:$pr}' >> "$FILE"
}

# triage_call <pr> [outcome] [workflow] — the incumbent's own token record.
triage_call() {
  jq -cn --arg pr "$(url "$1")" --arg o "${2:-}" --arg wf "${3:-pr-review}" --arg inc "$INC" '
    {ts:"2026-12-20T10:00:00Z", workflow:$wf, tier:"triage", engine:"claude", model:$inc,
     input_tokens:10, output_tokens:1, run_id:"1", context:$pr}
    + (if $o == "" then {} else {outcome:$o} end)' >> "$FILE"
}

# Two agreements, one of each disagreement, and one risk-only difference.
seed() {
  shadow 1 ok false LOW false LOW
  shadow 2 ok true HIGH true HIGH;    deep 2 escalate
  shadow 3 ok false LOW true HIGH;    deep 3 escalate
  shadow 4 ok true MEDIUM false LOW
  shadow 5 ok true MEDIUM true HIGH;  deep 5 approve
}

report() { run bash "$SCRIPT" --dir "$DIR" --json "$JSON" "$@"; echo "$output"; }
cand() { jq -c ".candidates[0] | ${1#| }" "$JSON"; }

@test "matrix: PR count, all four cells and the escalate agreement rate" {
  seed
  report
  [ "$status" -eq 0 ]
  [ "$(jq '.candidates | length' "$JSON")" -eq 1 ]
  [ "$(cand '| [.model, .shadow_prs, .shadow_runs, .compared_prs, .compared_runs]')" = '["claude-cand",5,5,5,5]' ]
  [ "$(cand .confusion_matrix)" = '{"both_escalate":2,"candidate_approve_incumbent_escalate":1,"candidate_escalate_incumbent_approve":1,"both_approve":1}' ]
  [ "$(cand '.escalate_agreement | [.agree, .total, .rate]')" = '[3,5,0.6]' ]
  [[ "$output" == *"60.0% (3 of 5)"* ]]
}

@test "matrix: re-reviews of one PR count as runs, not as more PRs" {
  shadow 1 ok false LOW false LOW 1
  shadow 1 ok true HIGH false LOW 2
  report
  [ "$(cand '| [.shadow_prs, .shadow_runs, .compared_prs, .compared_runs]')" = '[1,2,1,2]' ]
}

@test "matrix: the same record collected twice counts once" {
  shadow 1 ok false LOW false LOW
  cp "$FILE" "$DIR/b.jsonl"
  report
  [ "$(cand .shadow_runs)" = 1 ]
}

@test "matrix: a run without a decision from both sides is counted but not compared" {
  shadow 1 ok false LOW false LOW
  shadow 2 timeout null null true HIGH
  shadow 3 ok true HIGH null null
  report
  [ "$(cand '| [.shadow_prs, .compared_prs, .escalate_agreement.total]')" = '[3,1,1]' ]
  [ "$(cand .outcomes)" = '{"ok":2,"timeout":1}' ]
}

@test "candidates are reported separately" {
  shadow 1 ok false LOW false LOW
  shadow 1 ok true HIGH false LOW 2 00 claude-other
  report
  [ "$(jq -c '[.candidates[] | [.model, .shadow_prs, .escalate_agreement.rate]]' "$JSON")" = '[["claude-cand",1,1],["claude-other",1,0]]' ]
}

@test "refusals: the candidate rate is over answered calls only" {
  shadow 1 ok false LOW false LOW
  shadow 2 refusal null null true HIGH
  shadow 3 invalid-json null null true HIGH
  shadow 4 rate-limited null null true HIGH
  shadow 5 error null null true HIGH
  report
  [ "$(cand '.refusals | [.refused, .answered]')" = '[1,3]' ]
  [ "$(cand '.refusals.rate * 1000 | floor')" = 333 ]
}

@test "refusals: the incumbent rate comes from its own pr-review triage calls" {
  shadow 1 ok false LOW false LOW
  triage_call 1 ok; triage_call 2 ok; triage_call 3 ok; triage_call 4 refusal
  triage_call 9 refusal dev-lead
  report
  [ "$(cand '.incumbents')" = '[{"model":"claude-inc","shadow_runs":1,"refusals":{"refused":1,"answered":4,"rate":0.25,"recorded":true}}]' ]
}

@test "refusals: with no recorded outcome the incumbent rate is null, never 0%" {
  shadow 1 ok false LOW false LOW
  triage_call 1
  report
  [ "$(cand '.incumbents[0].refusals')" = '{"refused":0,"answered":0,"rate":null,"recorded":false}' ]
  [[ "$output" == *"not measured"* ]]
}

@test "refusals: an incumbent that answered every measured call has a 0% rate, not a null one" {
  shadow 1 ok false LOW false LOW
  triage_call 1 ok; triage_call 2 ok
  report
  [ "$(cand '.incumbents[0].refusals')" = '{"refused":0,"answered":2,"rate":0,"recorded":true}' ]
  [[ "$output" == *"| Refusal rate, incumbent \`claude-inc\` | 0.0% (0 of 2) |"* ]]
}

@test "refusals: calls from before outcomes were recorded do not dilute the incumbent rate" {
  shadow 1 ok false LOW false LOW
  triage_call 1; triage_call 2; triage_call 3; triage_call 4 ok; triage_call 5 refusal
  report
  [ "$(cand '.incumbents[0].refusals | [.refused, .answered, .rate]')" = '[1,2,0.5]' ]
}

@test "deep: agreement is scored only where the PR was escalated to deep review" {
  seed
  report
  # PR 2 agrees (escalate/escalate); PR 3 was a miss; PR 5 deep approved.
  [ "$(cand .deep_agreement)" = '{"agree":1,"total":3,"rate":0.3333333333333333,"candidate_approve_deep_escalate":1,"candidate_escalate_deep_approve":1,"incumbent_agree":2,"incumbent_rate":0.6666666666666666,"without_deep_result":0}' ]
}

@test "deep: a result joins the shadow of the same run, and the latest one before it" {
  shadow 1 ok false LOW true HIGH 7 00
  shadow 1 ok true HIGH true HIGH 7 10
  shadow 1 ok false LOW true HIGH 8 20
  deep 1 escalate 7 11
  report
  [ "$(cand '.deep_agreement | [.agree, .total, .without_deep_result]')" = '[1,1,2]' ]
}

@test "deep: no deep results gives a null rate" {
  shadow 1 ok true HIGH true HIGH
  report
  [ "$(cand '.deep_agreement | [.total, .rate, .without_deep_result]')" = '[0,null,1]' ]
}

@test "disagreements: every one is listed with its PR URL, would-be false approves first" {
  seed
  report
  [ "$(cand '.disagreements | map([.type, .pr_url])')" = \
    "[[\"candidate-approve\",\"$(url 3)\"],[\"candidate-escalate\",\"$(url 4)\"],[\"risk-only\",\"$(url 5)\"]]" ]
  [[ "$output" == *"$(url 3)"* ]]
  [[ "$output" == *"$(url 4)"* ]]
  [[ "$output" == *"$(url 5)"* ]]
  [[ "$output" != *"$(url 1)"* ]]
  [ "$(cand '.disagreements[0] | [.candidate.escalate, .incumbent.escalate, .deep.decision, .run_id]')" = '[false,true,"escalate","1"]' ]
}

@test "disagreements: more than any display cap are still all listed" {
  for i in $(seq 1 60); do shadow "$i" ok false LOW true HIGH; done
  report
  [ "$(cand '.disagreements | length')" = 60 ]
  [ "$(grep -c 'candidate-approve' <<<"$output")" -eq 60 ]
}

@test "the report decides nothing" {
  seed
  report
  [ "$status" -eq 0 ]
  ! grep -qiE 'verdict|PASS|FAIL' <<<"$output" || false
  [ "$(jq '[paths | map(tostring) | join(".")] | any(test("verdict|pass"))' "$JSON")" = false ]
}

@test "empty: no shadow records is a valid, empty summary" {
  triage_call 1
  report
  [ "$status" -eq 0 ]
  [ "$(jq -c .candidates "$JSON")" = '[]' ]
  [[ "$output" == *"No shadow triage records"* ]]
  rm "$FILE"
  report
  [ "$status" -eq 0 ]
  [ "$(jq -c .candidates "$JSON")" = '[]' ]
}

@test "untrusted: records stamped as untrusted are ignored and counted" {
  shadow 1 ok false LOW false LOW
  shadow 2 ok false LOW true HIGH
  jq -c 'if (.context | endswith("/2")) then .provenance = {run_id: 5, trusted: false, basis: "not-this-repository"} else . end' \
    "$FILE" > "$DIR/b.jsonl"; rm "$FILE"
  report
  [ "$(cand .shadow_prs)" = 1 ]
  [ "$(jq .input.untrusted_records_ignored "$JSON")" = 1 ]
}

@test "malformed: a shadow record with an unsafe field is dropped, counted and never printed" {
  shadow 1 ok false LOW false LOW
  jq -c '.context = "https://evil.example/pull/1 | ::error::x"' "$FILE" >> "$DIR/b.jsonl"
  jq -c '.model = "claude|x"' "$FILE" >> "$DIR/b.jsonl"
  jq -c '.escalate = "yes"' "$FILE" >> "$DIR/b.jsonl"
  jq -c '.run_id = "1 | ::error::x"' "$FILE" >> "$DIR/b.jsonl"
  report
  [ "$status" -eq 0 ]
  [ "$(cand .shadow_runs)" = 1 ]
  [ "$(jq .input.malformed_records_ignored "$JSON")" = 4 ]
  [[ "$output" != *"::error::x"* ]]
}

@test "errors: broken JSONL, a missing directory and bad arguments never look like a report" {
  shadow 1 ok false LOW false LOW
  echo '{"kind":"triage_shadow",' > "$DIR/b.jsonl"
  report
  [ "$status" -eq 3 ]
  [ ! -e "$JSON" ]
  run bash "$SCRIPT" --dir "$DIR/nope"
  [ "$status" -eq 66 ]
  run bash "$SCRIPT" --bogus
  [ "$status" -eq 64 ]
  run bash "$SCRIPT" --days 0
  [ "$status" -eq 64 ]
  run bash "$SCRIPT" --json
  [ "$status" -eq 64 ]
}

@test "collection: org records are filtered to trusted runs, and a failed read marks it incomplete" {
  source "$SCRIPT"
  collect_org_jsonl() {
    mkdir -p "$1"
    [ "$LOOKBACK_DAYS" = 9 ] || return 1
    shadow 1 ok false LOW false LOW
    shadow 2 ok false LOW true HIGH
    shadow 3 ok false LOW true HIGH
    # PR 3 has no provenance: a collected record must prove its origin.
    jq -c 'if (.context | endswith("/3")) then . else .provenance = {run_id: 5, trusted: (.context | endswith("/1")), basis: "x"} end' \
      "$FILE" > "$1/x.jsonl"
    echo "4 1 0 1 0" > "$COLLECT_STATS_FILE"
    echo "12 3"
  }
  run main --days 9 --json "$JSON"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(cand .shadow_prs)" = 1 ]
  [ "$(jq -c '.input | [.source, .complete, .failed_reads, .untrusted_records_ignored]' "$JSON")" = '["org-artifacts",false,2,2]' ]
  [[ "$output" == *"incomplete"* ]]
}

@test "collection: a failed discovery is an error, not an empty report" {
  source "$SCRIPT"
  collect_org_jsonl() { return 1; }
  run main --json "$JSON"
  [ "$status" -eq 3 ]
  [ ! -e "$JSON" ]
}

@test "dir: nested artifact directories are read, not reported as empty" {
  seed
  mkdir -p "$DIR/artifacts/token-usage-42"; mv "$FILE" "$DIR/artifacts/token-usage-42/records.jsonl"
  report
  [ "$status" -eq 0 ]
  [ "$(cand .shadow_runs)" -eq 5 ]
}

@test "dir: an identical copy of a file is not counted twice, distinct calls are kept" {
  shadow 1 ok false LOW false LOW
  triage_call 1 refusal; triage_call 2 ok
  cp "$FILE" "$DIR/copy.jsonl"
  report
  [ "$(cand '.incumbents[0].refusals | [.refused, .answered]')" = '[1,2]' ]
}

@test "dir: partial overlap between files is not double counted, distinct calls kept" {
  shadow 1 ok false LOW false LOW
  triage_call 1 refusal; triage_call 2 ok
  # a second file repeating only the success record
  grep '"tier":"triage"' "$FILE" | grep -v refusal > "$DIR/partial.jsonl" || true
  report
  [ "$(cand '.incumbents[0].refusals | [.refused, .answered]')" = '[1,2]' ]
}

@test "coverage: an org collection says the repository set is unverified" {
  source "$SCRIPT"
  collect_org_jsonl() {
    mkdir -p "$1"
    shadow 1 ok false LOW false LOW
    cp "$FILE" "$1/x.jsonl"
    echo "1 1 0 0 0" > "$COLLECT_STATS_FILE"
    echo "1 1"
  }
  run main --json "$JSON"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.input | [.source, .repository_coverage_verified]' "$JSON")" = '["org-artifacts",false]' ]
  [[ "$output" == *"Coverage is unverified"* ]]
}

@test "dir: an untrusted record copied into another file is counted once" {
  shadow 1 ok false LOW false LOW
  jq -c '.provenance = {run_id: 5, trusted: false, basis: "x"}' "$FILE" > "$DIR/u.jsonl"
  rm "$FILE"; cp "$DIR/u.jsonl" "$DIR/b.jsonl"
  report
  [ "$(jq .input.untrusted_records_ignored "$JSON")" = 1 ]
}

@test "input: --dir may be a symlink to the records directory" {
  seed
  ln -s "$DIR" "$BATS_TEST_TMPDIR/link"
  run bash "$SCRIPT" --dir "$BATS_TEST_TMPDIR/link" --json "$JSON"
  [ "$status" -eq 0 ]
  [ "$(cand .shadow_runs)" = "5" ]
}

@test "main: a caller that sourced the script keeps its EXIT trap and variables" {
  export TMP_NOTE="$BATS_TEST_TMPDIR/note"
  run bash -c '
    source "$1"
    collect_org_jsonl() { mkdir -p "$1"; dirname "$1" > "$TMP_NOTE"; echo "days=$LOOKBACK_DAYS"; echo "1 0 0 0 0" > "$COLLECT_STATS_FILE"; }
    LOOKBACK_DAYS=99
    trap "echo caller-trap" EXIT
    main --days 3
    echo "after=$LOOKBACK_DAYS stats=${COLLECT_STATS_FILE:-unset}"
    [ ! -e "$(cat "$TMP_NOTE")" ] && echo "tmp removed"
  ' _ "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"days=3"* ]]
  [[ "$output" == *"after=99 stats=unset"* ]]
  [[ "$output" == *"tmp removed"* ]]
  [ "${lines[-1]}" = "caller-trap" ]
}

@test "records: what the pr-review writers emit is what the report reads" {
  run bash -c '
    export TOKEN_LOG_FILE="$2" GITHUB_RUN_ID=77
    source "$1/scripts/lib/token-metrics.sh"
    emit_triage_shadow_record pr-review claude claude-cand ok "{\"escalate\":false,\"risk\":\"LOW\"}" \
      claude-inc "{\"escalate\":true,\"risk\":\"HIGH\"}" MISMATCH 5 "$3"
    emit_triage_shadow_deep_record pr-review escalate HIGH "$3"
  ' _ "$REPO_ROOT" "$FILE" "$(url 7)"
  [ "$status" -eq 0 ]
  report
  [ "$status" -eq 0 ]
  [ "$(jq .input.malformed_records_ignored "$JSON")" -eq 0 ]
  [ "$(cand .confusion_matrix.candidate_approve_incumbent_escalate)" = "1" ]
  [ "$(cand .deep_agreement.candidate_approve_deep_escalate)" = "1" ]
}

@test "effort: records from before the setting are kept apart from the CLI default" {
  shadow 1 ok false LOW false LOW
  shadow 2 ok false LOW false LOW
  # an explicit null is the CLI default; no key at all is unknown
  jq -c 'if (.context | endswith("/2")) then .effort = null else . end' "$FILE" > "$FILE.new"
  mv "$FILE.new" "$FILE"
  report
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.candidates[] | [.effort_unknown, .shadow_prs]] | sort' "$JSON")" = '[[false,1],[true,1]]' ]
  [[ "$output" == *'## Candidate `claude-cand` (effort not recorded)'* ]]
}

@test "effort: one model at two efforts is two candidates, and an unknown effort is malformed" {
  shadow 1 ok false LOW false LOW
  shadow 2 ok false LOW false LOW
  shadow 3 ok false LOW false LOW
  jq -c 'if (.context | endswith("/2")) then .effort = "low" elif (.context | endswith("/3")) then .effort = "turbo" else . end' "$FILE" > "$FILE.new"
  mv "$FILE.new" "$FILE"
  report
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.candidates[] | [.effort, .shadow_prs]]' "$JSON")" = '[[null,1],["low",1]]' ]
  [ "$(jq .input.malformed_records_ignored "$JSON")" -eq 1 ]
  [[ "$output" == *'## Candidate `claude-cand` at effort `low`'* ]]
}
