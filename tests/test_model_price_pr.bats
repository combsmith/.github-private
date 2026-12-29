#!/usr/bin/env bats
# Tests for the pricing step of model onboarding (#2126, epic #2113):
#   scripts/lib/model-price-pr.sh  the pure functions
#   scripts/model-price-pr.sh      the I/O around them, with `curl` and `gh` stubbed
#   .github/workflows/model-detection.yml  the job that runs it
#
# The price page and the price table are fixtures, so a real price change never
# changes a result here.
#
# Run with: bats tests/test_model_price_pr.bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  SCRIPT="$ROOT/scripts/model-price-pr.sh"
  WORKFLOW="$ROOT/.github/workflows/model-detection.yml"
  # shellcheck source=scripts/lib/model-price-pr.sh
  source "$ROOT/scripts/lib/model-price-pr.sh"
  T="$BATS_TEST_TMPDIR"
  _source_page > "$T/page.md"
  printf '# prices\nclaude-old-1*\t2026-01-01\t1.00\t0.10\t1.25\t5.00\n' > "$T/table.tsv"
}

_source_page() {
  cat <<'MD'
## Model pricing

| Model | Base input tokens | 5m cache writes | 1h cache writes | Cache hits and refreshes | Output tokens |
| :---- | :---- | :---- | :---- | :---- | :---- |
| Claude Nova 6.1 | $8 / MTok | $10 / MTok | $16 / MTok | $0.20 / MTok<sup>1</sup> | $40 / MTok |
| Claude Old 1 ([retired, except on Claude (Google managed)](https://example.com/x)) | $1 / MTok | $1.25 / MTok | $2 / MTok | $0.10 / MTok | $5 / MTok |
| Claude Tiny 6 (for prompts up to 100,000 tokens) | $0.10 / MTok | $0.125 / MTok | $0.20 / MTok | $0.01 / MTok | $0.50 / MTok |
| Claude Tiny 6 (for prompts over 100,000 tokens) | $0.50 / MTok | $0.625 / MTok | $1 / MTok | $0.05 / MTok | $2.50 / MTok |
| Claude Odd 7 (weekends only) | $1 / MTok | $1.25 / MTok | $2 / MTok | $0.10 / MTok | $5 / MTok |
| Claude Free 8 | Contact us | $1.25 / MTok | $2 / MTok | $0.10 / MTok | $5 / MTok |

## Batch processing

| Model | Batch input | Batch output |
| :--- | :--- | :--- |
| Claude Nova 6.1 | $4 / MTok | $20 / MTok |
MD
}

# _tiers <model> — the tiers the fixture page gives a model, in $T/tiers.json.
_tiers() {
  mpp_rates_anthropic < "$T/page.md" > "$T/rates.json" || return 1
  mpp_tiers "$1" "$T/rates.json" > "$T/tiers.json"
}

# _real_page — rows copied from the real pricing page on 2026-12-26: its header, a
# footnote mark, a link note with brackets inside, and a tiered model.
_real_page() {
  cat <<'MD'
| Model | Base input tokens | 5m cache writes | 1h cache writes | Cache hits and refreshes | Output tokens |
| :---- | :---- | :---- | :---- | :---- | :---- |
| Claude Mythos 5 ([limited availability](https://support.claude.com/articles/14604842)) | $10 / MTok | $12.50 / MTok | $20 / MTok | $1 / MTok | $50 / MTok |
| Claude Opus 4.1 ([retired, except on Claude Models on Google Cloud (Google managed) and Bedrock](https://platform.claude.com/docs/en/about-claude/model-deprecations)) | $15 / MTok | $18.75 / MTok | $30 / MTok | $1.50 / MTok | $75 / MTok |
| Claude Sonnet 5 | $2 / MTok<sup>3</sup> | $2.50 / MTok | $4 / MTok | $0.20 / MTok | $10 / MTok<sup>3</sup> |
| Claude Haiku 5.5 (for prompts up to 100,000 tokens) | $0.10 / MTok | $0.125 / MTok | $0.20 / MTok | $0.01 / MTok | $0.50 / MTok |
| Claude Haiku 5.5 (for prompts over 100,000 tokens) | $0.50 / MTok | $0.625 / MTok | $1 / MTok | $0.05 / MTok | $2.50 / MTok |
MD
}

# ── Reading the source ───────────────────────────────────────────────────────

@test "source: a plain model gives one base price, from the list-price table only" {
  _tiers claude-nova-6-1
  [ "$(jq -c 'map([.over, .input, .cache_read, .cache_write, .output])' "$T/tiers.json")" = '[[0,"8.00","0.20","10.00","40.00"]]' ]
}

@test "source: rows copied from the real page are all readable" {
  _real_page > "$T/page.md"
  mpp_rates_anthropic < "$T/page.md" > "$T/rates.json"
  [ "$(jq -c 'map([.stem, .over, .readable, .input, .output])' "$T/rates.json")" = \
    '[["claude-mythos-5",0,true,"10.00","50.00"],["claude-opus-4-1",0,true,"15.00","75.00"],["claude-sonnet-5",0,true,"2.00","10.00"],["claude-haiku-5-5",0,true,"0.10","0.50"],["claude-haiku-5-5",100000,true,"0.50","2.50"]]' ]
}

@test "source: prompt-size rows give a base price and a tier" {
  _tiers claude-tiny-6
  [ "$(jq -c 'map([.over, .input, .cache_read, .cache_write, .output])' "$T/tiers.json")" = \
    '[[0,"0.10","0.01","0.125","0.50"],[100000,"0.50","0.05","0.625","2.50"]]' ]
}

@test "source: a dated id is priced by its undated name, and a retired note is not part of the name" {
  _tiers claude-nova-6-1-20270101
  [ "$(jq length "$T/tiers.json")" -eq 1 ]
  _tiers claude-old-1
  [ "$(jq -r '.[0].output' "$T/tiers.json")" = "5.00" ]
}

@test "source: a model it does not list gives no price; a near name is not a match" {
  _tiers claude-nova-6
  [ "$(cat "$T/tiers.json")" = "[]" ]
}

@test "source: a row it cannot read fails for that model, and only for it" {
  run _tiers claude-odd-7
  [ "$status" -ne 0 ]
  run _tiers claude-free-8
  [ "$status" -ne 0 ]
  run _tiers claude-nova-6-1
  [ "$status" -eq 0 ]
}

@test "source: half of a tier pair, or a pair with different limits, fails" {
  grep -v 'Tiny 6 (for prompts over' "$T/page.md" > "$T/p" && mv "$T/p" "$T/page.md"
  run _tiers claude-tiny-6
  [ "$status" -ne 0 ]
  _source_page | sed 's/over 100,000/over 200,000/' > "$T/page.md"
  run _tiers claude-tiny-6
  [ "$status" -ne 0 ]
}

@test "source: a page without the price table fails instead of giving no price" {
  echo '# Moved' > "$T/page.md"
  run _tiers claude-nova-6-1
  [ "$status" -ne 0 ]
  { _source_page; _source_page; } > "$T/page.md"
  run _tiers claude-nova-6-1
  [ "$status" -ne 0 ]
}

# ── Row generation ───────────────────────────────────────────────────────────

@test "rows: a new row and a tiered pair, in the table's format" {
  _tiers claude-nova-6-1
  [ "$(mpp_rows claude-nova-6-1 2027-01-02 "$T/tiers.json")" = $'claude-nova-6-1*\t2027-01-02\t8.00\t0.20\t10.00\t40.00' ]
  _tiers claude-tiny-6-20270101
  [ "$(mpp_rows claude-tiny-6-20270101 2027-01-02 "$T/tiers.json")" = \
    $'claude-tiny-6*\t2027-01-02\t0.10\t0.01\t0.125\t0.50\nclaude-tiny-6*\t2027-01-02\t0.50\t0.05\t0.625\t2.50\t100000' ]
}

@test "rows: the generated test passes on the new table and fails on a changed rate" {
  _tiers claude-tiny-6
  mkdir -p "$T/repo/tests" "$T/repo/scripts/lib"
  cp "$ROOT/scripts/lib/model-pricing.sh" "$T/repo/scripts/lib/"
  { cat "$T/table.tsv"; mpp_table_block claude-tiny-6 2027-01-02 "$T/tiers.json" 41 https://example.com/p; } > "$T/repo/scripts/lib/model-pricing.tsv"
  { printf 'setup() { source "$BATS_TEST_DIRNAME/../scripts/lib/model-pricing.sh"; }\n'
    mpp_test_block claude-tiny-6 2027-01-02 "$T/tiers.json" 41; } > "$T/repo/tests/x.bats"
  run bats "$T/repo/tests/x.bats"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ok 1 "*"#41"* ]]
  sed -i 's/2\.50\t100000/2.60\t100000/' "$T/repo/scripts/lib/model-pricing.tsv"
  run bats "$T/repo/tests/x.bats"
  [ "$status" -ne 0 ]
}

# ── Append-only rule ─────────────────────────────────────────────────────────

@test "append-only: an appended row passes" {
  { cat "$T/table.tsv"; printf '# new\nclaude-nova-6-1*\t2027-01-02\t8.00\t0.20\t10.00\t40.00\n'; } > "$T/new.tsv"
  run mpp_append_only "$T/table.tsv" "$T/new.tsv"
  [ "$status" -eq 0 ]
}

@test "append-only: an edited, removed or moved old row is rejected" {
  local row=$'claude-nova-6-1*\t2027-01-02\t8.00\t0.20\t10.00\t40.00'
  { sed 's/5\.00$/6.00/' "$T/table.tsv"; echo "$row"; } > "$T/edited.tsv"
  { grep -v old "$T/table.tsv"; echo "$row"; } > "$T/removed.tsv"
  { echo "$row"; cat "$T/table.tsv"; } > "$T/moved.tsv"
  local f
  for f in edited removed moved; do
    run mpp_append_only "$T/table.tsv" "$T/$f.tsv"
    [ "$status" -ne 0 ] || { echo "$f passed"; return 1; }
  done
}

@test "append-only: no change, a malformed row, and a row that rewrites history are rejected" {
  run mpp_append_only "$T/table.tsv" "$T/table.tsv"
  [ "$status" -ne 0 ]
  local row
  for row in $'claude-nova-6-1*\t2027-01-02\t8.00\t0.20\t10.00' \
             $'claude-nova-6-1*\t2027-01-02\tfree\t0.20\t10.00\t40.00' \
             $'claude-nova-6-1*\t2027-01-02\t8.00\t0.20\t10.00\t40.00\t100K' \
             $'claude-old-1*\t2026-01-01\t2.00\t0.10\t1.25\t5.00' \
             $'claude-old-1*\t2025-06-01\t2.00\t0.10\t1.25\t5.00'; do
    { cat "$T/table.tsv"; echo "$row"; } > "$T/new.tsv"
    run mpp_append_only "$T/table.tsv" "$T/new.tsv"
    [ "$status" -ne 0 ] || { echo "passed: $row"; return 1; }
  done
}

@test "append-only: an empty old table still has its first added row checked" {
  : > "$T/empty.tsv"
  printf 'claude-nova-6-1*\t2027-01-02\t8.00\t0.20\t10.00\t40.00\n' > "$T/new.tsv"
  mpp_append_only "$T/empty.tsv" "$T/new.tsv"
  { printf 'claude-odd-7*\t2027-01-02\tfree\t0.20\t10.00\t40.00\n'; cat "$T/new.tsv"; } > "$T/bad.tsv"
  run mpp_append_only "$T/empty.tsv" "$T/bad.tsv"
  [ "$status" -ne 0 ]
}

# ── Price-change detection ───────────────────────────────────────────────────

# _compare <model> — compare $T/table.tsv with the page on 2027-01-02.
_compare() { _tiers "$1" && mpp_compare "$T/table.tsv" "$1" 2027-01-02 "$T/tiers.json"; }

@test "compare: a model without its own row is missing, even when a wider glob prices it" {
  printf 'claude-nova-*\t2026-01-01\t8.00\t0.20\t10.00\t40.00\n' >> "$T/table.tsv"
  run _compare claude-nova-6-1
  [ "$output" = "missing" ]
}

@test "compare: equal rates are the same, however they are written" {
  printf 'claude-nova-6-1*\t2027-01-01\t8\t0.2\t10.0\t40.00\n' >> "$T/table.tsv"
  run _compare claude-nova-6-1
  [ "$output" = "same" ]
}

@test "compare: each changed rate is detected and shown" {
  local row
  for row in $'9.00\t0.20\t10.00\t40.00' $'8.00\t0.40\t10.00\t40.00' $'8.00\t0.20\t11.00\t40.00' $'8.00\t0.20\t10.00\t41.00'; do
    printf 'claude-nova-6-1*\t2027-01-01\t%s\n' "$row" > "$T/table.tsv"
    run _compare claude-nova-6-1
    [ "${lines[0]}" = "changed" ]
    [[ "$output" == *"8.00 0.20 10.00 40.00"* ]]
  done
}

@test "compare: a changed, new or dropped tier is a price change" {
  local base=$'claude-tiny-6*\t2027-01-01\t0.10\t0.01\t0.125\t0.50' tier=$'claude-tiny-6*\t2027-01-01\t0.50\t0.05\t0.625\t2.50'
  printf '%s\n%s\t100000\n' "$base" "$tier" > "$T/table.tsv"
  run _compare claude-tiny-6
  [ "$output" = "same" ]
  printf '%s\n%s\t200000\n' "$base" "$tier" > "$T/table.tsv"
  run _compare claude-tiny-6
  [ "${lines[0]}" = "changed" ]
  printf '%s\n' "$base" > "$T/table.tsv"
  run _compare claude-tiny-6
  [ "${lines[0]}" = "changed" ]
  printf 'claude-nova-6-1*\t2027-01-01\t8.00\t0.20\t10.00\t40.00\nclaude-nova-6-1*\t2027-01-01\t9.00\t0.20\t10.00\t40.00\t50000\n' > "$T/table.tsv"
  run _compare claude-nova-6-1
  [ "${lines[0]}" = "changed" ]
}

@test "compare: a tier of another glob that prices the model is checked too" {
  # the page gives Nova 6.1 one price; the dated glob adds a tier the page does not have
  printf 'claude-nova-6-1*\t2027-01-01\t8.00\t0.20\t10.00\t40.00\nclaude-nova-6-1-2*\t2027-01-01\t9.00\t0.20\t10.00\t40.00\t50000\n' > "$T/table.tsv"
  run _compare claude-nova-6-1-20270101
  [ "${lines[0]}" = "changed" ]
  [[ "$output" == *"prompts over 50000 tokens"* ]]
  # that glob does not match the bare alias, and a tier from a later date does not count yet
  run _compare claude-nova-6-1
  [ "$output" = "same" ]
  sed -i.bak 's/^\(claude-nova-6-1-2\*\t\)2027-01-01/\12027-01-03/' "$T/table.tsv"
  run _compare claude-nova-6-1-20270101
  [ "$output" = "same" ]
}

@test "ready: only started, open records are priced" {
  local rec='<!-- model-onboarding-record: {"provider":"claude","model":"claude-nova-6-1","line":"nova","tasks":["deep"],"incumbent":null} -->'
  jq -n --arg b "$rec" '[
    {number: 1, state: "open",   labels: [{name: "model-onboarding"}], body: $b},
    {number: 2, state: "open",   labels: [{name: "model-onboarding"}, {name: "model-onboarding:queued"}], body: $b},
    {number: 3, state: "open",   labels: [{name: "model-onboarding"}, {name: "model-onboarding:needs-task"}], body: $b},
    {number: 4, state: "open",   labels: [{name: "model-onboarding"}, {name: "model-onboarding:paused"}], body: $b},
    {number: 5, state: "closed", labels: [{name: "model-onboarding"}], body: $b}]' > "$T/i.json"
  run mpp_ready < "$T/i.json"
  [ "$(jq -c 'map(.number)' <<<"$output")" = '[1]' ]
}

# ── The script ───────────────────────────────────────────────────────────────

_stubs() {
  export T GH_LOG="$T/gh.log"
  mkdir -p "$T/bin" "$T/sent"
  : > "$GH_LOG"
  echo 200 > "$T/http"
  echo '[]' > "$T/prs.json"
  cat > "$T/bin/curl" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$T/curl.log"
while [ $# -gt 0 ]; do [ "$1" != -o ] || out="$2"; shift; done
cp "$T/page.md" "$out"; cat "$T/http"
SH
  cat > "$T/bin/gh" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG"
body() { while [ $# -gt 0 ]; do [ "$1" != --body-file ] || cat "$2"; shift; done; }
sha=0123456789012345678901234567890123456789
case "$*" in
  *"/issues?labels="*) jq -c '[.]' "$T/issues.json" ;;
  "api repos/o/r/issues/"*) jq -c '.[0]' "$T/issues.json" ;;
  "pr list"*) cat "$T/prs.json" ;;
  *git/trees*)   cat > "$T/sent/tree.json"; echo $sha ;;
  *git/commits*) cat > "$T/sent/commit.json"; echo $sha ;;
  *"-X DELETE"*) ;;
  *git/refs*)    [ ! -e "$T/ref-fails" ] || exit 1 ;;
  "pr create"*)  [ ! -e "$T/pr-fails" ] || exit 1; body "$@" > "$T/sent/pr.md"; echo https://github.com/o/r/pull/88 ;;
  "issue comment"*) [ ! -e "$T/comment-fails" ] || exit 1; body "$@" >> "$T/sent/comments.md" ;;
esac
SH
  chmod +x "$T/bin/curl" "$T/bin/gh"
  export PATH="$T/bin:$PATH" GITHUB_REPOSITORY=o/r GITHUB_STEP_SUMMARY="$T/summary.md" GH_TOKEN=x \
    KILL_SWITCH_VALUE="" PRICING_TABLE="$T/table.tsv" MODEL_PRICE_TODAY=2027-01-02
}

