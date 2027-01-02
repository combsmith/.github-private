#!/usr/bin/env bats
# scripts/advisory-report.sh (#3091): the shadow report of the advisory reads, run on
# fixture artifacts. `gh` is a stub that serves them as the Actions API does.

SHA_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
SHA_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../scripts/advisory-report.sh"
  FIX="$BATS_TEST_TMPDIR/fix"
  mkdir -p "$FIX" "$BATS_TEST_TMPDIR/bin"
  export FIX PATH="$BATS_TEST_TMPDIR/bin:$PATH" GITHUB_REPOSITORY=o/.r
  unset BOT_USER
  TODAY="$(date -u +%Y-%m-%d)"
  YESTERDAY="$(date -u -d yesterday +%Y-%m-%d)"
  echo '{"artifacts":[]}' > "$FIX/artifacts"
  cat > "$BATS_TEST_TMPDIR/bin/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FIX/gh.log"
for arg in "$@"; do
  case "$arg" in
    repos/o/.r) echo main; exit 0 ;;
    repos/*/actions/artifacts\?*) f=artifacts ;;
    repos/*/actions/artifacts/*/zip) f="${arg%/zip}"; f="zip.${f##*/}" ;;
    repos/*/actions/runs/*) f="run.${arg##*/}" ;;
    repos/*/pulls/*/reviews*) f="${arg#*/pulls/}"; f="reviews.${f%%/*}" ;;
    repos/*/issues/*/comments*) f="${arg#*/issues/}"; f="comments.${f%%/*}" ;;
    *) continue ;;
  esac
  [[ ! -e "$FIX/fail.$f" ]] || { echo '{"message":"boom"}'; exit 1; }
  if [[ -e "$FIX/$f" ]]; then cat "$FIX/$f"; exit 0; fi
  case "$f" in reviews.* | comments.*) echo '[[]]'; exit 0 ;; esac
  exit 1
done
exit 1
GH
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
}

# list_artifact <id> <created_at> [<head_repository_id> [<head_branch>]]
list_artifact() {
  jq --argjson id "$1" --arg at "$2" --argjson head "${3:-1}" --arg branch "${4:-main}" '
    .artifacts += [{id: $id, name: "advisory-reads", expired: false, created_at: $at,
      workflow_run: {id: ($id + 1000), repository_id: 1, head_repository_id: $head, head_branch: $branch}}]' \
    "$FIX/artifacts" > "$FIX/artifacts.new"
  mv "$FIX/artifacts.new" "$FIX/artifacts"
}

# seal <id> — zips the tree $FIX/tree.<id> as that artifact's download.
seal() {
  python3 -I - "$FIX/tree.$1" "$FIX/zip.$1" <<'PY'
import pathlib, sys, zipfile
root = pathlib.Path(sys.argv[1])
with zipfile.ZipFile(sys.argv[2], "w") as z:
    for f in sorted(root.rglob("*")):
        if f.is_file():
            z.write(f, f.relative_to(root))
PY
}

# review_dir <id> <pr> <sha> — the directory one review's Results are in.
review_dir() { local d="$FIX/tree.$1/o/.r/$2/$3"; mkdir -p "$d"; printf '%s' "$d"; }

# result <dir> <reader> <status> <reason|null> <asks> <seconds> <cost|null> [<findings json>]
result() {
  jq -n --arg reader "$2" --arg status "$3" --arg reason "$4" --argjson asks "$5" --argjson seconds "$6" \
    --argjson cost "$7" --argjson findings "${8:-[]}" '
    {reader: $reader, status: $status, reason: (if $reason == "null" then null else $reason end), model: "m",
     findings: $findings, off_change: 0,
     usage: {input_tokens: 1, output_tokens: 1, cost_usd: $cost, seconds: $seconds, asks: $asks}}' \
    > "$1/advice.$2.json"
}

# cost <dir> <path> <final> <readers json>
cost() {
  jq -n --arg path "$2" --argjson final "$3" --argjson readers "$4" '
    {path: $path, effort: "elsewhere", final: $final, asks: ([$readers[].asks] | add),
     cost_usd: ([$readers[].cost_usd] | add), readers: $readers}' > "$1/cost.json"
}

