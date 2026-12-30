# shellcheck shell=bash
# scripts/lib/model-provider.sh — what differs between the providers of model
# onboarding (#2131, epic #2113). The stages themselves are in the model-*.sh libraries
# next to this one, and take a provider wherever something here does.
#
# Every function is PURE (ADR-0004): arguments, files named in them and stdin in, stdout
# and exit status out; no network. Tests: tests/test_model_provider.bats.
#
#              claude                        gemini
#   list       GET /v1/models                GET /v1beta/models, joined with the dates page
#   line       the API's `line`              worked out from the id (mv_normalize_gemini)
#   dates      in the model list             retirement.source in the policy file
#   price      glob <id>*                    the exact id: gemini-X* would also match gemini-X-lite
#   effort     --effort per task             none: engine.sh sends Gemini no effort
#   A/B chain  CLAUDE_TRIAGE_MODEL_CHAIN     GEMINI_FLASH_MODEL_CHAIN
#   limits     groups on a page              one per model
#   shadow     shadow triage                 none: shadow triage runs Claude candidates only
#
# Copilot is in none of this: it is off, for the reasons in the policy file
# (detection.disabled and retirement.not_watched).

# mv_known <provider> — is it a provider the pipeline onboards models of?
mv_known() {
  [[ "${1:-}" = claude || "${1:-}" = gemini ]]
}

# mv_override_var <provider> — the break-glass variable that wins over the config file.
mv_override_var() {
  case "${1:-}" in
    claude) echo AI_MODELS_CLAUDE ;;
    gemini) echo AI_MODELS_GEMINI ;;
    *) return 1 ;;
  esac
}

# mv_triage_chain_var <provider> — the variable that pins the model run_triage calls.
mv_triage_chain_var() {
  case "${1:-}" in
    claude) echo CLAUDE_TRIAGE_MODEL_CHAIN ;;
    gemini) echo GEMINI_FLASH_MODEL_CHAIN ;;
    *) return 1 ;;
  esac
}

# mv_price_glob <model> — what the price rows of a model are named after.
mv_price_glob() {
  case "$1" in
    gemini-*) printf '%s\n' "$1" ;;
    *)        sed -E 's/-[0-9]{8}$//; s/$/*/' <<<"$1" ;;
  esac
}

# mv_catalog_status <provider> <model> — the status of a promoted model in the catalog.
mv_catalog_status() {
  if [[ "$1" = gemini && "$2" =~ -preview(-|$) ]]; then echo preview; else echo active; fi
}

# mv_has_shadow <provider> — can shadow triage run a candidate of this provider?
mv_has_shadow() {
  [[ "${1:-}" = claude ]]
}

# mv_quota_block <provider> <caps.tsv> <model>...
# Why the fleet's own Gemini caps (gemini-quota-caps.tsv, #2146) keep one of the models
# from being called; prints nothing when they do not. A model needs one key with a number
# above 0 on every window. No row, or `unknown`, is no permission: the caps are a
# maintainer decision and are never guessed.
mv_quota_block() (
  local provider="$1" caps="$2" model idx row rpm tpm rpd found ok
  shift 2
  [[ "$provider" = gemini ]] || return 0
  [[ -r "$caps" ]] || return 1
  # A subshell: the row lookup of the engine, on this caps file.
  # shellcheck source=scripts/lib/gemini-quota.sh
  source "$(dirname "${BASH_SOURCE[0]}")/gemini-quota.sh" || return 1
  GEMINI_QUOTA_CAPS="$caps"
  for model in "$@"; do
    found="" ok=""
    while IFS= read -r idx; do
      row="$(gq_caps_for "$idx" "$model")" || return 1
      [[ -n "$row" ]] || continue
      found=1
      IFS=$'\t' read -r _ rpm tpm rpd <<<"$row"
      # `none` is no cap on that window
      if [[ "$rpm" =~ ^(none|0*[1-9][0-9]*)$ && "$tpm" =~ ^(none|0*[1-9][0-9]*)$ && "$rpd" =~ ^(none|0*[1-9][0-9]*)$ ]]; then ok=1; break; fi
    done < <(awk -F'\t' '!/^[[:space:]]*#/ && NF >= 6 && $1 != "setting" && !seen[$1]++ { print $1 }' "$caps")
    [[ -z "$ok" ]] || continue
    if [[ -n "$found" ]]; then printf '%s may not be called: no key has a cap above 0 in scripts/lib/gemini-quota-caps.tsv\n' "$model"
    else printf '%s has no row in scripts/lib/gemini-quota-caps.tsv\n' "$model"; fi
    return 0
  done
)