# _record <model> [provider] — one started record, issue 41.
_record() {
  jq -n --arg m "$1" --arg p "${2:-claude}" '[{number: 41, state: "open", labels: [{name: "model-onboarding"}],
    body: ("<!-- model-onboarding-record: " + ({provider: $p, model: $m, line: "x", tasks: ["deep"], incumbent: null} | tojson) + " -->")}]' > "$T/issues.json"
}

_wrote() { grep -Eq 'git/(trees|commits|refs)|^pr create|^issue (comment|edit)' "$GH_LOG"; }

@test "script: an unpriced model gets one PR that appends its rows and their test" {
  _stubs; _record claude-tiny-6
  run bash "$SCRIPT" open
  [ "$status" -eq 0 ]
  [ "$(grep -c '^pr create' "$GH_LOG")" -eq 1 ]
  [ "$(jq -c '[.tree[].path]' "$T/sent/tree.json")" = '["scripts/lib/model-pricing.tsv","tests/model_pricing.bats"]' ]
  jq -j '.tree[0].content' "$T/sent/tree.json" > "$T/new.tsv"
  mpp_append_only "$T/table.tsv" "$T/new.tsv"
  [ "$(grep -c '^claude-tiny-6\*' "$T/new.tsv")" -eq 2 ]
  jq -j '.tree[1].content' "$T/sent/tree.json" > "$T/new.bats"
  cmp -n "$(wc -c < "$ROOT/tests/model_pricing.bats")" "$ROOT/tests/model_pricing.bats" "$T/new.bats"
  grep -q 'price_for: claude-tiny-6 ' "$T/new.bats"
  [ "$(jq -r '.parents[0]' "$T/sent/commit.json")" = "$(git -C "$ROOT" rev-parse HEAD)" ]
  grep -q 'Refs #41' "$T/sent/pr.md"
  local section   # PR triage escalates a pull request that lacks them
  for section in Problem Risk "Test plan" Rollback Monitoring; do grep -qx "## $section" "$T/sent/pr.md"; done
  grep -q 'pull/88' "$T/sent/comments.md"
  ! grep -q 'auto' <<< "$(grep '^pr ' "$GH_LOG")" || false
  # the page asked for is the one the policy names
  grep -qF "$(yq -r .cost.price_source.claude "$ROOT/config/model-rollout-policy.yml")" "$T/curl.log"
}

