#!/usr/bin/env bash
# advisory-report.sh — what the advisory readers cost, how long they took and what they
# found that pr-review did not (#3091, epic #3083, ADR-0026).
#
# Reads the `advisory-reads` artifacts of one repository (written by
# scripts/lib/advisory-reads.sh: <owner>/<repo>/<number>/<head sha>/{cost,advice.<reader>}.json)
# and prints Markdown. It prints only: it posts nothing and decides nothing.
#
# Usage: GH_TOKEN=<token> bash scripts/advisory-report.sh [--days N]
#   --days N   artifacts created in the last N days, 1 to 30 (default 7; they are kept 30)
#
# Environment:
#   GITHUB_REPOSITORY   whose artifacts to read (default combsmith/.github-private)
#   BOT_USER            the account pr-review posts as (default donpetry-bot)
#   COLLECT_CONCURRENCY, COLLECT_ATTEMPTS, ARTIFACT_OP_TIMEOUT   see token_report.sh
#
# How it counts:
#   - A read is one reader on one review, however many requests it took. It was asked if
#     a request was sent, or may have been: a killed step leaves no Result, and its
#     cost.json holds the worst case. A reader with no usable Result is `no_result`.
#   - A read is partial where its Result is `incomplete` and one or more of the change's parts
#     were read (#3175). It is not `Completed`: it is `partial` under "Not completed", and
#     "Partial reads" gives the parts read, the parts there were, and the reasons. A Result
#     from before #3175 has no parts, and is never partial.
#   - A reader that read the PR at an earlier head, with too little changed since, is not asked
#     again (#3240). That is no failed or missing read: it is under "Read before" alone.
#   - A cost is the one in cost.json. Where the vendor gave none that is the worst case,
#     and "At worst case" counts such reads. Averages are over the reads asked.
#   - "Badly formed answers" gives each reader's faults (why an answer was `unparsed`) and how
#     many findings broke each rule, repaired or dropped: the codes of scripts/advisory/advice.py.
#     A Result from before #3159 has neither, and its fault is `not_recorded`.
#   - Every finding is listed, with the condition its reader gave. One from before #3202 has a
#     severity in its place, which is not shown, and its condition is "not recorded".
#   - A day is the UTC day its artifact was created on, as the day's ceiling counts it.
#   - "Also raised" is a text match. pr-review's findings exist only in the text it posts,
#     so a finding counts as raised when a review or comment by BOT_USER with the marker of
#     the same commit names the same file with a line, or a range, within 5 lines. What it
#     says there is not compared, and a finding it posted without a line is not seen.
#   - An escalation to a human is such a comment too, for the commit it says it reviewed. It is
#     edited in place each time, so what it said of an earlier commit is lost: a finding there is
#     "not known", with a note where the comment was rewritten since it was created. It gives a
#     summary only, so where it is all there is for the commit and it does not name the place,
#     the mark is "not known", not "no". A match is still "yes".
#
# Nothing is dropped silently: artifacts and files that could not be read are counted, and
# so are artifacts whose run is not trusted ("Trusted runs" in token_report.sh). Readers'
# titles, conditions and file names are untrusted text, printed only inside a code span, where
# Markdown, HTML and @mentions do nothing. Their messages and effects are never printed.
#
# Exit codes: 0 report printed (also for an empty window) · 3 the artifacts could not be
# listed · 64 usage.

set -euo pipefail

# _fmt_usd, _gh_timeout, _extract_zip and _artifact_run_trusted. Sourcing runs no main().
# shellcheck source=scripts/token_report.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/token_report.sh"

SEP=$'\x1f' # between the fields of a row: no field can hold it, and an empty one is kept

# ── Collection ───────────────────────────────────────────────────────────────

