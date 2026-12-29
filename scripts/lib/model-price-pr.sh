# shellcheck shell=bash
# scripts/lib/model-price-pr.sh — the decisions of the pricing step of model
# onboarding (#2126, epic #2113; rules in ADR-0022 and config/model-rollout-policy.yml).
#
# Every function is PURE (ADR-0004): arguments, files named in them and stdin in,
# stdout and exit status out; no network. scripts/model-price-pr.sh does the I/O.
# Tests: tests/test_model_price_pr.bats.
#
# "Tiers" are the prices of one model as the source gives them, base price first:
#   [{over, input, cache_read, cache_write, output}]   USD per MTok, as strings
# over = 0 is the base price; over = N prices prompts of more than N tokens.

_MPP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/model-pricing.sh
source "$_MPP_DIR/model-pricing.sh"
# shellcheck source=scripts/lib/model-detection.sh
source "$_MPP_DIR/model-detection.sh"

MPP_PAUSED_LABEL="$MD_LABEL:paused"

# mpp_stem <model id> — the id without a release date. The glob of its price rows is
# mv_price_glob (scripts/lib/model-provider.sh): <stem>* for Claude, the exact id for Gemini.
mpp_stem() {
  sed -E 's/-[0-9]{8}$//' <<<"$1"
}

