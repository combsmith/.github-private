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
         message: ([.message, .description, .title | if type == "number" then tostring else . end | text
                    | flat
                    # The credit is the script'"'"'s own, from adopted_from.
                    | gsub(" *(_\\(first raised by the advisory reader [^()]*\\)_|\\{\\{first-raised-by:[^{}]*\\}\\})"; "")
                    | sub("^ +"; "") | sub(" +$"; "") | select(length > 0)][0]
                   # The fallback applies after the cleaning, so a message that only hid characters
                   # or held the credit still gives a finding.
                   // "_no message in the verdict\((.category // "") | tostring
                       | if test("\\A[A-Za-z0-9_-]{1,40}\\z") then " (category: \(.))" else "" end)_")})
  | sort_by(.level | rank)
  | .[] | .index, .level, (if .place == "" then "" else .place + .line end), .reader, .message'

# Every text of the verdict that a comment could quote: the body, the summary, the findings and the
# first-raised record. One per record, ended by \u001e. Only those that could hold a private-key
# header: the letters alone are compared, raw or with HTML comments removed, so neither can hide one.
# Each is checked twice, with its comments kept and removed, and again with its character references
# decoded (#3236): a comment shows `&#86;` as the letter V. A header that only the decoded copy shows
# gives the record \u001d, footer or not: the posted text is the raw one, where redact_secrets does
# not know that header, so the key body would stay.
# The text is checked cleaned and on one line, as a finding is posted: redact_secrets works line by
# line, so a header split over two lines would otherwise pass while the summary keeps its key body.
# shellcheck disable=SC2016  # jq program text
_ESCALATION_KEY_TEXTS_JQ='
  def strip: gsub("<!--.*?-->"; ""; "s");
  def letters: ascii_upcase | gsub("[^A-Z]"; "") | contains("PRIVATEKEY");
  def clean: gsub("[\\s\\p{Zl}\\p{Zp}]+"; " ") | gsub("[\\p{Cc}\\p{Cf}]"; "");
  # joined: hidden characters (a newline is one) go before the whitespace is collapsed, so a header
  # split as PRIV, newline, ATE reads PRIVATE.
  # Zl and Zp (U+2028, U+2029) are dropped here too: the summary keeps them, so a header split by one
  # must read whole in at least one checked form.
  def joined: gsub("[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]"; "") | gsub("[\\s\\p{Zl}\\p{Zp}]+"; " ");
  # shown: the cleaning of the summary as escalation_summary posts it, line breaks kept.
  def shown: gsub("[\\p{Cf}\\x00-\\x08\\x0b-\\x1f\\x7f]"; "");
  def forms: clean, joined, shown, (strip | clean), (strip | joined), (strip | shown);
  def could_hold_header: letters or (strip | letters);
  # decode: the character references of ASCII characters, each decoded once, as a browser does.
  def decode: gsub("&#(?:0*(?<dec>1[01][0-9]|12[0-7]|[0-9]{1,2})|[xX]0*(?<hex>[0-7]?[0-9A-Fa-f]));";
    [if .dec then .dec | tonumber
     else reduce (.hex | ascii_downcase | explode[]) as $c (0; . * 16 + $c - (if $c > 96 then 87 else 48 end))
     end] | implode);
  def headers: [scan("-----BEGIN [A-Z ]*PRIVATE KEY(?: BLOCK)?-----")] | length;
  # adds_header: decoding shows a header that the same cleaning of the undecoded text does not.
  def adds_header: [.form | forms | headers] as $before | [.decoded | forms | headers] as $after
    | any(range($before | length); $after[.] > $before[.]);
  [.body?, .summary?, .findings?, .first_raised?] | .. | strings
  | (select(could_hold_header) | forms),
    # The cleaned forms are decoded, since the cleaning can join a split reference, and cleaned
    # again, since a reference can be a line break or a control character. Only a text with an & that
    # a # follows, or could once cleaned, is decoded: the cleaning of a long text is slow.
    (select(test("&[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]*[#<]"))
     | [([forms] | unique[]) as $form | $form | decode | select(. != $form and could_hold_header)
        | {$form, decoded: .}] as $pairs
     | (if any($pairs[]; adds_header) then "\u001d" else empty end),
       ([$pairs[].decoded] | unique[] | forms))
  | . + "\u001e"'