# mv_dates_gemini   (stdin: Google's deprecations page, Markdown with HTML tables)
# Prints {<model id>: {released, state, retires}}. released = epoch seconds or null.
# state:
#   none        "No shutdown date announced"
#   date        a date is given; retires holds it (YYYY-MM-DD). The page calls it the
#               earliest possible one, so it is the deadline to plan for
#   deprecated  deprecated without a date: listed under "Deprecated models", or "N/A",
#               which the page uses for a name that already answers as another model
#   unreadable  anything else, or two rows that disagree
# Fails when no table has the four expected columns, so a changed page is never read as
# "nothing retires".
mv_dates_gemini() {
  jq -Rs '
    def squeeze: gsub("\\s+"; " ") | gsub("^ | $"; "");
    def cells: [scan("<t[dh]\\b[^>]*>(.*?)</t[dh]>") | .[0] | squeeze];
    def day: try (strptime("%B %d, %Y") | mktime) catch null;
    ["Model", "Release date", "Shutdown date", "Recommended replacement"] as $head
    | gsub("\r"; "") | gsub("<table[^>]*>"; "<table>") | split("<table>") as $parts
    | [range(1; $parts | length) as $i
       | ([$parts[:$i][] | split("\n")[] | select(test("^#+ "))] | last // "") as $title
       | ($parts[$i] | split("</table>")[0] | gsub("\n"; " ") | split("<tr>") | map(cells | select(. != []))) as $rows
       | select($rows[0] == $head)
       | $rows[1:][] | select(length >= 3)
       | (.[0] | capture("^`(?<id>[^`]+)`").id // null) as $id | select($id != null)
       | (.[2] | day) as $end
       | {id: $id, released: (.[1] | day),
          state: (if $end != null then "date"
                  elif .[2] == "N/A" then "deprecated"
                  elif .[2] == "No shutdown date announced" then
                    (if $title | test("^#+ Deprecated") then "deprecated" else "none" end)
                  else "unreadable" end),
          retires: ($end | if . then strftime("%Y-%m-%d") else null end)}]
    | if length == 0 then error("the page has no table of release and shutdown dates") else . end
    | group_by(.id)
    | map({key: .[0].id, value: (if (unique | length) == 1 then .[0] | del(.id)
                                 else {released: null, state: "unreadable", retires: null} end)})
    | from_entries'
}

# mv_normalize_gemini <dates.json> <today>   (stdin: the pages of GET /v1beta/models)
# The shape of md_normalize_anthropic, plus `watched`: false when the dates page has no
# readable row for the model. Then nothing shows that it is not retiring, so it has no
# release date either and is never compared, started or chosen.
#
# Only models that could run a task here are kept: they answer generateContent, and are
# not made for speech, images, live sessions and the like. The line is the id without the
# version and the preview mark: gemini-3.8-flash and gemini-4-flash-preview are `flash`,
# gemini-3.5-flash-lite is `flash-lite`, gemini-4-carbon is `carbon`. An alias (-latest)
# is no model of its own.
mv_normalize_gemini() {
  jq -s --slurpfile dates "$1" --arg today "$2" '
    def special: test("(^|-)(tts|live|image|audio|transcribe|translate|embedding|robotics|computer|omni|banana|decision|customtools|latest|exp|experimental)(-|$)");
    if length == 0 or any(.[]; type != "object" or (.models | type) != "array") then
      error("not a model list") else . end
    | [.[].models[]
       | if (.name | type) != "string" or (.name | test("^models/[A-Za-z0-9][A-Za-z0-9._-]*$") and (contains("\n") | not) | not)
         then error("unusable model name") else . end
       | (.name | ltrimstr("models/")) as $id
       | select((.supportedGenerationMethods // []) | index("generateContent"))
       | select($id | startswith("gemini-") and (special | not))
       | ($id | ltrimstr("gemini-") | sub("-preview(-.*)?$"; "") | sub("^[0-9]+(\\.[0-9]+)?-"; "") | sub("(-[0-9.]+)+$"; "")) as $line
       | ($dates[0][$id] // {released: null, state: "unreadable", retires: null}) as $d
       | ($d.state != "unreadable") as $watched
       | {id: $id, line: (if $line | test("^[a-z]+(-[a-z]+)*$") then $line else null end),
          lifecycle: (if $d.state == "deprecated" then "deprecated"
                      elif $d.state == "date" and $d.retires <= $today then "retired" else "active" end),
          released: (if $watched then $d.released else null end),
          retiring: ($d.state == "date" or $d.state == "deprecated"), retires: $d.retires, watched: $watched}]
    | if length == 0 then error("the model list has no text model") else unique_by(.id) end'
}

# mv_rates_gemini <today>   (stdin: Google's pricing page)
# The shape of mpp_rates_anthropic. A section names its model ids above its first table,
# which is the Standard one; the paid column counts. The page puts several prices in a cell:
#   $2.00, prompts <= 200k tokens $4.00, prompts > 200k tokens     two tiers
#   $0.75 through December 31, 2026. $1.50 starting January 1, 2027.     today decides
#   $0.50 (text / image / video) $1.00 (audio)     the text price counts
# Storage per hour is not a token price and is left out. Any other text makes the row
# unreadable. Google does not charge for writing the cache, so cache_write is the input
# price, as in the other rows of the table.
mv_rates_gemini() {
  jq -Rs --arg today "$1" '
    def squeeze: gsub("\\s+"; " ") | gsub("^ | $"; "");
    def cells: [scan("<t[dh]\\b[^>]*>(.*?)</t[dh]>") | .[0] | squeeze];
    def day: strptime("%B %d, %Y") | mktime | strftime("%Y-%m-%d");
    def usd: if contains(".") | not then . + ".00" elif test("\\.[0-9]$") then . + "0" else . end;
    "[A-Z][a-z]+ [0-9]{1,2}, [0-9]{4}" as $date
    # {"0": base price, "<n>": price over n tokens}, or null
    | def price:
        gsub("\\$[0-9.]+ / 1,000,000 tokens per hour \\(storage price\\)( (through|starting) \($date)\\.?)?"; "")
        | sub("Implicit caching only \\(explicit caching is not supported\\)\\."; "")
        | gsub("\\$[0-9.]+ \\(audio\\)( (through|starting) \($date)\\.?)?"; "")
        | gsub(" \\(text[^)]*\\)"; "") | squeeze
        | if startswith("$") | not then null else
            [ltrimstr("$") | split("$")[] | squeeze
             | capture("^(?<v>[0-9]+(\\.[0-9]+)?)((, prompts <= (?<upto>[0-9]+)k( tokens)?)|, prompts > (?<over>[0-9]+)k( tokens)?| through (?<last>\($date))\\.?| starting (?<first>\($date))\\.?)?$") // null]
            | if any(.[]; . == null) then null else
                map(select((.last == null or (.last | day) >= $today) and (.first == null or (.first | day) <= $today)))
                | if ([.[] | select(.upto) | .upto | tonumber] | sort) != ([.[] | select(.over) | .over | tonumber] | sort)
                  then null else . end   # a "<= N" without its "> N", or a gap or overlap between them
                | if . == null then null else map({key: (if .over then (.over | tonumber * 1000 | tostring) else "0" end), value: (.v | usd)})
                  | if (map(.key) | unique | length) != length or (any(.[]; .key == "0") | not) then null else from_entries end end
              end
          end;
    gsub("<table[^>]*>"; "<table>")
    | split("\n## ")[1:]
    | map(select(contains("<table>")) | split("<table>") as $t
        | select($t[0] | squeeze | endswith(" Standard"))
        | [$t[0] | scan("\\[`(gemini-[A-Za-z0-9._-]+)`\\]") | .[0]] as $ids | select($ids != [])
        | ($t[1] | split("</table>")[0] | gsub("\n"; " ") | split("<tr>") | map(cells | select(. != []))) as $rows
        | ([$rows[0][]? | startswith("Paid Tier, per 1M tokens in USD")] | index(true)) as $paid
        | def cell($name): if $paid == null then null else [$rows[] | select(.[0] | startswith($name)) | .[$paid] // "" | price][0] end;
          {input: cell("Input price"), cache_read: cell("Context caching price"), output: cell("Output price")} as $p
        | (if any($p[]; . == null) or ([$p[] | keys] | unique | length) != 1 then null else $p.input | keys | map(tonumber) | sort end) as $overs
        | ($ids | unique)[] as $id
        | if $overs == null then {stem: $id, over: 0, upto: null, readable: false}
          else range($overs | length) as $i | ($overs[$i] | tostring) as $k
            | {stem: $id, over: $overs[$i], upto: $overs[$i + 1], readable: true,
               input: $p.input[$k], cache_read: $p.cache_read[$k], cache_write: $p.input[$k], output: $p.output[$k]} end)
    | if length == 0 then error("the page has no price table of a Gemini model") else . end'
}
