#!/usr/bin/env bash
# land-approved.sh — after idea:approved, land the brief approved on the
# Discussion as the ideas/<slug>/ package PR (#2699).
#
# The brief lives on the Discussion until a human approves the idea (#2698):
# post-discussion.sh posts brief.md, market-research.md and ost.md there as
# marker comments, <!-- decision-brief:<slug>:<file> --> (+ :part-N for a split
# file, and <!-- decision-brief:<slug>:complete --> on the last one). When the
# Discussion is labelled `idea:approved`, this script:
#
#   1. reads those comments (only ones this token authored, the same trust rule
#      post-discussion.sh edits by, so a human quoting a marker is never read
#      as the brief) and picks the slug of the newest completion marker;
#   2. rebuilds the three files, joining numbered parts and undoing everything
#      post-discussion.sh added: the marker + heading lines, the "Decide here"
#      footer, the completion marker, the footnote definitions repeated into a
#      split part, a code fence closed and reopened at a part boundary, and the
#      ```yaml fence that shows the frontmatter;
#   3. runs the provenance + structure gate (validate-package.sh) against the
#      target's ideas/package-spec.json, exactly as the land job does;
#   4. calls open-pr.sh (APPROVED=1) to open the incubate/<slug> PR, or refresh
#      it on a re-approval.
#
# Outcomes:
#   - no brief comment on the Discussion  -> ::notice::, exit 0 (never fails the
#     run; initiative-planner runs in its own workflow regardless)
#   - a brief whose post never finished    -> ::notice::, exit 0
#   - a missing part, a failed read, a gate failure -> ::error::, exit 1, no PR
#
# Every failure and the unfinished-brief notice end with the manual retry: a
# workflow_dispatch of the central decision-brief.yml with land_approved=true
# (#2719). Re-labelling would work too, but it also re-fires initiative-planner.
#
# It never applies or removes a label on the Discussion.
#
# Env:
#   REPO               owner/repo holding the Discussion; the PR opens here (required)
#   DISCUSSION_NUMBER  the approved Discussion (required)
#   CENTRAL_REPO       repo hosting decision-brief.yml, named in the retry hint
#                      (default combsmith/.github-private)
#   PACKAGE_OUT        directory the rebuilt files are copied to (the rebuild itself
#                      always runs in a fresh staging dir)
#   RUN_URL / GIT_USER_NAME / GIT_USER_EMAIL   passed through to open-pr.sh
#   DRY_RUN / DRY_RUN_LOG                       passed through (reads still happen)
#   GH_TOKEN           token with discussions:read and contents + pull-requests
#                      write on the target (required)
set -euo pipefail

REPO="${REPO:?REPO required}"
DISCUSSION_NUMBER="${DISCUSSION_NUMBER:?DISCUSSION_NUMBER required}"

[[ "$DISCUSSION_NUMBER" =~ ^[1-9][0-9]*$ ]] || { echo "::error::DISCUSSION_NUMBER must be a positive integer, got '$DISCUSSION_NUMBER'" >&2; exit 1; }
# The land opens a PR with the org PAT, so the target is held to the org: a
# dispatch can name only a combsmith repo (LAND_ALLOWED_OWNER overrides it for
# tests), and no `..` segment.
ALLOWED_OWNER="${LAND_ALLOWED_OWNER:-combsmith}"
[[ "$ALLOWED_OWNER" =~ ^[A-Za-z0-9_-]+$ ]] || { echo "::error::LAND_ALLOWED_OWNER must be a plain owner name, got '$ALLOWED_OWNER'" >&2; exit 1; }
[[ "$REPO" =~ ^${ALLOWED_OWNER}/[A-Za-z0-9_.-]+$ && "$REPO" != *..* ]] || { echo "::error::REPO must be ${ALLOWED_OWNER}/<repo> (owner/repo, no '..'), got '$REPO'" >&2; exit 1; }

