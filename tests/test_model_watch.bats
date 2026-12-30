#!/usr/bin/env bats
# Tests for the watch after a promotion and its rollback (#2129, epic #2113):
#   scripts/lib/model-watch.sh  the verdict, the next step and what to restore (pure)
#   scripts/model-watch.sh      the I/O around them, with `gh` stubbed
#   .github/workflows/model-detection.yml  the job that runs it
#
# Run with: bats tests/test_model_watch.bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  SCRIPT="$ROOT/scripts/model-watch.sh"
  T="$BATS_TEST_TMPDIR"; export T
  # shellcheck source=scripts/lib/model-watch.sh
  source "$ROOT/scripts/lib/model-watch.sh"
  yq -o=json . "$ROOT/config/model-rollout-policy.yml" > "$T/policy.json" 2>/dev/null \
    || yq . "$ROOT/config/model-rollout-policy.yml" > "$T/policy.json"
  OLD_CONFIG="$ROOT/tests/dev-lead/fixtures/ai-engines.json"
}

# ── The verdict (AC 1, 3) ────────────────────────────────────────────────────

# _stream <n> <input tokens per call> <p50> <p95> <calls with an outcome> <refused>
_stream() {
  jq -nc --argjson n "$1" --argjson i "$2" --argjson a "$3" --argjson b "$4" --argjson o "$5" --argjson r "$6" \
    '{n: $n, timed: $n, p50: $a, p95: $b, large: 0, outcomes: $o, refused: $r, tokens: {in: ($n * $i), cr: 0, cw: 0, out: 0}}
     | . + {days: [{n, timed, p50, tokens}]}'
}
# _verdict <baseline stream> <candidate stream> [complete] — the full result, for one stream.
_verdict() {
  jq -n --argjson s "$1" '{"pr-review/deep": $s}' > "$T/b.json"
  jq -n --argjson s "$2" '{"pr-review/deep": $s}' > "$T/c.json"
  mw_evaluate "$T/policy.json" "$T/b.json" "$T/c.json" "2 0 0 10" "2 0 0 10" "${3:-true}" '["pr-review/deep"]'
}
_short() { _verdict "$@" | jq -c '[.verdict, .trigger]'; }

@test "evaluate: no regression is ok" {
  [ "$(_short "$(_stream 60 1000 100 200 60 0)" "$(_stream 60 1050 105 220 60 0)")" = '["ok",null]' ]
}

@test "evaluate: a cost beyond tolerance is a regression" {
  [ "$(_short "$(_stream 60 1000 100 200 60 0)" "$(_stream 60 1300 100 200 60 0)")" = '["regression","cost_beyond_tolerance"]' ]
}

@test "evaluate: p50 and p95 latency beyond tolerance are regressions, each on its own" {
  local old; old="$(_stream 60 1000 100 200 60 0)"
  [ "$(_short "$old" "$(_stream 60 1000 115 200 60 0)")" = '["regression","latency_beyond_tolerance"]' ]
  [ "$(_short "$old" "$(_stream 60 1000 100 260 60 0)")" = '["regression","latency_beyond_tolerance"]' ]
}

@test "evaluate: one day above the spike cap is a regression before the sample is full" {
  [ "$(_short "$(_stream 60 1000 100 200 60 0)" "$(_stream 6 3500 100 200 6 0)")" = '["regression","spike_cap_breach"]' ]
}

@test "evaluate: a refusal spike is a regression" {
  # 2 of 60 is above 1%
  [ "$(_short "$(_stream 60 1000 100 200 60 0)" "$(_stream 60 1000 100 200 60 2)")" = '["regression","refusal_or_error_rate_spike"]' ]
  # 0.8% is below 1%, and more than twice the 0.1% of the previous default
  [ "$(_short "$(_stream 1000 1000 100 200 1000 1)" "$(_stream 1000 1000 100 200 1000 8)")" = '["regression","refusal_or_error_rate_spike"]' ]
  [ "$(_short "$(_stream 1000 1000 100 200 1000 5)" "$(_stream 1000 1000 100 200 1000 8)")" = '["ok",null]' ]
}

@test "evaluate: one refused call alone is never a spike" {
  [ "$(_short "$(_stream 60 1000 100 200 60 0)" "$(_stream 60 1000 100 200 60 1)")" = '["ok",null]' ]
}

@test "evaluate: too few calls, unread records or no baseline is insufficient, whatever the numbers say" {
  local old; old="$(_stream 60 1000 100 200 60 0)"
  [ "$(_short "$old" "$(_stream 20 1300 200 400 20 5)")" = '["insufficient",null]' ]
  [ "$(_short "$old" "$(_stream 0 0 null null 0 0)")" = '["insufficient",null]' ]
  [ "$(_short "$old" "$(_stream 60 9000 900 900 60 30)" false)" = '["insufficient",null]' ]
  [ "$(_short "$(_stream 2 1000 100 200 2 0)" "$(_stream 60 9000 900 900 60 30)")" = '["insufficient",null]' ]
}

@test "evaluate: a stream whose calls record no outcome says so, and does not hold up the verdict" {
  _verdict "$(_stream 60 1000 100 200 0 0)" "$(_stream 60 1000 100 200 0 0)" > "$T/v.json"
  [ "$(jq -r .verdict "$T/v.json")" = ok ]
  [ "$(jq -r '.stages[] | select(.stage == "refusal") | .status' "$T/v.json")" = unmeasured ]
}

@test "evaluate: a baseline recorded before refusals were kept still works" {
  [ "$(_short "$(_stream 60 1000 100 200 0 0 | jq -c 'del(.outcomes, .refused)')" "$(_stream 60 1000 100 200 60 0)")" = '["ok",null]' ]
}

@test "stats: refusals are counted per stream from the token records" {
  source "$ROOT/scripts/canary_report.sh"
  mkdir "$T/rec"
  jq -nc '("ok", "ok", "refusal", null) as $o | {ts: "2027-01-07T12:00:00Z", workflow: "pr-review", tier: "deep", model: "claude-opus-5-6", input_tokens: 1, cache_read_tokens: 0,
    cache_creation_tokens: 0, output_tokens: 0} + (if $o then {outcome: $o} else {} end)' > "$T/rec/a.jsonl"
  canary_annotate "$T/rec" | mo_stats claude-opus-5-6 '["pr-review/deep"]' 2027-01-01T00:00:00Z 2027-02-01T00:00:00Z > "$T/s.json"
  [ "$(jq -c '.["pr-review/deep"] | [.n, .outcomes, .refused]' "$T/s.json")" = '[4,3,1]' ]
}

# ── The next step (AC 4) ─────────────────────────────────────────────────────

M='{"step":"promotion-merged","pr":70,"sha":"s","merged_at":"2027-01-06T00:00:00Z"}'
# _next <now> <paused> <runs> [event...] — "<action> <since>"; _from: the same with `from`
_next() {
  local now="$1" paused="$2" runs="$3"; shift 3
  printf '%s\n' "$@" | jq -sc --arg now "$now" --argjson p "$paused" --argjson r "$runs" \
    '{now: $now, paused: $p, runs: $r, interval_hours: 24, days_after_stable: 14, events: .}' | mw_next | jq -r --arg k "${KEY:-since}" '.action + (if .[$k] then " " + (.[$k] | tostring) else "" end)'
}
_from() { KEY=from _next "$@"; }

@test "next: a long-running watch judges the last interval, so healthy history cannot hide a regression" {
  local w='{"step":"watch","verdict":"ok","at":"2027-01-14T00:00:00Z"}'
  # merged eight days ago: the window is the last 24h plus the hour of slack, not the merge
  [ "$(_next 2027-01-15T00:00:00Z false true "$M" "$w")" = "evaluate 2027-01-13T23:00:00Z" ]
  # a merge or a lifted pause inside that window is still the lower bound
  [ "$(_next 2027-01-06T12:00:00Z false true "$M")" = "evaluate 2027-01-06T00:00:00Z" ]
  # and it stays on hand for a task with too few calls in the last interval
  [ "$(_from 2027-01-15T00:00:00Z false true "$M" "$w")" = "evaluate 2027-01-06T00:00:00Z" ]
  [ "$(_from 2027-01-15T00:00:00Z false true "$M" '{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-09T00:00:00Z"}' "$w")" = "evaluate 2027-01-09T00:00:00Z" ]
}

@test "next: nothing before the merge, an evaluation after it" {
  [ "$(_next 2027-01-08T00:00:00Z false true '{"step":"promotion-pr","pr":70}')" = none ]
  # a late first one leaves nothing out: it starts at the merge
  [ "$(_next 2027-01-08T00:00:00Z false true "$M")" = "evaluate 2027-01-06T00:00:00Z" ]
  [ "$(KEY=latest _next 2027-01-08T00:00:00Z false true "$M")" = "evaluate 2027-01-06T23:00:00Z" ]
}