@test "script: one model that cannot be handled fails the run, but not the next model" {
  _stubs
  _record claude-odd-7; mv "$T/issues.json" "$T/first.json"
  _record claude-tiny-6
  jq -s '[(.[0][0] | .number = 40), .[1][0]]' "$T/first.json" "$T/issues.json" > "$T/both.json"
  mv "$T/both.json" "$T/issues.json"
  run bash "$SCRIPT" open
  [ "$status" -eq 1 ]
  [[ "$output" == *"the price of claude-odd-7 "*"could not be understood"* ]]
  [ "$(grep -c '^pr create' "$GH_LOG")" -eq 1 ]
  grep -q 'Refs #41' "$T/sent/pr.md"
}

@test "script: an open or closed pricing PR is not opened again; a fork's PR does not count" {
  _stubs; _record claude-tiny-6
  local state
  for state in OPEN CLOSED MERGED; do
    jq -n --arg s "$state" '[{number: 87, state: $s, isCrossRepository: false}]' > "$T/prs.json"
    run bash "$SCRIPT" open
    [ "$status" -eq 0 ]
    [[ "$output" == *"#87"* ]]
    ! _wrote || false
  done
  echo '[{"number": 87, "state": "OPEN", "isCrossRepository": true}]' > "$T/prs.json"
  run bash "$SCRIPT" open
  [ "$status" -eq 0 ]
  grep -q '^pr create' "$GH_LOG"
}