CENTRAL_REPO="${CENTRAL_REPO:-combsmith/.github-private}"
[[ "$CENTRAL_REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { echo "::error::CENTRAL_REPO must be owner/repo, got '$CENTRAL_REPO'" >&2; exit 1; }
# The manual land (#2719): retries without re-labelling the Discussion.
land_by_hand="land it by hand, no need to re-label (that re-fires initiative-planner): gh workflow run decision-brief.yml --repo ${CENTRAL_REPO} -f land_approved=true -f discussion=${DISCUSSION_NUMBER} -f target_repo=${REPO} -f dry_run=false"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# ── the Discussion and the comments this token authored ──────────────────────
# The read spans several GraphQL pages, and post-discussion.sh may refresh the
# brief (a separate concurrency lane) while it runs, so one pass could see the
# old brief on page 1 and the new OST on page 2. The comments are therefore read
# twice, and the script lands only when both snapshots (bodies and edit times)
# are byte-identical: a refresh finishing during or between the passes changes a
# body or an edit time, so a mixed generation is never landed.
q='query($owner:String!,$name:String!,$number:Int!,$after:String){ repository(owner:$owner,name:$name){ discussion(number:$number){ id title url labels(first:100){ nodes{ name } } comments(first:100, after:$after){ nodes{ body viewerDidAuthor createdAt lastEditedAt } pageInfo{ hasNextPage endCursor } } } } }'
meta=""
approved=""
# read_comments <outfile> — authored marker comments, one JSON line each.
read_comments() {
  local out="$1" after="" page
  : >"$out"
  while :; do
    if ! page="$(jq -nc --arg q "$q" --arg owner "${REPO%%/*}" --arg name "${REPO#*/}" \
        --argjson number "$DISCUSSION_NUMBER" --arg after "$after" \
        '{query:$q, variables:({owner:$owner, name:$name, number:$number} + (if $after == "" then {} else {after:$after} end))}' \
        | gh api graphql --input -)"; then
      echo "::error::could not read the comments of discussion #${DISCUSSION_NUMBER} in ${REPO} — not landing; once the API recovers, ${land_by_hand}" >&2
      exit 1
    fi
    if ! jq -e '.data.repository.discussion.comments' <<<"$page" >/dev/null 2>&1; then
      echo "::error::discussion #${DISCUSSION_NUMBER} was not found in ${REPO}" >&2
      exit 1
    fi
    [[ -n "$meta" ]] || meta="$(jq -c '.data.repository.discussion | {id, title}' <<<"$page")"
    # Fail closed: a missing or unreadable labels field counts as not approved.
    approved="$(jq -r '[.data.repository.discussion.labels.nodes[]?.name] | any(. == "idea:approved")' <<<"$page")"
    # One line per authored marker comment: {key, body}. GitHub may store CRLF.
    jq -c '
      .data.repository.discussion.comments.nodes[]
      | select(.viewerDidAuthor == true)
      | ((.body // "") | gsub("\r\n"; "\n")) as $b
      | {key: ($b | split("\n")[0] | (capture("^<!-- (?<k>[^ ]+) -->$") // {k: ""}) | .k), body: $b, at: (.lastEditedAt // .createdAt // "")}
      | select(.key | startswith("decision-brief:"))' <<<"$page" >>"$out"
    [[ "$(jq -r '.data.repository.discussion.comments.pageInfo.hasNextPage' <<<"$page")" == "true" ]] || break
    after="$(jq -r '.data.repository.discussion.comments.pageInfo.endCursor // empty' <<<"$page")"
    [[ -n "$after" ]] || break
  done
}
trusted="$work/trusted.jsonl"
read_comments "$trusted"
# Approval is the human gate: the brief stays on the Discussion until someone
# applies idea:approved, whichever path started this run (label or dispatch).
if [[ "$approved" != "true" ]]; then
  echo "::error::discussion #${DISCUSSION_NUMBER} in ${REPO} does not carry the idea:approved label — not landing; a brief is landed only once a human approves the idea" >&2
  exit 1
fi
read_comments "$work/trusted.second.jsonl"
if ! cmp -s "$trusted" "$work/trusted.second.jsonl"; then
  echo "::error::the brief comments on discussion #${DISCUSSION_NUMBER} changed while they were being read (a refresh is in progress) — not landing a mixed generation; once the re-brief finishes, ${land_by_hand}" >&2
  exit 1
fi
[[ "$approved" == "true" ]] || { echo "::error::idea:approved was removed from discussion #${DISCUSSION_NUMBER} — not landing" >&2; exit 1; }

# ── which brief: the slug whose completion comment was written last ─────────
# post-discussion.sh edits a re-briefed slug's comments in place, so list order
# is not completion order: compare when each completion comment was last edited.
# The slug comes from each comment's own first-line key, and only a comment that
# ends with that same slug's completion marker counts: marker-like text inside the
# approved Markdown (a fenced example of another idea's marker) is never read.
slug="$(jq -rs '[.[] | . as $x | ($x.key | capture("^decision-brief:(?<s>[a-z0-9]+(-[a-z0-9]+)*):[^:]+(:part-[0-9]+)?$")) as $k | select($x.body | test("(^|\n)<!-- decision-brief:" + $k.s + ":complete -->[ \t]*\n*$")) | {s: $k.s, at: $x.at}] | sort_by(.at) | last | .s // empty' "$trusted")"
if [[ -z "$slug" ]]; then
  if jq -se 'any(.[]; .key | test("^decision-brief:[a-z0-9-]+:brief\\.md$"))' "$trusted" >/dev/null; then
    echo "::notice::discussion #${DISCUSSION_NUMBER} in ${REPO} carries an incomplete decision brief (no completion marker: the post never finished) — nothing to land; re-run the brief, then ${land_by_hand}"
  else
    echo "::notice::discussion #${DISCUSSION_NUMBER} in ${REPO} has no decision brief comment — nothing to land"
  fi
  exit 0
fi

# Always rebuild into a fresh staging directory so files left in PACKAGE_OUT by an
# earlier run can never satisfy the gate or enter the PR; PACKAGE_OUT gets a copy.
pkg="$work/package/ideas/${slug}"
mkdir -p "$pkg"
comments="$work/comments.json"
# Two active comments under one key mean a refresh whose retirement of the old
# generation failed: the reduction below would keep the old body under the new
# completion marker. Retired comments share a :superseded key by design.
if jq -se --arg p "decision-brief:${slug}:" '
    [.[] | select(.key | startswith($p)) | select(.key | endswith(":superseded") | not) | .key]
    | group_by(.) | any(length > 1)' "$trusted" >/dev/null; then
  echo "::error::the ${slug} brief on discussion #${DISCUSSION_NUMBER} has duplicate active comments (an interrupted refresh) — not landing; re-run the brief, then ${land_by_hand}" >&2
  exit 1
fi
jq -s --arg p "decision-brief:${slug}:" '
  map(select(.key | startswith($p)))
  | reduce .[] as $x ({}; if has($x.key) then . else .[$x.key] = $x.body end)' "$trusted" >"$comments"
# Briefs posted since the repair tags carry a format=2 line before the completion
# marker. An older split brief has untagged repairs we cannot undo exactly.
fmt2=false
jq -se --arg s "$slug" 'any(.[]; .body | contains("\n<!-- decision-brief:format=2 -->\n<!-- decision-brief:" + $s + ":complete -->"))' "$trusted" >/dev/null && fmt2=true

# _rebuild <file> — print {content} or {missing:true} or {error} for <file>.
_rebuild() {
  jq -c --arg slug "$slug" --arg file "$1" --argjson fmt2 "$fmt2" --arg title "$(jq -r '.title // empty' <<<"$meta")" '
    # Only the footnote definitions post-discussion.sh repeats after the tag: a
    # literal tag line in the author'"'"'s Markdown is left alone.
    def strip_footnotes:
      "\n<!-- decision-brief:footnotes -->\n" as $t
      | if contains($t) and ((split($t) | last) | test("^(\\[\\^[^] ]+\\]:[^\n]*\n?( {2,}[^\n]*\n?|\t[^\n]*\n?)*)+$"))
        then (split($t) | .[:-1] | join($t)) else . end;
    def before_last($s): if contains($s) then (split($s) | .[:-1] | join($s)) else . end;
    def fence_tail: test("\n<!-- decision-brief:fence-split(-cut)? -->\n?$");
    def cut_tail: test("\n<!-- decision-brief:fence-split-cut -->\n?$");
    # The ```yaml fence post-discussion.sh shows the frontmatter in, back to ---.
    def unrender:
      split("\n") as $l
      | ([range(1; $l | length) | select($l[.] == "```")] | first) as $j
      | if $l[0] == "```yaml" and $j != null then ($l | .[0] = "---" | .[$j] = "---" | join("\n")) else . end;
    . as $c
    | ("decision-brief:" + $slug + ":" + $file) as $base
    | if $c[$base] == null then {missing: true}
      else
        # The heading ends with the Discussion title, then " (part 1 of N)" when split;
        # drop a trailing title first so a title ending in "(part 1 of 2)" is not a count.
        (($c[$base] | split("\n")[1] // "") as $h
          | (if $title != "" and ($h | endswith(" — " + $title)) then "" else $h end)
          | ((capture(" \\(part 1 of (?<n>[0-9]+)\\)$") | .n | tonumber) // 1)) as $n
        | [range(1; $n + 1) | if . == 1 then $base else "\($base):part-\(.)" end] as $keys
        | [$keys[] | select($c[.] == null)] as $miss
        | if ($miss | length) > 0 then {error: ("missing " + ($miss | join(", ")))}
          elif $n > 1 and ($fmt2 | not) then {error: "split across comments by an older post format whose repairs cannot be undone exactly; re-run the brief to repost it"}
          else
            [range(0; $n) as $i
              | $c[$keys[$i]] | split("\n") | .[3:] | join("\n")
              | if $i == $n - 1 then
                  sub("(\n<!-- decision-brief:format=2 -->)?\n<!-- decision-brief:" + $slug + ":complete -->[ \t\n]*$"; "")
                  | if $file == "brief.md" then before_last("\n\n---\n**Decide here.**") else . end
                else . end
              | if $n > 1 then strip_footnotes else . end] as $parts
            | [range(0; $n) as $i
              | $parts[$i]
              | if $i > 0 and ($parts[$i - 1] | fence_tail) then (split("\n") | .[1:] | join("\n")) else . end
              | if cut_tail then sub("\n *(```+|~~~+)\n<!-- decision-brief:fence-split-cut -->\n?$"; "")
                elif fence_tail then sub("\n<!-- decision-brief:fence-split -->\n?$"; "") | split("\n") | .[:-1] + [""] | join("\n") else . end]
            | join("")
            | if endswith("\n") then . else . + "\n" end
            | {content: unrender}
          end
      end' "$comments"
}

for file in brief.md market-research.md ost.md; do
  res="$(_rebuild "$file")"
  if jq -e '.error' <<<"$res" >/dev/null; then
    echo "::error::the ${slug} brief on discussion #${DISCUSSION_NUMBER} is incomplete: ${file} — $(jq -r '.error' <<<"$res") — not landing" >&2
    exit 1
  fi
  if jq -e '.missing' <<<"$res" >/dev/null; then
    if [[ "$file" == "brief.md" ]]; then
      echo "::error::discussion #${DISCUSSION_NUMBER} marks the ${slug} brief complete but holds no brief.md comment — not landing" >&2
      exit 1
    fi
    echo "::warning::discussion #${DISCUSSION_NUMBER} holds no ${file} comment for ${slug}"
    continue
  fi
  jq -j '.content' <<<"$res" >"$pkg/$file"
done
if [[ -n "${PACKAGE_OUT:-}" ]]; then
  mkdir -p "$PACKAGE_OUT"
  cp -Rp "$pkg"/. "$PACKAGE_OUT"/
fi
echo "rebuilt the ${slug} brief from discussion #${DISCUSSION_NUMBER} into ${PACKAGE_OUT:-$pkg}"

# ── the gate: the target's package spec, then validate-package.sh ────────────
spec="$work/package-spec.json"
err="$work/spec.err"
if content="$(gh api "repos/${REPO}/contents/ideas/package-spec.json" --jq '.content' 2>"$err")"; then
  printf '%s' "$content" | base64 -d >"$spec"
  jq -e . "$spec" >/dev/null 2>&1 || { echo "::error::${REPO}:ideas/package-spec.json is not valid JSON — fix it, then ${land_by_hand}" >&2; exit 1; }
elif grep -qE 'HTTP 404|Not Found' "$err"; then
  rm -f "$spec"
  echo "::notice::${REPO} has no ideas/package-spec.json — validating against the stage's built-in sections only"
else
  echo "::error::could not read ${REPO}:ideas/package-spec.json — $(tr '\n' ' ' <"$err" | cut -c1-200) — no PR opened; once the API recovers, ${land_by_hand}" >&2
  exit 1
fi
spec_args=()
[[ -s "$spec" ]] && spec_args=(--spec "$spec")
if ! bash "$SCRIPT_DIR/validate-package.sh" "$pkg" --slug "$slug" --discussion "$DISCUSSION_NUMBER" ${spec_args[@]+"${spec_args[@]}"}; then
  echo "::error::the approved ${slug} brief rebuilt from discussion #${DISCUSSION_NUMBER} fails validate-package.sh — no PR opened; fix the brief (re-run it), then ${land_by_hand}" >&2
  exit 1
fi

# ── slug collision: the default branch must not hold another Discussion's package
# gather-context.sh checks this at drafting time, but a package can merge while
# the brief awaits approval, and open-pr.sh checks ownership only on the branch.
err="$work/pkg.err"
if existing_brief="$(gh api "repos/${REPO}/contents/ideas/${slug}/brief.md" --jq '.content' 2>"$err")"; then
  existing_brief="$(printf '%s' "$existing_brief" | base64 -d 2>/dev/null || true)"
  if ! grep -qE "/discussions/${DISCUSSION_NUMBER}([^0-9]|$)" <<<"$existing_brief"; then
    echo "::error::ideas/${slug}/brief.md on the default branch of ${REPO} belongs to another Discussion — slug collision; no PR opened. Re-run the brief with an explicit slug, then ${land_by_hand}" >&2
    exit 1
  fi
elif ! grep -qE 'HTTP 404|Not Found' "$err"; then
  echo "::error::could not read ${REPO}:ideas/${slug}/brief.md — $(tr '\n' ' ' <"$err" | cut -c1-200)" >&2
  exit 1
fi

# ── the PR ────────────────────────────────────────────────────────────────────
APPROVED=1 SLUG="$slug" PACKAGE_DIR="$pkg" \
  DISCUSSION_NODE_ID="$(jq -r '.id // empty' <<<"$meta")" \
  IDEA_TITLE="$(jq -r '.title // empty' <<<"$meta")" \
  bash "$SCRIPT_DIR/open-pr.sh"