@test "next: the policy interval sets the pace, with an hour of slack for a late or early run" {
  local w='{"step":"watch","verdict":"ok","at":"2027-01-07T09:00:00Z"}'
  [ "$(_next 2027-01-08T07:30:00Z false true "$M" "$w")" = wait ]
  [ "$(_next 2027-01-08T08:10:00Z false true "$M" "$w")" = "evaluate 2027-01-07T07:10:00Z" ]
}

@test "next: the watch ends the policy's number of days after stable, not before" {
  local p='{"step":"promoted","at":"2027-01-10T00:00:00Z"}'
  [ "$(KEY=latest _next 2027-01-23T23:00:00Z false true "$M" "$p")" = "evaluate 2027-01-22T22:00:00Z" ]
  # no evaluation since the end is due: one last one, bounded by the end
  [ "$(KEY=latest _next 2027-01-24T00:00:00Z false true "$M" "$p")" = "evaluate 2027-01-22T23:00:00Z" ]
  [ "$(KEY=until _next 2027-01-24T04:00:00Z false true "$M" "$p")" = "evaluate 2027-01-24T00:00:00Z" ]
  # once an evaluation at or after the end is on record, the watch is over
  [ "$(_next 2027-01-24T08:00:00Z false true "$M" "$p" '{"step":"watch","verdict":"ok","at":"2027-01-24T04:00:00Z"}')" = none ]
}

@test "next: a late evaluation starts at the previous one, so no calls between them go unjudged" {
  local w='{"step":"watch","verdict":"ok","at":"2027-01-08T00:00:00Z"}'
  [ "$(_next 2027-01-12T00:00:00Z false true "$M" "$w")" = "evaluate 2027-01-08T00:00:00Z" ]
  # on time, the window is the interval plus the slack, as before
  [ "$(_next 2027-01-09T00:00:00Z false true "$M" "$w")" = "evaluate 2027-01-07T23:00:00Z" ]
}

@test "next: the last interval is given on its own, however long the runs were missed" {
  local w='{"step":"watch","verdict":"ok","at":"2027-01-08T00:00:00Z"}' p='{"step":"promoted","at":"2027-01-10T00:00:00Z"}'
  [ "$(KEY=latest _next 2027-01-12T00:00:00Z false true "$M" "$w")" = "evaluate 2027-01-10T23:00:00Z" ]
  # never before the merge, and after the end of the watch it is the last interval before that end
  [ "$(KEY=latest _next 2027-01-06T12:00:00Z false true "$M")" = "evaluate 2027-01-06T00:00:00Z" ]
  [ "$(KEY=latest _next 2027-01-28T00:00:00Z false true "$M" "$p" "$w")" = "evaluate 2027-01-22T23:00:00Z" ]
}

@test "next: a model that no longer runs any of its tasks is not watched" {
  [ "$(_next 2027-01-08T00:00:00Z false false "$M")" = none ]
}

