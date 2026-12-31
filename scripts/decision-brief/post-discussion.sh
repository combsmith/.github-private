#!/usr/bin/env bash
# post-discussion.sh — land a validated brief package ON its source Discussion.
#
# The decision brief informs the go/no-go on an idea, and the human makes that
# call on the Discussion, so the brief goes there (#2698). The package
# (brief.md, market-research.md, ost.md) is posted as comments on the source
# Discussion with GraphQL addDiscussionComment, one comment per file, each
# headed by the marker
#
#   <!-- decision-brief:<slug>:<file> -->
#
# A file over the comment size limit is split on line boundaries into numbered
# parts. Part 1 keeps the plain marker; part N (N ≥ 2) is headed
# <!-- decision-brief:<slug>:<file>:part-N -->. A code fence left open at a
# part boundary is closed there and reopened at the top of the next part (a
# Mermaid fence reopens as plain text: the remainder is not a renderable
# diagram on its own). Footnote definitions a part cites but does not hold are
# appended to that part, since GitHub resolves footnotes per comment.
# Both repairs are tagged with an invisible line, so land-approved.sh can undo
# them exactly when it rebuilds the files after idea:approved (#2699): a fence
# closed at a boundary is followed by <!-- decision-brief:fence-split --> (the
# next part's first line is the reopened fence), and repeated footnote
# definitions are preceded by <!-- decision-brief:footnotes -->.
# The last comment posted carries <!-- decision-brief:<slug>:complete --> (after a
# <!-- decision-brief:format=2 --> line that says the repairs above are tagged), so
# the queue sweep can tell a finished package from an interrupted one.
#
# No branch, commit or PR is created. The ideas/<slug>/ package PR is a later
# step, after idea:approved: land-approved.sh rebuilds the files from these
# comments and opens it with open-pr.sh.
#
# Idempotent:
#   - a comment already carrying the marker -> edited (updateDiscussionComment),
#                                              never duplicated
#   - a re-run that needs fewer parts       -> the extra part comments are edited
#                                              to a short "superseded" note
#   - a re-run that needs a comment the     -> all of that file's parts are posted
#     file has no marker comment for yet       again as new comments, in order, and
#     (its part count grew, #2702)             its old comments are edited to a
#                                              "superseded — see below" note under
#                                              <!-- decision-brief:<slug>:<file>:superseded -->,
#                                              a marker no later run matches; every
#                                              later file is re-posted after it the
#                                              same way, so the package reads in
#                                              order and the completion marker stays
#                                              on the bottom comment
#   - only comments this token may edit AND authored (viewerCanUpdate and
#     viewerDidAuthor) are matched, so a human quoting a marker is never
#     mistaken for the brief and never overwritten
#   - DRY_RUN=1                             -> every intended mutation is logged
#                                              to $DRY_RUN_LOG as JSONL; the
#                                              comments are read, nothing is written
#
# Env:
#   REPO               owner/repo of the TARGET (required; for logs)
#   SLUG               idea slug (required)
#   PACKAGE_DIR        local dir holding the drafted files (required)
#   DISCUSSION_NUMBER  source Discussion number (required)
#   DISCUSSION_NODE_ID GraphQL node id of the Discussion (required)
#   IDEA_TITLE         Discussion title (optional, for the comment headings)
#   STATUS_PATH        Mary's JSON status (optional; summarised under the brief)
#   RUN_URL            link to this Actions run (optional, for provenance)
#   MAX_COMMENT_CHARS  per-comment size budget in bytes (default 60000; GitHub
#                      rejects a comment body over 65536 characters, and a byte
#                      count is never below the character count)
#   DRY_RUN / DRY_RUN_LOG
#   GH_TOKEN           token with discussions:write on the target (required)
set -euo pipefail