# _escalation_key_withheld <verdict_file> — 0 when a text of the verdict quotes a private-key header
#   with no footer, or one that is written with character references. 2 when the verdict could not be
#   read.
_escalation_key_withheld() {
  local texts text
  texts="$(jq -j "$_ESCALATION_KEY_TEXTS_JQ" "$1" 2>/dev/null)" || return 2
  while IFS= read -r -d $'\x1e' text; do
    [[ "$text" != $'\x1d' ]] || return 0
    _escalation_redact "$text" || return 0
  done <<<"$texts"
  return 1
}

# escalation_findings <verdict_file>
#   ESCALATION_FINDINGS  the section, or empty when the verdict has no findings;
#   ESCALATION_LISTED    the indices in .findings of those it lists, as a JSON array;
#   ESCALATION_WITHHELD  true when no finding text is posted.
#   When the body, the summary or any finding holds a private-key header with no footer, or one that
#   is written with character references, no finding text is posted, only a line that says so. When
#   the findings cannot be read, a line says that; when the verdict's texts cannot be checked for a
#   header, escalation_summary posts no summary either.
escalation_findings() {
  local index level place reader message where list="" listed="" total=0 shown=0 out rc=0
  ESCALATION_FINDINGS="" ESCALATION_LISTED="[]" ESCALATION_WITHHELD=false ESCALATION_KEY_WITHHELD=false ESCALATION_UNCHECKED=false
  _escalation_key_withheld "$1" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    ESCALATION_WITHHELD=true ESCALATION_KEY_WITHHELD=true
  elif [[ "$rc" -ne 1 ]]; then
    ESCALATION_UNCHECKED=true
    _escalation_unreadable
    return 0
  fi
  if [[ "$ESCALATION_WITHHELD" == "true" ]]; then
    _escalation_withheld
    return 0
  fi
  out="$(jq -r "$_ESCALATION_FINDINGS_JQ" "$1" 2>/dev/null)" || { _escalation_unreadable; return 0; }
  while IFS= read -r index && IFS= read -r level && IFS= read -r place \
        && IFS= read -r reader && IFS= read -r message; do
    total=$((total + 1))
    [[ "$shown" -lt "$ESCALATION_MAX_FINDINGS" ]] || continue
    where=""
    if [[ -n "$place" ]]; then
      _escalation_redact "$place" || { _escalation_withheld; return 0; }
      where=" \`$(printf '%s' "$_ESC_TEXT" | tr '\n' ' ' | _escalation_cut "$ESCALATION_PLACE_CHARS")\`"
    fi
    _escalation_redact "$message" || { _escalation_withheld; return 0; }
    message="$(printf '%s' "$_ESC_TEXT" | tr '\n' ' ' | escalation_neutralise_mentions \
      | _escalation_cut "$ESCALATION_MESSAGE_CHARS")"
    list+="- **$level**$where: $message${reader:+ _(first raised by the advisory reader $reader)_}"$'\n'
    listed+="${listed:+,}$index"
    shown=$((shown + 1))
  done <<<"$out"
  [[ "$shown" -gt 0 ]] || return 0
  ESCALATION_LISTED="[$listed]"
  ESCALATION_FINDINGS="### Findings"$'\n\n'"${list%$'\n'}"
  [[ "$total" -gt "$shown" ]] || return 0
  if [[ $((total - shown)) -eq 1 ]]; then
    ESCALATION_FINDINGS+=$'\n\n'"_1 more finding was left out of this list._"
  else
    ESCALATION_FINDINGS+=$'\n\n'"_$((total - shown)) more findings were left out of this list._"
  fi
}

_escalation_withheld() {
  ESCALATION_WITHHELD=true ESCALATION_KEY_WITHHELD=true ESCALATION_LISTED="[]"
  ESCALATION_FINDINGS="### Findings"$'\n\n'"_The findings are withheld from this comment: the review quoted a private-key header with no footer or written with character references, so no finding text is posted here. A human must read them from the reviewer's verdict in the run._"
}