@test "next: a pause for a regression after the merge is rolled back, any other pause is left to a person" {
  local t
  for t in cost_beyond_tolerance latency_beyond_tolerance spike_cap_breach refusal_or_error_rate_spike; do
    [ "$(_next 2027-01-08T00:00:00Z true true "$M" "{\"step\":\"pause\",\"trigger\":\"$t\",\"merged\":true,\"at\":\"2027-01-07T00:00:00Z\"}")" = rollback ]
  done
  [ "$(_next 2027-01-08T00:00:00Z true true "$M" '{"step":"pause","trigger":"infra_failure_after_retries","merged":true}')" = none ]
  [ "$(_next 2027-01-08T00:00:00Z true true "$M" '{"step":"pause","trigger":"cost_beyond_tolerance","merged":false}')" = none ]
  [ "$(_next 2027-01-08T00:00:00Z true true '{"step":"pause","trigger":"cost_beyond_tolerance","merged":true}' "$M")" = none ]
  # paused by hand, with no step on record
  [ "$(_next 2027-01-08T00:00:00Z true true "$M")" = none ]
}

@test "next: a rollback goes on after main is restored, and stops when it is finished" {
  local p='{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-07T00:00:00Z"}'
  [ "$(_next 2027-01-08T00:00:00Z true false "$M" "$p")" = rollback ]
  [ "$(_next 2027-01-08T00:00:00Z true false "$M" "$p" '{"step":"rolled-back"}')" = none ]
}

@test "next: after a lifted pause only new calls count, and the old regression does not come back with a new label" {
  local p='{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-07T00:00:00Z"}' w='{"step":"watch","verdict":"ok","at":"2027-01-08T00:00:00Z"}'
  [ "$(_next 2027-01-08T00:00:00Z false true "$M" "$p")" = "evaluate 2027-01-07T00:00:00Z" ]
  [ "$(_next 2027-01-09T00:00:00Z true true "$M" "$p" "$w")" = none ]
}

@test "next: the measures of lifted pauses are accepted for this promotion, unless the rollback was finished" {
  local p='{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-07T00:00:00Z"}'
  local l='{"step":"pause","trigger":"latency_beyond_tolerance","merged":true,"at":"2027-01-08T00:00:00Z"}'
  _accepted() { KEY=accepted _next 2027-01-10T00:00:00Z false true "$@"; }
  [ "$(_accepted "$M")" = 'evaluate []' ]
  [ "$(_accepted "$M" "$p")" = 'evaluate ["cost_beyond_tolerance"]' ]
  [ "$(_accepted "$M" "$p" "$l")" = 'evaluate ["cost_beyond_tolerance","latency_beyond_tolerance"]' ]
  # a finished rollback, a pause that came from another rollout, another reason, an earlier promotion
  [ "$(_accepted "$M" "$p" '{"step":"rolled-back","at":"2027-01-07T08:00:00Z"}' "$l")" = 'evaluate ["latency_beyond_tolerance"]' ]
  [ "$(_accepted "$M" "${p/\"merged\":true/\"merged\":false}")" = 'evaluate []' ]
  [ "$(_accepted "$M" "${p/cost_beyond_tolerance/infra_failure_after_retries}")" = 'evaluate []' ]
  [ "$(_accepted "$p" "$M")" = 'evaluate []' ]
}

# ── What to restore (AC 2) ───────────────────────────────────────────────────

# _new_config — the fixture after Sonnet 5.6 was promoted on action and duck.
_new_config() {
  jq '.tasks.action.claude = ["claude-sonnet-5-6","claude-sonnet-5"] | .tasks.duck.claude = ["claude-sonnet-5-6"] | .models["claude-sonnet-5-6"] = .models["claude-sonnet-5-5"]' "$OLD_CONFIG"
}
_restore() { mw_restore "$T/now.json" "$OLD_CONFIG" claude '["action","duck"]' claude-sonnet-5-6 "${1:-{\}}" 2027-01-08; }

@test "restore: both models of every pair come back as they were" {
  _new_config > "$T/now.json"
  [ "$(_restore | jq -cS .chains)" = "$(jq -cS '{action: .tasks.action.claude, duck: .tasks.duck.claude}' "$OLD_CONFIG")" ]
  [ "$(_restore | jq -r .stop)" = null ]
}

@test "restore: a task that runs another model by now is left alone" {
  _new_config | jq '.tasks.action.claude[0] = "claude-sonnet-5-7"' > "$T/now.json"
  [ "$(_restore | jq -c '.chains | keys')" = '["duck"]' ]
}

@test "restore: a previous model that is retired or past its date needs a person" {
  _new_config | jq '.models["claude-sonnet-5-5"].status = "retired"' > "$T/now.json"
  _restore | jq -e '.stop | contains("claude-sonnet-5-5")'
  _new_config | jq '.models["claude-sonnet-5"].retirement_date = "2027-01-08"' > "$T/now.json"
  _restore | jq -e '.stop | contains("claude-sonnet-5")'
  _new_config > "$T/now.json"
  _restore '{"models":["claude-sonnet-5-5"],"deadline":"2027-01-01"}' | jq -e '.stop != null'
  _restore '{"models":["claude-sonnet-5-5"],"deadline":"2027-03-01"}' | jq -e '.stop == null'
  _restore '{"models":["claude-sonnet-5-5"],"deadline":null}' | jq -e '.stop == null'
}

@test "unavailable: a destination model the current catalog retired is found, whether or not main needs a restore" {
  _new_config | jq '.models["claude-sonnet-5-5"].status = "retired"' > "$T/now.json"
  mw_unavailable "$T/now.json" "$OLD_CONFIG" claude '["action","duck"]' '{"models":[],"deadline":null}' 2026-12-28 | jq -e 'index("claude-sonnet-5-5") != null'
  _new_config > "$T/now.json"
  [ "$(mw_unavailable "$T/now.json" "$OLD_CONFIG" claude '["action","duck"]' '{"models":[],"deadline":null}' 2026-12-28)" = "[]" ]
}

@test "unavailable: an empty provider checks every task and provider of the destination" {
  _new_config | jq '.models["claude-sonnet-5-5"].status = "retired"' > "$T/now.json"
  mw_unavailable "$T/now.json" "$OLD_CONFIG" "" "$(jq -c '.tasks | keys' "$OLD_CONFIG")" '{"models":[],"deadline":null}' 2026-12-28 | jq -e 'index("claude-sonnet-5-5") != null'
}

@test "unavailable: the provider preference of a task is not read as a chain of models" {
  _new_config > "$T/now.json"
  jq '.tasks.deep.prefer = ["claude","gemini"]' "$OLD_CONFIG" > "$T/dest.json"
  [ "$(mw_unavailable "$T/now.json" "$T/dest.json" "" '["deep"]' '{"models":[],"deadline":null}' 2026-12-28)" = "[]" ]
}

@test "channel tags: every major of a channel is listed, highest first" {
  echo '[{"ref":"refs/tags/a/v1-stable"},{"ref":"refs/tags/a/v2-stable"},{"ref":"refs/tags/a/v2-next"},{"ref":"refs/tags/ab/v3-stable"}]' > "$T/refs.json"
  source "$ROOT/scripts/lib/model-promote.sh"
  [ "$(mo_channel_tags a stable < "$T/refs.json" | tr '\n' ' ')" = "a/v2-stable a/v1-stable " ]
}

@test "releases: those of the agent's channel major, newest first" {
  echo '[{"ref":"refs/tags/a/v2.9.0"},{"ref":"refs/tags/a/v2.10.0"},{"ref":"refs/tags/a/v3.0.0"},{"ref":"refs/tags/a/v2-next"},{"ref":"refs/tags/ab/v2.11.0"},{"ref":"refs/tags/a/v2.10.1"}]' > "$T/refs.json"
  [ "$(mw_releases a a/v2-stable < "$T/refs.json" | tr '\n' ' ')" = "v2.10.1 v2.10.0 v2.9.0 " ]
}

# ── The script ───────────────────────────────────────────────────────────────

SHA=0123456789012345678901234567890123456789

# _event <issue> <json> — a step the pipeline recorded earlier.
_event() {
  [ -e "$T/comments-$1.json" ] || echo '[]' > "$T/comments-$1.json"
  jq --arg b "$(mg_event_marker "$(jq -c '{incumbent: "claude-sonnet-5-5"} + .' <<<"$2")")" '. + [{id: (length + 1), user: {login: "github-actions[bot]"}, body: $b}]' "$T/comments-$1.json" > "$T/c" && mv "$T/c" "$T/comments-$1.json"
}
# _issue <number> <model> <incumbent> <tasks json> [state] [label suffix]
_issue() {
  [ -e "$T/issues.json" ] || echo '[]' > "$T/issues.json"
  jq --argjson n "$1" --arg s "${5:-open}" --arg l "${6:-}" --arg b "$(md_record_marker "$(jq -nc --arg m "$2" --arg i "$3" --argjson t "$4" '{provider: "claude", model: $m, line: "sonnet", tasks: $t, incumbent: $i}')")" \
    '. + [{number: $n, state: $s, closed_at: (if $s == "closed" then "2027-01-07T09:00:00Z" else null end), body: $b, labels: ([{name: "model-onboarding"}] + (if $l == "" then [] else [{name: "model-onboarding:\($l)"}] end))}]' "$T/issues.json" > "$T/i"
  mv "$T/i" "$T/issues.json"
}
# _calls <n> [input tokens] [ms] — that many real calls of Sonnet 5.6 in every stream.
_calls() {
  jq -nc --argjson n "$1" --argjson i "${2:-10000}" --argjson ms "${3:-1000}" --arg ts "${4:-2027-01-07T12:00:00Z}" '
    ["dev-lead/writer", "pr-review/action", "pr-review/duck"][] | split("/") as $s | range($n)
    | {ts: $ts, workflow: $s[0], tier: $s[1], engine: "claude", model: "claude-sonnet-5-6", input_tokens: $i, cache_read_tokens: 0, cache_creation_tokens: 0,
       output_tokens: 0, duration_ms: $ms, context: "x", provenance: {trusted: true, run_id: 5}}' >> "$T/calls.jsonl"
}
# _refused — one refused call in every stream, at that time.
_refused() { _calls 1 10000 1000 "$1"; tail -n 3 "$T/calls.jsonl" | jq -c '.outcome = "refusal"' > "$T/r"; head -n -3 "$T/calls.jsonl" > "$T/c"; cat "$T/c" "$T/r" > "$T/calls.jsonl"; }
# _on <channel>=<release>... — both agents' channels. v1.2.0 and later hold the new model.
_on() {
  local a c
  for a in dev-lead pr-review; do for c in "$@"; do echo "${c#*=}" > "$T/tags/$a-v1-${c%%=*}"; done; done
}
_at() { cat "$T/tags/$1-v1-$2"; }

# _run_setup — record 41: Sonnet 5.6 over 5.5 on action and duck, on stable everywhere, closed.
_run_setup() {
  mkdir -p "$T/bin" "$T/sent" "$T/tags"
  export GH_LOG="$T/gh.log" SHA OLD_CONFIG; : > "$GH_LOG"
  # written by the promotion itself, so it has the real file's layout
  mo_edit_config "$OLD_CONFIG" claude-sonnet-5-6 claude "$(mo_catalog_entry claude sonnet-5.5-5.6 41)" \
    '{"action": ["claude-sonnet-5-6", "claude-sonnet-5"], "duck": ["claude-sonnet-5-6"]}' > "$T/cfg.json"
  export AI_ENGINES_CONFIG="$T/cfg.json"
  _issue 41 claude-sonnet-5-6 claude-sonnet-5-5 '["action","duck"]' closed
  local s='{"n":60,"timed":60,"p50":1000,"p95":1000,"large":0,"outcomes":0,"refused":0,"tokens":{"in":600000,"cr":0,"cw":0,"out":0}}'
  _event 41 "{\"step\":\"stage\",\"stage\":\"cost\",\"status\":\"pass\",\"reason\":\"ok\",\"trigger\":null,\"baseline\":{\"dev-lead/writer\":$s,\"pr-review/action\":$s,\"pr-review/duck\":$s}}"
  _event 41 '{"step":"promotion-pr","pr":70}'
  _event 41 "{\"step\":\"promotion-merged\",\"pr\":70,\"sha\":\"$SHA\",\"merged_at\":\"2027-01-06T00:00:00Z\"}"
  _event 41 '{"step":"promoted","at":"2027-01-07T09:00:00Z","tasks":["action","duck"]}'
  echo '[]' > "$T/prs.json"; : > "$T/calls.jsonl"
  _on next=v1.3.0 ring0=v1.3.0 ring1=v1.2.0 stable=v1.2.0
  grep -vE '^claude-sonnet-5-[56]' "$ROOT/scripts/lib/model-pricing.tsv" > "$T/prices.tsv"
  printf 'claude-sonnet-5-5*\t2026-01-01\t2.00\t0.20\t2.50\t10.00\nclaude-sonnet-5-6*\t2026-01-01\t2.00\t0.20\t2.50\t10.00\n' >> "$T/prices.tsv"
  jq -n '["next", "ring0", "ring1", "stable"] as $c | {agents: (["dev-lead", "pr-review"] | map({key: ., value: {host: "o/r",
    rings: [range(4) as $i | {channel: $c[$i], order: $i}], gate: {baseline_window_days: 14, transitions: {}}}}) | from_entries)}' > "$T/rings.json"
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
all="$*"; echo "${GH_TOKEN:-} $*" >> "$GH_LOG"
arg() { local k="$1"; shift; while [ $# -gt 0 ]; do [ "$1" != "$k" ] || { echo "$2"; return; }; shift; done; }
field() { local k="$1"; shift; printf '%s\n' "$@" | sed -n "s/^$k=//p"; }
edit() { local f="$1"; shift; jq "$@" "$f" > "$f.new" && mv "$f.new" "$f"; }
# the release a ref stands for
release() { if [ -e "$T/tags/${1//\//-}" ]; then cat "$T/tags/${1//\//-}"; else echo "${1##*/}"; fi; }
case "$*" in
  *"/issues?labels="*) jq -c '[.]' "$T/issues.json" ;;
  *"/issues/comments/"*PATCH*) f="$(field body "$@")"
    for c in "$T"/comments-*.json; do edit "$c" --argjson id "${2##*/}" --rawfile b "${f#@}" 'map(if .id == $id then .body = $b else . end)'; done ;;
  *"/issues/"*"/comments"*) n="${all#*/issues/}"; n="${n%%/*}"; if [ -e "$T/comments-$n.json" ]; then jq -c '[.]' "$T/comments-$n.json"; else echo '[[]]'; fi ;;
  "issue comment"*)
    [ ! -e "$T/comment-fails" ] || exit 1
    [ -e "$T/comments-$3.json" ] || echo '[]' > "$T/comments-$3.json"
    edit "$T/comments-$3.json" --rawfile b "$(arg --body-file "$@")" '. + [{id: (length + 1), user: {login: "github-actions[bot]"}, body: $b}]' ;;
  "issue edit"*)
    [ ! -e "$T/edit-fails-$3" ] || exit 1
    l="$(arg --add-label "$@")"; [ "$l" != for-human-analysis ] || [ ! -e "$T/analysis-fails" ] || exit 1
    [ -z "$l" ] || edit "$T/issues.json" --argjson n "$3" --arg l "$l" 'map(if .number == $n then .labels += [{name: $l}] else . end)'
    l="$(arg --remove-label "$@")"; [ -z "$l" ] || edit "$T/issues.json" --argjson n "$3" --arg l "$l" 'map(if .number == $n then .labels |= map(select(.name != $l)) else . end)' ;;
  "issue reopen"*) [ ! -e "$T/reopen-fails" ] || exit 1; edit "$T/issues.json" --argjson n "$3" 'map(if .number == $n then .state = "open" else . end)' ;;
  "label create"*) ;;
  *"/canary-rings.json"*) cat "$T/rings.json" ;;
  "api orgs/o/repos"*) echo o/r:main ;;
  *"/actions/artifacts --paginate"*) echo '{"artifacts":[{"id":3,"name":"token-usage-5","expired":false,"created_at":"2099-01-08T00:00:00Z","workflow_run":{"id":5,"repository_id":1,"head_repository_id":1,"head_branch":"main"}}]}' ;;
  *"/actions/artifacts/"*"/zip"*)
    [ ! -e "$T/zip-fails" ] || exit 1
    python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1], "w").write(sys.argv[2], "s.jsonl")' "$T/calls.zip" "$T/calls.jsonl"; cat "$T/calls.zip" ;;
  "pr list"*"--head"*) [ ! -e "$T/pr-list-fails" ] || exit 1; jq -c --arg h "$(arg --head "$@")" '[.[] | select(.headRefName == $h) | {number, url, createdAt, isCrossRepository}]' "$T/prs.json" ;;
  "pr list"*) jq -c '[.[] | select(.state == "open")]' "$T/prs.json" ;;
  "pr create"*)
    [ ! -e "$T/create-fails" ] || exit 1
    cp "$(arg --body-file "$@")" "$T/sent/pr.md"
    edit "$T/prs.json" --arg h "$(arg --head "$@")" --arg b "$(arg --base "$@")" --arg s "$SHA" '(80 + length) as $n | . + [{number: $n, url: "https://github.com/o/r/pull/\($n)", state: "open", headRefName: $h,
      isCrossRepository: false, isDraft: false, draft: false, autoMergeRequest: null, auto_merge: null, merged: false, head: {sha: $s}, base: {ref: $b, repo: {default_branch: "main"}}}]'
    # created, but the answer got lost
    [ ! -e "$T/create-lost" ] || exit 1
    jq -r '.[-1].url' "$T/prs.json" ;;
  "pr merge"*"--disable-auto"*) edit "$T/prs.json" --argjson n "$3" 'map(if .number == $n then .autoMergeRequest = null | .auto_merge = null else . end)' ;;
  "pr merge"*"--auto"*) edit "$T/prs.json" --argjson n "$3" 'map(if .number == $n then .autoMergeRequest = {} | .auto_merge = {} else . end)' ;;
  "pr ready"*"--undo"*) edit "$T/prs.json" --argjson n "$3" 'map(if .number == $n then .isDraft = true | .draft = true else . end)' ;;
  "api repos/o/r/pulls/"*) [ ! -e "$T/pr-read-fails" ] || exit 1; jq -c --argjson n "${2##*/}" '.[] | select(.number == $n)' "$T/prs.json" ;;
  *timelineItems*) jq -c '.[-1] | {data: {repository: {pullRequest: {number, state: "OPEN", headRefOid: .head.sha, baseRefName: "main",
      timelineItems: {pageInfo: {hasPreviousPage: false}, nodes: []}, comments: {totalCount: 0, nodes: []}, reviews: {nodes: []}}}}}' "$T/prs.json" ;;
  *mergeQueueEntry*) jq -c '.[-1] | {data: {repository: {pullRequest: {id: "PR_1", state: "OPEN", headRefOid: .head.sha, mergeQueueEntry: null, latestOpinionatedReviews: {nodes: []}}}}}' "$T/prs.json" ;;
  *git/matching-refs/tags/*) a="${all#*/tags/}"; a="${a%%/*}"
    more='[]'; [ ! -e "$T/more-$a" ] || more="$(cat "$T/more-$a")"
    jq -nc --arg a "$a" --argjson more "$more" '[["v1-next", "v1-ring0", "v1-ring1", "v1-stable", "v1.0.0", "v1.1.0", "v1.2.0", "v1.3.0"] + $more | map({ref: "refs/tags/\($a)/\(.)"})]' ;;
  "api repos/o/r/commits/$SHA"*) [ ! -e "$T/parent-fails" ] || exit 1; echo parent ;;
  *"/contents/config/ai-engines.json?ref=parent"*) cat "$OLD_CONFIG" ;;
  *"/contents/config/ai-engines.json?ref="*) r="$(release "${all##*ref=}")"
    [[ "$r" != v0.* && "$r" != "$(cat "$T/bare" 2>/dev/null)" ]] || { echo "gh: ($(cat "$T/no-config"))" >&2; exit 1; }
    if [[ "$r" < v1.2.0 ]]; then cat "$OLD_CONFIG"; else cat "$T/cfg-new.json"; fi ;;
  *"/compare/$SHA..."*) r="${all#*...}"; r="$(release "${r%%\?*}")"; if [[ "$r" < v1.2.0 || "$r" = v2.0.0 ]]; then echo behind; else echo ahead; fi ;;
  *"/compare/"*) l="${all#*/compare/}"; r="${l#*...}"; if [ "$(release "${l%%...*}")" = "$(release "${r%%\?*}")" ]; then echo identical; else echo ahead; fi ;;
  "workflow run canary-rollout.yml"*)
    [ ! -e "$T/dispatch-fails" ] || { echo "HTTP 403" >&2; exit 1; }
    # a release that somebody moves forward while the others go back
    [ ! -e "$T/meddle" ] || [ "$(field agent "$@")" = dev-lead ] || { echo v1.2.0 > "$T/tags/dev-lead-v1-stable"; unlink "$T/meddle"; }
    # a person closes the restore pull request while this channel is moved
    [ ! -e "$T/closes" ] || edit "$T/prs.json" 'map(.state = "closed")'
    [ -e "$T/no-move" ] || field to "$@" > "$T/tags/$(field agent "$@")-$(field ring "$@")" ;;
  *git/trees*)   cat > "$T/sent/tree.json"; echo "$SHA" ;;
  *"git/commits/"*) jq -r .message "$T/branch-${2##*/}" ;;
  *git/commits*) cat > "$T/sent/commit.json"; echo "$SHA" ;;
  # one branch, kept as the commit it is on
  *"git/refs -X POST"*) [ ! -e "$T/branch-$SHA" ] || { echo "HTTP 422" >&2; exit 1; }; cp "$T/sent/commit.json" "$T/branch-$SHA" ;;
  *"git/ref/heads/"*) [ -e "$T/branch-$SHA" ] || exit 1; echo "$SHA" ;;
  *"git/refs/heads/"*DELETE*) [ ! -e "$T/create-fails" ] || exit 1; unlink "$T/branch-$SHA" ;;
  *"git/refs/heads/"*PATCH*) cp "$T/sent/commit.json" "$T/branch-$SHA" ;;
  *) echo "gh stub: unexpected call: $*" >&2; exit 1 ;;