@test "script: a priced model needs nothing" {
  _stubs; _record claude-old-1
  run bash "$SCRIPT" open
  [ "$status" -eq 0 ]
  ! _wrote || false
}

@test "script: a model the source does not price pauses with that reason" {
  _stubs; _record claude-ghost-1
  run bash "$SCRIPT" open
  [ "$status" -eq 0 ]
  grep -q 'price source gives no price' "$T/sent/comments.md"
  grep -q '^issue edit 41 .*--add-label model-onboarding:paused' "$GH_LOG"
  ! grep -q '^pr create' "$GH_LOG" || false
}

@test "script: a changed price pauses instead of appending a new row" {
  _stubs; _record claude-nova-6-1
  printf 'claude-nova-6-1*\t2027-01-01\t9.00\t0.20\t10.00\t40.00\n' >> "$T/table.tsv"
  run bash "$SCRIPT" open
  [ "$status" -eq 0 ]
  grep -q 'price change invalidates cost evidence' "$T/sent/comments.md"
  ! grep -q '^pr create' "$GH_LOG" || false
}

@test "script: verify passes on an unchanged price and writes nothing" {
  _stubs; _record claude-old-1
  run bash "$SCRIPT" verify 41
  [ "$status" -eq 0 ]
  ! _wrote || false
}

