#!/usr/bin/env bats
# Tests for scripts/validate-advisory-readers.py, the CI gate on
# config/advisory-readers.json (#3086, part of epic #3083). The validator checks
# the file against config/advisory-readers.schema.json, then refuses:
#   - a host scripts/advisory/transport.py's family() does not know;
#   - a Bedrock reader whose api is not `chat`;
#   - a fallback in the same host family as the reader it stands in for, for a
#     reader that is not in the file or is itself a fallback, or not asked on
#     every path of the reader it stands in for;
#   - readers whose worst cases add up to more than ceiling_usd_per_review.
#
# Each failing case starts from the committed file, changes one thing, and
# asserts that rule's message and that it is the only error.
#
# Run with: scripts/test-local.sh tests/test_validate_advisory_readers.bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  VALIDATOR="$ROOT/scripts/validate-advisory-readers.py"
  CONFIG="$ROOT/config/advisory-readers.json"
  FIXTURE="$BATS_TEST_TMPDIR/advisory-readers.json"
}

# _check <jq filter> — run the validator on the committed file changed by <filter>.
_check() {
  jq "$1" "$CONFIG" > "$FIXTURE"
  run python3 -B "$VALIDATOR" --config "$FIXTURE"
}

# _refused <text> — the last _check failed with one error, which holds <text>.
_refused() {
  echo "$output"
  [ "$status" -eq 1 ]
  [ "$(grep -c '^::error::' <<< "$output")" -eq 1 ]
  [[ "$output" == *"$1"* ]]
}

@test "the committed file passes" {
  run python3 -B "$VALIDATOR"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"advisory-readers OK: 3 reader(s), worst case \$7.96 of \$10.00"* ]]
}