esac
SH
  chmod +x "$T/bin/gh"
  cp "$T/cfg.json" "$T/cfg-new.json"
  export PATH="$T/bin:$PATH" GITHUB_REPOSITORY=o/r GITHUB_STEP_SUMMARY="$T/summary.md" GH_TOKEN=actions MODEL_PROMOTE_PAT=pat \
    WATCH_SWITCH_VALUE=true KILL_SWITCH_VALUE="" DEFAULT_BRANCH=main MODEL_WATCH_POLL_SECONDS=0 MODEL_WATCH_POLLS=2 \
    COLLECT_RETRY_DELAY=0 MQ_READ_RETRY_DELAY_SEC=0 MODEL_GATES_NOW=2027-01-08T08:30:00Z PRICING_TABLE="$T/prices.tsv"
}
_steps() { mg_events < "$T/comments-${1:-41}.json" | jq -r '[.[4:][] | if .moves then .step as $s | .moves[] | "\($s):\(.agent)/\(.channel)=\(.to)" else .step + (if .verdict then "=" + .verdict elif .trigger then ":" + .trigger else "" end) end] | join(" ")'; }
_paused() { jq -e --argjson n "${1:-41}" '.[] | select(.number == $n) | any(.labels[]; .name == "model-onboarding:paused")' "$T/issues.json" >/dev/null; }
_untouched() { ! grep -qE 'pr create|pr merge|workflow run|issue (comment|edit|reopen)|PATCH' "$GH_LOG" || false; }
ALL_BACK="channel-rollback:dev-lead/v1-stable=v1.1.0 channel-rollback:dev-lead/v1-ring1=v1.1.0 channel-rollback:dev-lead/v1-ring0=v1.1.0 channel-rollback:dev-lead/v1-next=v1.1.0 channel-rollback:pr-review/v1-stable=v1.1.0 channel-rollback:pr-review/v1-ring1=v1.1.0 channel-rollback:pr-review/v1-ring0=v1.1.0 channel-rollback:pr-review/v1-next=v1.1.0"