@test "script: verify pauses on a changed or withdrawn price, with exit 3" {
  _stubs; _record claude-old-1
  sed -i 's/| \$5 \/ MTok |$/| $6 \/ MTok |/' "$T/page.md"
  run bash "$SCRIPT" verify 41
  [ "$status" -eq 3 ]
  grep -q 'price change invalidates cost evidence' "$T/sent/comments.md"
  grep -q '^issue edit 41 .*--add-label model-onboarding:paused' "$GH_LOG"
  grep -v 'Claude Old 1' "$T/page.md" > "$T/p" && mv "$T/p" "$T/page.md"
  run bash "$SCRIPT" verify 41
  [ "$status" -eq 3 ]
}

@test "script: verify never passes when it could not check: no merged row, no page, not a record" {
  _stubs; _record claude-nova-6-1
  run bash "$SCRIPT" verify 41
  [ "$status" -eq 1 ]
  _record claude-old-1; echo 503 > "$T/http"
  run bash "$SCRIPT" verify 41
  [ "$status" -eq 1 ]
  echo 200 > "$T/http"; echo '[{"number": 41, "state": "open", "body": "hello"}]' > "$T/issues.json"
  run bash "$SCRIPT" verify 41
  [ "$status" -eq 1 ]
  run bash "$SCRIPT" verify abc
  [ "$status" -eq 1 ]
  ! _wrote || false
}