REPO="${REPO:?REPO required}"
SLUG="${SLUG:?SLUG required}"
PACKAGE_DIR="${PACKAGE_DIR:?PACKAGE_DIR required}"
DISCUSSION_NUMBER="${DISCUSSION_NUMBER:?DISCUSSION_NUMBER required}"
IDEA_TITLE="${IDEA_TITLE:-discussion #${DISCUSSION_NUMBER}}"
MAX_COMMENT_CHARS="${MAX_COMMENT_CHARS:-60000}"

[[ "$DISCUSSION_NUMBER" =~ ^[1-9][0-9]*$ ]] || { echo "::error::DISCUSSION_NUMBER must be a positive integer" >&2; exit 1; }
[[ "$SLUG" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || { echo "::error::SLUG must be kebab-case, got '$SLUG'" >&2; exit 1; }
[[ -n "${DISCUSSION_NODE_ID:-}" ]] || { echo "::error::DISCUSSION_NODE_ID is required — the gather step did not hand the Discussion's node id to the land job" >&2; exit 1; }
[[ -d "$PACKAGE_DIR" ]] || { echo "::error::PACKAGE_DIR '$PACKAGE_DIR' is not a directory" >&2; exit 1; }
[[ -f "$PACKAGE_DIR/brief.md" ]] || { echo "::error::PACKAGE_DIR has no brief.md" >&2; exit 1; }
if ! [[ "$MAX_COMMENT_CHARS" =~ ^[0-9]+$ ]] || (( MAX_COMMENT_CHARS < 1000 || MAX_COMMENT_CHARS > 65536 )); then
  echo "::error::MAX_COMMENT_CHARS must be an integer from 1000 to 65536, got '$MAX_COMMENT_CHARS'" >&2; exit 1
fi

# redact_for_markdown (#2830, #3196): Mary's package and status are model-written and land on
# a public Discussion, so they are scrubbed of credential-shaped text first.
# shellcheck source=../lib/redact.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/redact.sh"

_is_dry_run() { [[ "${DRY_RUN:-0}" == "1" ]]; }
_dry_log() { printf '%s\n' "$1" >>"${DRY_RUN_LOG:-./dry-run.jsonl}"; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# _gql — POST the GraphQL request JSON on stdin; print the response. A non-2xx
# or an `errors` body makes gh exit non-zero, which fails the caller.
_gql() { gh api graphql --input -; }

# ── the comments already on the Discussion ────────────────────────────────────
# One JSON object per line: {key, id}, where key is the marker text
# (decision-brief:<slug>:<file>[:part-N]) of a comment this token may edit.
# The first comment per key wins.
existing="$work/existing.jsonl"
: >"$existing"
list_q='query($id:ID!,$after:String){ node(id:$id){ ... on Discussion { comments(first:100, after:$after){ nodes{ id body viewerCanUpdate viewerDidAuthor } pageInfo{ hasNextPage endCursor } } } } }'
after=""
while :; do
  if ! page="$(jq -nc --arg q "$list_q" --arg id "$DISCUSSION_NODE_ID" --arg after "$after" \
      '{query:$q, variables:({id:$id} + (if $after == "" then {} else {after:$after} end))}' | _gql)"; then
    echo "::error::could not read the comments of discussion #${DISCUSSION_NUMBER} in ${REPO} — not posting (a failed read must not turn an edit into a duplicate)" >&2
    exit 1
  fi
  if ! jq -e '.data.node.comments' <<<"$page" >/dev/null 2>&1; then
    echo "::error::discussion node ${DISCUSSION_NODE_ID} (#${DISCUSSION_NUMBER} in ${REPO}) was not found" >&2
    exit 1
  fi
  jq -c --arg p "decision-brief:${SLUG}:" --arg s "$SLUG" '
    .data.node.comments.nodes[]
    | select(.viewerCanUpdate == true and .viewerDidAuthor == true)
    | ((.body // "") | gsub("\r\n"; "\n")) as $b
    | {id, key: ($b | split("\n")[0] | (capture("^<!-- (?<k>[^ ]+) -->$") // {k: ""}) | .k),
       complete: ($b | test("(^|\n)<!-- decision-brief:" + $s + ":complete -->[ \t]*(\n|$)")),
       body: $b}
    | select(.key | startswith($p))
    | if .complete then . else del(.body) end' <<<"$page" >>"$existing"
  [[ "$(jq -r '.data.node.comments.pageInfo.hasNextPage' <<<"$page")" == "true" ]] || break
  after="$(jq -r '.data.node.comments.pageInfo.endCursor // empty' <<<"$page")"
  [[ -n "$after" ]] || break
done
_existing_id() { jq -r --arg k "$1" 'select(.key == $k) | .id' "$existing" | head -n1; }

# ── Mary's status, summarised under the brief ─────────────────────────────────
status_summary=""
if [[ -n "${STATUS_PATH:-}" && -s "${STATUS_PATH}" ]] && jq -e . "$STATUS_PATH" >/dev/null 2>&1; then
  status_summary="$(jq -r '
    "**Recommendation:** " + ((.recommendation // "see brief") | tostring) +
    " · **Score:** " + ((.score // "see brief") | tostring) +
    " · **Sources cited:** " + ((.sources // []) | length | tostring)
  ' "$STATUS_PATH" | redact_for_markdown)"
fi
brief_footer="$(cat <<EOF


---
**Decide here.** Mary (Analyst) drafted this brief with the org decision-brief stage. It informs the go/no-go; it does not make it. Add \`idea:approved\` to this Discussion to approve the idea, or reply with why not. The market research and the opportunity-solution tree are in the comments that follow.
${status_summary:+
${status_summary}
}
Provenance: every market claim cites a source, is tagged \`[ASSUMPTION]\`, or says "unknown — needs discovery", checked by \`scripts/decision-brief/validate-package.sh\` in combsmith/.github-private before this was posted.${RUN_URL:+ Run: ${RUN_URL}}
EOF
)"

# _render <file> — the file as it should read in a comment. A leading YAML
# frontmatter block (--- … ---) becomes a ```yaml fence: left raw, GitHub
# renders its closing --- as a setext underline that turns the last key into a
# heading. Everything else passes through unchanged; an unclosed frontmatter
# block is left as it is.
_render() {
  if [[ "$(head -n1 "$1")" == "---" ]] && tail -n +2 "$1" | grep -x -- '---' >/dev/null; then
    awk 'NR == 1 { print "```yaml"; fm = 1; next }
         fm && $0 == "---" { print "```"; fm = 0; next }
         { print }' "$1"
  else
    cat "$1"
  fi
}

# _split <file> <budget> <outprefix> — split <file> on line boundaries into
# <outprefix>.1 … .N, each at most <budget> bytes, and print N. A fence open at
# a boundary is closed in that part, tagged with the FENCE_SPLIT line, and its
# opening line repeats at the top of the next (a Mermaid fence continues as
# ```text, since the remainder is not a valid diagram). A single line longer
# than a part is cut, as a last resort.
FENCE_SPLIT='<!-- decision-brief:fence-split -->'
# A fence closed in the middle of a cut line gets this tag instead, and its closer
# on a line of its own, so that undoing the repair keeps the cut fragment.
FENCE_SPLIT_CUT='<!-- decision-brief:fence-split-cut -->'
FOOTNOTES_TAG='<!-- decision-brief:footnotes -->'
_split() {
  LC_ALL=C awk -v B="$2" -v out="$3" -v tag="$FENCE_SPLIT" -v tagcut="$FENCE_SPLIT_CUT" '
    function room() { return B - (infence ? length(reopen) + length(closer) + length(tagcut) + 5 : 0) }
    function emit(   f) {
      n++; f = out "." n
      if (infence && substr(buf, length(buf), 1) != "\n") printf "%s\n%s\n%s\n", buf, closer, tagcut > f
      else if (infence) printf "%s%s\n%s\n", buf, closer, tag > f
      else printf "%s", buf > f
      close(f)
      buf = ""
      if (infence) buf = reopen "\n"
      if (infence && room() <= length(buf)) {
        print "::error::a code-fence opener leaves no room for content in a comment part" > "/dev/stderr"
        exit 1
      }
      base = length(buf)
    }
    BEGIN { n = 0; buf = ""; base = 0; infence = 0 }
    {
      line = $0 "\n"
      if (length(buf) + length(line) > room() && length(buf) > base) emit()
      while (length(buf) + length(line) > room()) {
        cut = room() - length(buf)
        if (cut < 1) cut = 1
        # Never cut inside a multibyte UTF-8 character: back off while the next
        # byte is a continuation byte (0x80-0xBF), at most 3 bytes.
        for (k = 0; k < 3 && cut > 1 && substr(line, cut + 1, 1) ~ /[\200-\277]/; k++) cut--
        buf = buf substr(line, 1, cut); line = substr(line, cut + 1); emit()
      }
      buf = buf line
      if (!infence && match($0, /^ *(```+|~~~+)/)) {
        infence = 1; opener = $0
        closer = substr($0, RSTART, RLENGTH); sub(/^ +/, "", closer)
        # A Mermaid continuation is not a diagram (it lacks the declaration),
        # so it reopens as plain text rather than as a broken render.
        reopen = (tolower($0) ~ /mermaid/) ? closer "text" : opener
      } else if (infence && match($0, /^ *(```+|~~~+)[ \t]*$/)) {
        tok = substr($0, RSTART, RLENGTH); sub(/^ +/, "", tok); sub(/[ \t]+$/, "", tok)
        if (substr(tok, 1, 1) == substr(closer, 1, 1) && length(tok) >= length(closer)) infence = 0
      }
    }
    END {
      if (n == 0 || length(buf) > base) { n++; f = out "." n; printf "%s", buf > f; close(f) }
      print n
    }
  ' "$1"
}

# _footnotes <full-render> <partfile> — print the footnote definitions the part
# cites (`[^id]`) but does not itself define, taken from the whole file, after
# the FOOTNOTES_TAG line.
_footnotes() {
  LC_ALL=C awk -v tag="$FOOTNOTES_TAG" '
    function scan(line,   s, id) {
      s = line
      while (match(s, /\[\^[^] ]+\]/)) {
        id = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
        if (!(id in used)) { used[id] = 1; order[++u] = id }
      }
    }
    NR == FNR {
      if (match($0, /^\[\^[^] ]+\]:/)) { cur = substr($0, 1, RLENGTH - 1); defs[cur] = $0; next }
      if (cur != "" && $0 ~ /^( {2,}|\t)/) { defs[cur] = defs[cur] "\n" $0; next }
      cur = ""; next
    }
    {
      if (match($0, /^\[\^[^] ]+\]:/)) { held[substr($0, 1, RLENGTH - 1)] = 1; sub(/^\[\^[^] ]+\]:/, "") }
      scan($0)
    }
    END {
      for (i = 1; i <= u; i++) { id = order[i]; if ((id in defs) && !(id in held)) out = out defs[id] "\n" }
      if (out != "") printf "\n%s\n%s", tag, out
    }
  ' "$1" "$2"
}

# _mutate <id> <key> <bodyfile> <file> <part> <parts> — edit comment <id>, or
# add a new comment when <id> is empty. Prints the comment URL (empty in dry-run).
_mutate() {
  local id="$1" key="$2" bodyf="$3" file="$4" part="$5" parts="$6" resp
  if _is_dry_run; then
    _dry_log "$(jq -nc --arg op "$([[ -n $id ]] && echo update_discussion_comment || echo add_discussion_comment)" \
      --arg repo "$REPO" --argjson n "$DISCUSSION_NUMBER" --arg marker "$key" --arg file "$file" \
      --argjson part "$part" --argjson parts "$parts" --arg cid "$id" --rawfile body "$bodyf" \
      '{op:$op, repo:$repo, discussion:$n, marker:$marker, file:$file, part:$part, parts:$parts,
        comment_id:(if $cid == "" then null else $cid end), body_len:($body|length)}')"
    return 0
  fi
  if [[ -n $id ]]; then
    resp="$(jq -nc --arg id "$id" --rawfile body "$bodyf" \
      '{query:"mutation($id:ID!,$body:String!){ updateDiscussionComment(input:{commentId:$id, body:$body}){ comment{ id url } } }", variables:{id:$id, body:$body}}' \
      | _gql)" || { echo "::error::could not edit the ${key} comment on discussion #${DISCUSSION_NUMBER} (needs discussions:write on ${REPO})" >&2; return 1; }
    jq -r '.data.updateDiscussionComment.comment.url // empty' <<<"$resp"
  else
    resp="$(jq -nc --arg id "$DISCUSSION_NODE_ID" --rawfile body "$bodyf" \
      '{query:"mutation($id:ID!,$body:String!){ addDiscussionComment(input:{discussionId:$id, body:$body}){ comment{ id url } } }", variables:{id:$id, body:$body}}' \
      | _gql)" || { echo "::error::could not post the ${key} comment on discussion #${DISCUSSION_NUMBER} (needs discussions:write on ${REPO})" >&2; return 1; }
    jq -r '.data.addDiscussionComment.comment.url // empty' <<<"$resp"
  fi
}

# _post <key> <bodyfile> <file> <part> <parts> — edit the comment carrying
# <key>, or add one.
_post() { _mutate "$(_existing_id "$1")" "$@"; }

# ── redacted renders of the files (before any write, dry run included) ───────
# Each file is rendered and redacted whole here, before the completion marker is
# withdrawn or any comment is posted (#2830). redact_for_markdown removes the
# file's HTML comments (#3196); the markers and repair tags this script writes are
# added after it. It drops everything
# after a private-key header with no footer; a random end line, redacted with
# the render, survives only when nothing was dropped. A file cut short that way
# is refused, not posted truncated (#2953 review; open-pr.sh does the same).
redact_end="redact-end-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')-$$"
for file in brief.md market-research.md ost.md; do
  [[ -f "$PACKAGE_DIR/$file" ]] || continue
  _render "$PACKAGE_DIR/$file" >"$work/${file}.raw"
  redact_for_markdown <"$work/${file}.raw" >"$work/${file}.render" || { echo "::error::could not redact ${file}; not posting" >&2; exit 1; }
  if [[ "$({ cat "$work/${file}.raw"; printf '\n%s\n' "$redact_end"; } | redact_for_markdown | tail -n 1)" != "$redact_end" ]]; then
    echo "::error::${file} quotes a private-key header with no footer, so redaction would cut it short; not posting (#2830). Remove the key text from the brief, then post it again." >&2
    exit 1
  fi
done

# ── withdraw the completion marker before refreshing anything ───────────────
# A refresh that fails part-way must not leave an earlier run's completion
# marker over a mix of old and new comments: land-approved.sh would take the
# mixed package as complete. The marker is re-added by the last comment of this run.
while IFS= read -r cid; do
  [[ -n "$cid" ]] || continue
  stripped="$work/uncomplete.${cid//[^A-Za-z0-9]/_}"
  jq -rj --arg id "$cid" --arg s "$SLUG" 'select(.id == $id) | .body
    | sub("(\n<!-- decision-brief:format=2 -->)?\n<!-- decision-brief:" + $s + ":complete -->[ \t\n]*$"; "\n")' "$existing" >"$stripped"
  if _is_dry_run; then
    _dry_log "$(jq -nc --arg repo "$REPO" --argjson n "$DISCUSSION_NUMBER" --arg cid "$cid" \
      '{op:"withdraw_completion_marker", repo:$repo, discussion:$n, comment_id:$cid}')"
  else
    jq -nc --arg id "$cid" --rawfile body "$stripped" \
      '{query:"mutation($id:ID!,$body:String!){ updateDiscussionComment(input:{commentId:$id, body:$body}){ comment{ id } } }", variables:{id:$id, body:$body}}' \
      | _gql >/dev/null || { echo "::error::could not withdraw the completion marker on discussion #${DISCUSSION_NUMBER} — not refreshing" >&2; exit 1; }
  fi
done < <(jq -r 'select(.complete == true) | .id' "$existing")

# ── post, in reading order ────────────────────────────────────────────────────
brief_url=""
posted=0
# Once a file is re-posted at the bottom of the thread, every later file is too,
# or it would read above the file it follows. The old comments of a re-posted
# file are superseded only after everything is posted, so a failed add leaves
# the previous package readable.
repost=0
supersede="$work/supersede.tsv"
: >"$supersede"
last_file=""
for file in brief.md market-research.md ost.md; do
  [[ -f "$PACKAGE_DIR/$file" ]] && last_file="$file"
done
for file in brief.md market-research.md ost.md; do
  if [[ ! -f "$PACKAGE_DIR/$file" ]]; then
    echo "::warning::PACKAGE_DIR has no ${file} — not posted"
    continue
  fi
  footer=""
  [[ "$file" == "brief.md" ]] && footer="$brief_footer"
  base_key="decision-brief:${SLUG}:${file}"
  # Fixed overhead per comment: the longest marker + heading this file can get
  # (a part suffix of up to 4 digits), the blank lines, and the footer.
  head_max="$(printf '<!-- %s:part-9999 -->\n### 📊 Decision brief · `%s` — %s (part 9999 of 9999)\n\n' "$base_key" "$file" "$IDEA_TITLE")"
  marker_reserve=0
  if [[ "$file" == "$last_file" ]]; then
    marker_reserve="$(printf '\n<!-- decision-brief:format=2 -->\n<!-- decision-brief:%s:complete -->\n' "$SLUG" | LC_ALL=C wc -c)"
    marker_reserve="${marker_reserve//[[:space:]]/}"
  fi
  budget=$(( MAX_COMMENT_CHARS - $(printf '%s' "$head_max" | LC_ALL=C wc -c) - $(printf '%s\n' "$footer" | LC_ALL=C wc -c) - marker_reserve - 8 ))
  (( budget >= 200 )) || { echo "::error::MAX_COMMENT_CHARS=${MAX_COMMENT_CHARS} leaves no room for ${file} after its heading" >&2; exit 1; }
  # $work/${file}.render was redacted whole, before the split (#2830, above): a
  # PEM block cut across two parts would leave its body lines in the part that
  # lacks the BEGIN line.
  # Room for the footnote definitions every part may need to repeat.
  fn_defs="$(LC_ALL=C awk '/^\[\^[^] ]+\]:/ { f = 1 } f && (/^\[\^[^] ]+\]:/ || /^( {2,}|\t)/) { print; next } { f = 0 }' "$work/${file}.render" | LC_ALL=C wc -c)"
  fn_defs="${fn_defs//[[:space:]]/}"
  if (( fn_defs > 0 && fn_defs <= budget / 3 )); then budget=$(( budget - fn_defs - ${#FOOTNOTES_TAG} - 3 )); fn_repeat=1; else fn_repeat=0; fi
  parts="$(_split "$work/${file}.render" "$budget" "$work/${file}.part")"
  # A part with no marker comment yet would land at the bottom of the thread,
  # out of reading order: post every part of this file as a new comment instead.
  if (( ! repost )); then
    for ((i = 1; i <= parts; i++)); do
      key="$base_key"
      if (( i > 1 )); then key="${base_key}:part-${i}"; fi
      [[ -n "$(_existing_id "$key")" ]] || { repost=1; break; }
    done
  fi
  # Two active comments under one marker mean an earlier re-post was interrupted
  # before it could supersede the old generation: editing in place would mix the
  # generations, so re-post this file (and every later one) afresh.
  if (( ! repost )) && [[ -n "$(jq -r --arg k "$base_key" \
      'select(.key == $k or (.key | startswith($k + ":part-"))) | .key' "$existing" | sort | uniq -d | head -n1)" ]]; then
    repost=1
  fi
  for ((i = 1; i <= parts; i++)); do
    key="$base_key"; label=""
    if (( i > 1 )); then key="${base_key}:part-${i}"; fi
    if (( parts > 1 )); then label=" (part ${i} of ${parts})"; fi
    bodyf="$work/${file}.body.${i}"
    {
      printf '<!-- %s -->\n### 📊 Decision brief · `%s` — %s%s\n\n' "$key" "$file" "$IDEA_TITLE" "$label"
      cat "$work/${file}.part.${i}"
      if (( parts > 1 && fn_repeat )); then _footnotes "$work/${file}.render" "$work/${file}.part.${i}"; fi
      if (( i == parts )) && [[ -n "$footer" ]]; then printf '%s\n' "$footer"; fi
      if (( i == parts )) && [[ "$file" == "$last_file" ]]; then printf '\n<!-- decision-brief:format=2 -->\n<!-- decision-brief:%s:complete -->\n' "$SLUG"; fi
    } >"$bodyf"
    if (( repost )); then
      url="$(_mutate "" "$key" "$bodyf" "$file" "$i" "$parts")"
    else
      url="$(_post "$key" "$bodyf" "$file" "$i" "$parts")"
    fi
    [[ "$file" == "brief.md" && $i -eq 1 ]] && brief_url="$url"
    posted=$((posted + 1))
  done
  if (( repost )); then
    # Every earlier comment of this file is superseded at the end of the run.
    jq -r --arg k "$base_key" --arg f "$file" \
      'select(.key == $k or (.key | startswith($k + ":part-"))) | [.id, $f] | @tsv' "$existing" >>"$supersede"
    continue
  fi
  # Part comments a longer earlier run left behind: edited to a short note, so
  # no stale text survives and the comment ids stay stable for the next run.
  while IFS= read -r stale; do
    [[ -n "$stale" ]] || continue
    n="${stale##*:part-}"
    if ! [[ "$n" =~ ^[0-9]+$ ]] || (( n <= parts )); then continue; fi
    bodyf="$work/${file}.stale.${n}"
    printf '<!-- %s -->\n_This part of `%s` was superseded: the current brief fits in %s comment(s) above._\n' \
      "$stale" "$file" "$parts" >"$bodyf"
    _post "$stale" "$bodyf" "$file" "$n" "$parts" >/dev/null
  done < <(jq -r --arg p "${base_key}:part-" 'select(.key | startswith($p)) | .key' "$existing" | sort -u)
done

# The comments of re-posted files, retired under a marker no later run matches.
while IFS=$'\t' read -r sid sfile; do
  [[ -n "$sid" ]] || continue
  skey="decision-brief:${SLUG}:${sfile}:superseded"
  bodyf="$work/superseded.${sid//[^A-Za-z0-9_-]/_}"
  printf '<!-- %s -->\n_This comment of `%s` was superseded — see below: the current version is posted further down this thread._\n' \
    "$skey" "$sfile" >"$bodyf"
  _mutate "$sid" "$skey" "$bodyf" "$sfile" 0 0 >/dev/null
done <"$supersede"

if _is_dry_run; then
  echo "[dry-run] would post ${posted} comment(s) for ${SLUG} on ${REPO} discussion #${DISCUSSION_NUMBER}; see ${DRY_RUN_LOG:-./dry-run.jsonl}"
  exit 0
fi
[[ -n "${GITHUB_OUTPUT:-}" && -n "$brief_url" ]] && printf 'brief_comment_url=%s\n' "$brief_url" >>"$GITHUB_OUTPUT"
echo "posted the ${SLUG} brief on ${REPO} discussion #${DISCUSSION_NUMBER} (${posted} comment(s))${brief_url:+: ${brief_url}}"