@test "script: a model within tolerance is reported in one comment, which is brought up to date and not repeated" {
  _run_setup
  _calls 60
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "watch=ok" ]
  ! _paused || false
  # 4 hours later it is not due; a day later the same comment is edited
  MODEL_GATES_NOW=2027-01-08T12:51:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'orgs/o/repos' "$GH_LOG")" -eq 1 ]
  _calls 60 10000 1000 2027-01-08T20:00:00Z
  MODEL_GATES_NOW=2027-01-09T08:20:00Z run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "watch=ok" ]
  [ "$(mg_events < "$T/comments-41.json" | jq -r '.[-1].at')" = 2027-01-09T08:20:00Z ]
  ! grep -qE 'pr create|workflow run' "$GH_LOG" || false
}

# _gemini_setup — record 41 as a Gemini rollout instead: gemini-9-flash over 3.8 on triage.
_gemini_setup() {
  _run_setup
  mo_edit_config "$OLD_CONFIG" gemini-9-flash gemini "$(mo_catalog_entry gemini gemini-9-flash 41)" \
    '{"triage": ["gemini-9-flash", "gemini-3.8-flash"]}' > "$T/cfg.json"
  cp "$T/cfg.json" "$T/cfg-new.json"
  printf 'gemini-9-flash\t2026-01-01\t2.00\t0.20\t2.50\t10.00\n' >> "$T/prices.tsv"
  rm "$T/issues.json" "$T/comments-41.json"
  _issue 41 gemini-9-flash gemini-3.8-flash '["triage"]' closed
  jq '.[0].body |= sub("\"provider\":\"claude\""; "\"provider\":\"gemini\"")' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  local e i='"incumbent":"gemini-3.8-flash"' s='{"n":60,"timed":60,"p50":1000,"p95":1000,"large":0,"outcomes":0,"refused":0,"rates":"2.00 0.20 2.50 10.00","tokens":{"in":600000,"cr":0,"cw":0,"out":0}}'
  for e in "\"step\":\"stage\",\"stage\":\"cost\",\"status\":\"pass\",\"reason\":\"ok\",\"trigger\":null,\"baseline\":{\"pr-review/triage\":$s,\"dev-lead/writer\":$s}" \
    '"step":"promotion-pr","pr":70' \
    "\"step\":\"promotion-merged\",\"pr\":70,\"sha\":\"$SHA\",\"merged_at\":\"2027-01-06T00:00:00Z\"" \
    '"step":"promoted","at":"2027-01-07T09:00:00Z","tasks":["triage"]'; do _event 41 "{$i,$e}"; done
}
# _gemini_calls <n> [input tokens] — as _calls, for the streams of triage.
_gemini_calls() {
  _calls "$@"
  jq -c 'select(.tier != "duck") | .engine = "gemini" | .model = "gemini-9-flash" | if .tier == "action" then .tier = "triage" else . end' "$T/calls.jsonl" > "$T/g"
  mv "$T/g" "$T/calls.jsonl"
}

@test "script: a healthy Gemini model is watched and changes nothing (#2131)" {
  _gemini_setup
  _gemini_calls 60
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "watch=ok" ]
  ! grep -qE 'pr create|workflow run' "$GH_LOG" || false
}

@test "script: a Gemini regression restores the Gemini chains alone and rolls the channels back (#2131)" {
  _gemini_setup
  _gemini_calls 60 13000
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "pause:cost_beyond_tolerance rollback-pr $ALL_BACK" ]
  _paused
  jq -r '.tree[0].content' "$T/sent/tree.json" > "$T/restored.json"
  [ "$(jq -cS .tasks "$T/restored.json")" = "$(jq -cS .tasks "$OLD_CONFIG")" ]
  python3 "$ROOT/scripts/validate-ai-engines.py" --config "$T/restored.json"
}

@test "script: the interval comes from the policy file" {
  _run_setup
  _calls 60
  sed 's/^  interval_hours: .*/  interval_hours: 4/' "$ROOT/config/model-rollout-policy.yml" > "$T/policy.yml"
  export MODEL_ROLLOUT_POLICY="$T/policy.yml"
  run bash "$SCRIPT"
  MODEL_GATES_NOW=2027-01-08T12:51:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(mg_events < "$T/comments-41.json" | jq -r '.[-1].at')" = 2027-01-08T12:51:00Z ]
}

@test "script: a cost regression pauses, restores both models by pull request and rolls every channel back, in one run" {
  _run_setup
  _calls 60 13000
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "pause:cost_beyond_tolerance rollback-pr $ALL_BACK" ]
  _paused
  [ "$(jq -r '.[0].state' "$T/issues.json")" = open ]
  jq -r '.[4].body' "$T/comments-41.json" | grep -q 'cost per call is 30% up'
  # the pull request: only the chains, both models, armed for auto-merge, nothing approved
  jq -r '.tree[0].content' "$T/sent/tree.json" > "$T/restored.json"
  [ "$(jq -cS .tasks "$T/restored.json")" = "$(jq -cS .tasks "$OLD_CONFIG")" ]
  python3 "$ROOT/scripts/validate-ai-engines.py" --config "$T/restored.json"
  grep -q "^pat pr merge 80 .*--auto --squash --match-head-commit $SHA" "$GH_LOG"
  grep -q 'Refs #41' "$T/sent/pr.md"
  ! grep -qE 'pr review|--admin|/reviews' "$GH_LOG" || false
  # the Release Manager is asked for a real move, and no tag is written here
  grep -q '^pat workflow run canary-rollout.yml -R combsmith/.github .*command=rollback.*agent=pr-review.*ring=v1-stable .*to=v1.1.0.*dry_run=false' "$GH_LOG"
  ! grep -E 'git/refs/tags|git/tags' "$GH_LOG" | grep -q -- '-X' || false
}

@test "script: a rollback is finished once main and every channel run the previous model again; the label stays" {
  _run_setup
  _calls 60 13000
  run bash "$SCRIPT"
  # nothing is repeated while the pull request waits
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'pr create' "$GH_LOG")" -eq 1 ]
  [ "$(grep -c 'workflow run' "$GH_LOG")" -eq 8 ]
  # the Release Manager cut a release from main before the merge: that one goes back too
  _on next=v1.3.0
  cp "$OLD_CONFIG" "$T/cfg.json"
  jq 'map(.state = "closed" | .merged = true)' "$T/prs.json" > "$T/p" && mv "$T/p" "$T/prs.json"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_at dev-lead next)" = v1.1.0 ]
  [[ "$(_steps)" == *"channel-rollback:pr-review/v1-next=v1.1.0 rolled-back" ]]
  _paused
  : > "$GH_LOG"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  _untouched
}

@test "script: a channel that is moved forward again during the rollback keeps it open" {
  _run_setup
  _calls 60 13000
  # main has the previous chains already
  jq '.[0] |= (.state = "open" | .labels += [{name: "model-onboarding:paused"}])' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  _event 41 '{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-08T04:00:00Z"}'
  cp "$OLD_CONFIG" "$T/cfg.json"
  touch "$T/meddle"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_at dev-lead stable)" = v1.2.0 ]
  [[ "$(_steps)" != *rolled-back* ]]
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_at dev-lead stable)" = v1.1.0 ]
  [[ "$(_steps)" == *rolled-back ]]
}

@test "script: a closed restore pull request of an earlier regression does not stop the next one" {
  _run_setup
  _calls 60 13000
  # its comment failed, so it is on no record; a person closed it and lifted that pause
  echo '[{"number":80,"url":"https://github.com/o/r/pull/80","createdAt":"2027-01-07T01:00:00Z","state":"closed","merged":false,"headRefName":"model-rollback/41-claude-sonnet-5-6","isCrossRepository":false}]' > "$T/prs.json"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[-1].headRefName' "$T/prs.json")" = model-rollback/41-claude-sonnet-5-6-2 ]
  [[ "$(_steps)" == *"rollback-pr $ALL_BACK" ]]
}