# _list_reads <cutoff> — one line per artifact in the window: "<id> <origin> <run id>
# <day>". The origins are those of _list_repo_artifacts in token_report.sh, and `expired`.
_list_reads() {
  local default_branch
  default_branch="$(_gh_timeout api "repos/$REPORT_REPO" --jq .default_branch 2>/dev/null)" || default_branch=""
  _gh_timeout api "repos/$REPORT_REPO/actions/artifacts?name=advisory-reads&per_page=100" --paginate \
    | jq -r --arg cutoff "$1" --arg def "$default_branch" '
      .artifacts[] | select(.name == "advisory-reads" and .created_at >= $cutoff)
      | (.workflow_run // {}) as $w
      | ([$w.id, $w.repository_id, $w.head_repository_id] | all(type == "number")) as $known
      | [.id, (if .expired then "expired" elif ($known | not) then "unknown"
               elif $w.head_repository_id != $w.repository_id then "foreign"
               elif $def != "" and $w.head_branch == $def then "default" else "branch" end),
         ($w.id // "-"), .created_at[0:10]]
      | map(tostring) | join(" ")'
}

# READ_JQ — one file of an artifact as a record, or nothing where its shape is not the one
# advise.py writes. The message and effect of a finding are left behind here.
# shellcheck disable=SC2016,SC2089  # jq program text, exported whole
READ_JQ='
  def str($re): type == "string" and test($re);
  def amount: type == "number" and . >= 0 and . <= 1000000;
  def finding_ok: type == "object"
    and ((.condition | type == "string" and . != "")
         or (.condition == null and (.severity | IN("blocking", "major", "minor", "info"))))
    and (.file | . == null or (type == "string" and . != ""))
    and (.line | . == null or (type == "number" and . >= 1 and . <= 999999999 and . == floor))
    and (.title | type == "string" and . != "");
  def result_ok: .reader == $reader and (.status | IN("completed", "incomplete", "failed"))
    and (if .status == "completed" then .reason == null else .reason | str("\\A[a-z_]{1,40}\\z") end)
    and (.fault | . == null or str("\\A[a-z_]{1,40}\\z"))
    and (.malformed | . == null or (type == "object" and (to_entries
         | all((.key | str("\\A[a-z_]{1,40}\\z")) and (.value | amount and . == floor)))))
    and (.parts | . == null or (type == "object" and (.count | amount and . == floor) and (.read | amount and . == floor)
         and .read <= .count and (.not_read | type == "array" and all(type == "string"))))
    and (.findings | type) == "array" and (.findings | all(finding_ok))
    and (.usage | type) == "object" and (.usage.asks | amount) and (.usage.seconds | amount)
    and (.usage.cost_usd | . == null or amount);
  def cost_ok: (.path | IN("single", "deep")) and (.final | type) == "boolean" and (.readers | type) == "object"
    and (.readers | to_entries | all((.key | str("\\A[a-z0-9_-]{1,40}\\z")) and (.value | type) == "object"
         and (.value.asks | amount) and (.value.cost_usd | amount)
         and (.value | (.family | IN("azure", "bedrock")) or .cost_usd == 0)));
  select(length == 1) | .[0] | select(type == "object")
  | if $reader == "" then select(cost_ok) | {kind: "cost", path, final, readers}
    else select(result_ok) | {kind: "result", reader, status, reason, usage, malformed: (.malformed // {}),
                              partial: (if .status == "incomplete" and (.parts.read // 0) > 0
                                        then .parts | {count, read} else null end),
                              fault: (if .reason == "unparsed" then .fault // "not_recorded" else null end),
                              findings: [.findings[] | {condition, file, line, title}]} end
  | . + {artifact: $artifact, day: $day, repo: $repo, number: $number, sha: $sha}'

# _read_one <id> <origin> <run id> <day> — reads one artifact into $READS_DIR/<id>.jsonl.
# One that cannot be read leaves no such file, whatever the cause: that is how it is counted.
_read_one() {
  local id="$1" origin="$2" run_id="$3" day="$4" rc=0 ex f seen=0 bad=0 reader
  local out="$READS_DIR/$id.jsonl" part="$READS_DIR/$id.part"
  [[ "$origin" != branch ]] || _artifact_run_trusted "$REPORT_REPO" "$run_id" || rc=$?
  case "$origin.$rc" in
    default.0 | branch.0) ;;
    foreign.0 | branch.1) echo '{"kind": "ignored"}' > "$out"; return 0 ;;
    *) return 0 ;;
  esac
  ex="$(mktemp -d "$READS_DIR/x.XXXXXX")" || return 0
  : > "$part"
  if _gh_timeout api "repos/$REPORT_REPO/actions/artifacts/$id/zip" > "$ex.zip" 2>/dev/null \
     && _extract_zip "$ex.zip" "$ex" >/dev/null 2>&1; then
    while IFS= read -r -d '' f; do
      seen=$((seen + 1))
      if [[ "${f#"$ex"/}" =~ ^([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)/([0-9]{1,9})/([0-9a-f]{40})/(cost|advice\.([a-z0-9_-]+))\.json$ ]]; then
        reader="${BASH_REMATCH[5]:-}"
        jq -ces --arg reader "$reader" --arg artifact "$id" --arg day "$day" --arg repo "${BASH_REMATCH[1]}" \
          --arg number "${BASH_REMATCH[2]}" --arg sha "${BASH_REMATCH[3]}" "$READ_JQ" "$f" >> "$part" 2>/dev/null && continue
      fi
      bad=$((bad + 1))
    done < <(find "$ex" -type f -print0)
  fi
  [[ "$bad" -eq 0 ]] || printf '{"kind": "bad", "artifact": "%s", "count": %d}\n' "$id" "$bad" >> "$part"
  # An artifact is uploaded only when there is a file to upload, so an empty one is not whole.
  [[ "$seen" -eq 0 ]] || mv "$part" "$out"
  rm -rf "$ex" "$ex.zip"
}

# POSTED_JQ — the pages of reviews and comments of one PR as what _read_posted returns. An
# escalation (post-pr-review.sh) names its commit in a sentence of the script's own, which comes
# before the model's summary: the first match is the one. Its `reset` is when it was last written.
# shellcheck disable=SC2016,SC2089  # jq program text, exported whole
POSTED_JQ='
  {pr: $pr, ok: true, posted: [.[][][] | select(.user.login == $bot and (.body | type) == "string")
    | . as $post | .body
    | if startswith("<!-- pr-review-agent human-escalation v1 -->")
      then {shas: [scan("\\(risk: [^,\n]*, reviewed commit `([0-9a-f]{40})`\\)")[0]][:1], body: ., escalation: true,
            replaced: ([scan("<!-- pr-review-agent human-escalation reset=([0-9TZ:-]+) -->")[0]][0] as $reset
                       | $reset != null and $reset > $post.created_at and $post.updated_at > $post.created_at)}
      else {shas: [scan("<!-- pr-review-agent v1 sha=([0-9a-f]{40})[ >]")[0]], body: ., escalation: false, replaced: false} end
    | select(.shas != [])]}'

# _read_posted <repo> <number> — what pr-review posted on one PR, as {pr, ok, posted:
# [{shas, body, replaced}]}. Anyone can write a marker in a comment, so its author is checked.
_read_posted() {
  local pr="$1#$2" f="$POSTED_DIR/${1//\//_}.$2"
  if _gh_timeout api "repos/$1/pulls/$2/reviews?per_page=100" --paginate --slurp > "$f.r" 2>/dev/null \
     && _gh_timeout api "repos/$1/issues/$2/comments?per_page=100" --paginate --slurp > "$f.c" 2>/dev/null \
     && jq -cs --arg pr "$pr" --arg bot "$BOT_USER" "$POSTED_JQ" "$f.r" "$f.c" > "$f.json" 2>/dev/null; then
    return 0
  fi
  jq -cn --arg pr "$pr" '{pr: $pr, ok: false, posted: []}' > "$f.json"
}

# ── Summary ──────────────────────────────────────────────────────────────────

# SUMMARY_JQ — the records of every artifact as the numbers and findings of the report.
# shellcheck disable=SC2016  # jq program text
SUMMARY_JQ='
  def tally: group_by(.) | map("`\(.[0])` \(length)") | if . == [] then "–" else join(", ") end;
  def mean: if . == [] then null else add / length end;
  def count($s): map(select(. == $s)) | length;
  ([.[] | select(.kind == "cost" or .kind == "result")] | group_by([.artifact, .repo, .number, .sha])
   | map(.[0] as $r | (map(select(.kind == "cost"))[0]) as $c
         | (map(select(.kind == "result") | {key: .reader, value: .}) | from_entries) as $results
         | {day: $r.day, repo: $r.repo, number: $r.number, sha: $r.sha, cost: $c,
            reads: [($results + ($c.readers // {})) | keys[] | . as $name | $results[$name] as $said | $c.readers[$name] as $paid
              | {reader: $name, reason: (if $said then $said.reason else "no_result" end),
                 asked: (if $said then $said.usage.asks > 0 else $paid.asks > 0 or $paid.cost_usd > 0 end),
                 cost: $paid.cost_usd,
                 worst: ($paid != null and $paid.cost_usd > 0 and ($c.final != true or $said.usage.cost_usd == null)),
                 partial: $said.partial, seconds: $said.usage.seconds, fault: $said.fault, malformed: ($said.malformed // {}),
                 findings: ($said.findings // [])}]})) as $reviews
  | {
      ignored: (map(select(.kind == "ignored")) | length),
      bad: (map(select(.kind == "bad")) | {files: (map(.count) | add // 0), artifacts: map(.artifact | tonumber) | sort}),
      unpaid: ($reviews | map(select(.cost == null)) | length),
      readers: ([$reviews[].reads[]] | group_by(.reader) | map(
        map(select(.asked)) as $asked | [$asked[].cost | numbers] as $costs | [$asked[].seconds | numbers] as $times
        | map(select(.partial)) as $partial
        | {reader: .[0].reader, asked: ($asked | length), completed: ($asked | map(select(.reason == null)) | length),
           reasons: ([$asked[] | if .partial then "partial" else .reason | strings end] | tally),
           partial: ($partial | length), parts_read: ([$partial[].partial.read] | add),
           parts: ([$partial[].partial.count] | add), partial_reasons: ([$partial[].reason] | tally),
           unasked: ([.[] | select(.asked | not) | .reason // "none" | select(. != "already_read")] | tally),
           before: (map(select(.reason == "already_read")) | length),
           average_cost: ($costs | mean), highest_cost: ($costs | max), worst: ($asked | map(select(.worst)) | length),
           average_time: ($times | mean), longest_time: ($times | max),
           faults: ([.[].fault | strings] | tally),
           malformed: ([.[].malformed | to_entries[]] | group_by(.key) | map("`\(.[0].key)` \(map(.value) | add)")
                       | if . == [] then "–" else join(", ") end),
           found: ([.[].findings[]] | length)})),
      days: ($reviews | group_by(.day) | map(
        [.[].cost.readers // {} | .[]] as $paid | [.[].cost.path] as $paths
        | {day: .[0].day, azure: ([$paid[] | select(.family == "azure") | .cost_usd] | add // 0),
           bedrock: ([$paid[] | select(.family == "bedrock") | .cost_usd] | add // 0),
           single: ($paths | count("single")), deep: ($paths | count("deep")), unknown: ($paths | count(null))})),
      findings: ([$reviews[] | . as $r | .reads[] | .reader as $reader | .findings[]
                  | . + {reader: $reader, repo: $r.repo, number: $r.number, sha: $r.sha}]
                 | sort_by(.repo, (.number | tonumber), .sha, .file, .line))
    }'

# FINDINGS_JQ — one row a finding: reader, PR URL, commit, place, title, condition, mark.
# shellcheck disable=SC2016  # jq program text
FINDINGS_JQ='
  # Untrusted text as one code span: a fence longer than any run of backticks in it, and
  # no character that ends the line, or hides or turns text.
  def code: gsub("[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]"; "?")
    | ([scan("`+") | length] | max // 0) as $run
    | if $run == 0 then "`\(.)`" else ([range($run + 1) | "`"] | add) as $fence | "\($fence) \(.) \($fence)" end;
  # Whether a posted text names $file, as a whole path, with a line within 5 of $line:
  # `file:12`, `file:10-20`, file#L12, "file, lines 10-20", or {"file": …, "line": 12}.
  def names($file; $line): (. / $file) as $parts
    | any(range(1; $parts | length);
        . as $i
        | ($parts[$i - 1][-60:] | . == "" or test("([^A-Za-z0-9_./-]|/blob/[0-9a-f]{40}/)\\z"))
          and ([$parts[$i][0:80]
                | capture("\\A(?:[`\u0027\"*)\\]]*(?::|#L|,? *\\(?(?:at )?lines? )|\"\\s*,\\s*\"line\"\\s*:\\s*\"?)(?<a>[0-9]{1,9})(?:[-–](?:L)?(?<b>[0-9]{1,9}))?")
                | (.a | tonumber) as $a | ([$a, (.b // "0" | tonumber)] | max) as $b
                | $line >= $a - 5 and $line <= $b + 5] | any));
  (reduce $posted[] as $p ({}; .[$p.pr] = $p)) as $by_pr
  | .findings[] | . as $f | $by_pr["\(.repo)#\(.number)"] as $p
  | [$p.posted[]? | select(.shas | index($f.sha))] as $mine
  | [$mine[] | select(.escalation | not) | .body] as $reviews
  | [$mine[] | select(.escalation) | .body] as $escalations
  | ($reviews + $escalations) as $bodies
  | [$p.posted[]? | select(.replaced) | .shas[0][0:10]] as $replaced_by
  | [.reader, "https://github.com/\(.repo)/pull/\(.number)", .sha[0:10],
     (if .file == null then "no file" else .file + (if .line then ":\(.line)" else "" end) | code end), (.title | code),
     (if .condition == null then "not recorded" else .condition | gsub("\\s+"; " ") | code end),
     (if $p.ok != true then "**not known** (its reviews could not be read)"
      elif $bodies == [] and $replaced_by != [] then
        "**not known** (it posted no review of this commit, but an earlier escalation on this PR was replaced by the one of `\($replaced_by[-1])` and may have been of this commit)"
      elif $bodies == [] then "**not known** (it posted no review of this commit)"
      elif .file == null or .line == null then "**no** (it names no line to compare)"
      elif any($bodies[]; names($f.file; $f.line)) then "**yes**"
      elif $reviews == [] then "**not known** (only an escalation names this commit, and it gives a summary of the review, not every finding)"
      else "**no**" end)]
  | join($sep)'

# ── Printing ─────────────────────────────────────────────────────────────────

_usd_or_none() { if [[ -n "$1" ]]; then _fmt_usd "$1"; else printf '–'; fi; }
_time_or_none() { if [[ -n "$1" ]]; then printf '%.0f s' "$1"; else printf '–'; fi; }

# _rows <jq filter> <file> — the filter's arrays, one line each, null as an empty field.
_rows() { jq -r --arg sep "$SEP" "$1 | map(. // \"\" | tostring) | join(\$sep)" "$2"; }

# render_advisory_report <summary> <finding rows> <days> <artifacts read> <unread ids>
# shellcheck disable=SC2016  # the backticks are Markdown
render_advisory_report() {
  local summary="$1" rows="$2" days="$3" read_count="$4" unread="$5"
  local ignored bad bad_in unpaid name asked done_ reasons unasked avg high worst avg_s long_s
  local day azure bedrock single deep unknown found faults malformed partial parts_read parts before url sha place title condition mark
  IFS="$SEP" read -r ignored bad bad_in unpaid < <(
    _rows '[.ignored, .bad.files, (.bad.artifacts | map(tostring) | join(", ")), .unpaid]' "$summary")

  printf '# Advisory reads: last %s day(s)\n\n' "$days"
  printf -- '- Repository: `%s`, up to %s UTC\n' "$REPORT_REPO" "$(date -u +'%Y-%m-%d %H:%M')"
  printf -- '- Artifacts read: %s\n' "$read_count"
  [[ -z "$unread" ]] || printf -- '- **%s artifact(s) could not be read**: %s. The numbers below leave them out.\n' \
    "$(wc -w <<< "$unread" | tr -d ' ')" "$(paste -sd' ' <<< "$unread" | sed 's/ /, /g')"
  [[ "$bad" -eq 0 ]] || printf -- '- **%s file(s) could not be read**, in artifact(s) %s\n' "$bad" "$bad_in"
  [[ "$unpaid" -eq 0 ]] || printf -- '- The spend of %s review(s) is missing: no readable `cost.json`\n' "$unpaid"
  [[ "$ignored" -eq 0 ]] || printf -- '- %s artifact(s) ignored: not from a trusted run of this repository\n' "$ignored"
  printf '\n'

  if [[ "$(jq '.readers | length' "$summary")" -eq 0 ]]; then
    if [[ -n "$unread" || "$bad" -ne 0 ]]; then
      printf 'No advisory read could be read in this window.\n'
    else
      printf 'No advisory read in this window.\n'
    fi
    return 0
  fi

  printf '## Per reader\n\n'
  printf '| Reader | Asked | Completed | Not completed | Not asked | Average cost | Highest cost | At worst case | Average time | Longest |\n'
  printf '|---|---:|---:|---|---|---:|---:|---:|---:|---:|\n'
  while IFS="$SEP" read -r name asked done_ reasons unasked avg high worst avg_s long_s; do
    [[ "$asked" -eq 0 ]] || done_="$done_ ($((done_ * 100 / asked))%)"
    printf '| `%s` | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n' "$name" "$asked" "$done_" "$reasons" "$unasked" \
      "$(_usd_or_none "$avg")" "$(_usd_or_none "$high")" "$worst" "$(_time_or_none "$avg_s")" "$(_time_or_none "$long_s")"
  done < <(_rows '.readers[] | [.reader, .asked, .completed, .reasons, .unasked, .average_cost, .highest_cost, .worst,
                                .average_time, .longest_time]' "$summary")
  printf '\nCosts and times are over the reads asked. "At worst case" counts the reads whose cost is not known and stands at the most it can be.\n\n'

  printf '### Partial reads\n\nA large diff is read in parts. In these reads some parts were read and others were not, or a file fitted in no part.\n\n'
  printf '| Reader | Partial reads | Parts read | Why the rest was not |\n|---|---:|---:|---|\n'
  while IFS="$SEP" read -r name partial parts_read parts reasons; do
    if [[ "$partial" -eq 0 ]]; then parts_read='–'; else parts_read="$parts_read of $parts"; fi
    printf '| `%s` | %s | %s | %s |\n' "$name" "$partial" "$parts_read" "$reasons"
  done < <(_rows '.readers[] | [.reader, .partial, .parts_read, .parts, .partial_reasons]' "$summary")

  if [[ "$(jq '[.readers[].before] | add' "$summary")" -gt 0 ]]; then
    printf '\n### Read before\n\nA reader reads a PR once, and again only after a large change. In these reviews it was not asked, at no cost.\n\n'
    printf '| Reader | Reviews |\n|---|---:|\n'
    while IFS="$SEP" read -r name before; do
      printf '| `%s` | %s |\n' "$name" "$before"
    done < <(_rows '.readers[] | select(.before > 0) | [.reader, .before]' "$summary")
  fi

  printf '\n### Findings by reader\n\n| Reader | Findings |\n|---|---:|\n'
  while IFS="$SEP" read -r name found; do
    printf '| `%s` | %s |\n' "$name" "$found"
  done < <(_rows '.readers[] | [.reader, .found]' "$summary")

  printf '\n### Badly formed answers\n\n| Reader | Why an answer was `unparsed` | Findings repaired or dropped, by rule |\n|---|---|---|\n'
  while IFS="$SEP" read -r name faults malformed; do
    printf '| `%s` | %s | %s |\n' "$name" "$faults" "$malformed"
  done < <(_rows '.readers[] | [.reader, .faults, .malformed]' "$summary")

  printf '\n## Per day (UTC)\n\n| Day | Azure | Bedrock | Total | Single path | Deep path | Path not known |\n'
  printf '|---|---:|---:|---:|---:|---:|---:|\n'
  while IFS="$SEP" read -r day azure bedrock avg single deep unknown; do
    printf '| %s | %s | %s | %s | %s | %s | %s |\n' "$day" "$(_fmt_usd "$azure")" "$(_fmt_usd "$bedrock")" \
      "$(_fmt_usd "$avg")" "$single" "$deep" "$unknown"
  done < <(_rows '.days[] | [.day, .azure, .bedrock, .azure + .bedrock, .single, .deep, .unknown]' "$summary")

  printf '\n## Findings\n\n'
  if [[ ! -s "$rows" ]]; then
    printf 'No finding.\n'
    return 0
  fi
  printf '"Also raised" means that pr-review'"'"'s posted review of the same commit, or its escalation to a human that names that commit, names the same file within 5 lines.\n\n'
  while IFS="$SEP" read -r name url sha place title condition mark; do
    printf -- '- `%s`, %s at `%s`, %s: %s — condition: %s — also raised by pr-review: %s\n' \
      "$name" "$url" "$sha" "$place" "$title" "$condition" "$mark"
  done < "$rows"
}

# ── Main ─────────────────────────────────────────────────────────────────────

advisory_report_usage() { echo "usage: advisory-report.sh [--days N], N from 1 to 30" >&2; exit 64; }

advisory_report_main() {
  local days=7 work cutoff unread read_count
  while [[ "$#" -gt 0 ]]; do
    [[ "$1" == --days && "${2:-}" =~ ^([1-9]|[12][0-9]|30)$ ]] || advisory_report_usage
    days="$2"
    shift 2
  done
  REPORT_REPO="${GITHUB_REPOSITORY:-combsmith/.github-private}"
  BOT_USER="${BOT_USER:-donpetry-bot}"
  work="$(mktemp -d)"
  # shellcheck disable=SC2064  # the path as it is now
  trap "rm -rf '$work'" EXIT
  READS_DIR="$work/reads" POSTED_DIR="$work/posted"
  mkdir "$READS_DIR" "$POSTED_DIR"
  # shellcheck disable=SC2090  # each jq program is one argument to jq, always quoted
  export REPORT_REPO BOT_USER READS_DIR POSTED_DIR READ_JQ POSTED_JQ ARTIFACT_OP_TIMEOUT COLLECT_ATTEMPTS COLLECT_RETRY_DELAY
  export -f _read_one _read_posted _gh_timeout _extract_zip _artifact_run_trusted

  cutoff="$(date -u -d "$days days ago" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-"$days"d +%Y-%m-%dT%H:%M:%SZ)"
  if ! _list_reads "$cutoff" > "$work/list" 2>/dev/null; then
    echo "ERROR: the advisory-reads artifacts of $REPORT_REPO could not be listed (needs actions:read)" >&2
    exit 3
  fi
  xargs -r -P "$COLLECT_CONCURRENCY" -n 4 bash -c '_read_one "$@"' _ < "$work/list" || true

  unread="$(while read -r id _; do [[ -e "$READS_DIR/$id.jsonl" ]] || echo "$id"; done < "$work/list" | sort -n)"
  find "$READS_DIR" -name '*.jsonl' -exec cat {} + > "$work/records"
  jq -s "$SUMMARY_JQ" "$work/records" > "$work/summary"
  read_count=$(($(find "$READS_DIR" -name '*.jsonl' | wc -l) - $(jq .ignored "$work/summary")))

  jq -r '.findings[] | "\(.repo) \(.number)"' "$work/summary" | sort -u > "$work/prs"
  xargs -r -P "$COLLECT_CONCURRENCY" -n 2 bash -c '_read_posted "$@"' _ < "$work/prs" || true
  find "$POSTED_DIR" -name '*.json' -exec cat {} + > "$work/posted.jsonl"
  jq -r --arg sep "$SEP" --slurpfile posted "$work/posted.jsonl" "$FINDINGS_JQ" "$work/summary" > "$work/rows"

  render_advisory_report "$work/summary" "$work/rows" "$days" "$read_count" "$unread"
}

if [[ "${BASH_SOURCE[0]}" = "${0}" ]]; then
  advisory_report_main "$@"
fi
