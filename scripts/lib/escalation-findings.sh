# shellcheck shell=bash
# scripts/lib/escalation-findings.sh — the findings in the human-escalation comment (#3224).
#
# A verdict's findings are a model's text about a PR author's diff, and the comment is public.
# So each text is cleaned, redacted, robbed of its mentions and bounded in length, in that order:
# a token that hidden characters or an HTML comment split is whole when it is redacted, and no
# cut can leave a part of one.
#
# Sourced by scripts/post-pr-review.sh after redact.sh. Defines functions only.

ESCALATION_MAX_FINDINGS=20
# In characters. With 20 findings, and 20 places in the advisory line, the comment stays below
# GitHub's 65536.
ESCALATION_MESSAGE_CHARS=1500
ESCALATION_PLACE_CHARS=200
ESCALATION_SUMMARY_CHARS=10000

# escalation_neutralise_mentions — stdin → stdout, with a zero-width space after each @ that
# could mention somebody. An @ inside a word (a@b.c, checkout@v4) mentions nobody.
escalation_neutralise_mentions() {
  local zw=$'\u200b'
  sed -E -e 's/&(#0*64|#[xX]0*40|commat);/@/g' -e "s/(^|[^A-Za-z0-9])@([A-Za-z0-9&])/\\1@${zw}\\2/g"
}

# _escalation_cut <characters> — stdin → stdout, cut to that length.
_escalation_cut() {
  jq -Rrsj --argjson n "$1" 'rtrimstr("\n") | if length > $n then .[:$n] + "… (cut short)" else . end'
}

# _escalation_redact <text> — the text redacted, in _ESC_TEXT. Non-zero when redact_secrets
# dropped its end, as it does after a private-key header with no footer.
_escalation_redact() {
  local end="redact-end-$$-$RANDOM$RANDOM"
  _ESC_TEXT="$(printf '%s\n%s\n' "$1" "$end" | redact_for_markdown)"
  [[ "$_ESC_TEXT" == *"$end" ]] || return 1
  _ESC_TEXT="${_ESC_TEXT%"$end"}"
  _ESC_TEXT="${_ESC_TEXT%$'\n'}"
}