@test "script: a model that a person kept with a higher cost is not paused for its cost again, but is for its latency" {
  _run_setup
  _event 41 '{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-07T04:00:00Z"}'
  _calls 60 13000
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$(_steps)" == *watch=ok ]]
  ! grep -qE 'workflow run|--add-label' "$GH_LOG" || false
  jq -r '.[-1].body' "$T/comments-41.json" | grep -q 'A person kept the model with this'
  _calls 60 13000 9000
  MODEL_GATES_NOW=2027-01-10T08:30:00Z run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$(_steps)" == *"pause:latency_beyond_tolerance "* ]]
}

@test "script: a promotion that paused on its way through the rings is rolled back on the channels it reached" {
  _run_setup
  jq '.[0] |= (.state = "open" | .labels += [{name: "model-onboarding:paused"}])' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  jq 'del(.[3])' "$T/comments-41.json" > "$T/c" && mv "$T/c" "$T/comments-41.json"
  _event 41 '{"step":"pause","trigger":"latency_beyond_tolerance","merged":true,"at":"2027-01-08T04:00:00Z"}'
  _on next=v1.2.0 ring0=v1.1.0 ring1=v1.1.0 stable=v1.0.0
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "rollback-pr channel-rollback:dev-lead/v1-next=v1.1.0 channel-rollback:pr-review/v1-next=v1.1.0" ]
  [ "$(_at dev-lead stable)" = v1.0.0 ]
}

@test "script: insufficient data and unread records never roll back" {
  _run_setup
  _calls 20 13000
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "watch=insufficient" ]
  _calls 60 13000 1000 2027-01-09T01:00:00Z
  touch "$T/zip-fails"
  MODEL_GATES_NOW=2027-01-09T08:30:00Z run bash "$SCRIPT"
  [[ "$(_steps)" != *pause* ]]
  ! _paused || false
  ! grep -qE 'pr create|workflow run' "$GH_LOG" || false
}

@test "script: a regression of the last day is found after days of healthy calls" {
  _run_setup
  local d
  for d in 06 07 08; do _calls 200 10000 1000 "2027-01-${d}T12:00:00Z"; done
  _calls 60 13000 1000 2027-01-09T12:00:00Z
  MODEL_GATES_NOW=2027-01-10T08:30:00Z run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$(_steps)" == "pause:cost_beyond_tolerance "* ]]
}

@test "script: after missed runs, a regression of the last interval and one of the missed days are both found" {
  _run_setup
  local d
  _event 41 '{"step":"watch","verdict":"ok","at":"2027-01-08T08:30:00Z"}'
  # four intervals were missed: many healthy calls, then a dearer last day
  for d in 09 10 11; do _calls 200 10000 1000 "2027-01-${d}T06:00:00Z"; done
  _calls 60 13000 1000 2027-01-12T06:00:00Z
  cp "$T/comments-41.json" "$T/before.json"; cp "$T/issues.json" "$T/issues-before.json"
  MODEL_GATES_NOW=2027-01-12T08:30:00Z run bash "$SCRIPT"
  echo "$output"
  [[ "$(_steps)" == *"pause:cost_beyond_tolerance "* ]]
  # the other way round: the missed days were dearer, and the last day has many healthy calls
  cp "$T/before.json" "$T/comments-41.json"; cp "$T/issues-before.json" "$T/issues.json"; echo '[]' > "$T/prs.json"; : > "$T/calls.jsonl"
  _on next=v1.3.0 ring0=v1.3.0 ring1=v1.2.0 stable=v1.2.0
  _calls 60 13000 1000 2027-01-10T06:00:00Z
  _calls 600 10000 1000 2027-01-12T06:00:00Z
  MODEL_GATES_NOW=2027-01-12T08:30:00Z run bash "$SCRIPT"
  echo "$output"
  [[ "$(_steps)" == *"pause:cost_beyond_tolerance "* ]]
}

@test "script: a late first evaluation also judges the missed days and the last one together" {
  _run_setup
  # one refusal in each part is no spike, two in both together are
  _calls 60 10000 1000 2027-01-06T12:00:00Z; _refused 2027-01-06T12:00:00Z
  _calls 60 10000 1000 2027-01-08T06:00:00Z; _refused 2027-01-08T06:00:00Z
  jq -c 'if .outcome then . else .outcome = "ok" end' "$T/calls.jsonl" > "$T/c" && mv "$T/c" "$T/calls.jsonl"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$(_steps)" == "pause:refusal_or_error_rate_spike "* ]]
}

@test "script: a task with too few calls in a day is judged on all of them since the merge" {
  _run_setup
  local d
  for d in 06 07 08; do _calls 15 13000 1000 "2027-01-${d}T12:00:00Z"; done
  MODEL_GATES_NOW=2027-01-09T08:30:00Z run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "watch=insufficient" ]
  _calls 15 13000 1000 2027-01-09T12:00:00Z
  MODEL_GATES_NOW=2027-01-10T08:30:00Z run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  _paused
  [[ "$(_steps)" == *" pause:cost_beyond_tolerance "* ]]
}

@test "script: off by default and under the kill switch nothing is read, evaluated or rolled back" {
  _run_setup
  _calls 60 13000
  WATCH_SWITCH_VALUE="" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"MODEL_ONBOARDING_WATCH"* ]]
  KILL_SWITCH_VALUE=true run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "script: the kill switch also stops a rollback that was under way" {
  _run_setup
  jq '.[0] |= (.state = "open" | .labels += [{name: "model-onboarding:paused"}])' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  _event 41 '{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-08T04:00:00Z"}'
  KILL_SWITCH_VALUE=true run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "script: a rollout already started on one of the tasks is paused too, one on other tasks is not" {
  _run_setup
  _issue 42 claude-sonnet-5-7 claude-sonnet-5-6 '["duck"]'
  _issue 43 claude-opus-5-7 claude-opus-5-6 '["deep"]'
  _issue 44 claude-sonnet-5-8 claude-sonnet-5-6 '["action"]' open queued
  _calls 60 13000
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  _paused 42
  ! _paused 43 || false
  ! _paused 44 || false
  [ "$(mg_events < "$T/comments-42.json" | jq -c '[.[-1].step, .[-1].trigger, .[-1].merged]')" = '["pause","cost_beyond_tolerance",false]' ]
  jq -r '.[-1].body' "$T/comments-42.json" | grep -q '#41'
}

@test "script: a rollout paused by an earlier one is not evaluated in the same run" {
  _run_setup
  # it runs triage on main, is merged and is due as well
  _issue 42 claude-haiku-4-5-20251001 claude-haiku-4-5 '["triage","duck"]'
  _event 42 "{\"incumbent\":\"claude-haiku-4-5\",\"step\":\"promotion-merged\",\"pr\":71,\"sha\":\"$SHA\",\"merged_at\":\"2027-01-06T00:00:00Z\"}"
  _calls 60 13000
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  _paused 42
  [ "$(mg_events < "$T/comments-42.json" | jq -c 'map(.step)')" = '["promotion-merged","pause"]' ]
}

@test "script: a related rollout that could not be paused is paused by the next run" {
  _run_setup
  _issue 42 claude-sonnet-5-7 claude-sonnet-5-6 '["duck"]'
  _calls 60 13000
  touch "$T/edit-fails-42"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 1 ]
  ! _paused 42 || false
  rm "$T/edit-fails-42"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  _paused 42
  # and not a second time
  run bash "$SCRIPT"
  [ "$(mg_events < "$T/comments-42.json" | jq '[.[] | select(.step == "pause")] | length')" -eq 1 ]
}

@test "script: a rollback is not recorded as finished while a related rollout could not be paused" {
  _run_setup
  _issue 42 claude-sonnet-5-7 claude-sonnet-5-6 '["duck"]'
  _calls 60 13000
  touch "$T/edit-fails-42"
  run bash "$SCRIPT"
  cp "$OLD_CONFIG" "$T/cfg.json"
  jq 'map(.state = "closed" | .merged = true)' "$T/prs.json" > "$T/p" && mv "$T/p" "$T/prs.json"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$(_steps)" != *rolled-back* ]]
  rm "$T/edit-fails-42"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  _paused 42
  [[ "$(_steps)" == *rolled-back ]]
}

@test "script: a regression record that could not be reopened or labelled is retried, and the rollback goes on meanwhile" {
  _run_setup
  _calls 60 13000
  touch "$T/reopen-fails" "$T/analysis-fails"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 1 ]
  [ "$(_at dev-lead stable)" = v1.1.0 ]
  # main is restored as well: only the record itself is unfinished
  cp "$OLD_CONFIG" "$T/cfg.json"
  jq 'map(.state = "closed" | .merged = true)' "$T/prs.json" > "$T/p" && mv "$T/p" "$T/prs.json"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$(_steps)" != *rolled-back* ]]
  unlink "$T/reopen-fails"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [ "$(jq -r '.[0].state' "$T/issues.json")" = open ]
  [[ "$(_steps)" != *rolled-back* ]]
  unlink "$T/analysis-fails"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  jq -e '.[0].labels | any(.name == "for-human-analysis")' "$T/issues.json"
  [[ "$(_steps)" == *rolled-back ]]
}