@test "script: an unreadable page is a failure, not a pause" {
  _stubs; _record claude-tiny-6
  echo '<html>moved</html>' > "$T/page.md"
  run bash "$SCRIPT" open
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error::"* ]]
  ! _wrote || false
}

@test "script: a failed step fails the run, and leaves no branch behind" {
  _stubs; _record claude-tiny-6
  touch "$T/pr-fails"
  run bash "$SCRIPT" open
  [ "$status" -eq 1 ]
  grep -q -- '-X DELETE' "$GH_LOG"
  # a branch this run did not create is not deleted
  : > "$GH_LOG"; touch "$T/ref-fails"
  run bash "$SCRIPT" open
  [ "$status" -eq 1 ]
  ! grep -q -- '-X DELETE' "$GH_LOG" || false
  rm "$T/pr-fails" "$T/ref-fails"; touch "$T/comment-fails"
  _record claude-ghost-1
  run bash "$SCRIPT" open
  [ "$status" -eq 1 ]
  ! grep -q '^issue edit' "$GH_LOG" || false
}

@test "script: a provider with no price source in the policy fails without a request" {
  _stubs; _record openai-9 copilot
  run bash "$SCRIPT" open
  [ "$status" -eq 1 ]
  [[ "$output" == *"price source"* ]]
  [ ! -e "$T/curl.log" ]
}