_escalation_unreadable() {
  ESCALATION_WITHHELD=true
  echo "::warning::escalation: the verdict's findings could not be read, so the comment lists none (#3224)" >&2
  ESCALATION_LISTED="[]"
  ESCALATION_FINDINGS="### Findings"$'\n\n'"_The findings could not be listed: the verdict could not be read. A human must read them from the reviewer's verdict in the run._"
}

# _escalation_fence_closer — stdin → stdout: the line that closes a code fence the text leaves open,
# or nothing. The first line is not looked at: the comment puts text before it.
_escalation_fence_closer() {
  awk '
    NR > 1 && match($0, /^ {0,3}(`{3,}|~{3,})/) {
      t = substr($0, 1, RLENGTH); sub(/^ +/, "", t); c = substr(t, 1, 1); n = length(t)
      rest = substr($0, RLENGTH + 1)
      if (open == "") {
        if (!(c == "`" && index(rest, "`"))) { open = c; len = n }
      } else if (c == open && n >= len && rest ~ /^[ \t]*$/) { open = "" }
    }
    END { if (open != "") { s = ""; for (i = 0; i < len; i++) s = s open; print s } }'
}

# escalation_summary <verdict_file> — the summary as the comment shows it. Call it after
#   escalation_findings. handover.py ends the summary with a line that names the adopted findings
#   it does not credit, and records that line as .first_raised; here the line is made anew, to name
#   only those that the list does not credit either. The summary is cleaned like a finding's text
#   (hidden characters out, line breaks kept), redacted, robbed of its mentions and cut; a code
#   fence it leaves open is closed, so the list after it is not shown as code.
escalation_summary() {
  local line text closer
  if [[ "${ESCALATION_UNCHECKED:-false}" == "true" ]]; then
    printf '%s' "_The summary is withheld from this comment: the verdict could not be checked for a private-key header. A human must read it from the reviewer's verdict in the run._"
    return 0
  fi
  # A header split over lines escapes the line-based redaction, so when the verdict quotes one the
  # summary is not posted either.
  if [[ "${ESCALATION_KEY_WITHHELD:-false}" == "true" ]]; then
    printf '%s' "_The summary is withheld from this comment: the review quoted a private-key header with no footer or written with character references. A human must read it from the reviewer's verdict in the run._"
    return 0
  fi
  text="$(jq -r '(.summary // "" | tostring) as $s | ((.first_raised.line? | strings) // "") as $l
         | (if $l != "" then $s | rtrimstr("\n\n" + $l) else $s end)
         | gsub("[\\p{Cf}\\x00-\\x08\\x0b-\\x1f\\x7f]"; "")' "$1" \
    | redact_for_markdown | escalation_neutralise_mentions | _escalation_cut "$ESCALATION_SUMMARY_CHARS")"
  printf '%s' "$text"
  closer="$(printf '%s\n' "$text" | _escalation_fence_closer)"
  [[ -z "$closer" ]] || printf '\n%s' "$closer"
  [[ "$ESCALATION_WITHHELD" != "true" ]] || return 0
  line="$(jq -r --argjson listed "$ESCALATION_LISTED" --argjson most "$ESCALATION_MAX_FINDINGS" '
    .first_raised | objects | .findings | arrays
    | map(select(.index as $i | $listed | index($i) | not) | .text | tostring | .[:300]
          | gsub("[\\p{Cf}\\x00-\\x1f\\x7f]"; "")) as $left
    | "_First raised by an advisory reader: "
      + (if $left == [] then "only findings that the list below credits"
         else ($left[:$most] | join(", "))
           + (if ($left | length) > $most then ", and \(($left | length) - $most) more" else "" end) end)
      + "._"' "$1" 2>/dev/null | redact_for_markdown | escalation_neutralise_mentions | _escalation_cut "$ESCALATION_SUMMARY_CHARS")" || line=""
  [[ -z "$line" ]] || printf '\n\n%s' "$line"
}