@test "script: a related rollout that is paused already is held again on every run" {
  _run_setup
  _issue 42 claude-sonnet-5-7 claude-sonnet-5-6 '["duck"]' open paused
  jq -n --arg s "$SHA" '[{number: 90, url: "u", state: "open", headRefName: "PREFIX42-x", isCrossRepository: false, isDraft: false, draft: false, autoMergeRequest: {}, auto_merge: {}, merged: false, head: {sha: $s}, base: {ref: "main", repo: {default_branch: "main"}}}]' \
    | sed "s|PREFIX|$(sed -n 's/^BRANCH_PREFIX=//p' "$ROOT/scripts/model-promote.sh" | tr -d "\"'")|" > "$T/prs.json"
  _calls 60 13000
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.[] | select(.number == 90) | [.isDraft]' "$T/prs.json")" = '[true]' ]
  [ "$(jq -c '.[] | select(.number == 90) | .autoMergeRequest' "$T/prs.json")" = null ]
  grep -q 'pr merge 90 .*--disable-auto' "$GH_LOG"
  [ ! -e "$T/comments-42.json" ]
}

@test "script: a channel goes back to a release of its own major" {
  _run_setup
  echo '["v2-next", "v2.0.0", "v2.1.0"]' > "$T/more-dev-lead"
  echo v2.1.0 > "$T/tags/dev-lead-v2-next"
  _calls 60 13000
  run bash "$SCRIPT"
  echo "$output"
  grep -q 'workflow run .*agent=dev-lead .*ring=v1-stable .*to=v1.1.0' "$GH_LOG"
  grep -q 'workflow run .*agent=dev-lead .*ring=v2-next .*to=v2.0.0' "$GH_LOG"
  # the older major's channel goes back too, by its own name: a bare `next` would move v2-next
  grep -q 'workflow run .*agent=dev-lead .*ring=v1-next .*to=v1.1.0' "$GH_LOG"
  [ "$(_at dev-lead next)" = v1.1.0 ]
}

@test "script: a channel whose release has no model config does not stop the watch; any other failed read does" {
  _run_setup
  cp "$OLD_CONFIG" "$T/cfg.json"
  echo '["v0-next", "v0-ring0", "v0-ring1", "v0-stable", "v0.9.0"]' > "$T/more-dev-lead"
  local c; for c in next ring0 ring1 stable; do echo v0.9.0 > "$T/tags/dev-lead-v0-$c"; done
  _calls 60
  echo 'HTTP 502' > "$T/no-config"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 1 ]
  _untouched
  echo 'HTTP 404' > "$T/no-config"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "watch=ok" ]
}

@test "script: a rollback release without a model config does not stop the watch, and a person picks the release" {
  _run_setup
  cp "$OLD_CONFIG" "$T/cfg.json"
  echo v1.1.0 > "$T/bare"; echo 'HTTP 404' > "$T/no-config"
  _calls 60 13000
  run bash "$SCRIPT"
  echo "$output"; cat "$T/comments-41.json"
  _paused
  grep -q 'no release from before the change with a model config was found for dev-lead, pr-review' "$T/comments-41.json"
  ! grep -q 'workflow run' "$GH_LOG" || false
}

@test "script: a model that main has moved on from is watched while a channel still serves it" {
  _run_setup
  cp "$OLD_CONFIG" "$T/cfg.json"
  _calls 60
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "watch=ok" ]
}

@test "script: a model that main has moved on from is not watched once no channel serves it" {
  _run_setup
  cp "$OLD_CONFIG" "$T/cfg.json"
  _on next=v1.1.0 ring0=v1.1.0 ring1=v1.1.0 stable=v1.1.0
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  _untouched
}

@test "script: no channel is read for a rollout that is not merged yet" {
  _run_setup
  echo '[]' > "$T/issues.json"
  _issue 45 claude-sonnet-5-7 claude-sonnet-5-6 '["duck"]'
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  ! grep -qE 'canary-rings|matching-refs|contents/config' "$GH_LOG" || false
}

@test "script: a rollback the Release Manager's repository refuses is said once with the commands to run, and the rest is done" {
  _run_setup
  _calls 60 13000
  touch "$T/dispatch-fails"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 1 ]
  [ "$(_steps)" = "pause:cost_beyond_tolerance rollback-pr rollback-stopped" ]
  _paused
  jq -r '.[-1].body' "$T/comments-41.json" > "$T/stop.md"
  grep -q '| `dev-lead` | `v1-stable` | `v1.1.0` |' "$T/stop.md"
  grep -q '| `pr-review` | `v1-next` | `v1.1.0` |' "$T/stop.md"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [ "$(_steps)" = "pause:cost_beyond_tolerance rollback-pr rollback-stopped" ]
}

@test "script: a channel that does not move in time is an error, is not recorded as moved, and is tried again" {
  _run_setup
  _calls 60 13000
  touch "$T/no-move"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [ "$(_steps)" = "pause:cost_beyond_tolerance rollback-pr" ]
  # the runs of one agent share a concurrency group: a second dispatch would replace a waiting one
  [ "$(grep -c 'workflow run' "$GH_LOG")" -eq 2 ]
  rm "$T/no-move"
  run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "pause:cost_beyond_tolerance rollback-pr $ALL_BACK" ]
}

@test "script: a restore pull request that a person closed stops the rollback" {
  _run_setup
  jq '.[0] |= (.state = "open" | .labels += [{name: "model-onboarding:paused"}])' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  _event 41 '{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-08T04:00:00Z"}'
  _event 41 '{"step":"rollback-pr","pr":80}'
  echo '[{"number":80,"state":"closed","merged":false,"draft":false,"headRefName":"model-rollback/41-claude-sonnet-5-6","isCrossRepository":false}]' > "$T/prs.json"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  _untouched
}

@test "script: a restore pull request that cannot be read moves no channel, as a person can have closed it" {
  _run_setup
  jq '.[0] |= (.state = "open" | .labels += [{name: "model-onboarding:paused"}])' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  _event 41 '{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-08T04:00:00Z"}'
  echo '[{"number":80,"state":"closed","merged":false,"draft":false,"createdAt":"2027-01-08T04:01:00Z","headRefName":"model-rollback/41-claude-sonnet-5-6","isCrossRepository":false}]' > "$T/prs.json"
  # not on record, and the search for it fails
  touch "$T/pr-list-fails"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -ne 0 ]
  ! grep -q 'command=rollback' "$GH_LOG" || false
  # found, and the comment that records it fails; the read of the promotion commit does not matter
  rm "$T/pr-list-fails"; touch "$T/comment-fails" "$T/parent-fails"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -ne 0 ]
  ! grep -q 'command=rollback' "$GH_LOG" || false
  # on record, and reading it fails
  rm "$T/comment-fails" "$T/parent-fails"; touch "$T/pr-read-fails"
  _event 41 '{"step":"rollback-pr","pr":80}'
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -ne 0 ]
  ! grep -q 'command=rollback' "$GH_LOG" || false
}

@test "script: closing the restore pull request while the channels are moved stops the other channels" {
  _run_setup
  _calls 60 13000
  touch "$T/closes"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'command=rollback' "$GH_LOG")" -eq 1 ]
  [[ "$(_steps)" != *rolled-back* ]]
}

@test "script: a pull request that cannot be read in the run that paused does not keep the channels waiting" {
  _run_setup
  _calls 60 13000
  touch "$T/pr-read-fails"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -ne 0 ]
  grep -q 'command=rollback' "$GH_LOG"
}

@test "script: a closed restore pull request stops the rollback even after main moved on" {
  _run_setup
  cp "$OLD_CONFIG" "$T/cfg.json"
  jq '.[0] |= (.state = "open" | .labels += [{name: "model-onboarding:paused"}])' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  _event 41 '{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-08T04:00:00Z"}'
  _event 41 '{"step":"rollback-pr","pr":80}'
  echo '[{"number":80,"state":"closed","merged":false,"draft":false,"headRefName":"model-rollback/41-claude-sonnet-5-6","isCrossRepository":false}]' > "$T/prs.json"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  ! grep -q 'rolled-back' "$GH_LOG" || false
}

@test "script: a closed restore pull request that is on no record stops the rollback after main moved on" {
  _run_setup
  cp "$OLD_CONFIG" "$T/cfg.json"
  jq '.[0] |= (.state = "open" | .labels += [{name: "model-onboarding:paused"}])' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  _event 41 '{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-08T04:00:00Z"}'
  echo '[{"number":80,"state":"closed","merged":false,"draft":false,"headRefName":"model-rollback/41-claude-sonnet-5-6","isCrossRepository":false}]' > "$T/prs.json"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  ! grep -qE 'command=rollback|pr create' "$GH_LOG" || false
}