@test "script: the kill switch stops it before any call" {
  _stubs; _record claude-tiny-6
  KILL_SWITCH_VALUE=true run bash "$SCRIPT" open
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [ ! -e "$T/curl.log" ]
}

@test "script: policy prints the switch the policy names, and fails without one" {
  sed 's/MODEL_ROLLOUT_PAUSED/OTHER_SWITCH/' "$ROOT/config/model-rollout-policy.yml" > "$T/policy.yml"
  MODEL_ROLLOUT_POLICY="$T/policy.yml" run bash "$SCRIPT" policy
  [ "$output" = "kill_switch=OTHER_SWITCH" ]
  echo 'version: 1' > "$T/policy.yml"
  MODEL_ROLLOUT_POLICY="$T/policy.yml" run bash "$SCRIPT" policy
  [ "$status" -eq 1 ]
}

@test "workflow: the price job follows detection, reads the switch and opens PRs with a PAT" {
  local job
  job="$(yq -o=json .jobs.price "$WORKFLOW" 2>/dev/null || yq .jobs.price "$WORKFLOW")"
  [ "$(jq -r .needs <<<"$job")" = detect ]
  [[ "$job" == *'model-price-pr.sh open'* ]]
  [[ "$job" == *'vars[steps.policy.outputs.kill_switch]'* ]]
  # a PR opened with the default token starts no checks
  [[ "$job" == *'secrets.GH_PAT_DON_PETRY || secrets.GH_PAT_WORKFLOWS'* ]]
  [[ "$job" != *'ANTHROPIC_API_KEY'* ]] || false
}
