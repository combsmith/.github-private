#!/usr/bin/env bats
# Tests for comment-disposition-verify.sh (issue #1813)
#
# The pure verifier that turns a dev-lead comment-disposition reply into a
# machine-checkable claim, and decides whether the harness may resolve (minimize
# as RESOLVED) the original PR issue comment. Mirrors addressed-claim-verify.sh
# (review-thread path) for the issue-comment path.
#
#   cdv_parse_disposition <reply_body>
#     0 + canonical JSON {id,disposition,sha,ref}   (valid single marker)
#     1 + reason token (no-disposition | multiple-dispositions | bad-id |
#                       bad-disposition | bad-sha | missing-ref)
#   cdv_authorize <disposition> <is_human> <verified>
#     0 = the harness may minimize the comment RESOLVED; 1 = leave it open
#   cdv_reply_needs_response <bot_reply_body>
#     0 = the bot's reply-to-our-disposition raises a NEW finding (answer it)
#     1 = boilerplate / acknowledgement / ambiguous (do NOT answer — loop safety)

setup() {
  export SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME%/*}")" && pwd)/../../scripts"
  LIB="$SCRIPT_DIR/lib/comment-disposition-verify.sh"
}

teardown() {
  unset SCRIPT_DIR
}

_parse() {
  run bash -c "source '$LIB'; cdv_parse_disposition \"\$1\"" _ "$1"
}

_authorize() {
  run bash -c "source '$LIB'; cdv_authorize \"\$1\" \"\$2\" \"\$3\"" _ "$1" "$2" "$3"
}

_needs_response() {
  run bash -c "source '$LIB'; cdv_reply_needs_response \"\$1\"" _ "$1"
}

# ────────────────────────────────────────────────────────────────────
# STRUCTURAL
# ────────────────────────────────────────────────────────────────────

@test "verifier: has correct shebang" {
  head -1 "$LIB" | grep -q "^#!/usr/bin/env bash"
}

@test "verifier: uses set -euo pipefail" {
  grep -q "^set -euo pipefail" "$LIB"
}

@test "verifier: shellcheck passes" {
  command -v shellcheck >/dev/null 2>&1 || skip "shellcheck not installed"
  shellcheck --shell=bash --severity=warning "$LIB"
}

# ────────────────────────────────────────────────────────────────────
# cdv_parse_disposition
# ────────────────────────────────────────────────────────────────────

@test "parse: valid answered disposition → JSON" {
  _parse 'Answered below.
<!-- dev-lead:comment-disposition id=IC_123 disposition=answered -->'
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.id == "IC_123" and .disposition == "answered"'
}

@test "parse: valid fixed disposition with sha → JSON" {
  _parse 'Fixed.
<!-- dev-lead:comment-disposition id=IC_9 disposition=fixed sha=3cc4132fd4b4692aa20865f8b68ea8e21de604b8 -->'
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.disposition == "fixed" and (.sha | length) == 40'
}

@test "parse: valid out-of-scope disposition with ref → JSON" {
  _parse 'Tracked elsewhere.
<!-- dev-lead:comment-disposition id=IC_9 disposition=out-of-scope ref=#42 -->'
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.disposition == "out-of-scope" and .ref == "#42"'
}

@test "parse: no marker → no-disposition rc1" {
  _parse 'Just a plain reply with no marker.'
  [ "$status" -eq 1 ]
  [ "$output" = "no-disposition" ]
}

@test "parse: two markers → multiple-dispositions rc1" {
  _parse '<!-- dev-lead:comment-disposition id=a disposition=answered -->
<!-- dev-lead:comment-disposition id=b disposition=invalid -->'
  [ "$status" -eq 1 ]
  [ "$output" = "multiple-dispositions" ]
}

@test "parse: unknown disposition word → bad-disposition rc1" {
  _parse '<!-- dev-lead:comment-disposition id=a disposition=maybe -->'
  [ "$status" -eq 1 ]
  [ "$output" = "bad-disposition" ]
}

@test "parse: fixed without sha → bad-sha rc1" {
  _parse '<!-- dev-lead:comment-disposition id=a disposition=fixed -->'
  [ "$status" -eq 1 ]
  [ "$output" = "bad-sha" ]
}

@test "parse: fixed with abbreviated sha → bad-sha rc1" {
  _parse '<!-- dev-lead:comment-disposition id=a disposition=fixed sha=3cc4132 -->'
  [ "$status" -eq 1 ]
  [ "$output" = "bad-sha" ]
}

@test "parse: out-of-scope without ref → missing-ref rc1" {
  _parse '<!-- dev-lead:comment-disposition id=a disposition=out-of-scope -->'
  [ "$status" -eq 1 ]
  [ "$output" = "missing-ref" ]
}

@test "parse: missing id → bad-id rc1" {
  _parse '<!-- dev-lead:comment-disposition disposition=answered -->'
  [ "$status" -eq 1 ]
  [ "$output" = "bad-id" ]
}

# ────────────────────────────────────────────────────────────────────
# cdv_authorize  (AC4 / AC5)
# ────────────────────────────────────────────────────────────────────

@test "authorize: bot comment + any verified disposition → 0 (resolve)" {
  _authorize answered false true
  [ "$status" -eq 0 ]
}

@test "authorize: bot comment + unverified disposition → 1 (leave open)" {
  _authorize answered false false
  [ "$status" -eq 1 ]
}

# AC9(c): a fixed disposition whose sha is not on head is unverified → blocks.
@test "AC9c: fixed disposition, sha not on head (verified=false) → 1 (block)" {
  _authorize fixed false false
  [ "$status" -eq 1 ]
}

# AC5: a human maintainer comment auto-resolves ONLY on a verified fixed.
@test "AC5: human comment + verified fixed → 0 (resolve)" {
  _authorize fixed true true
  [ "$status" -eq 0 ]
}

# AC9(d): a human comment with a non-fixed disposition stays open for the human.
@test "AC9d: human comment + verified invalid → 1 (leave open for human)" {
  _authorize invalid true true
  [ "$status" -eq 1 ]
}

@test "AC9d: human comment + verified answered → 1 (leave open for human)" {
  _authorize answered true true
  [ "$status" -eq 1 ]
}

# ────────────────────────────────────────────────────────────────────
# cdv_reply_needs_response  (AC7 / AC9f — loop safety)
# ────────────────────────────────────────────────────────────────────

# AC9(f): a bot's boilerplate/acknowledgement reply does not trigger another reply.
@test "AC9f: bot boilerplate ack reply → 1 (do not respond)" {
  _needs_response '✅ Customized review instruction saved!'
  [ "$status" -eq 1 ]
}

@test "AC9f: bot reply with a genuinely new finding → 0 (respond)" {
  _needs_response 'Potential issue: this introduces a SQL injection vulnerability.'
  [ "$status" -eq 0 ]
}

@test "AC9f: ambiguous bot reply → 1 (do not respond — no chain)" {
  _needs_response 'Thanks for the update.'
  [ "$status" -eq 1 ]
}

# ────────────────────────────────────────────────────────────────────
# cdv_select_disposition  (issue #1992 — duplicate recovery / idempotency)
#
#   cdv_select_disposition <cid> <bot_user> <comments_json>
#     Picks, among BOT_USER-authored, non-minimized, parseable disposition
#     replies citing <cid>, the LATEST by createdAt (tie-break: node id). Emits
#     {auth_count, chosen:{id,createdAt,disposition}, superseded:[ids]} and
#     returns 0 when >=1, else emits auth_count 0 and returns 1. Pure.
# ────────────────────────────────────────────────────────────────────

_select() {
  run bash -c "source '$LIB'; cdv_select_disposition \"\$1\" \"\$2\" \"\$3\"" _ "$1" "$2" "$3"
}

# A BOT_USER disposition reply node. $1=id $2=createdAt $3=disposition $4=target-id [$5=sha]
_mk_reply() {
  local id="$1" created="$2" disp="$3" tid="$4" sha="${5:-}"
  local marker="<!-- dev-lead:comment-disposition id=${tid} disposition=${disp}"
  [ -n "$sha" ] && marker="${marker} sha=${sha}"
  marker="${marker} -->"
  jq -n --arg id "$id" --arg c "$created" \
    --arg body "Looked into it.
${marker}" \
    '{id:$id, author:{login:"donpetry-bot", __typename:"User"}, body:$body, isMinimized:false, minimizedReason:null, createdAt:$c}'
}

@test "select: single authorized disposition → auth_count 1, chosen is it, no superseded (idempotent)" {
  local c; c=$(jq -s '.' <(_mk_reply "R1" "2026-09-26T21:00:00Z" "invalid" "IC_X"))
  _select "IC_X" "donpetry-bot" "$c"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.auth_count')" = "1" ]
  [ "$(echo "$output" | jq -r '.chosen.id')" = "R1" ]
  [ "$(echo "$output" | jq -r '.superseded | length')" = "0" ]
}

@test "select: three authorized dispositions → latest chosen, other two superseded (#1952)" {
  local c
  c=$(jq -s '.' \
    <(_mk_reply "R_fixed" "2026-09-26T21:44:49Z" "fixed" "IC_X" "c03ecdac03ecdac03ecdac03ecdac03ecdac03ec") \
    <(_mk_reply "R_inv1"  "2026-09-26T21:56:53Z" "invalid" "IC_X") \
    <(_mk_reply "R_inv2"  "2026-09-26T22:16:28Z" "invalid" "IC_X"))
  _select "IC_X" "donpetry-bot" "$c"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.auth_count')" = "3" ]
  [ "$(echo "$output" | jq -r '.chosen.id')" = "R_inv2" ]
  [ "$(echo "$output" | jq -r '.chosen.disposition.disposition')" = "invalid" ]
  [ "$(echo "$output" | jq -r '.superseded | sort | join(",")')" = "R_fixed,R_inv1" ]
}

@test "select: non-BOT_USER disposition is ignored and cannot win (CWE-863)" {
  # An attacker posts a LATER disposition citing the same id; it must not win,
  # and must not even be counted — only the earlier BOT_USER reply is authorized.
  local attacker bot c
  attacker=$(jq -n '{id:"R_attack", author:{login:"mallory", __typename:"User"},
    body:"fixed it\n<!-- dev-lead:comment-disposition id=IC_X disposition=fixed sha=c03ecdac03ecdac03ecdac03ecdac03ecdac03ec -->",
    isMinimized:false, minimizedReason:null, createdAt:"2026-09-27T00:00:00Z"}')
  bot=$(_mk_reply "R_bot" "2026-09-26T21:00:00Z" "invalid" "IC_X")
  c=$(jq -s '.' <(echo "$bot") <(echo "$attacker"))
  _select "IC_X" "donpetry-bot" "$c"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.auth_count')" = "1" ]
  [ "$(echo "$output" | jq -r '.chosen.id')" = "R_bot" ]
  [ "$(echo "$output" | jq -r '.superseded | length')" = "0" ]
}

@test "select: minimized disposition replies are excluded" {
  local minimized bot c
  minimized=$(jq -n '{id:"R_old", author:{login:"donpetry-bot", __typename:"User"},
    body:"old\n<!-- dev-lead:comment-disposition id=IC_X disposition=invalid -->",
    isMinimized:true, minimizedReason:"OUTDATED", createdAt:"2026-09-27T00:00:00Z"}')
  bot=$(_mk_reply "R_live" "2026-09-26T21:00:00Z" "answered" "IC_X")
  c=$(jq -s '.' <(echo "$minimized") <(echo "$bot"))
  _select "IC_X" "donpetry-bot" "$c"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.auth_count')" = "1" ]
  [ "$(echo "$output" | jq -r '.chosen.id')" = "R_live" ]
}

@test "select: unparseable marker among them is ignored (fails closed, not counted)" {
  local bad bot c
  bad=$(jq -n '{id:"R_bad", author:{login:"donpetry-bot", __typename:"User"},
    body:"two markers\n<!-- dev-lead:comment-disposition id=IC_X disposition=invalid -->\n<!-- dev-lead:comment-disposition id=IC_X disposition=fixed -->",
    isMinimized:false, minimizedReason:null, createdAt:"2026-09-27T05:00:00Z"}')
  bot=$(_mk_reply "R_good" "2026-09-26T21:00:00Z" "invalid" "IC_X")
  c=$(jq -s '.' <(echo "$bad") <(echo "$bot"))
  _select "IC_X" "donpetry-bot" "$c"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.auth_count')" = "1" ]
  [ "$(echo "$output" | jq -r '.chosen.id')" = "R_good" ]
}

@test "select: a disposition citing a DIFFERENT id does not match" {
  local c; c=$(jq -s '.' <(_mk_reply "R1" "2026-09-26T21:00:00Z" "invalid" "IC_OTHER"))
  _select "IC_X" "donpetry-bot" "$c"
  [ "$status" -eq 1 ]
  [ "$(echo "$output" | jq -r '.auth_count')" = "0" ]
}

@test "select: zero authorized dispositions → rc1, auth_count 0" {
  _select "IC_X" "donpetry-bot" "[]"
  [ "$status" -eq 1 ]
  [ "$(echo "$output" | jq -r '.auth_count')" = "0" ]
}

@test "select: equal createdAt ties broken deterministically by node id (higher wins)" {
  local c
  c=$(jq -s '.' \
    <(_mk_reply "R_aaa" "2026-09-26T21:00:00Z" "invalid" "IC_X") \
    <(_mk_reply "R_zzz" "2026-09-26T21:00:00Z" "answered" "IC_X"))
  _select "IC_X" "donpetry-bot" "$c"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.chosen.id')" = "R_zzz" ]
  [ "$(echo "$output" | jq -r '.superseded[0]')" = "R_aaa" ]
}

@test "select: a reply with missing isMinimized is excluded (fails closed)" {
  local c
  c=$(jq -s '.' \
    <(_mk_reply "R_ok" "2026-09-26T21:00:00Z" "invalid" "IC_X") \
    <(_mk_reply "R_unk" "2026-09-26T22:00:00Z" "invalid" "IC_X" | jq 'del(.isMinimized)'))
  _select "IC_X" "donpetry-bot" "$c"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.auth_count')" = "1" ]
  [ "$(echo "$output" | jq -r '.chosen.id')" = "R_ok" ]
}

@test "select: a reply with a malformed createdAt cannot win as latest (fails closed)" {
  local c
  c=$(jq -s '.' \
    <(_mk_reply "R_ok" "2026-09-26T21:00:00Z" "invalid" "IC_X") \
    <(_mk_reply "R_bad" "zzzz-not-a-time" "invalid" "IC_X"))
  _select "IC_X" "donpetry-bot" "$c"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.auth_count')" = "1" ]
  [ "$(echo "$output" | jq -r '.chosen.id')" = "R_ok" ]
}

@test "select: matches BOT_USER given with [bot] suffix (graphql-stripped login)" {
  local c; c=$(jq -s '.' <(_mk_reply "R1" "2026-09-26T21:00:00Z" "invalid" "IC_X"))
  _select "IC_X" "donpetry-bot[bot]" "$c"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r '.chosen.id')" = "R1" ]
}

# ── #2008: edits re-open a dispositioned comment ─────────────────────────────
# cdv_disposition_is_stale <comment_lastEditedAt> <disposition_createdAt>
#   0 = the comment was edited AFTER the disposition (stale — needs a fresh one)
#   1 = not stale (never edited, or edited at/before the disposition)
#   2 = a timestamp is unreadable (caller fails closed)

_stale() {
  run bash -c "source '$LIB'; cdv_disposition_is_stale \"\$1\" \"\$2\"" _ "$1" "$2"
}

@test "stale(#2008): edited after the disposition → 0 (stale)" {
  _stale "2026-10-01T20:35:00Z" "2026-10-01T19:23:54Z"
  [ "$status" -eq 0 ]
}

@test "stale(#2008): edited before the disposition → 1" {
  _stale "2026-10-01T19:20:00Z" "2026-10-01T19:23:54Z"
  [ "$status" -eq 1 ]
}

@test "stale(#2008): edited at exactly the disposition time → 1 (the disposition saw that body)" {
  _stale "2026-10-01T19:23:54Z" "2026-10-01T19:23:54Z"
  [ "$status" -eq 1 ]
}

@test "stale(#2008): never edited (empty or null lastEditedAt) → 1" {
  _stale "" "2026-10-01T19:23:54Z"
  [ "$status" -eq 1 ]
  _stale "null" "2026-10-01T19:23:54Z"
  [ "$status" -eq 1 ]
}

@test "stale(#2008): an unreadable timestamp fails closed → 2" {
  _stale "yesterday" "2026-10-01T19:23:54Z"
  [ "$status" -eq 2 ]
  _stale "2026-10-01T20:35:00Z" ""
  [ "$status" -eq 2 ]
  _stale "2026-10-01T20:35:00Z" "not-a-time"
  [ "$status" -eq 2 ]
}

# ── #2004: a `fixed` disposition is verified by the cited commit's DIFF CONTENT ──
# On PR #1977 a `fixed` disposition cited 89f46597, the commit that INTRODUCED the
# finding (it added `--emit-workflow-only`), not e7e7008b, the commit that removed
# it. The cited diff must REMOVE a distinctive token from the finding and must not
# ADD it. A tokenless finding fails closed unless the commit is from this pass.
#   cdv_finding_tokens <body>                  → one token per line
#   cdv_diff_token_verdict <diff> <tokens>     → content-removes-token (rc0) |
#       content-adds-token | content-no-token-removed | no-tokens (rc1)
#   cdv_removed_token <diff> <tokens>          → the token the diff removes (rc0)
#   cdv_fixed_verdict <on_head> <in_base> <own_files> <commit_date> <finding_created> <content>
#       → content-removes-token | tokenless-this-pass (rc0), else a reason token (rc1)

_tokens() {
  run bash -c "source '$LIB'; cdv_finding_tokens \"\$1\"" _ "$1"
}

_diff_verdict() {
  run bash -c "source '$LIB'; cdv_diff_token_verdict \"\$1\" \"\$2\"" _ "$1" "$2"
}

_fixed_verdict() {
  run bash -c "source '$LIB'; cdv_fixed_verdict \"\$@\"" _ "$@"
}

# The #1977 CodeAnt nitpick, the introducing diff, and the fixing diff.
_1977_FINDING='**Nitpick:** this comment names a nonexistent `--emit-workflow-only` mode in `scripts/template_stub_drift.sh`; the real mode is "--emit-workflow".'
_1977_INTRODUCING='diff --git a/scripts/template_stub_drift.sh b/scripts/template_stub_drift.sh
--- a/scripts/template_stub_drift.sh
+++ b/scripts/template_stub_drift.sh
@@ -10,0 +11 @@
+# the --emit-workflow-only REFERENCE_MANIFEST mode'
_1977_FIXING='diff --git a/scripts/template_stub_drift.sh b/scripts/template_stub_drift.sh
--- a/scripts/template_stub_drift.sh
+++ b/scripts/template_stub_drift.sh
@@ -11 +11 @@
-#  --emit-workflow-only
+#  --emit-workflow'

@test "tokens(#2004): backticked spans, flags and quoted identifiers are extracted" {
  _tokens "$_1977_FINDING"
  [ "$status" -eq 0 ]
  grep -qxF -- '--emit-workflow-only' <<< "$output"
  ! grep -qxF -- 'scripts/template_stub_drift.sh' <<< "$output" || false  # path-like spans are generic (#2004 rule 3a)
  grep -qxF -- '--emit-workflow' <<< "$output"
}

@test "tokens(#2004): HTML comments and fenced code blocks are ignored; short spans dropped" {
  _tokens 'See `x` and <!-- `hidden_token` --> here.
```suggestion
`fenced_token`
```
Also `real_token`.'
  [ "$status" -eq 0 ]
  [ "$output" = "real_token" ]
}

@test "tokens(#2004): a finding with no distinctive token yields nothing" {
  _tokens "Please double-check the null path."
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "tokens(#2004): an apostrophe in prose is not a quoted identifier" {
  _tokens "It's fine, but don't skip it."
  [ -z "$output" ]
}

@test "diff verdict(#2004): the INTRODUCING diff (adds the token) is content-adds-token" {
  _diff_verdict "$_1977_INTRODUCING" "$(bash -c "source '$LIB'; cdv_finding_tokens \"\$1\"" _ "$_1977_FINDING")"
  [ "$status" -eq 1 ]
  [ "$output" = "content-adds-token" ]
}

@test "diff verdict(#2004): the FIXING diff (removes the token) is content-removes-token" {
  _diff_verdict "$_1977_FIXING" "$(bash -c "source '$LIB'; cdv_finding_tokens \"\$1\"" _ "$_1977_FINDING")"
  [ "$status" -eq 0 ]
  [ "$output" = "content-removes-token" ]
  run bash -c "source '$LIB'; cdv_removed_token \"\$1\" \"\$2\"" _ "$_1977_FIXING" "--emit-workflow-only"
  [ "$status" -eq 0 ]
  [ "$output" = "--emit-workflow-only" ]
}

@test "diff verdict(#2004): an UNRELATED diff is content-no-token-removed" {
  _diff_verdict 'diff --git a/other.txt b/other.txt
--- a/other.txt
+++ b/other.txt
@@ -1 +1 @@
-hello
+world' $'--emit-workflow-only\nscripts/template_stub_drift.sh'
  [ "$status" -eq 1 ]
  [ "$output" = "content-no-token-removed" ]
}

@test "diff verdict(#2004): a token removed on one line and re-added on another does not count" {
  _diff_verdict '--- a/f
+++ b/f
@@ -1 +1 @@
-run --emit-workflow-only now
+run --emit-workflow-only later' "--emit-workflow-only"
  [ "$status" -eq 1 ]
  [ "$output" = "content-adds-token" ]
}

@test "diff verdict(#2004): file headers never count as removed or added lines" {
  _diff_verdict '--- a/scripts/template_stub_drift.sh
+++ b/scripts/template_stub_drift.sh
@@ -1 +1 @@
-a
+b' "scripts/template_stub_drift.sh"
  [ "$status" -eq 1 ]
  [ "$output" = "content-no-token-removed" ]
}

@test "diff verdict(#2004): no tokens → no-tokens" {
  _diff_verdict "$_1977_FIXING" ""
  [ "$status" -eq 1 ]
  [ "$output" = "no-tokens" ]
}

@test "fixed verdict(#2004): a content-verified ancestor commit after the finding verifies" {
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-removes-token
  [ "$status" -eq 0 ]
  [ "$output" = "content-removes-token" ]
}

@test "fixed verdict(#2004): no token fails closed unless the commit is from this pass" {
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" no-tokens
  [ "$status" -eq 1 ]
  [ "$output" = "tokenless-not-this-pass" ]
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" no-tokens false
  [ "$status" -eq 1 ]
  [ "$output" = "tokenless-not-this-pass" ]
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" no-tokens true
  [ "$status" -eq 0 ]
  [ "$output" = "tokenless-this-pass" ]
}

@test "finding tokens(#2004): generic spans (local, true, numbers, paths) are not tokens" {
  _tokens 'Drop `local` here, and `true`, `42`, `scripts/foo.sh`, `return`.'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  _tokens 'The `local` keyword and `my_helper` call.'
  [ "$output" = "my_helper" ]
}

@test "diff verdict(#2004): a local-only finding is tokenless, so deleting a local line does not verify" {
  tokens=$(bash -c "source '$LIB'; cdv_finding_tokens \"\$1\"" _ 'Remove `local` here.')
  [ -z "$tokens" ]
  run bash -c "source '$LIB'; cdv_diff_token_verdict \"\$1\" \"\$2\"" _ $'-  local x=1' "$tokens"
  [ "$status" -eq 1 ]
  [ "$output" = "no-tokens" ]
}

@test "fixed verdict(#2004): each failure has its own reason token" {
  _fixed_verdict false false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-removes-token
  [ "$status" -eq 1 ]; [ "$output" = "not-on-head" ]
  _fixed_verdict true unknown 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-removes-token
  [ "$status" -eq 1 ]; [ "$output" = "base-unknown" ]
  _fixed_verdict true true 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-removes-token
  [ "$status" -eq 1 ]; [ "$output" = "on-base-branch" ]
  _fixed_verdict true false 0 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-removes-token
  [ "$status" -eq 1 ]; [ "$output" = "empty-diff" ]
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-adds-token
  [ "$status" -eq 1 ]; [ "$output" = "content-adds-token" ]
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-no-token-removed
  [ "$status" -eq 1 ]; [ "$output" = "content-no-token-removed" ]
  _fixed_verdict true false 1 "" "2026-10-02T10:00:00Z" content-removes-token
  [ "$status" -eq 1 ]; [ "$output" = "undated" ]
  _fixed_verdict true false 1 "2026-10-02T09:00:00Z" "2026-10-02T10:00:00Z" content-removes-token
  [ "$status" -eq 1 ]; [ "$output" = "predates-finding" ]
}

@test "fixed verdict(#2004): a tokenless this-pass commit that predates the finding fails" {
  _fixed_verdict true false 1 "2026-10-02T09:00:00Z" "2026-10-02T10:00:00Z" no-tokens true
  [ "$status" -eq 1 ]
  [ "$output" = "predates-finding" ]
}

@test "fixed verdict(#2004): an unknown content verdict fails closed" {
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" ""
  [ "$status" -eq 1 ]
  [ "$output" = "content-unknown" ]
}

@test "diff verdict(#2051): token match is whole-token, not substring" {
  local d=$'--- a/x\n+++ b/x\n@@ -1 +0,0 @@\n-run --emit-workflow-only now'
  run bash -c "source '$LIB'; cdv_removed_token \"\$1\" \"\$2\"" _ "$d" "--emit-workflow"
  [ "$status" -eq 1 ]
  run bash -c "source '$LIB'; cdv_removed_token \"\$1\" \"\$2\"" _ "$d" "--emit-workflow-only"
  [ "$status" -eq 0 ]
}

@test "diff verdict(#2051): incidental token removal in unrelated change" {
  # Finding with multiple distinct tokens extracted from different issues
  # An unrelated change that incidentally removes one token but leaves the core issue
  local tokens=$'emit_only\nmanifest_ref'
  # Example: diff changes a comment that mentions both tokens, but the change is unrelated
  local d=$'--- a/f\n+++ b/f\n@@ -1,2 +1,2 @@\n- # Use emit_only and manifest_ref carefully\n+ # Fixed for manifest_ref only\n  other code'
  _diff_verdict "$d" "$tokens"
  # Current implementation accepts if any token appears on a removed line
  # (emit_only is removed, even though the change is not a real fix)
  [ "$status" -eq 0 ]
  [ "$output" = "content-removes-token" ]
}

@test "#2051: a token at column 0 of a removed line is matched (diff marker stripped)" {
  local d=$'--- a/x.md\n+++ b/x.md\n@@ -1,2 +1,1 @@\n---emit-gone usage\n keep'
  run bash -c "source '$LIB'; cdv_removed_token \"\$1\" \"\$2\"" _ "$d" "--emit-gone"
  [ "$status" -eq 0 ]
  [ "$output" = "--emit-gone" ]
}

# ── #2152: the lib dir must survive the caller's cd into the PR worktree ──────

@test "#2152: cdv_body_has_findings is cwd-independent when sourced by a relative path" {
  # dev-lead-fix-reviews.sh runs as `bash .dev-lead/scripts/...` and cds into the
  # PR worktree before this is called. A no-finding notice must still read as
  # no-finding (1); resolving the lib dir at call time failed closed to 0.
  local root="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$root/.dev-lead" "$root/pr-worktree"
  ln -s "$SCRIPT_DIR" "$root/.dev-lead/scripts"
  local notice="> [!NOTE] > Gemini is unable to generate a review for this pull request due to the file types involved not being currently supported."
  run bash -c "cd '$root' && source .dev-lead/scripts/lib/comment-disposition-verify.sh && cd pr-worktree && cdv_body_has_findings \"\$1\"" _ "$notice"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "#2152: a finding-bearing body still reads as finding-bearing after the cd" {
  local root="$BATS_TEST_TMPDIR/ws"
  mkdir -p "$root/.dev-lead" "$root/pr-worktree"
  ln -s "$SCRIPT_DIR" "$root/.dev-lead/scripts"
  run bash -c "cd '$root' && source .dev-lead/scripts/lib/comment-disposition-verify.sh && cd pr-worktree && cdv_body_has_findings '**Actionable comments posted: 2**'"
  [ "$status" -eq 0 ]
}

# ── #2269: an additive fix to a finding that names a token ───────────────────
# The #2004 rule accepts a `fixed` disposition only when the cited diff REMOVES a
# token the finding names. A fix that only adds lines (a missing assertion, a
# missing guard) removes nothing, so it could never verify. Such a commit now
# verifies when THIS pass produced it and it changes a file the finding names:
# the rule a review-thread claim already passes.
#   cdv_finding_paths <body>                    → one named file per line
#   cdv_touches_named_file <own_files> <paths>  → rc0 when a file is in both
#   cdv_fixed_verdict … <this_pass> <touches_named> [from_bot]
#       → this-pass-touches-named-file (rc0) for that case, and
#         this-pass-adds-named-token (rc0) when the diff adds a token a BOT named

FIXTURES_2269="$BATS_TEST_DIRNAME/../../fixtures/comment-disposition"

_paths() {
  run bash -c "source '$LIB'; cdv_finding_paths \"\$1\"" _ "$1"
}

_touches() {
  run bash -c "source '$LIB'; cdv_touches_named_file \"\$1\" \"\$2\"" _ "$1" "$2"
}

@test "finding paths(#2269): a named file is read without its line, and a link target is not a named file" {
  _paths 'Incomplete implementation · [`tests/test_advisory_offline_mode.bats:147`](https://github.com/o/r/pull/1/files#diff-abcR147-R147)'
  [ "$status" -eq 0 ]
  [ "$output" = "tests/test_advisory_offline_mode.bats" ]
}

@test "finding paths(#2269): prose paths, a leading ./ and a sentence-ending period" {
  _paths 'See scripts/foo.sh. Also ./lib/bar.py:12-14 and README.md, but not https://example.com/a/b.sh or v1.2.3.'
  [ "$status" -eq 0 ]
  [ "$output" = "README.md
lib/bar.py
scripts/foo.sh" ]
}

@test "finding paths(#2269): HTML comments and fenced code name no file, and a body with none echoes nothing" {
  _paths 'Check the guard.
<!-- scripts/hidden.sh -->
```
scripts/fenced.sh
```'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  _paths ""
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "touches named file(#2269): the whole path must match" {
  _touches "scripts/foo.sh
docs/x.md" "tests/a.bats
scripts/foo.sh"
  [ "$status" -eq 0 ]
  # A bare file name does not match a file in a directory, nor the reverse.
  _touches "scripts/foo.sh" "foo.sh"
  [ "$status" -eq 1 ]
  _touches "foo.sh" "scripts/foo.sh"
  [ "$status" -eq 1 ]
  # A path is not a pattern.
  _touches "scripts/fooXsh" "scripts/foo.sh"
  [ "$status" -eq 1 ]
  # Nothing named, or an empty diff: no match.
  _touches "scripts/foo.sh" ""
  [ "$status" -eq 1 ]
  _touches "" "scripts/foo.sh"
  [ "$status" -eq 1 ]
}

@test "fixed verdict(#2269): this pass's commit in a file the finding names verifies though it removes no token" {
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-no-token-removed true true
  [ "$status" -eq 0 ]
  [ "$output" = "this-pass-touches-named-file" ]
}

@test "fixed verdict(#2269): a diff that ADDS a token a PERSON names never verifies, even from this pass in a named file" {
  # "Remove `eval` from scripts/x.sh": a commit that adds another `eval` there is
  # the defect again, not a fix.
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-adds-token true true
  [ "$status" -eq 1 ]
  [ "$output" = "content-adds-token" ]
  # Anything but "true" is not a bot.
  local from_bot
  for from_bot in false "" unknown; do
    _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-adds-token true true "$from_bot"
    [ "$status" -eq 1 ]
    [ "$output" = "content-adds-token" ]
  done
}

@test "fixed verdict: a BOT's finding verifies on this pass's commit in a named file though the diff adds a named token" {
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-adds-token true true true
  [ "$status" -eq 0 ]
  [ "$output" = "this-pass-adds-named-token" ]
}

@test "fixed verdict: a BOT's finding still needs this pass, a named file and every earlier check" {
  local row on_head in_base files date pass touches want
  while IFS='|' read -r on_head in_base files date pass touches want; do
    _fixed_verdict "$on_head" "$in_base" "$files" "$date" "2026-10-02T10:00:00Z" content-adds-token "$pass" "$touches" true
    [ "$status" -eq 1 ] || { echo "row for $want verified"; return 1; }
    [ "$output" = "$want" ] || { echo "got <$output>, want <$want>"; return 1; }
  done <<'ROWS'
true|false|1|2026-10-02T12:00:00Z|false|true|content-adds-token
true|false|1|2026-10-02T12:00:00Z|true|false|content-adds-token
false|false|1|2026-10-02T12:00:00Z|true|true|not-on-head
true|true|1|2026-10-02T12:00:00Z|true|true|on-base-branch
true|unknown|1|2026-10-02T12:00:00Z|true|true|base-unknown
true|false|0|2026-10-02T12:00:00Z|true|true|empty-diff
true|false|1||true|true|undated
true|false|1|2026-10-02T09:00:00Z|true|true|predates-finding
ROWS
}

@test "fixed verdict: being a bot's finding changes no other verdict" {
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-no-token-removed true true true
  [ "$output" = "this-pass-touches-named-file" ]
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-no-token-removed false true true
  [ "$status" -eq 1 ]; [ "$output" = "content-no-token-removed" ]
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-removes-token false false true
  [ "$status" -eq 0 ]; [ "$output" = "content-removes-token" ]
}

@test "finding paths(#2269): the forms reviewer bots write a location in" {
  local row body want
  while IFS='|' read -r body want; do
    [ -n "$body" ] || continue
    _paths "$body"
    [ "$status" -eq 0 ]
    [ "$output" = "$want" ] || { echo "body <$body>: got <$output>, want <$want>"; return 1; }
  done <<'ROWS'
In `scripts/foo.sh` the guard is missing.|scripts/foo.sh
See scripts/foo.sh:L12-L14 for the loop.|scripts/foo.sh
See scripts/foo.sh#L12 for the loop.|scripts/foo.sh
(scripts/foo.sh), then stop.|scripts/foo.sh
**scripts/lib/a-b_c.sh**: wrong exit code.|scripts/lib/a-b_c.sh
The file .github/workflows/lint.yml sets no timeout.|.github/workflows/lint.yml
ROWS
}

@test "touches named file(#2269): a commit that renames or deletes the named file touches it" {
  # The commit's own files list both sides of a rename (it is read without rename
  # detection), and a deleted file by its old path.
  _touches "scripts/old.sh
scripts/new.sh" "scripts/old.sh"
  [ "$status" -eq 0 ]
  _touches "scripts/gone.sh" "scripts/gone.sh"
  [ "$status" -eq 0 ]
}

@test "fixed verdict(#2269): an earlier pass's commit, or one outside the named files, keeps the removed-token rule" {
  # Not from this pass (the #1977 introducing commit is one of these).
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-adds-token false true
  [ "$status" -eq 1 ]
  [ "$output" = "content-adds-token" ]
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-no-token-removed false true
  [ "$status" -eq 1 ]
  [ "$output" = "content-no-token-removed" ]
  # From this pass, but in no file the finding names.
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-no-token-removed true false
  [ "$status" -eq 1 ]
  [ "$output" = "content-no-token-removed" ]
  # The two new arguments default to "no".
  _fixed_verdict true false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-no-token-removed
  [ "$status" -eq 1 ]
  [ "$output" = "content-no-token-removed" ]
}

@test "fixed verdict(#2269): the additive case still fails every earlier check" {
  _fixed_verdict false false 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-no-token-removed true true
  [ "$output" = "not-on-head" ]
  _fixed_verdict true true 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-no-token-removed true true
  [ "$output" = "on-base-branch" ]
  _fixed_verdict true unknown 1 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-no-token-removed true true
  [ "$output" = "base-unknown" ]
  _fixed_verdict true false 0 "2026-10-02T12:00:00Z" "2026-10-02T10:00:00Z" content-no-token-removed true true
  [ "$output" = "empty-diff" ]
  _fixed_verdict true false 1 "" "2026-10-02T10:00:00Z" content-no-token-removed true true
  [ "$output" = "undated" ]
  _fixed_verdict true false 1 "2026-10-02T09:00:00Z" "2026-10-02T10:00:00Z" content-no-token-removed true true
  [ "$status" -eq 1 ]
  [ "$output" = "predates-finding" ]
}

@test "#2269 AC3: the PR #2205 CodeAnt comment and the diff of 3e5025bd verify as this pass's additive fix" {
  # The real comment body and the real diff. The fix adds one line and removes
  # neither token the finding names, so the removed-token rule says no…
  local body diff tokens paths
  body=$(cat "$FIXTURES_2269/pr2205-codeant-nitpick.md")
  diff=$(cat "$FIXTURES_2269/pr2205-fix-3e5025bd.diff")
  tokens=$(bash -c "source '$LIB'; cdv_finding_tokens \"\$1\"" _ "$body")
  _diff_verdict "$diff" "$tokens"
  [ "$status" -eq 1 ]
  [ "$output" = "content-no-token-removed" ]
  # …and the commit changes the one file the finding names.
  paths=$(bash -c "source '$LIB'; cdv_finding_paths \"\$1\"" _ "$body")
  [ "$paths" = "tests/test_advisory_offline_mode.bats" ]
  _touches "tests/test_advisory_offline_mode.bats" "$paths"
  [ "$status" -eq 0 ]
  # Made by the pass that answers the finding (16:58Z), it verifies; cited by a
  # later pass, it does not.
  _fixed_verdict true false 1 "2026-10-10T21:34:01Z" "2026-10-10T16:58:23Z" content-no-token-removed true true
  [ "$status" -eq 0 ]
  [ "$output" = "this-pass-touches-named-file" ]
  _fixed_verdict true false 1 "2026-10-10T21:34:01Z" "2026-10-10T16:58:23Z" content-no-token-removed false true
  [ "$status" -eq 1 ]
}

# ── #2521: a rejected reply carries the reason the next pass is told ──────────
_tag() {
  run bash -c "source '$LIB'; cdv_tag_rejected \"\$1\" \"\$2\" \"\$3\"" _ "$1" "$2" "$3"
}

@test "cdv_tag_rejected(#2521): appends one rejection marker naming the comment and the reason" {
  _tag $'Fixed.\n<!-- dev-lead:comment-disposition id=IC_A disposition=fixed sha=c293899b7406de4dc221b3ae14ba2a4a98a5d285 -->' \
    IC_A "fixed-unverified:content-no-token-removed"
  [ "$status" -eq 0 ]
  [[ "$output" == $'Fixed.\n<!-- dev-lead:comment-disposition id=IC_A disposition=fixed sha=c293899b7406de4dc221b3ae14ba2a4a98a5d285 -->\n\n<!-- dev-lead:disposition-rejected id=IC_A reason=fixed-unverified:content-no-token-removed -->' ]]
}

@test "cdv_tag_rejected(#2521): a body already tagged for that comment with that reason is left unchanged" {
  local body=$'No finding.\n\n<!-- dev-lead:disposition-rejected id=IC_A reason=no-evidence -->'
  _tag "$body" IC_A "no-evidence"
  [ "$status" -eq 0 ]
  [ "$output" = "$body" ]
}

@test "cdv_tag_rejected(#2521): an earlier marker for that comment with another reason is replaced, not kept" {
  _tag $'No finding.\n\n<!-- dev-lead:disposition-rejected id=IC_A+b= reason=no-evidence -->' "IC_A+b=" "informational-on-findings"
  [ "$status" -eq 0 ]
  [ "$output" = $'No finding.\n\n<!-- dev-lead:disposition-rejected id=IC_A+b= reason=informational-on-findings -->' ]
}

@test "cdv_tag_rejected(#2521): a marker for another comment, or a quoted partial prefix, is left as text" {
  _tag $'See <!-- dev-lead:disposition-rejected id=IC_A \n<!-- dev-lead:disposition-rejected id=IC_B reason=no-evidence -->' IC_A "no-evidence"
  [ "$status" -eq 0 ]
  [[ "$output" == *'See <!-- dev-lead:disposition-rejected id=IC_A '* ]]
  [[ "$output" == *'<!-- dev-lead:disposition-rejected id=IC_B reason=no-evidence -->'* ]]
  [[ "$output" == *$'\n\n<!-- dev-lead:disposition-rejected id=IC_A reason=no-evidence -->' ]]
}

@test "cdv_tag_rejected(#2521): a malformed id or reason writes nothing" {
  _tag "body" 'IC A' "no-evidence"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  _tag "body" IC_A 'no evidence -->'
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  _tag "body" IC_A ""
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

# ── #2529: an `answered` after a rejected `fixed` must quote code at the head ──
# The reader stands in for the PR head: FILE_<n> holds a path and its content.
# A path it does not know is missing at the head (rc 1).
_answered_verdict() {
  run bash -c "
    source '$LIB'
    head_file() {
      case \"\$1\" in
        scripts/guard.sh) printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail' '' 'check_input() {' '  [[ -n \"\${1:-}\" ]] || return 1' '  printf \"%s\" \"\$1\" | jq -e . >/dev/null' '}' ;;
        docs/notes.md) printf '%s\n' '# Notes' 'Nothing here.' ;;
        *) return 1 ;;
      esac
    }
    cdv_answered_verdict \"\$1\" head_file" _ "$1"
}

@test "cdv_answer_citations(#2529): lists each path:line once, outside the marker and URLs" {
  run bash -c "source '$LIB'; cdv_answer_citations \"\$1\"" _ $'See `scripts/guard.sh:5` and ./scripts/guard.sh:5, also README.md:2.\nhttps://example.com/a/b.sh:9\n<!-- dev-lead:comment-disposition id=IC_A disposition=answered -->'
  [ "$status" -eq 0 ]
  [ "$output" = $'README.md\t2\nscripts/guard.sh\t5' ]
}

@test "cdv_answer_citations(#2529): root-level dotfiles and extensionless names are citations" {
  run bash -c "source '$LIB'; cdv_answer_citations \"\$1\"" _ $'See .gitignore:3 and Makefile:2.'
  [ "$status" -eq 0 ]
  [ "$output" = $'.gitignore\t3\nMakefile\t2' ]
}

@test "cdv_answer_citations(#2529): a path with a .. segment, or no line, is not a citation" {
  run bash -c "source '$LIB'; cdv_answer_citations \"\$1\"" _ $'See ../etc/passwd.txt:1 and scripts/guard.sh with no line.'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "cdv_answered_verdict(#2529): a fenced excerpt present in the cited file verifies, whitespace trimmed" {
  _answered_verdict $'The guard already exists at `scripts/guard.sh:5`:\n\n```bash\ncheck_input() {\n      [[ -n "${1:-}" ]] || return 1\n```\n\n<!-- dev-lead:comment-disposition id=IC_A disposition=answered -->'
  [ "$status" -eq 0 ]
  [ "$output" = "quoted-at-head" ]
}

@test "cdv_answered_verdict(#2529): quoting the cited line inline verifies" {
  _answered_verdict $'Line scripts/guard.sh:6 reads `printf "%s" "$1" | jq -e . >/dev/null`, which rejects bad JSON.\n<!-- dev-lead:comment-disposition id=IC_A disposition=answered -->'
  [ "$status" -eq 0 ]
  [ "$output" = "quoted-at-head" ]
}

@test "cdv_answered_verdict(#2529): a markdown-linked or parenthesized citation verifies like a bare one" {
  _answered_verdict $'See [scripts/guard.sh:6](https://example.com/x): `printf "%s" "$1" | jq -e . >/dev/null`\n<!-- dev-lead:comment-disposition id=IC_A disposition=answered -->'
  [ "$status" -eq 0 ]
  [ "$output" = "quoted-at-head" ]
  _answered_verdict $'See (scripts/guard.sh:6): `printf "%s" "$1" | jq -e . >/dev/null`\n<!-- dev-lead:comment-disposition id=IC_A disposition=answered -->'
  [ "$status" -eq 0 ]
  [ "$output" = "quoted-at-head" ]
}

@test "cdv_answered_verdict(#2529): a quote that only contains the cited line as a substring is rejected" {
  _answered_verdict $'scripts/guard.sh:6 has `if true; then printf "%s" "$1" | jq -e . >/dev/null`\n<!-- dev-lead:comment-disposition id=IC_A disposition=answered -->'
  [ "$status" -eq 1 ]
  [ "$output" = "excerpt-not-at-head" ]
}

@test "cdv_answered_verdict(#2529): a fenced excerpt wrapping a real line in a fabricated guard is rejected" {
  _answered_verdict $'scripts/guard.sh:6 is guarded:\n\n```bash\nif [[ -n "$x" ]]; then\n  printf "%s" "$1" | jq -e . >/dev/null\nfi\n```\n<!-- dev-lead:comment-disposition id=IC_A disposition=answered -->'
  [ "$status" -eq 1 ]
  [ "$output" = "excerpt-not-at-head" ]
}

@test "cdv_answered_verdict(#2529): a tilde-fenced excerpt wrapping a real line in a fabricated guard is rejected" {
  _answered_verdict $'scripts/guard.sh:6 is guarded:\n\n~~~bash\nif [[ -n "$x" ]]; then\n  printf "%s" "$1" | jq -e . >/dev/null\nfi\n~~~\n<!-- dev-lead:comment-disposition id=IC_A disposition=answered -->'
  [ "$status" -eq 1 ]
  [ "$output" = "excerpt-not-at-head" ]
}

@test "cdv_answered_verdict(#2529): a tilde-fenced excerpt present in the cited file verifies" {
  _answered_verdict $'The guard already exists at `scripts/guard.sh:5`:\n\n~~~bash\ncheck_input() {\n      [[ -n "${1:-}" ]] || return 1\n~~~\n\n<!-- dev-lead:comment-disposition id=IC_A disposition=answered -->'
  [ "$status" -eq 0 ]
  [ "$output" = "quoted-at-head" ]
}

@test "cdv_answered_verdict(#2529): a cited line quoted only inside an HTML comment is rejected" {
  _answered_verdict $'scripts/guard.sh:6 handles it.\n<!-- printf "%s" "$1" | jq -e . >/dev/null -->\n<!-- dev-lead:comment-disposition id=IC_A disposition=answered -->'
  [ "$status" -eq 1 ]
  [ "$output" = "excerpt-not-at-head" ]
}

@test "cdv_answered_verdict(#2529): an excerpt absent from the cited file is rejected" {
  _answered_verdict $'Fixed at scripts/guard.sh:5:\n\n```bash\n[[ "$1" =~ ^[0-9]+$ ]] || exit 2\n```\n<!-- dev-lead:comment-disposition id=IC_A disposition=answered -->'
  [ "$status" -eq 1 ]
  [ "$output" = "excerpt-not-at-head" ]
}

@test "cdv_answered_verdict(#2529): an excerpt found only in another, uncited file is rejected" {
  _answered_verdict $'See docs/notes.md:1:\n\n```\ncheck_input() {\n  [[ -n "${1:-}" ]] || return 1\n```\n<!-- dev-lead:comment-disposition id=IC_A disposition=answered -->'
  [ "$status" -eq 1 ]
  [ "$output" = "excerpt-not-at-head" ]
}

@test "cdv_answered_verdict(#2529): a citation of a path missing at the head is rejected" {
  _answered_verdict $'See scripts/gone.sh:5:\n\n```\ncheck_input() {\n```\n<!-- dev-lead:comment-disposition id=IC_A disposition=answered -->'
  [ "$status" -eq 1 ]
  [ "$output" = "path-missing" ]
}

@test "cdv_answered_verdict(#2529): an answer citing no path:line is rejected" {
  _answered_verdict $'The code handles it:\n\n```\ncheck_input() {\n```\n<!-- dev-lead:comment-disposition id=IC_A disposition=answered -->'
  [ "$status" -eq 1 ]
  [ "$output" = "no-citation" ]
}

@test "cdv_answered_verdict(#2529): a trivial excerpt (a lone brace) never verifies" {
  _answered_verdict $'See scripts/guard.sh:7:\n\n```\n}\n```\n<!-- dev-lead:comment-disposition id=IC_A disposition=answered -->'
  [ "$status" -eq 1 ]
  [ "$output" = "excerpt-not-at-head" ]
}

@test "cdv_answer_citations(#2529): bracketed and parenthesized path segments are citations, .. still is not" {
  run bash -c "source '$LIB'; cdv_answer_citations \"\$1\"" _ $'See app/[id]/page.tsx:7 and app/(dash)/x.tsx:2, but not ../x/y.ts:1.'
  [ "$status" -eq 0 ]
  [ "$output" = $'app/(dash)/x.tsx\t2\napp/[id]/page.tsx\t7' ]
}