# mpp_rates_anthropic   (stdin: the pricing page, Markdown)
# Prints [{stem, over, upto, readable, input, …}], one entry per row of the list-price
# table: the one table with all five columns below. Fails when there is not exactly one,
# or it has no rows, so a changed page is never read as "no price". A row whose
# qualifier or rates are not understood is kept with readable = false.
mpp_rates_anthropic() {
  jq -Rs '
    def cells: gsub("^\\s*\\||\\|\\s*$"; "") | split("|") | map(gsub("^\\s+|\\s+$"; ""));
    def usd: capture("^\\$(?<v>[0-9]+(\\.[0-9]+)?) / MTok(<sup>[0-9]+</sup>)?$") // null
      | if . == null then null else .v
        | if contains(".") | not then . + ".00" elif test("\\.[0-9]$") then . + "0" else . end end;
    def tokens($re): (capture($re) // null) | if . then (.n | gsub(","; "") | tonumber) else null end;
    {input: "Base input tokens", cache_read: "Cache hits and refreshes",
     cache_write: "5m cache writes", output: "Output tokens"} as $columns
    | split("\n") as $lines
    | [range($lines | length) | select($lines[.] | startswith("|"))
       | select(($lines[.] | cells) as $c | (["Model"] + [$columns[]]) - $c == [])] as $heads
    | if ($heads | length) != 1 then error("the page does not have exactly one list-price table") else . end
    | ($lines[$heads[0]] | cells) as $head
    | $lines[$heads[0] + 2:]
    | .[:(map(startswith("|")) | index(false)) // length]
    | map(cells as $c
        | ($c[$head | index("Model")] | capture("^(?<name>[^(]+?)( \\((?<note>.*)\\))?$")) as $m
        | ($m.note // "") as $note
        | ($note | tokens("^for prompts up to (?<n>[0-9,]+) tokens$")) as $upto
        | ($note | tokens("^for prompts over (?<n>[0-9,]+) tokens$")) as $over
        | ($columns | map_values(. as $name | $c[$head | index($name)] // "" | usd)) as $rates
        | {stem: ($m.name | ascii_downcase | gsub("[ .]+"; "-")), over: ($over // 0), upto: $upto,
           # a link is a note on availability; any other text could change the price
           readable: (all($rates[]; . != null)
                      and ($note == "" or ($note | startswith("[")) or $upto != null or $over != null))}
          + $rates)
    | if length == 0 then error("the list-price table is empty") else . end'
}

# mpp_tiers <model id> <rates.json> — the tiers of one model; [] when the source does
# not list it. Fails when its rows are unreadable or do not fit together.
mpp_tiers() {
  jq -c --arg stem "$(mpp_stem "$1")" '
    map(select(.stem == $stem)) | sort_by(.over) as $rows
    | if $rows == [] then []
      elif any($rows[]; .readable | not) then error("a price row of \($stem) could not be read")
      elif ($rows | map(select(.over == 0)) | length) != 1 or ($rows | map(.over) | unique | length) != ($rows | length)
           or $rows[0].upto != ($rows[1].over // null)
        then error("the price rows of \($stem) do not fit together")
      else $rows | map({over, input, cache_read, cache_write, output}) end' "$2"
}

# mpp_rows <model id> <date> <tiers.json> — the rows for model-pricing.tsv.
mpp_rows() {
  jq -r --arg glob "$(mv_price_glob "$1")" --arg date "$2" '
    .[] | [$glob, $date, .input, .cache_read, .cache_write, .output] + (if .over > 0 then [.over | tostring] else [] end)
    | join("\t")' "$3"
}

# mpp_table_block <model id> <date> <tiers.json> <issue> <source url> — text to append
# to model-pricing.tsv.
mpp_table_block() {
  printf '# %s (#%s): appended by the pricing step of model onboarding (#2126). Rates read\n# %s from %s.\n' \
    "$1" "$4" "$2" "$5"
  mpp_rows "$1" "$2" "$3"
}

# mpp_test_block <model id> <date> <tiers.json> <issue> — text to append to
# tests/model_pricing.bats: it locks every new row, and both sides of each threshold.
mpp_test_block() {
  jq -r --arg m "$1" --arg date "$2" --arg issue "$4" '
    def rates: "\(.input) \(.cache_read) \(.cache_write) \(.output)";
    def check($prompt; $want): "  run price_for \"\($m)\" \"\($date)\" \($prompt)", "  [ \"$output\" = \"\($want)\" ]";
    . as $tiers
    | "", "@test \"price_for: \($m) from \($date), at the rates its onboarding read — #\($issue)\" {",
      check(0; $tiers[0] | rates),
      (range(1; $tiers | length) as $i
       | check($tiers[$i].over; $tiers[$i - 1] | rates), check($tiers[$i].over + 1; $tiers[$i] | rates)),
      "}"' "$3"
}

# mpp_append_only <old table> <new table> — true when the new table is the old one,
# byte for byte, plus at least one price row. Every added row must be well formed, and
# later than the old rows of its glob: an earlier date would re-price past calls.
mpp_append_only() {
  local size
  size="$(wc -c < "$1")" || return 1
  cmp -s -n "$size" "$1" "$2" || return 1
  # an old last line without a newline would be continued, not kept
  [[ "$size" -eq 0 ]] || [[ -z "$(tail -c 1 "$1")" ]] || return 1
  tail -c "+$((size + 1))" "$2" | awk -F'\t' '
    old { if ($0 !~ /^[[:space:]]*#/ && NF >= 6 && $2 > last[$1]) last[$1] = $2; next }
    /^[[:space:]]*(#|$)/ { next }
    {
      added++
      if (NF < 6 || NF > 7 || $1 == "" || $2 !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/) bad = 1
      for (i = 3; i <= 6; i++) if ($i !~ /^[0-9]+(\.[0-9]+)?$/) bad = 1
      if (NF == 7 && $7 !~ /^[1-9][0-9]*$/) bad = 1
      if (($1 in last) && $2 <= last[$1]) bad = 1
    }
    END { exit (bad || !added) }' old=1 "$1" old=0 -
}

# mpp_has_row <table> <model id> <date> — true when the model has a price row of its own
# in force on that date. A wider glob that happens to match it does not count.
mpp_has_row() {
  local stem own
  stem="$(mpp_stem "$2")"
  own="$(awk -F'\t' -v a="$stem*" -v b="$stem" -v c="$2" -v d="$3" '
    /^[[:space:]]*#/ || NF < 6 { next }
    ($1 == a || $1 == b || $1 == c) && $2 <= d { print 1 }' "$1")" || return 2
  [[ -n "$own" ]]
}

# mpp_compare <table> <model id> <date> <tiers.json>
# Compares the table with the source, for a prompt of every size. First line:
#   missing  the model has no row of its own (a wider glob may still match it)
#   same     every rate is equal
#   changed  otherwise; one line per difference follows
mpp_compare() {
  local model="$2" date="$3" has=0 overs glob eff over prompt want got diff=""
  local PRICING_TABLE="$1"
  mpp_has_row "$PRICING_TABLE" "$model" "$date" || has=$?
  case "$has" in
    0) ;;
    1) echo missing; return 0 ;;
    *) return 1 ;;
  esac
  # Every row that can price this model sets a threshold to check, also one of another
  # glob: price_for takes the most specific match, which can be a tier of a dated glob.
  overs="$( {
    echo 0
    while IFS=$'\t' read -r glob eff over; do
      # shellcheck disable=SC2053  # the table holds globs: match, do not compare
      if [[ "$model" == $glob && ! "$eff" > "$date" ]]; then printf '%s\n' "$over"; fi
    done < <(awk -F'\t' -v OFS='\t' '!/^[[:space:]]*#/ && $7 ~ /^[1-9][0-9]*$/ { print $1, $2, $7 }' "$PRICING_TABLE")
    jq -r '.[].over' "$4"
  } | sort -nu)" || return 1
  while IFS= read -r over; do
    prompt=$((over > 0 ? over + 1 : 0))
    want="$(jq -r --argjson p "$prompt" '
      [.[] | select(.over == 0 or $p > .over)] | last // empty
      | "\(.input) \(.cache_read) \(.cache_write) \(.output)"' "$4")" || return 1
    got="$(price_for "$model" "$date" "$prompt")" || return 1
    awk -v a="$want" -v b="$got" 'BEGIN {
      n = split(a, x, " "); if (n != 4 || split(b, y, " ") != 4) exit 1
      for (i = 1; i <= 4; i++) if (x[i] + 0 != y[i] + 0) exit 1 }' && continue
    diff+="- $([[ "$over" -gt 0 ]] && echo "prompts over $over tokens" || echo "base price"): the table has \`${got:-nothing}\`, the source has \`${want:-nothing}\`"$'\n'
  done <<<"$overs"
  if [[ -z "$diff" ]]; then echo same; else printf 'changed\n%s' "$diff"; fi
}

# mpp_ready   (stdin: a JSON array of REST issues)
# The onboarding records to price, as md_records prints them: open, and not queued,
# waiting for a task, or paused.
mpp_ready() { mpp_ready_issues | md_records; }

# mpp_ready_issues   (stdin: a JSON array of REST issues) — the same choice without reading the
# record markers, so a damaged one cannot fail it. Prints the issues.
mpp_ready_issues() {
  jq --arg label "$MD_LABEL" '
    [.[] | select(.state == "open")
     | select([.labels[]?.name] | any(. == "\($label):queued" or . == "\($label):needs-task" or . == "\($label):paused") | not)]'
}

# mpp_pause_comment <trigger> <model id> <source url> [detail] — the comment that pauses
# a rollout. The trigger is one of pause_triggers in the policy file.
mpp_pause_comment() {
  local reason next
  case "$1" in
    price_change_invalidates_cost_evidence)
      reason="price change invalidates cost evidence"
      next="append rows with the new rates to \`scripts/lib/model-pricing.tsv\` (never edit the old ones), and redo the cost evidence" ;;
    price_missing_from_source)
      reason="the price source gives no price for this model"
      next="wait until the source lists a price for the model, or correct the source in \`config/model-rollout-policy.yml\` (rows added by hand do not help: the source is read first)" ;;
    *) return 1 ;;
  esac
  printf '**Paused: %s.**\n\nModel `%s`, source %s (trigger `%s`).\n' "$reason" "$2" "$3" "$1"
  [[ -z "${4:-}" ]] || printf '\nRates are input, cache read, cache write, output, in USD per million tokens.\n\n%s\n' "$4"
  printf '\nTo resume: %s, then remove the label `%s`.\n' "$next" "$MPP_PAUSED_LABEL"
}