# finding <condition> <file|null> <line|null> <title>
finding() {
  jq -nc --arg c "$1" --arg f "$2" --argjson l "$3" --arg t "$4" '
    [{category: "functional", file: (if $f == "null" then null else $f end), line: $l,
      title: $t, message: "SECRET-MESSAGE-BODY", effect: "SECRET-EFFECT-BODY", condition: $c}]'
}

# rated <severity> <file|null> <line|null> <title> — a finding as it was stored before #3202.
rated() { finding x "${@:2}" | jq -c --arg s "$1" 'map(del(.effect, .condition) + {severity: $s})'; }

# posted <reviews|comments> <pr> <login> <sha> <text> — what is posted on a PR.
posted() {
  jq -n --arg login "$3" --arg body "<!-- pr-review-agent v1 sha=$4 decision=approved risk=LOW -->
$5" '[[{user: {login: $login}, body: $body}]]' > "$FIX/$1.$2"
}

# escalated <pr> <login> <sha> <text> [<reset>] — the escalation comment on a PR, in the words
# of post-pr-review.sh. It was created at 10:00:05; a later <reset> is one edited in place.
escalated() {
  jq -n --arg login "$2" --arg reset "${5:-2026-01-01T10:00:00Z}" --arg body "## Automated review — escalated to human

The automated review cascade escalated this PR to a human reviewer at review cycle 0/3 (risk: HIGH, reviewed commit \`$3\`).

**Reviewer summary:** $4" '
    [[{user: {login: $login}, created_at: "2026-01-01T10:00:05Z",
       updated_at: (if $reset > "2026-01-01T10:00:05Z" then $reset else "2026-01-01T10:00:05Z" end),
       body: "<!-- pr-review-agent human-escalation v1 -->\n<!-- pr-review-agent human-escalation reset=\($reset) -->\n\($body)"}]]' \
    > "$FIX/comments.$1"
}

# one_finding <findings json> — one Kimi read of PR 7 at SHA_A, holding those findings.
one_finding() {
  local d
  d="$(review_dir 1 7 "$SHA_A")"
  result "$d" kimi completed null 1 60 0.26 "$1"
  cost "$d" single true '{"kimi": {"family": "bedrock", "asks": 1, "cost_usd": 0.26}}'
  seal 1
  list_artifact 1 "${TODAY}T00:00:01Z"
}

report() { run bash "$SCRIPT" "$@"; }

has() { grep -qF -- "$1" <<< "$output" || { echo "missing: $1"; echo "$output"; return 1; }; }
hasnt() { if grep -qF -- "$1" <<< "$output"; then echo "present: $1"; echo "$output"; return 1; fi; }

# Two days, three reviews: two deep and one single.
three_reviews() {
  local d
  d="$(review_dir 1 7 "$SHA_A")"
  result "$d" astra completed null 1 200 1.004 "$(jq -nc --argjson a "$(rated minor x 1 t)" --argjson b "$(finding c x 1 t)" '$a + $b')"
  result "$d" kimi incomplete rate_limited 2 30 null
  result "$d" kimiazure completed null 1 90 0.5
  cost "$d" deep true '{"astra": {"family": "azure", "asks": 1, "cost_usd": 1.004}, "kimi": {"family": "bedrock", "asks": 2, "cost_usd": 0}, "kimiazure": {"family": "azure", "asks": 1, "cost_usd": 0.5}}'
  seal 1
  list_artifact 1 "${YESTERDAY}T23:59:59Z"

  d="$(review_dir 2 8 "$SHA_A")"
  result "$d" astra failed unparsed 1 400 3
  result "$d" kimi completed null 1 50 0.2
  result "$d" kimiazure incomplete not_called 0 0 null
  cost "$d" deep true '{"astra": {"family": "azure", "asks": 1, "cost_usd": 3}, "kimi": {"family": "bedrock", "asks": 1, "cost_usd": 0.2}, "kimiazure": {"family": "azure", "asks": 0, "cost_usd": 0}}'
  d="$(review_dir 2 9 "$SHA_B")"
  result "$d" kimi incomplete timed_out 1 540 null
  cost "$d" single true '{"kimi": {"family": "bedrock", "asks": 1, "cost_usd": 2.04}}'
  seal 2
  list_artifact 2 "${TODAY}T00:00:00Z"
}

@test "per reader: asked, completed, reasons, cost and time" {
  three_reviews
  report --days 3
  [ "$status" -eq 0 ]
  # reader, asked, completed, not completed, not asked, average, highest, worst case, average time, longest
  has '| `astra` | 2 | 1 (50%) | `unparsed` 1 | – | $2.00 | $3.00 | 0 | 300 s | 400 s |'
  has '| `kimi` | 3 | 1 (33%) | `rate_limited` 1, `timed_out` 1 | – | $0.75 | $2.04 | 1 | 207 s | 540 s |'
  has '| `kimiazure` | 1 | 1 (100%) | – | `not_called` 1 | $0.50 | $0.50 | 0 | 90 s | 90 s |'
}

@test "per reader: the count of findings, of old and new Results" {
  three_reviews
  report --days 3
  [ "$status" -eq 0 ]
  local table
  table="$(sed -n '/^### Findings by reader/,/^### Badly formed/p' <<< "$output")"
  grep -qxF '| `astra` | 2 |' <<< "$table"
  grep -qxF '| `kimi` | 0 |' <<< "$table"
  hasnt everity
}

@test "per day: spend by host family and reviews by path" {
  three_reviews
  report --days 3
  [ "$status" -eq 0 ]
  has "| $YESTERDAY | \$1.50 | \$0.00 | \$1.50 | 0 | 1 | 0 |"
  has "| $TODAY | \$3.00 | \$2.24 | \$5.24 | 1 | 1 | 0 |"
}

@test "a finding is listed with its PR link, file, line, title and condition, and no message or effect" {
  one_finding "$(finding 'The list is empty.' src/a.sh 40 'The loop never ends')"
  posted reviews 7 donpetry-bot "$SHA_A" 'Nothing here.'
  report
  [ "$status" -eq 0 ]
  has 'https://github.com/o/.r/pull/7'
  has '`src/a.sh:40`'
  has '`The loop never ends`'
  has 'condition: `The list is empty.`'
  has 'also raised by pr-review: **no**'
  hasnt SECRET-
}

@test "every finding of a stored Result with a severity is listed, its condition not recorded" {
  local all='[]' severity
  for severity in blocking major minor info; do
    all="$(jq -nc --argjson a "$all" --argjson b "$(rated "$severity" src/a.sh 40 "Was $severity")" '$a + $b')"
  done
  one_finding "$all"
  report
  [ "$status" -eq 0 ]
  hasnt 'could not be read'
  for severity in blocking major minor info; do has "\`Was $severity\` — condition: not recorded"; done
}

@test "no finding says so" {
  one_finding '[]'
  report
  [ "$status" -eq 0 ]
  has 'No finding.'
}

@test "a hostile condition stays inside one code span on one line" {
  # shellcheck disable=SC2016  # Markdown, not a command
  one_finding "$(finding $'``` @octocat\n\n# <img src=x>\u202e' src/a.sh 4 t)"
  report
  [ "$status" -eq 0 ]
  has 'condition: ```` ``` @octocat # <img src=x>? ````'
}

@test "also raised: the same file within 5 lines, and not at 6" {
  local at
  one_finding "$(finding c src/a.sh 40 t)"
  for at in 35 45; do
    posted reviews 7 donpetry-bot "$SHA_A" "- **major** (\`src/a.sh:$at\`): it"
    report
    has 'also raised by pr-review: **yes**'
  done
  for at in 34 46; do
    posted reviews 7 donpetry-bot "$SHA_A" "- **major** (\`src/a.sh:$at\`): it"
    report
    has 'also raised by pr-review: **no**'
  done
}

@test "also raised: a range, a link, words, and a finding posted as JSON" {
  local text
  one_finding "$(finding c src/a.sh 40 t)"
  for text in '`src/a.sh:10-36`' 'src/a.sh#L10-L36' '`src/a.sh`, lines 10-36' '`src/a.sh` (line 41)' \
              '{"message":"m","file":"src/a.sh","line":41}' \
              "https://github.com/o/.r/blob/$SHA_A/src/a.sh#L41"; do
    posted comments 7 donpetry-bot "$SHA_A" "$text"
    report
    has 'also raised by pr-review: **yes**'
  done
}

@test "also raised: another file whose name holds this one's does not count" {
  local text
  one_finding "$(finding c a.sh 40 t)"
  for text in 'src/a.sh:40' 'a.sh.bak:40' 'aa.sh:40' 'axsh:40'; do
    posted reviews 7 donpetry-bot "$SHA_A" "$text"
    report
    has 'also raised by pr-review: **no**'
  done
}

@test "also raised: only pr-review's own review of the same commit counts" {
  one_finding "$(finding c src/a.sh 40 t)"
  posted reviews 7 donpetry-bot "$SHA_B" 'src/a.sh:40'
  report
  has 'also raised by pr-review: **not known** (it posted no review of this commit)'
  posted reviews 7 somebody "$SHA_A" 'src/a.sh:40'
  report
  has 'also raised by pr-review: **not known** (it posted no review of this commit)'
}

@test "also raised: an escalation of the commit is compared as a review is" {
  one_finding "$(finding c src/a.sh 40 t)"
  escalated 7 donpetry-bot "$SHA_A" 'It breaks at `src/a.sh:45`.'
  report
  [ "$status" -eq 0 ]
  has 'also raised by pr-review: **yes**'
  escalated 7 donpetry-bot "$SHA_A" 'It breaks at `src/a.sh:46`.'
  report
  has 'also raised by pr-review: **not known** (only an escalation names this commit, and it gives a summary of the review, not every finding)'
  # Escalated again at the same commit: nothing of this commit was lost, but it is still a summary.
  escalated 7 donpetry-bot "$SHA_A" 'It breaks at `src/a.sh:46`.' 2026-01-01T12:00:00Z
  report
  has 'also raised by pr-review: **not known** (only an escalation names this commit, and it gives a summary of the review, not every finding)'
  # A review of the commit itself that does not name the place still says no.
  posted reviews 7 donpetry-bot "$SHA_A" 'src/other.sh:1'
  report
  has 'also raised by pr-review: **no**'
}

@test "also raised: two escalations on one PR, each for its own commit, are each read for theirs" {
  one_finding "$(finding c src/a.sh 40 t)"
  escalated 7 donpetry-bot "$SHA_A" 'It breaks at `src/a.sh:40`.'
  local first
  first="$(cat "$FIX/comments.7")"
  escalated 7 donpetry-bot "$SHA_B" 'src/a.sh:40 as well.'
  jq -s '[[.[0][0][0], .[1][0][0]]]' <(echo "$first") "$FIX/comments.7" > "$FIX/comments.7.new"
  mv "$FIX/comments.7.new" "$FIX/comments.7"
  report
  [ "$status" -eq 0 ]
  has 'also raised by pr-review: **yes**'
  # The one of SHA_A does not name the place; the one of SHA_B must not be taken for it.
  escalated 7 donpetry-bot "$SHA_A" 'It breaks at `src/a.sh:90`.'
  first="$(cat "$FIX/comments.7")"
  escalated 7 donpetry-bot "$SHA_B" 'src/a.sh:40 as well.'
  jq -s '[[.[0][0][0], .[1][0][0]]]' <(echo "$first") "$FIX/comments.7" > "$FIX/comments.7.new"
  mv "$FIX/comments.7.new" "$FIX/comments.7"
  report
  has 'also raised by pr-review: **not known** (only an escalation names this commit, and it gives a summary of the review, not every finding)'
}

@test "also raised: an escalation of another commit does not count, whatever its summary names" {
  one_finding "$(finding c src/a.sh 40 t)"
  escalated 7 donpetry-bot "$SHA_B" "Unlike (risk: LOW, reviewed commit \`$SHA_A\`), src/a.sh:40 breaks."
  report
  [ "$status" -eq 0 ]
  has 'also raised by pr-review: **not known** (it posted no review of this commit)'
}

@test "also raised: an escalation that was replaced is said to be" {
  one_finding "$(finding c src/a.sh 40 t)"
  escalated 7 donpetry-bot "$SHA_B" 'src/a.sh:40' 2026-01-01T12:00:00Z
  report
  [ "$status" -eq 0 ]
  has 'also raised by pr-review: **not known** (it posted no review of this commit, but an earlier escalation on this PR was replaced by the one of `bbbbbbbbbb` and may have been of this commit)'
  # A review of the commit itself still answers.
  posted reviews 7 donpetry-bot "$SHA_A" 'src/a.sh:40'
  report
  has 'also raised by pr-review: **yes**'
}

@test "also raised: an escalation by another account is ignored" {
  one_finding "$(finding c src/a.sh 40 t)"
  escalated 7 somebody "$SHA_A" 'src/a.sh:40'
  report
  [ "$status" -eq 0 ]
  has 'also raised by pr-review: **not known** (it posted no review of this commit)'
  escalated 7 somebody "$SHA_B" 'src/a.sh:40' 2026-01-01T12:00:00Z
  report
  has 'also raised by pr-review: **not known** (it posted no review of this commit)'
}

# The report reads the commit and the time out of these words, so a change to them must fail here.
@test "post-pr-review.sh still writes the escalation the report reads" {
  local post="$BATS_TEST_DIRNAME/../scripts/post-pr-review.sh"
  # shellcheck disable=SC2016  # text of the script, not expansions
  grep -A 5 -F 'ESC_BODY=$(cat <<ESC_END' "$post" > "$FIX/esc"
  [ "$(sed -n 2p "$FIX/esc")" = '$ESCALATION_COMMENT_MARKER' ]
  [ "$(sed -n 3p "$FIX/esc")" = '<!-- pr-review-agent human-escalation reset=$ESC_RESET_TS -->' ]
  grep -qxF "ESCALATION_COMMENT_MARKER='<!-- pr-review-agent human-escalation v1 -->'" "$post"
  grep -qF '(risk: $RISK, reviewed commit \`$PR_HEAD_SHA\`)' "$post"
}

@test "also raised: reviews that cannot be read are not a no" {
  one_finding "$(finding c src/a.sh 40 t)"
  posted reviews 7 donpetry-bot "$SHA_A" 'src/a.sh:40'
  touch "$FIX/fail.comments.7"
  report
  [ "$status" -eq 0 ]
  has 'also raised by pr-review: **not known** (its reviews could not be read)'
}

@test "a finding with no file or no line is listed and says it cannot be compared" {
  one_finding "$(jq -nc --argjson a "$(finding c null null 'No place')" --argjson b "$(finding c src/a.sh null 'No line')" '$a + $b')"
  posted reviews 7 donpetry-bot "$SHA_A" 'src/a.sh:40'
  report
  [ "$status" -eq 0 ]
  has '`No place`'
  has '`src/a.sh`'
  [ "$(grep -c 'also raised by pr-review: \*\*no\*\* (it names no line to compare)' <<< "$output")" -eq 2 ]
}

@test "a hostile title stays inside one code span on one line" {
  # shellcheck disable=SC2016  # Markdown, not a command
  one_finding "$(finding c 'src/a`b.sh' 4 '``` @octocat | <img src=x> [a](http://e.x) \')"
  report
  [ "$status" -eq 0 ]
  has '```` ``` @octocat | <img src=x> [a](http://e.x) \ ````'
  has '`` src/a`b.sh:4 ``'
}

@test "a control or bidi character in a file name is shown as ?" {
  one_finding "$(finding c $'src/a\nb\u202ec.sh' 4 t)"
  report
  [ "$status" -eq 0 ]
  has '`src/a?b?c.sh:4`'
}

@test "an empty window says so and exits 0" {
  report
  [ "$status" -eq 0 ]
  has 'No advisory read in this window.'
  has 'Artifacts read: 0'
}

@test "an artifact older than the window is left out" {
  one_finding '[]'
  sed -i "s/${TODAY}T/2020-01-01T/" "$FIX/artifacts"
  report --days 2
  [ "$status" -eq 0 ]
  has 'No advisory read in this window.'
}

@test "an artifact that cannot be downloaded or unzipped is counted and named" {
  one_finding '[]'
  list_artifact 2 "${TODAY}T00:00:00Z"
  echo 'not a zip' > "$FIX/zip.3"
  list_artifact 3 "${TODAY}T00:00:00Z"
  report
  [ "$status" -eq 0 ]
  has '| `kimi` | 1 | 1 (100%) |'
  has 'Artifacts read: 1'
  has '**2 artifact(s) could not be read**: 2, 3'
}

@test "an unreadable artifact shows in an otherwise empty window" {
  list_artifact 2 "${TODAY}T00:00:00Z"
  report
  [ "$status" -eq 0 ]
  has 'No advisory read could be read in this window.'
  has '**1 artifact(s) could not be read**: 2'
}

@test "an expired artifact inside the window is counted as not read" {
  one_finding '[]'
  sed -i 's/"expired": false/"expired": true/' "$FIX/artifacts"
  report
  [ "$status" -eq 0 ]
  has '**1 artifact(s) could not be read**: 1'
}

@test "a malformed Result is counted, and its reader is shown without a Result" {
  one_finding '[]'
  echo '{"reader": "kimi"' > "$FIX/tree.1/o/.r/7/$SHA_A/advice.kimi.json"
  seal 1
  report
  [ "$status" -eq 0 ]
  has '| `kimi` | 1 | 0 (0%) | `no_result` 1 |'
  has '**1 file(s) could not be read**, in artifact(s) 1'
}

@test "a Result of another shape does not reach the report" {
  one_finding "$(rated wrecking src/a.sh 4 'Injected title')"
  report
  [ "$status" -eq 0 ]
  hasnt 'Injected title'
  has '**1 file(s) could not be read**, in artifact(s) 1'
}

# mark_result <id> <pr> <sha> <reader> <jq filter> — changes one Result of a tree.
mark_result() {
  local f="$FIX/tree.$1/o/.r/$2/$3/advice.$4.json"
  jq "$5" "$f" > "$FIX/x"
  mv "$FIX/x" "$f"
}

@test "badly formed answers: each reader's faults and counts, added up over its reads" {
  three_reviews
  mark_result 1 7 "$SHA_A" astra '.fault = null | .malformed = {category: 2, line: 1}'
  mark_result 2 8 "$SHA_A" astra '.fault = "no_usable_finding" | .malformed = {category: 1, severity: 3}'
  mark_result 2 8 "$SHA_A" kimi '.fault = null | .malformed = {}'
  seal 1
  seal 2
  report --days 3
  [ "$status" -eq 0 ]
  hasnt 'could not be read'
  has '| `astra` | `no_usable_finding` 1 | `category` 3, `line` 1, `severity` 3 |'
  has '| `kimi` | – | – |'
}

@test "badly formed answers: a Result from before the two fields is read, and its fault is not recorded" {
  three_reviews
  report --days 3
  [ "$status" -eq 0 ]
  hasnt 'could not be read'
  has '| `astra` | 2 | 1 (50%) | `unparsed` 1 |'
  has '| `astra` | `not_recorded` 1 | – |'
}

@test "badly formed answers: a fault or a count that is no code does not reach the report" {
  local change
  # shellcheck disable=SC2016  # jq program text
  for change in '.fault = "@octocat hi"' '.malformed = {"@octocat hi": 1}' '.malformed = {line: "@octocat hi"}' \
                '.malformed = ["@octocat hi"]' '.malformed = {line: 1.5}'; do
    rm -rf "$FIX/tree.1"
    echo '{"artifacts":[]}' > "$FIX/artifacts"
    one_finding '[]'
    mark_result 1 7 "$SHA_A" kimi "$change"
    seal 1
    report
    [ "$status" -eq 0 ]
    hasnt octocat
    has '**1 file(s) could not be read**, in artifact(s) 1'
  done
}

@test "partial reads: counted apart from whole ones, with the parts read and the parts there were" {
  three_reviews
  mark_result 1 7 "$SHA_A" astra '.parts = {count: 2, read: 2, not_read: []}'
  mark_result 1 7 "$SHA_A" kimi '.parts = {count: 4, read: 3, not_read: ["SECRET-PATH"]}'
  mark_result 2 8 "$SHA_A" kimi '.parts = {count: 1, read: 1, not_read: []}'
  mark_result 2 9 "$SHA_B" kimi '.parts = {count: 5, read: 1, not_read: ["SECRET-PATH"]}'
  seal 1
  seal 2
  report --days 3
  [ "$status" -eq 0 ]
  hasnt 'could not be read'
  hasnt SECRET-PATH
  has '| `kimi` | 3 | 1 (33%) | `partial` 2 | – |'
  has '| `kimi` | 2 | 4 of 9 | `rate_limited` 1, `timed_out` 1 |'
  has '| `astra` | 0 | – | – |'
}

@test "partial reads: a fallback that read some parts and was not called for others was asked" {
  local d
  d="$(review_dir 1 7 "$SHA_A")"
  result "$d" kimiazure incomplete not_called 1 90 0.5 "$(finding minor x 1 t)"
  cost "$d" single true '{"kimiazure": {"family": "azure", "asks": 1, "cost_usd": 0.5}}'
  mark_result 1 7 "$SHA_A" kimiazure '.parts = {count: 4, read: 1, not_read: ["a", "b"]}'
  seal 1
  list_artifact 1 "${TODAY}T00:00:01Z"
  report
  [ "$status" -eq 0 ]
  has '| `kimiazure` | 1 | 0 (0%) | `partial` 1 | – | $0.50 |'
  has '| `kimiazure` | 1 | 1 of 4 | `not_called` 1 |'
}

@test "partial reads: a Result that read no part, or from before the parts, is not one" {
  three_reviews
  mark_result 2 9 "$SHA_B" kimi '.parts = {count: 5, read: 0, not_read: ["a"]}'
  seal 2
  report --days 3
  [ "$status" -eq 0 ]
  hasnt 'could not be read'
  has '| `kimi` | 3 | 1 (33%) | `rate_limited` 1, `timed_out` 1 |'
  has '| `kimi` | 0 | – | – |'
}

@test "partial reads: parts of another shape do not reach the report" {
  local change
  # shellcheck disable=SC2016  # jq program text
  for change in '.parts = "@octocat"' '.parts = {count: 1}' '.parts = {count: 1, read: 2, not_read: []}' \
                '.parts = {count: 2, read: 1.5, not_read: []}' '.parts = {count: "@octocat", read: 1, not_read: []}' \
                '.parts = {count: 2, read: 1, not_read: "@octocat"}'; do
    rm -rf "$FIX/tree.1"
    echo '{"artifacts":[]}' > "$FIX/artifacts"
    one_finding '[]'
    mark_result 1 7 "$SHA_A" kimi "$change"
    seal 1
    report
    [ "$status" -eq 0 ]
    hasnt octocat
    has '**1 file(s) could not be read**, in artifact(s) 1'
  done
}

@test "a review whose cost.json cannot be read is counted, and its spend is said to be missing" {
  one_finding '[]'
  echo '[]' > "$FIX/tree.1/o/.r/7/$SHA_A/cost.json"
  seal 1
  report
  [ "$status" -eq 0 ]
  has "| $TODAY | \$0.00 | \$0.00 | \$0.00 | 0 | 0 | 1 |"
  has 'The spend of 1 review(s) is missing'
}

@test "what advise.py itself writes is read whole" {
  local d
  d="$(review_dir 1 7 "$SHA_A")"
  printf 'diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n' > "$FIX/diff"
  # No key, so no reader is asked and nothing is sent.
  env -u ADVISORY_AZURE_KEY -u ADVISORY_BEDROCK_KEY python3 "$BATS_TEST_DIRNAME/../scripts/advisory/advise.py" \
    --path deep --effort elsewhere --rules /dev/null --diff "$FIX/diff" --out "$d"
  seal 1
  list_artifact 1 "${TODAY}T00:00:00Z"
  report
  [ "$status" -eq 0 ]
  hasnt 'could not be read'
  has '| `astra` | 0 | 0 | – | `no_key` 1 |'
  has "| $TODAY | \$0.00 | \$0.00 | \$0.00 | 0 | 1 | 0 |"
}

@test "a step killed before its end counts at its worst case" {
  local d
  d="$(review_dir 1 7 "$SHA_A")"
  cost "$d" single false '{"kimi": {"family": "bedrock", "asks": 0, "cost_usd": 2.04}, "kimiazure": {"family": "azure", "asks": 0, "cost_usd": 0}}'
  seal 1
  list_artifact 1 "${TODAY}T00:00:00Z"
  report
  [ "$status" -eq 0 ]
  has '| `kimi` | 1 | 0 (0%) | `no_result` 1 | – | $2.04 | $2.04 | 1 | – | – |'
  has '| `kimiazure` | 0 | 0 | – | `no_result` 1 | – | – | 0 | – | – |'
}

@test "a killed step's finished read stands at the worst case cost.json still holds" {
  local d
  d="$(review_dir 1 7 "$SHA_A")"
  result "$d" kimi completed null 1 60 0.26
  cost "$d" single false '{"kimi": {"family": "bedrock", "asks": 0, "cost_usd": 2.04}}'
  seal 1
  list_artifact 1 "${TODAY}T00:00:00Z"
  report
  [ "$status" -eq 0 ]
  has '| `kimi` | 1 | 1 (100%) | – | – | $2.04 | $2.04 | 1 | 60 s | 60 s |'
}

@test "an artifact from a fork's run is ignored and counted" {
  one_finding "$(finding c src/a.sh 4 'From a fork')"
  jq '.artifacts[0].workflow_run.head_repository_id = 2' "$FIX/artifacts" > "$FIX/x"
  mv "$FIX/x" "$FIX/artifacts"
  report
  [ "$status" -eq 0 ]
  hasnt 'From a fork'
  has '1 artifact(s) ignored'
}

@test "an artifact from a branch counts only when its run is this repository's" {
  one_finding '[]'
  jq '.artifacts[0].workflow_run.head_branch = "topic"' "$FIX/artifacts" > "$FIX/x"
  mv "$FIX/x" "$FIX/artifacts"
  report
  has '**1 artifact(s) could not be read**: 1'      # the run could not be looked up
  echo '{"id": 1001, "repository": {"id": 1}, "head_repository": {"id": 1}, "actor": {"login": "a"}}' > "$FIX/run.1001"
  report
  has 'Artifacts read: 1'
  echo '{"id": 1001, "repository": {"id": 1}, "head_repository": {"id": 2}, "actor": {"login": "a"}}' > "$FIX/run.1001"
  report
  has '1 artifact(s) ignored'
}

@test "a listing that fails is no empty window: exit 3 and no report" {
  touch "$FIX/fail.artifacts"
  report
  [ "$status" -eq 3 ]
  hasnt '# Advisory reads'
}

@test "a bad argument exits 64" {
  local bad
  for bad in "--days" "--days 0" "--days x" "--days 31" "--day 3" "7"; do
    # shellcheck disable=SC2086  # two words on purpose
    report $bad
    [ "$status" -eq 64 ]
  done
}

@test "it only reads: no request but GETs" {
  one_finding "$(finding c src/a.sh 4 t)"
  report
  [ "$status" -eq 0 ]
  ! grep -qE -- '(-X|--method|-f|-F|--input|comment|create)( |$)' "$FIX/gh.log" || false
}

@test "a reader that read the PR before is under 'Read before', and not failed or missing (#3240)" {
  local d
  d="$(review_dir 1 7 "$SHA_A")"
  result "$d" kimi incomplete already_read 0 0 null
  jq --arg head "$SHA_B" '.head_read = $head' "$d/advice.kimi.json" > "$d/new" && mv "$d/new" "$d/advice.kimi.json"
  result "$d" astra completed null 1 200 1
  cost "$d" deep true '{"astra": {"family": "azure", "asks": 1, "cost_usd": 1}, "kimi": {"family": "bedrock", "asks": 0, "cost_usd": 0}}'
  seal 1
  list_artifact 1 "${TODAY}T00:00:01Z"
  report
  [ "$status" -eq 0 ]
  has '| `kimi` | 0 | 0 | – | – | – | – | 0 | – | – |'
  has '### Read before'
  has '| `kimi` | 1 |'
  hasnt already_read
  hasnt 'could not be read'
  has "| $TODAY | \$1.00 | \$0.00 | \$1.00 | 0 | 1 | 0 |"
}