# One finding in five lines: its index, level, place, reader and message. The most serious first;
# both scales are known, the cascade's and tier 4's. Nothing when `findings` is no list.
# shellcheck disable=SC2016  # jq program text
_ESCALATION_FINDINGS_JQ='
  def flat: tostring | gsub("[\\s\\p{Zl}\\p{Zp}]+"; " ") | gsub("[\\p{Cc}\\p{Cf}]"; "")
    | sub("^ +"; "") | sub(" +$"; "");
  def text: if type == "string" and test("\\S") then . else empty end;
  def rank: {critical: 0, high: 1, major: 1, medium: 2, minor: 3, low: 3, info: 5}[.] // 4;
  (.findings | if type == "array" then . else [] end)
  | to_entries
  | map(.key as $index | (.value | if type == "object" then . else {message: .} end)
      | {$index,
         level: ((.severity // "") | tostring | ascii_downcase
                 | if test("\\A[a-z][a-z-]{0,19}\\z") then . else "unrated" end),
         place: ([.file | text | flat | gsub("`"; "")][0] // ""),
         line: ((.line // "") | tostring | if test("\\A[0-9][0-9, -]{0,30}\\z") then ":" + . else "" end),
         reader: ((.adopted_from // "") | if type == "string" and test("\\A[a-z0-9][a-z0-9_-]{0,39}\\z") then . else "" end),
         message: ([.message, .description, .title | if type == "number" then tostring else . end | text][0]
                   // "_no message in the verdict\((.category // "") | tostring
                       | if test("\\A[A-Za-z0-9_-]{1,40}\\z") then " (category: \(.))" else "" end)_"
                   | flat
                   # The credit is the script'"'"'s own, from adopted_from.
                   | gsub(" *(_\\(first raised by the advisory reader [^()]*\\)_|\\{\\{first-raised-by:[^{}]*\\}\\})"; ""))})
  | sort_by(.level | rank)
  | .[] | .index, .level, (if .place == "" then "" else .place + .line end), .reader, .message'

# escalation_findings <verdict_file>
#   ESCALATION_FINDINGS  the section, or empty when the verdict has no findings;
#   ESCALATION_LISTED    the indices in .findings of those it lists, as a JSON array.
#   A finding whose text redaction cut short is the last one listed: key text may go on in the next.
escalation_findings() {
  local index level place reader message where list="" listed="" total=0 shown=0 cut=false why=""
  ESCALATION_FINDINGS="" ESCALATION_LISTED="[]"
  while IFS= read -r index && IFS= read -r level && IFS= read -r place \
        && IFS= read -r reader && IFS= read -r message; do
    total=$((total + 1))
    [[ "$cut" == "false" && "$shown" -lt "$ESCALATION_MAX_FINDINGS" ]] || continue
    where=""
    if [[ -n "$place" ]]; then
      _escalation_redact "$place" || cut=true
      where=" \`$(printf '%s' "$_ESC_TEXT" | tr '\n' ' ' | _escalation_cut "$ESCALATION_PLACE_CHARS")\`"
    fi
    if [[ "$cut" == "true" ]]; then
      message="_withheld_"
    else
      _escalation_redact "$message" || cut=true
      message="$(printf '%s' "$_ESC_TEXT" | tr '\n' ' ' | escalation_neutralise_mentions \
        | _escalation_cut "$ESCALATION_MESSAGE_CHARS")"
    fi
    list+="- **$level**$where: $message${reader:+ _(first raised by the advisory reader $reader)_}"$'\n'
    listed+="${listed:+,}$index"
    shown=$((shown + 1))
  done < <(jq -r "$_ESCALATION_FINDINGS_JQ" "$1" 2>/dev/null || true)
  [[ "$shown" -gt 0 ]] || return 0
  ESCALATION_LISTED="[$listed]"
  ESCALATION_FINDINGS="### Findings"$'\n\n'"${list%$'\n'}"
  [[ "$total" -gt "$shown" ]] || return 0
  [[ "$cut" == "false" ]] || why=", because a finding quoted a private-key header with no footer"
  if [[ $((total - shown)) -eq 1 ]]; then
    ESCALATION_FINDINGS+=$'\n\n'"_1 more finding was left out of this list$why._"
  else
    ESCALATION_FINDINGS+=$'\n\n'"_$((total - shown)) more findings were left out of this list$why._"
  fi
}

# escalation_summary <verdict_file> — the summary as the comment shows it. Call it after
#   escalation_findings. handover.py ends the summary with a line that names the adopted findings
#   it does not credit, and records that line as .first_raised; here the line is made anew, to name
#   only those that the list does not credit either.
escalation_summary() {
  local line
  jq -r '(.summary // "" | tostring) as $s | ((.first_raised.line? | strings) // "") as $l
         | if $l != "" then $s | rtrimstr("\n\n" + $l) else $s end' "$1" \
    | redact_for_markdown | escalation_neutralise_mentions | _escalation_cut "$ESCALATION_SUMMARY_CHARS"
  line="$(jq -r --argjson listed "$ESCALATION_LISTED" --argjson most "$ESCALATION_MAX_FINDINGS" '
    .first_raised | objects | .findings | arrays
    | map(select(.index as $i | $listed | index($i) | not) | .text | tostring | .[:300]) as $left
    | "_First raised by an advisory reader: "
      + (if $left == [] then "only findings that the list below credits"
         else ($left[:$most] | join(", "))
           + (if ($left | length) > $most then ", and \(($left | length) - $most) more" else "" end) end)
      + "._"' "$1" 2>/dev/null | redact_for_markdown | escalation_neutralise_mentions)" || line=""
  [[ -z "$line" ]] || printf '\n\n%s' "$line"
}