@test "script: a task that main has moved on is watched while a channel still serves the model on it" {
  _run_setup
  # main moved duck on; only the duck calls regress
  jq --slurpfile old "$OLD_CONFIG" '.tasks.duck = $old[0].tasks.duck' "$T/cfg.json" > "$T/x" && mv "$T/x" "$T/cfg.json"
  _calls 60 13000
  jq -c 'select(.tier == "duck")' "$T/calls.jsonl" > "$T/c" && mv "$T/c" "$T/calls.jsonl"
  run bash "$SCRIPT"
  echo "$output"
  _paused
}

@test "script: a channel of an agent that does not serve the task is not moved" {
  _run_setup
  # main and the channels moved action on; duck, which only pr-review serves, still runs it
  jq --slurpfile old "$OLD_CONFIG" '.tasks.action = $old[0].tasks.action' "$T/cfg.json" > "$T/x" && cp "$T/x" "$T/cfg-new.json" && mv "$T/x" "$T/cfg.json"
  _calls 60 13000
  run bash "$SCRIPT"
  echo "$output"
  _paused
  [ "$(_at pr-review stable)" = v1.1.0 ]
  [ "$(_at dev-lead stable)" = v1.2.0 ]
  ! grep -q 'workflow run.*agent=dev-lead' "$GH_LOG" || false
}

@test "script: a retired model on another task stops a channel move that brings it back, not one that leaves it as it is" {
  _run_setup
  _calls 60 13000
  local with='.tasks.deep.gemini = ["gemini-gone"]'
  jq "$with" "$OLD_CONFIG" > "$T/old.json"; export OLD_CONFIG="$T/old.json"
  run bash "$SCRIPT"
  echo "$output"
  [ "$(_at pr-review stable)" = v1.2.0 ]
  [[ "$(_steps)" == *rollback-stopped* ]]
  jq -r '.[-1].body' "$T/comments-41.json" | grep -q 'gemini-gone'
  # the channels run it as well
  jq "$with" "$T/cfg.json" > "$T/cfg-new.json"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_at pr-review stable)" = v1.1.0 ]
}

@test "script: an open restore pull request is not merged once main has moved on" {
  _run_setup
  cp "$OLD_CONFIG" "$T/cfg.json"
  jq '.[0] |= (.state = "open" | .labels += [{name: "model-onboarding:paused"}])' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  _event 41 '{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-08T04:00:00Z"}'
  _event 41 '{"step":"rollback-pr","pr":80}'
  echo '[{"number":80,"state":"open","merged":false,"draft":false,"headRefName":"model-rollback/41-claude-sonnet-5-6","isCrossRepository":false,"auto_merge":null,"head":{"sha":"0123456789012345678901234567890123456789"},"base":{"ref":"main","repo":{"default_branch":"main"}}}]' > "$T/prs.json"
  run bash "$SCRIPT"
  echo "$output"; cat "$GH_LOG"
  [ "$status" -eq 0 ]
  ! grep -Eq 'pr merge|AutoMerge|auto_merge' "$GH_LOG" || false
}

@test "script: a restore pull request whose comment failed is not opened twice" {
  _run_setup
  jq '.[0] |= (.state = "open" | .labels += [{name: "model-onboarding:paused"}])' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  _event 41 '{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-08T04:00:00Z"}'
  touch "$T/comment-fails"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  rm "$T/comment-fails"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'pr create' "$GH_LOG")" -eq 1 ]
  [[ "$(_steps)" == *rollback-pr* ]]
}

@test "script: a restore pull request that was opened although its creation reported an error is kept" {
  _run_setup
  _calls 60 13000
  touch "$T/create-lost"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  ! grep -q 'git/refs/heads/.*DELETE' "$GH_LOG" || false
  [[ "$(_steps)" == *rollback-pr* ]]
}

@test "script: a restore branch left over from a failed run is taken over, anyone else's is not" {
  _run_setup
  _calls 60 13000
  touch "$T/create-fails"
  run bash "$SCRIPT"
  [ "$status" -eq 1 ]
  [ -e "$T/branch-$SHA" ]
  [[ "$(_steps)" != *rollback-pr* ]]
  rm "$T/create-fails"
  # the same branch with a commit of a person
  cp "$T/branch-$SHA" "$T/ours"
  echo '{"message":"by hand"}' > "$T/branch-$SHA"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 1 ]
  [ "$(jq -r .message "$T/branch-$SHA")" = "by hand" ]
  ! grep -q 'git/refs/heads/.*PATCH' "$GH_LOG" || false
  mv "$T/ours" "$T/branch-$SHA"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  grep -q '^pat api repos/o/r/git/refs/heads/model-rollback/41-.*PATCH.*force=false' "$GH_LOG"
  # nothing is displaced: the new commit is on top of the one that was there
  jq -e --arg s "$SHA" '.parents | length == 2 and .[0] == $s' "$T/branch-$SHA"
  [[ "$(_steps)" == *rollback-pr* ]]
}

@test "script: a previous model that is retired by now is left to a person, and nothing is moved" {
  _run_setup
  jq '.models["claude-sonnet-5-5"].status = "retired"' "$T/cfg.json" > "$T/x" && mv "$T/x" "$T/cfg.json"
  _calls 60 13000
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(_steps)" = "pause:cost_beyond_tolerance rollback-stopped" ]
  ! grep -qE 'pr create|workflow run' "$GH_LOG" || false
}

@test "script: a rollback that needs a person moves no channel when its comment fails" {
  _run_setup
  jq '.models["claude-sonnet-5-5"].status = "retired"' "$T/cfg.json" > "$T/x" && mv "$T/x" "$T/cfg.json"
  jq '.[0] |= (.state = "open" | .labels += [{name: "model-onboarding:paused"}])' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  _event 41 '{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-08T04:00:00Z"}'
  touch "$T/comment-fails"
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" != *"channel"* ]]
  ! grep -q 'matching-refs' "$GH_LOG" || false
}

@test "script: a rollback that stops after a ring paused the record is marked for a person too" {
  _run_setup
  jq '.models["claude-sonnet-5-5"].status = "retired"' "$T/cfg.json" > "$T/x" && mv "$T/x" "$T/cfg.json"
  jq '.[0] |= (.state = "open" | .labels += [{name: "model-onboarding:paused"}])' "$T/issues.json" > "$T/i" && mv "$T/i" "$T/issues.json"
  _event 41 '{"step":"pause","trigger":"cost_beyond_tolerance","merged":true,"at":"2027-01-08T04:00:00Z"}'
  run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$(_steps)" == *rollback-stopped ]]
  jq -e '.[] | select(.number == 41) | any(.labels[]; .name == "for-human-analysis")' "$T/issues.json"
}

@test "script: a final evaluation that is days late is still made, once" {
  _run_setup
  _event 41 '{"step":"watch","verdict":"ok","at":"2027-01-19T08:30:00Z"}'
  _calls 60 10000 1000 2027-01-20T12:00:00Z
  # stable on January 7, so the watch ended on the 21st
  MODEL_GATES_NOW=2027-01-26T08:30:00Z run bash "$SCRIPT"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(mg_events < "$T/comments-41.json" | jq -r 'last | "\(.step) \(.at)"')" = "watch 2027-01-26T08:30:00Z" ]
  : > "$GH_LOG"
  MODEL_GATES_NOW=2027-01-27T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  _untouched
}

@test "script: an issue closed before the watch window is not read" {
  _run_setup
  MODEL_GATES_NOW=2027-02-20T08:30:00Z run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  ! grep -q '/issues/41/comments' "$GH_LOG" || false
}

# ── The workflow (AC 4) ──────────────────────────────────────────────────────

@test "workflow: the watch job follows promote on both schedules, with its own switch, the kill switch and only the permissions it needs" {
  yq -o=json . "$ROOT/.github/workflows/model-detection.yml" > "$T/wf.json" 2>/dev/null || yq . "$ROOT/.github/workflows/model-detection.yml" > "$T/wf.json"
  jq -e '.jobs.watch | .needs == "promote" and .if == "${{ !cancelled() }}" and .permissions == {contents: "read", issues: "write"}' "$T/wf.json"
  jq -e '.jobs.watch.steps[-1] | .run == "bash scripts/model-watch.sh" and .env.GH_TOKEN == "${{ github.token }}"
    and .env.WATCH_SWITCH_VALUE == "${{ vars.MODEL_ONBOARDING_WATCH }}" and .env.KILL_SWITCH_VALUE == "${{ vars[steps.policy.outputs.kill_switch] }}"' "$T/wf.json"
  [ "$(bash "$SCRIPT" policy)" = "kill_switch=$(jq -r .kill_switch.repository_variable "$T/policy.json")" ]
}