@test "the committed file holds the agreed readers and ceilings" {
  run jq -r '"\(.ceiling_usd_per_review) \(.ceiling_usd_per_day)",
    (.readers | to_entries[] | .key as $k | .value |
      [$k, .host, .deployment, .model, .api, (.paths | join("+")), (.fallback_of // "none"),
       .effort.critical, .effort.elsewhere, .output_tokens, .prompt_characters, .seconds, .share,
       .usd_per_million.input, .usd_per_million.output] | map(tostring) | join(" "))' "$CONFIG"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "10 50" ]
  [ "${lines[1]}" = "astra combsmith-pr-review.services.ai.azure.com gpt-6.2-astra gpt-6.2-astra responses deep none max xhigh 72000 190000 120 900 10 40" ]
  [ "${lines[2]}" = "kimi bedrock-runtime.us-west-2.amazonaws.com global.moonshotai.kimi-k3.1 global.moonshotai.kimi-k3.1 chat single+deep none xhigh high 64000 190000 900 540 4 20" ]
  [ "${lines[3]}" = "kimiazure combsmith-pr-review.services.ai.azure.com kimi-k3.1-pro Kimi-K3.1 chat single+deep kimi xhigh high 61130 190000 900 540 2.3 11.5" ]
  [ "${#lines[@]}" -eq 4 ]
}

# ── Refusals ──────────────────────────────────────────────────────────────────

@test "a host the transport does not know is refused" {
  _check '.readers.astra.host = "api.openai.com"'
  _refused "readers.astra.host: api.openai.com is not a host the transport knows"
}

@test "a host that only starts like a known one is refused" {
  _check '.readers.astra.host = "combsmith-pr-review.services.ai.azure.com.example.com"'
  _refused "is not a host the transport knows"
}

@test "a Bedrock reader whose api is not chat is refused" {
  _check '.readers.kimi.api = "responses"'
  _refused "readers.kimi.api: a Bedrock reader takes chat only, not responses"
}

@test "a fallback in the same host family is refused" {
  _check '.readers.kimiazure.fallback_of = "astra"'
  _refused "readers.kimiazure.fallback_of: kimiazure and astra are both on azure"
}

@test "a reader that is its own fallback is refused" {
  _check '.readers.kimi.fallback_of = "kimi"'
  _refused "readers.kimi.fallback_of: kimi and kimi are both on bedrock"
}

@test "a fallback for a reader that is not in the file is refused" {
  _check '.readers.kimiazure.fallback_of = "carbon"'
  _refused "readers.kimiazure.fallback_of: carbon is not a reader"
}

@test "a fallback for a reader that is itself a fallback is refused" {
  _check '.readers.spare = (.readers.kimi | .fallback_of = "kimiazure") | .ceiling_usd_per_review = 100'
  _refused "readers.spare.fallback_of: kimiazure is itself a fallback, of kimi"
}

@test "two readers that stand in for each other are both refused" {
  _check '.readers.kimi.fallback_of = "kimiazure"'
  echo "$output"
  [ "$status" -eq 1 ]
  [ "$(grep -c '^::error::' <<< "$output")" -eq 2 ]
  [[ "$output" == *"readers.kimi.fallback_of: kimiazure is itself a fallback, of kimi"* ]]
  [[ "$output" == *"readers.kimiazure.fallback_of: kimi is itself a fallback, of kimiazure"* ]]
}

@test "a fallback that misses a path of the reader it stands in for is refused" {
  _check '.readers.kimiazure.paths = ["deep"]'
  _refused "readers.kimiazure.paths: kimi is also asked on single, where kimiazure is not"
}

@test "a fallback asked on more paths than the reader it stands in for passes" {
  _check '.readers.kimi.paths = ["deep"]'
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "worst cases over the per-review ceiling are refused" {
  _check '.ceiling_usd_per_review = 7.95'
  _refused "worst cases add up to \$7.96"
}

@test "a worst case counts both the prompt and the output" {
  # Each adds a little over the $2.04 left under the ceiling.
  _check '.readers.astra.prompt_characters = 395000'
  _refused "over ceiling_usd_per_review"
  _check '.readers.astra.output_tokens = 124000'
  _refused "over ceiling_usd_per_review"
}

@test "worst cases that equal the ceiling exactly pass" {
  # 7.959995 = (1.9 + 2.88) + (0.76 + 1.28) + (0.437 + 0.702995)
  _check '.ceiling_usd_per_review = 7.959995'
  [ "$status" -eq 0 ]
  _check '.ceiling_usd_per_review = 7.959994'
  _refused "over ceiling_usd_per_review"
}

@test "every failure is reported, not just the first" {
  _check '.readers.astra.host = "api.openai.com" | .readers.kimi.api = "responses"'
  [ "$status" -eq 1 ]
  [[ "$output" == *"readers.astra.host"* ]]
  [[ "$output" == *"readers.kimi.api"* ]]
}

# ── Schema and file ───────────────────────────────────────────────────────────

@test "schema: a missing field, an unknown field and a bad value are each refused" {
  _check 'del(.readers.kimi.share)'
  _refused "schema: readers.kimi: 'share' is a required property"
  _check '.readers.kimi.key = "x"'
  _refused "schema: readers.kimi: Additional properties"
  _check '.readers.kimi.paths = ["triage"]'
  _refused "schema: readers.kimi.paths.0:"
  _check '.readers.kimi.usd_per_million.input = 0'
  _refused "schema: readers.kimi.usd_per_million.input:"
  _check 'del(.ceiling_usd_per_day)'
  _refused "schema: (root): 'ceiling_usd_per_day' is a required property"
}

@test "a file that is missing, broken or holds a number that is not finite is refused" {
  run python3 -B "$VALIDATOR" --config "$BATS_TEST_TMPDIR/nope.json"
  _refused "could not read"
  printf '{"readers": ' > "$FIXTURE"
  run python3 -B "$VALIDATOR" --config "$FIXTURE"
  _refused "is not valid JSON"
  local n
  for n in NaN Infinity 1e999; do
    sed "s/\"ceiling_usd_per_review\": 10/\"ceiling_usd_per_review\": $n/" "$CONFIG" > "$FIXTURE"
    grep -q "$n" "$FIXTURE"
    run python3 -B "$VALIDATOR" --config "$FIXTURE"
    _refused "is not valid JSON"
  done
}

# ── Prices ────────────────────────────────────────────────────────────────────

@test "each reader's model is priced in model-pricing.tsv as the config says" {
  # shellcheck source=../scripts/lib/model-pricing.sh
  source "$ROOT/scripts/lib/model-pricing.sh"
  local model input output_price row n=0
  while IFS=$'\t' read -r model input output_price; do
    # The newest row, whatever its date: a later price must not leave the config stale.
    row="$(price_for "$model" 9999-12-31)"
    echo "$model: config $input/$output_price, table $row"
    awk -v i="$input" -v o="$output_price" '{ exit !(NF == 4 && $1 == i && $4 == o) }' <<< "$row"
    n=$((n + 1))
  done < <(jq -r '.readers[] | [.model, .usd_per_million.input, .usd_per_million.output] | @tsv' "$CONFIG")
  [ "$n" -eq 3 ]
}
