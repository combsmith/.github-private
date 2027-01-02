#!/usr/bin/env bash
# Maintainer issue-comment gate (issues #1290, #1813)
#
# A maintainer finding posted as a PR *issue comment* — what `gh pr comment` and
# the GitHub main comment box produce — creates NO review thread. So unlike an
# inline review comment it:
#   1. does not trip `required_review_thread_resolution` → does not block merge, and
#   2. is never enumerated by dev-lead's fix-reviews prompt (it walks reviewThreads),
# and pr-review approves → the PR auto-merges with the defect intact. The same
# words, posted two ways, have opposite force; the easy path (`gh pr comment`) is
# the silent one.
#
# This gate closes the "does not block" half at the pr-review approval boundary.
#
# #1813 REDESIGN — "addressed" means a VERIFIED DISPOSITION, not a timestamp.
#   The original gate (#1290) judged a comment addressed by comparing timestamps:
#   a push at/after the comment cleared it. That was wrong twice over:
#     • it depended on the head-push timestamp, which GitHub now always returns
#       as null, so the gate failed closed on every open PR (the #1813 outage); and
#     • a push is only a proxy — it says nothing about whether a comment's finding
#       was read, checked, and acted on.
#   The redesign removes the push-timestamp model entirely. dev-lead
#   researches each undispositioned comment and posts exactly one evidence-backed
#   reply carrying `<!-- dev-lead:comment-disposition id=<id> disposition=<...> -->`;
#   the harness verifies that disposition and then minimizes the ORIGINAL comment
#   with classifier RESOLVED (GraphQL minimizeComment). This gate treats a
#   RESOLVED-minimized comment as addressed and withholds approval while ANY
#   non-agent issue comment lacks that signal.
#
#   Scope: every PR issue comment, from human maintainers and bots alike
#   (codeant-ai, qodo-code-review, and so on), EXCEPT the exemption set recorded
#   in ADR-0012 (#2209), which narrows #1813's "every PR issue comment":
#     • our bot login;
#     • from an OWNER/MEMBER/COLLABORATOR only (#1921): a body carrying one of our
#       registered automation markers — our own disposition/ack/note replies (so
#       the agent never has to answer itself) and the
#       `<!-- auto-rebase-conflict: ... -->` sentinel (the conflict already
#       blocks the merge, so counting the comment gates it twice). From any other
#       author the marker does nothing, so a pasted marker cannot hide a finding;
#     • from an OWNER/MEMBER/COLLABORATOR only: a review request, matched on the
#       whole trimmed body (`@<bot user>`, optionally `please review` with an
#       optional `.`/`!`, optionally the Claude Code footer) and nothing looser;
#     • from an OWNER/MEMBER/COLLABORATOR only: the explicit opt-out marker
#       `<!-- maintainer:not-a-finding -->`;
#     • a registered clean info-status bot comment (#1918), from a GitHub App
#       author (`author.__typename` "Bot") only;
#     • a Codex or CodeRabbit summary whose own structured state reports no
#       finding (_MAINTAINER_GATE_NO_FINDING_JQ_DEFS), from a GitHub App author only.
#   No author is exempt by login alone: don-petry is also the account dev-lead and
#   the personas post from (ADR-0008). A steering comment stays in scope unless
#   the maintainer opts it out. The definition is _MAINTAINER_GATE_SCOPE_JQ_DEFS,
#   shared with dev-lead's candidate filter (maintainer_gate_open_comment_ids).
#
# It FAILS CLOSED: an inability to evaluate the snapshot must block, and is
# reported DISTINCTLY (return 2 → a distinct verdict reason) so an undeterminable
# gate state can never recur disguised as a legitimate hold (#1813 AC8).
#
# check_maintainer_comments <pr_snapshot_json> [bot_user]
#   <pr_snapshot_json> — output of `gh pr view --json comments,...`; each comment
#                        must carry {author.login, authorAssociation, body,
#                        isMinimized, minimizedReason}.
#   [bot_user]         — the agent's own login (default donpetry-bot)
# Returns:
#   0 = every non-agent issue comment is minimized RESOLVED (or none exist)
#   1 = at least one non-agent issue comment lacks a verified disposition → block
#   2 = the snapshot could not be evaluated (malformed) → fail closed → block
#
# The check is pure: it makes no `gh`/network calls and reuses the snapshot the
# caller already fetched, so it adds no API round-trip and is trivially testable.
# maintainer_gate_head_committer_date() is a thin `gh` helper retained for the
# sibling review-thread gate's push-time needs; it uses committer.date and reads
# NO push-timestamp field (#1813 AC1 / matching advisory-review-gate.sh, #577).

set -euo pipefail

# Regex (case-sensitive) matching the HTML markers our own automation stamps into
# comment bodies — pr-review reviews/acks (`<!-- pr-review-agent ... -->`,
# `<!-- persona:pr-review -->`), the pr-review re-review claim marker
# (`<!-- pr-review-claim ... -->`, issue #1589), dev-lead notes AND dev-lead
# comment-dispositions (`<!-- dev-lead ... -->` / `<!-- dev-lead:comment-disposition ... -->`),
# and the dependency-advisory pass (`<!-- dependency-advisory -->`). A comment
# carrying any of these is one of ours, never a finding we must disposition.
# This marker-based exclusion is essential because these workflows post as the
# human owner (`don-petry`) — the same account a human maintainer would use — so
# login alone cannot separate the agent's comments from a person's. It is also
# the loop-safety guard (#860 / #1813 AC7): our own disposition reply carries the
# `dev-lead` marker, so it is never itself counted as a comment needing a response.
# `maintainer-resolve` is the marker on the reply maintainer-resolve-comment.sh
# posts when it dispositions a registered reviewer bot's comment (#1918) — that
# reply must not itself become a fresh undispositioned blocker.
# `auto-rebase-conflict:` is the auto-rebase sentinel (#2209). A conflict already
# blocks the merge, so the comment reporting it is not a second blocker.
# The gate honours these markers only from a trusted author association
# (agent_marked in _MAINTAINER_GATE_SCOPE_JQ_DEFS, #1921). Our own bot login is
# exempt by login, without any marker.
readonly _MAINTAINER_GATE_AGENT_MARKERS='<!-- (pr-review-agent|pr-review-claim|persona:|dev-lead|dependency-advisory|maintainer-resolve|auto-rebase-conflict:)[^>]*-->'

# The gate's scope (#2209, ADR-0012) as jq definitions, shared by
# check_maintainer_comments and maintainer_gate_open_comment_ids so the gate and
# dev-lead's candidate filter cannot disagree. The caller binds $botuser and
# $markers (_MAINTAINER_GATE_AGENT_MARKERS).
#   trusted_author — authorAssociation is OWNER, MEMBER or COLLABORATOR. A missing
#                    association is untrusted, so neither exemption below applies
#                    and the comment blocks (fail closed).
#   review_request — from a trusted author, the WHOLE trimmed body is the bot
#                    mention, optionally `please review` (case-insensitive, with an
#                    optional final `.`/`!`), optionally the Claude Code footer.
#                    Anchored at both ends: any other text keeps it in scope.
#   opted_out      — from a trusted author, the body carries
#                    `<!-- maintainer:not-a-finding -->`.
#   agent_marked   — from a trusted author, the body carries a registered
#                    automation marker ($markers). The marker alone is not enough
#                    (#1921): the repo is public, so anyone can paste one into a
#                    comment. Our automation posts as don-petry (an OWNER/MEMBER)
#                    or as our bot login (exempt by login), so requiring trust
#                    costs it nothing. This matches the rule dev-lead-intent.sh
#                    applies to the rebase sentinel. A missing association is
#                    untrusted, so a marker without one blocks (fail closed).
#   in_gate_scope  — not our bot login, and none of the three exemptions above.
readonly _MAINTAINER_GATE_SCOPE_JQ_DEFS='
  def gate_bot_bare: ($botuser | if endswith("[bot]") then .[0:-5] else . end);
  def trusted_author:
    ((.authorAssociation // "") | tostring | ascii_upcase) as $a
    | ["OWNER", "MEMBER", "COLLABORATOR"] | index($a) != null;
  def review_request:
    trusted_author
    and ((.body // "") | tostring | gsub("\\A\\s+|\\s+\\z"; "")
         | test("\\A@(?i:" + (gate_bot_bare | gsub("(?<c>[^A-Za-z0-9_-])"; "\\\(.c)")) + ")"
                + "(?:\\s+(?i:please\\s+review)[.!]?)?"
                + "(?:\\s+---[ \\t]*\\r?\\n\\s*_Generated by \\[Claude Code\\]\\([^()\\s]+\\)_)?\\z"));
  def opted_out:
    trusted_author
    and ((.body // "") | tostring | contains("<!-- maintainer:not-a-finding -->"));
  def agent_marked:
    trusted_author
    and ((.body // "") | tostring | test($markers));
  def in_gate_scope:
    (.author?.login // "" | tostring) as $l
    | ($l != $botuser and $l != gate_bot_bare)
      and (agent_marked | not)
      and (review_request | not)
      and (opted_out | not);
'

# The known-clean info-status classifier (#1918) as a jq definition, shared by
# check_maintainer_comments and maintainer_gate_open_comment_ids so the gate and
# dev-lead's candidate filter cannot disagree. The caller binds $infopatterns
# (_maintainer_gate_info_patterns_json) and $findre (_maintainer_gate_finding_re).
#   info_status_clear — ALL of: the author is a GitHub App bot
#                    (author.__typename "Bot"); its login, with any [bot] suffix
#                    stripped, has a registered info_status_pattern; the body
#                    matches that pattern; and the body carries no finding-bearing
#                    section (#2008). The login alone is not enough: an ordinary
#                    User account can hold a registered bot's bare login (a User
#                    named `sonarqubecloud` exists), so the same text from it must
#                    still block. A missing __typename is not "Bot" (fail closed).
readonly _MAINTAINER_GATE_INFO_JQ_DEFS='
  def info_status_clear:
    ((.author?.__typename // "") == "Bot")
    and ((.author?.login // "" | tostring | if endswith("[bot]") then .[0:-5] else . end) as $lbare
         | ($infopatterns[$lbare] // null) as $p
         | ((.body // "") | tostring) as $b
         | ($p != null)
           and (($b | test($findre)) | not)
           and ($b | test($p)));
'

# The superseded CI-analysis classifier (#2537) as a jq definition, shared by
# check_maintainer_comments and maintainer_gate_open_comment_ids. The CI Failure
# Analyst posts one `## CI Failure` comment per failing head, as github-actions,
# opening with `<!-- ci-analyst sha=<head sha> -->`. It reports on that commit
# only. No reviewer-bot retry answers it and maintainer-resolve-comment.sh
# refuses it, so before this rule one such comment held approval for good. The
# caller passes $headsha, the PR head (40 hex), or "" when it is not known.
#   stale_ci_analysis($headsha) — ALL of: the author is the GitHub Actions app
#                    (author.__typename "Bot", bare login `github-actions`; only
#                    a workflow in the repo posts as it, and a User account
#                    holding the login is not a Bot); the body OPENS with the
#                    marker, carrying a 40-hex sha; $headsha is 40 hex; and the
#                    two differ. An analysis of the current head stays in scope:
#                    it describes a failure that is still there. An unknown head
#                    or a missing __typename clears nothing (fail closed).
#   The head is the one the caller's snapshot was taken at. An analysis posted
#   for a NEWER head after that snapshot reads as superseded until the next
#   snapshot. That window is accepted: an approval is bound to the commit it
#   reviewed, and the required checks at the head still block the merge.
#   Every caller's comment nodes need author.__typename; a snapshot without it
#   makes the rule never fire, which is the old behaviour.
readonly _MAINTAINER_GATE_CI_ANALYST_JQ_DEFS='
  def stale_ci_analysis($headsha):
    ((.author?.__typename // "") == "Bot")
    and ((.author?.login // "" | tostring | if endswith("[bot]") then .[0:-5] else . end) == "github-actions")
    and (($headsha // "") | tostring | test("^[0-9a-f]{40}$"))
    # A body without the marker captures nothing: read that as "", never as an
    # empty stream, which would drop the comment from the gate.
    and (([ (.body // "") | tostring
            | capture("\\A<!-- ci-analyst sha=(?<s>[0-9a-f]{40}) -->") | .s ] | first // "") as $s
         | $s != "" and $s != $headsha);
'

# The no-finding summary classifier as jq definitions. Codex and CodeRabbit each
# keep ONE summary comment per PR and edit it on every push. Under #2008 each edit
# needs a fresh dev-lead disposition, and on a `dev-lead:hands-off` PR dev-lead
# posts none, so pr-review approved and then dismissed its own approval (combsmith/
# .github-private PRs 2456 and 2467). A summary whose bot reports, in its own
# structured state, that the review found nothing needs no disposition. The match
# is on that state, never on prose. The caller binds $findre
# (_maintainer_gate_finding_re).
#   codex_no_finding     — the body opens with Codex's summary marker and carries
#                    exactly one `codex-review-state:v1` JSON; that JSON says the
#                    code review is `completed` with has_any_findings and
#                    has_unresolved_findings both `false` for a 40-hex commit_sha,
#                    and a security_review object carrying all four fields that
#                    either never ran (every field null) or completed the same way
#                    for that same commit. Any other state (failed, in progress,
#                    findings, a null, partial or other-commit security review,
#                    unparseable) is not cleared. has_any_findings stays true for the
#                    life of the PR once Codex has raised anything, so `true` also
#                    clears when has_unresolved_findings is `false` AND the harness
#                    recorded codexThreadsClear: no Codex review thread is open
#                    (maintainer_gate_mark_codex_threads, #3100). Without that
#                    field it blocks (fail closed).
#   coderabbit_no_finding — the body opens with CodeRabbit's summary marker (after
#                    its optional `coderabbit-ai-generated:v1` marker) and
#                    carries exactly one `final_review_risk_label` field reading
#                    Merge Risk "⚪ Minimal" or "Minimal" (CodeRabbit dropped
#                    the symbol, #3245; a "Low" rating comes with follow-ups,
#                    so it is not cleared in either form), exactly one
#                    `final_review_risk_coverage` JSON with kind "reviewed", and
#                    pre-merge check badges that are all "passed" (at least one).
#   no_finding_summary   — ALL of: a GitHub App author (author.__typename "Bot",
#                    as info_status_clear requires); its bare login is the bot the
#                    recognizer belongs to; the recognizer matches; and the body
#                    carries no finding-bearing section (#2008). A missing
#                    __typename is not "Bot" (fail closed).
readonly _MAINTAINER_GATE_NO_FINDING_JQ_DEFS='
  def nf_sha: (type == "string") and test("^[0-9a-f]{40}$");
  def nf_json($re):
    (first(capture($re) | .j) // null)
    | if . == null then null else (try fromjson catch null) end;
  def codex_state:
    ((.body // "") | tostring) as $b
    | if ([$b | scan("codex-review-state")] | length) == 1
      then ($b | nf_json("\\A<!-- codex-pull-request-review-summary -->\\s*<!-- codex-review-state:v1 (?<j>\\{[^\\n]*\\}) -->"))
      else null end
    | if type == "object" and ((.code_review // null) | type) == "object" then . else null end;
  def codex_no_finding:
    (.codexThreadsClear == true) as $threads_clear
    | (codex_state as $s
        | $s != null
          and $s.code_review.status == "completed"
          and ($s.code_review.has_any_findings == false
               or ($s.code_review.has_any_findings == true and $threads_clear))
          and $s.code_review.has_unresolved_findings == false
          and ($s.code_review.commit_sha | nf_sha)
          and ($s.code_review.commit_sha as $sha
               | ($s.security_review // null) as $r
               | (($r | type) == "object")
                 and ($r | has("status") and has("has_any_findings")
                           and has("has_unresolved_findings") and has("commit_sha"))
                 and (([$r.status, $r.has_any_findings, $r.has_unresolved_findings, $r.commit_sha]
                       | all(. == null))
                      or ($r.status == "completed"
                          and $r.has_any_findings == false
                          and $r.has_unresolved_findings == false
                          and $r.commit_sha == $sha))));
  def coderabbit_no_finding:
    ((.body // "") | tostring) as $b
    | ($b | test("\\A(?:<!-- coderabbit-ai-generated:v1 -->\\s*)?<!-- This is an auto-generated comment: summarize by coderabbit\\.ai -->"))
      and ([$b | scan("final_review_risk_label")] | length) == 1
      and ($b | test("<!-- final_review_risk_label\\r?\\n\\*\\*Merge Risk:\\*\\* \\*\\*(?:⚪ )?Minimal\\*\\* · up to `[0-9a-f]{5,40}`\\r?\\n-->"))
      and ([$b | scan("final_review_risk_coverage")] | length) == 1
      and ($b | nf_json("<!-- final_review_risk_coverage:(?<j>\\{[^\\n]*\\}) -->")
           | (type == "object") and .kind == "reviewed"
             and (.sourceCommitId | nf_sha) and (.coveredCommitId | nf_sha))
      and ([$b | scan("pre-merge-checks-(?:counter-)?([a-z]+)[-.]") | .[0]] | unique) == ["passed"];
  def no_finding_summary:
    ((.author?.__typename // "") == "Bot")
    and (((.body // "") | tostring | test($findre)) | not)
    and ((.author?.login // "" | tostring | if endswith("[bot]") then .[0:-5] else . end) as $l
         | ($l == "chatgpt-codex-connector" and codex_no_finding)
           or ($l == "coderabbitai" and coderabbit_no_finding));
'

# This library's own directory, resolved ONCE at source time. dev-lead-fix-reviews.sh
# is run by a relative path (`bash .dev-lead/scripts/...`) and later cds into the
# PR worktree, so a function resolving BASH_SOURCE at call time gets a path that
# no longer exists and every registry read fails closed (#2208, as #2152).
_MAINTAINER_GATE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null && pwd)"
readonly _MAINTAINER_GATE_LIB_DIR

# log_info <message>
#   Log an informational message to stderr with the maintainer-gate prefix.
log_info() {
  echo "[maintainer-gate] $*" >&2
}

# _maintainer_gate_info_patterns_json
#   Echo a JSON object mapping each reviewer-source login to its known clean
#   *informational* status-comment pattern (#1918), read from the reviewer-source
#   registry (scripts/lib/reviewer-sources.tsv, column info_status_pattern). A
#   comment authored by such a login whose body matches the pattern is a clean
#   status report (e.g. SonarCloud's "Quality Gate passed") that carries no finding.
#   FAILS OPEN TO "{}" — an unreadable registry yields an empty map, so the gate
#   degrades to blocking EVERY undispositioned bot comment (fail closed on the gate
#   verdict: an info comment we can't classify simply stays a blocker), never to
#   clearing something it cannot classify.
_maintainer_gate_info_patterns_json() {
  local lib_dir="$_MAINTAINER_GATE_LIB_DIR" patterns status
  if [[ ! -f "$lib_dir/reviewer-sources.sh" ]]; then
    printf '%s' '{}'
    return 0
  fi
  # Source in a subshell so the registry helper's vars/functions never leak into
  # the gate's caller; capture only the login\tpattern lines. Assign the command
  # substitution and capture its status separately (with set -e disabled) rather
  # than in a `|| { … }` list, so a failure inside the subshell cannot be swallowed
  # by set -e in a conditional context.
  set +e
  patterns="$(
    # shellcheck source=reviewer-sources.sh
    source "$lib_dir/reviewer-sources.sh" 2>/dev/null \
      && reviewer_sources_info_status_patterns 2>/dev/null
  )"
  status=$?
  set -e
  if [[ $status -ne 0 ]]; then
    printf '%s' '{}'
    return 0
  fi
  [[ -n "$patterns" ]] || { printf '%s' '{}'; return 0; }
  printf '%s\n' "$patterns" \
    | jq -R -s 'split("\n") | map(select(length > 0) | split("\t"))
                | map(select(length == 2) | {(.[0]): .[1]}) | add // {}' 2>/dev/null \
    || printf '%s' '{}'
}

# _maintainer_gate_registry_value <function>
#   Echo the output of a reviewer-sources.sh accessor, sourced in a subshell so the
#   registry helper never leaks into the gate's caller. Returns 1 (echoing nothing)
#   when the registry cannot be read. Each caller picks its own fail-closed default.
_maintainer_gate_registry_value() {
  local fn="${1:-}" lib_dir="$_MAINTAINER_GATE_LIB_DIR" out status
  [[ -n "$fn" && -f "$lib_dir/reviewer-sources.sh" ]] || return 1
  set +e
  out="$(
    # shellcheck source=reviewer-sources.sh
    source "$lib_dir/reviewer-sources.sh" 2>/dev/null && "$fn" 2>/dev/null
  )"
  status=$?
  set -e
  [[ $status -eq 0 && -n "$out" ]] || return 1
  printf '%s' "$out"
}

# _maintainer_gate_finding_re
#   The registry's finding-bearing-section regex (#2008). FAILS CLOSED to a regex
#   that matches EVERY body when the registry is unreadable. Then no
#   info_status_pattern can clear a comment, and no `informational` disposition can
#   cover one.
_maintainer_gate_finding_re() {
  _maintainer_gate_registry_value reviewer_sources_finding_section_pattern \
    || printf '%s' '[\s\S]'
}

# _maintainer_gate_registered_logins_json
#   JSON array of every registered reviewer-source login, or `null` when the
#   registry is unreadable. The edit re-open check (#2008) applies to registered
#   bots. Given `null`, it applies to EVERY RESOLVED comment (fail closed).
_maintainer_gate_registered_logins_json() {
  local logins
  if ! logins="$(_maintainer_gate_registry_value reviewer_sources_logins)"; then
    printf '%s' 'null'
    return 0
  fi
  printf '%s\n' "$logins" | jq -R -s 'split("\n") | map(select(length > 0))' 2>/dev/null \
    || printf '%s' 'null'
}

# Shared jq definitions for the disposition-coverage check (#2008). They are used
# by the gate and by maintainer_gate_stale_dispositions (the dev-lead-retry.sh
# sweep), so both read "covered" the same way. The caller binds $botuser.
#   iso           — a well-formed ISO-8601 UTC timestamp (second precision).
#   trusted_reply — authored by our bot account or by a repo OWNER/MEMBER/
#                   COLLABORATOR, and explicitly NOT minimized. A missing
#                   isMinimized fails closed, and a superseded reply minimized
#                   OUTDATED stops counting. A marker from a drive-by account
#                   never covers an edit.
#   covers($cid)  — the {createdAt, kind} this reply asserts for comment $cid,
#                   or empty. kind is the dev-lead disposition word, or
#                   "maintainer-resolve" for the maintainer escape hatch's reply
#                   (which pins id=<node>). A reply carrying more than one
#                   dev-lead disposition marker is malformed and covers nothing,
#                   matching cdv_parse_disposition. latest_cover breaks a
#                   createdAt tie in favour of `informational`, so a reply that
#                   also carries a maintainer-resolve marker cannot mask it.
#   resolved_verdict($all; $findre) — for a comment minimized RESOLVED: "block"
#                   when it was edited and no covering disposition exists, when it
#                   was edited strictly after its latest one, or when that one is
#                   `informational` but the body is finding-bearing, or when it
#                   has no covering disposition at all and the body is
#                   finding-bearing; "unreadable"
#                   when its edit time cannot be read; else "clear".
#   edit_state    — the comment's last-edit time; "never" when the comment was
#                   never edited; "unreadable" when the edit time cannot be read.
#                   It reads lastEditedAt and nothing else. updatedAt is never a
#                   proxy, because it moves on non-edit mutations: minimizing the
#                   comment would make every disposition look stale. gh pr view's
#                   includesCreatedEdit=false proves "never edited" when
#                   lastEditedAt was not fetched.
readonly _MAINTAINER_GATE_DISP_JQ_DEFS='
  def iso: test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$");
  def bot_stripped: ($botuser | if endswith("[bot]") then .[0:-5] else . end);
  def trusted_reply:
    (.isMinimized == false)
    and ((.createdAt // "") | tostring | iso)
    and (
      ((.author?.login // "") as $l | $l == $botuser or $l == bot_stripped)
      or (((.authorAssociation // "") | tostring | ascii_upcase) as $a
          | ["OWNER", "MEMBER", "COLLABORATOR"] | index($a) != null)
    );
  def attr($k): (" " + .) | (capture("\\s" + $k + "=(?<v>[^\\s]+)") | .v) // "";
  def covers($cid):
    (.body // "" | tostring) as $b
    | .createdAt as $c
    | ([$b | scan("<!-- dev-lead:comment-disposition ([^>]*?) -->") | .[0]]) as $dl
    | ([$b | scan("<!-- maintainer-resolve ([^>]*?) -->") | .[0]]) as $mr
    | ( if ($dl | length) == 1 and ($dl[0] | attr("id")) == $cid
        then ($dl[0] | attr("disposition")) as $k
          | if (["fixed","answered","invalid","out-of-scope","informational"] | index($k)) != null
               and ($k != "fixed" or (($dl[0] | attr("sha")) | test("^[0-9a-f]{40}$")))
               and ($k != "out-of-scope" or (($dl[0] | attr("ref")) != ""))
            then {createdAt: $c, kind: $k} else empty end
        else empty end ),
      ( $mr[] | select(attr("id") == $cid) | {createdAt: $c, kind: "maintainer-resolve"} );
  def latest_cover($all; $cid):
    [ $all[] | objects | select(trusted_reply) | covers($cid) ]
    | sort_by([.createdAt, (if .kind == "informational" then 1 else 0 end)]) | last;
  def edit_state:
    if has("lastEditedAt") then
      (if .lastEditedAt == null then "never"
       elif (.lastEditedAt | tostring | iso) then .lastEditedAt
       else "unreadable" end)
    elif .includesCreatedEdit == false then "never"
    else "unreadable" end;
  def resolved_verdict($all; $findre):
    edit_state as $e
    | latest_cover($all; (.id // "" | tostring)) as $cov
    | if $e == "unreadable" then "unreadable"
      elif $e != "never" and ($cov == null or $e > $cov.createdAt) then "block"
      elif ($cov == null or $cov.kind == "informational")
           and ((.body // "") | tostring | test($findre)) then "block"
      else "clear" end;
'

# log_warn <message>
#   Log a warning message to stderr with the maintainer-gate prefix.
log_warn() {
  echo "[maintainer-gate] WARNING: $*" >&2
}

# maintainer_gate_mark_codex_threads <owner/repo> <pr_number> <comments_array_json>
#   Echo the comments with `codexThreadsClear: true` on each Codex summary whose
#   completed review has findings but none unresolved, when no Codex review thread
#   is open on the PR (#3100). codex_no_finding needs that field to clear such a
#   summary. Every caller that evaluates comments applies this to the nodes it
#   fetched, so the gate, the retry sweep and the resolver agree.
#   Reads the threads only when a comment is in that state. FAILS CLOSED: when the
#   threads cannot be read, or an open thread is Codex's or has no readable author,
#   the comments are echoed unchanged and the summary still blocks. Always returns 0.
maintainer_gate_mark_codex_threads() {
  local repo="${1:-}" pr="${2:-}" comments="${3:-}" threads marked
  local codex_resolved='
    def codex_resolved:
      ((.author?.__typename // "") == "Bot")
      and ((.author?.login // "" | tostring | sub("\\[bot\\]$"; "")) == "chatgpt-codex-connector")
      and (codex_state | . != null and .code_review.status == "completed"
           and .code_review.has_any_findings == true
           and .code_review.has_unresolved_findings == false);'
  if ! printf '%s' "$comments" | jq -e "$_MAINTAINER_GATE_NO_FINDING_JQ_DEFS$codex_resolved"'
         any(.[] | objects; codex_resolved)' >/dev/null 2>&1; then
    printf '%s' "$comments"
    return 0
  fi
  # Sourced in a subshell so the fetch helper never leaks into the gate's caller.
  if ! threads="$(
         # shellcheck source=open-review-threads.sh
         source "${_MAINTAINER_GATE_LIB_DIR:-.}/open-review-threads.sh" 2>/dev/null \
           && ort_fetch_open_threads "$repo" "$pr" 2>/dev/null
       )"; then
    log_warn "could not read review threads for ${repo}#${pr} — the Codex summary stays open (#3100)"
    printf '%s' "$comments"
    return 0
  fi
  if printf '%s' "$threads" | jq -e '
       type == "array"
       and all(.[]; (.comments?.nodes?[0]?.author?.login? // "") as $l
               | $l != "" and ($l | sub("\\[bot\\]$"; "")) != "chatgpt-codex-connector")' >/dev/null 2>&1 \
     && marked=$(printf '%s' "$comments" | jq -c "$_MAINTAINER_GATE_NO_FINDING_JQ_DEFS$codex_resolved"'
          map(if type == "object" and codex_resolved then . + {codexThreadsClear: true} else . end)' 2>/dev/null); then
    printf '%s' "$marked"
  else
    printf '%s' "$comments"
  fi
}

# maintainer_gate_codex_running_ids <comments_array_json> <now_epoch> <max_age_sec>
#   Echo a JSON array of the node ids of every Codex summary whose code review is
#   still `running` and which was last edited under <max_age_sec> ago (#3100).
#   Codex edits the summary again when the review ends, so a disposition written
#   now would be stale within minutes. Past the limit the review counts as stuck
#   and is not listed. The gate does not use this: a running review still blocks.
#   Unreadable input echoes nothing and returns non-zero.
maintainer_gate_codex_running_ids() {
  local comments="${1:-}" now_epoch="${2:-}" max_age="${3:-}"
  [[ -n "$comments" && "$now_epoch" =~ ^[0-9]+$ && "$max_age" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "$comments" | jq -c --argjson now "$now_epoch" --argjson max "$max_age" \
    "$_MAINTAINER_GATE_NO_FINDING_JQ_DEFS"'
    [ .[] | objects
      | select((.author?.__typename // "") == "Bot")
      | select((.author?.login // "" | tostring | sub("\\[bot\\]$"; "")) == "chatgpt-codex-connector")
      | select(codex_state | . != null and .code_review.status == "running")
      | select((.lastEditedAt // .createdAt // "") as $e
               | (try ($e | fromdateiso8601) catch null) as $t
               | $t != null and ($now - $t) < $max)
      | .id ]' 2>/dev/null
}

# maintainer_gate_merge_edit_times <pr_url> <pr_snapshot_json>
#   Echo <pr_snapshot_json> with each comment's lastEditedAt merged in by node id
#   (#2008). `gh pr view --json comments` exposes no edit timestamp, only the
#   includesCreatedEdit boolean, so one paginated GraphQL read supplies it.
#   An edit-time lookup that fails, or a comment the lookup does not return, leaves
#   that comment WITHOUT a lastEditedAt key. The gate then fails closed (rc 2) for
#   any edited RESOLVED bot comment. The snapshot is never fabricated: on any
#   failure it is echoed unchanged.
#   The same read also merges each comment's author.__typename, which `gh pr view`
#   does not expose either. info_status_clear needs it ("Bot"); a comment without it
#   is never cleared as info-status, so a failed lookup fails closed there too.
#   Last, maintainer_gate_mark_codex_threads runs on the merged comments (#3100).
maintainer_gate_merge_edit_times() {
  local pr_url="${1:-}" snapshot="${2:-}"
  [[ -n "$snapshot" ]] || return 0
  if [[ -z "$pr_url" ]]; then
    printf '%s' "$snapshot"
    return 0
  fi
  # shellcheck disable=SC2016  # $url/$cursor are GraphQL variables, not shell
  local _gql='query($url:URI!,$cursor:String){resource(url:$url){...on PullRequest{comments(first:100,after:$cursor){pageInfo{hasNextPage endCursor} nodes{id lastEditedAt author{__typename}}}}}}'
  local edits="[]" page nodes has_next="true" cursor="" pages=0
  local -a cursor_args=()
  while [[ "$has_next" == "true" ]]; do
    pages=$((pages + 1))
    # A runaway pagination loop is undeterminable: stop and keep the snapshot unchanged.
    if [[ $pages -gt 50 ]]; then
      printf '%s' "$snapshot"
      return 0
    fi
    page=$(gh api graphql -f query="$_gql" -f url="$pr_url" ${cursor_args[@]+"${cursor_args[@]}"} 2>/dev/null) || {
      log_warn "could not fetch comment edit times — edited comments will fail closed"
      printf '%s' "$snapshot"
      return 0
    }
    # Reject GraphQL errors and incomplete nodes: a missing lastEditedAt must stay
    # unknown (fail closed), never read as "never edited".
    nodes=$(printf '%s' "$page" | jq -ce '
      if ((.errors // []) | length) > 0 then error("GraphQL errors")
      elif ((.data.resource.comments.nodes // []) | type) != "array"
           or any(.data.resource.comments.nodes[]?;
                  (type != "object") or (has("id") | not) or (has("lastEditedAt") | not))
      then error("incomplete comment edit data")
      else .data.resource.comments.nodes // empty
      end
    ' 2>/dev/null) || nodes=""
    if [[ -z "$nodes" ]]; then
      log_warn "comment edit-time lookup returned no data — edited comments will fail closed"
      printf '%s' "$snapshot"
      return 0
    fi
    edits=$(jq -cn --argjson a "$edits" --argjson b "$nodes" '$a + $b' 2>/dev/null) || {
      printf '%s' "$snapshot"
      return 0
    }
    has_next=$(printf '%s' "$page" | jq -r '.data.resource.comments.pageInfo.hasNextPage // false' 2>/dev/null || echo false)
    cursor=$(printf '%s' "$page" | jq -r '.data.resource.comments.pageInfo.endCursor // ""' 2>/dev/null || echo "")
    [[ -n "$cursor" ]] || has_next="false"
    cursor_args=(-f "cursor=${cursor}")
  done
  local merged comments marked
  merged=$(printf '%s' "$snapshot" | jq -c --argjson edits "$edits" '
    ([ $edits[] | objects | select(.id != null) | {key: .id, value: .lastEditedAt} ] | from_entries) as $m
    | ([ $edits[] | objects | select(.id != null)
         | select(((.author?.__typename // null) | type) == "string")
         | {key: .id, value: .author.__typename} ] | from_entries) as $t
    | if (.comments | type) == "array" then
        .comments |= map(if (type == "object") and ((.id // null) | type) == "string"
                            and (.id as $id | $m | has($id))
                         then . + {lastEditedAt: $m[.id]}
                           | if (.id as $id | $t | has($id))
                               and (((.author // null) | type) == "object" or .author == null)
                             then .author = ((.author // {}) + {__typename: $t[.id]})
                             else . end
                         else . end)
      else . end
  ' 2>/dev/null) || {
    printf '%s' "$snapshot"
    return 0
  }
  if [[ "$pr_url" =~ ^https://github\.com/([^/]+/[^/]+)/pull/([0-9]+)/?$ ]] \
     && comments=$(printf '%s' "$merged" | jq -ce '.comments | arrays' 2>/dev/null); then
    marked=$(maintainer_gate_mark_codex_threads "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "$comments")
    if [[ "$marked" != "$comments" ]]; then
      # Both documents go in on stdin, never as a jq argument: one argument is
      # capped near 128 KB on Linux. On failure keep the merged edit times.
      local with_marks
      if with_marks=$(printf '%s\n%s' "$merged" "$marked" | jq -cs '.[0] + {comments: .[1]}' 2>/dev/null); then
        merged="$with_marks"
      fi
    fi
  fi
  printf '%s' "$merged"
}

# maintainer_gate_reopen_candidates <comments_array_json> [bot_user]
#   The dev-lead harness's view of the #2008 re-open rule. <comments_array_json>
#   has the same node shape as maintainer_gate_stale_dispositions takes. Echoes a
#   JSON array of the node ids of every comment the gate would re-block after it
#   was minimized RESOLVED: authored by a Bot (or a registered reviewer login), and
#   either edited with no covering disposition, edited strictly after its latest one,
#   or covered only by `informational` while the body is finding-bearing. The
#   harness UNMINIMIZES these, so the comment is visibly open again and the next
#   pass dispositions the current body. A comment whose edit time is unreadable is
#   left alone here; the gate fails closed on it. Unreadable input echoes nothing
#   and returns 1.
maintainer_gate_reopen_candidates() {
  local comments="${1:-}" bot_user="${2:-donpetry-bot}" registered finding_re
  registered="$(_maintainer_gate_registered_logins_json)"
  finding_re="$(_maintainer_gate_finding_re)"
  printf '%s' "$comments" | jq -c \
    --arg botuser "$bot_user" \
    --arg findre "$finding_re" \
    --argjson registered "$registered" "$_MAINTAINER_GATE_DISP_JQ_DEFS$_MAINTAINER_GATE_NO_FINDING_JQ_DEFS"'
    . as $all
    | if type != "array" then error("not an array") else . end
    | [ .[] | objects
        | (.author?.login // "" | tostring | if endswith("[bot]") then .[0:-5] else . end) as $lbare
        | select(((.author?.__typename // "") == "Bot")
                 or ($registered != null and ($registered | index($lbare)) != null))
        # The gate clears a no-finding summary whatever its edit history, so
        # there is nothing to re-open.
        | select(no_finding_summary | not)
        | select(((.isMinimized // false) == true)
                 and (((.minimizedReason // "") | ascii_downcase) == "resolved"))
        | select((.id // "") != "")
        | select(resolved_verdict($all; $findre) == "block")
        | .id ]
  ' 2>/dev/null
}

# maintainer_gate_stale_dispositions <comments_array_json> [bot_user]
#   The dev-lead-retry.sh sweep's view of the #2008 re-open rule. <comments_array_json>
#   is an array of PR issue-comment nodes, each
#   {id, author{login,__typename}, authorAssociation, body, createdAt, isMinimized,
#   minimizedReason, lastEditedAt}.
#   Echoes a JSON array of {id, login, lastEditedAt, dispositionAt} for every
#   comment that is ALL of:
#   authored by a Bot (or a registered reviewer login); minimized RESOLVED or not
#   minimized (re-opened by the harness); covered by a dev-lead disposition; and
#   edited strictly after its latest covering disposition. Those are the comments
#   a fresh dev-lead pass must re-disposition. dispositionAt is the createdAt of
#   that latest (now stale) covering disposition; login is the bare author login.
#   Comments covered only by a maintainer-resolve reply are included too: an edit
#   after that reply re-blocks the gate, so a fresh pass must re-disposition them.
#   Unreadable input echoes nothing and returns 1, so a caller never dispatches on
#   a guess. Pure apart from reading the registry.
maintainer_gate_stale_dispositions() {
  local comments="${1:-}" bot_user="${2:-donpetry-bot}" registered finding_re
  registered="$(_maintainer_gate_registered_logins_json)"
  finding_re="$(_maintainer_gate_finding_re)"
  printf '%s' "$comments" | jq -c \
    --arg botuser "$bot_user" \
    --arg findre "$finding_re" \
    --argjson registered "$registered" "$_MAINTAINER_GATE_DISP_JQ_DEFS$_MAINTAINER_GATE_NO_FINDING_JQ_DEFS"'
    . as $all
    | if type != "array" then error("not an array") else . end
    | [ .[] | objects
        | (.author?.login // "" | tostring | if endswith("[bot]") then .[0:-5] else . end) as $lbare
        | select(((.author?.__typename // "") == "Bot")
                 or ($registered != null and ($registered | index($lbare)) != null))
        # A no-finding summary needs no disposition, so a stale one is not chased.
        | select(no_finding_summary | not)
        # RESOLVED (cleared but stale), or not minimized at all (already re-opened
        # by the harness and still awaiting a fresh disposition). A comment
        # minimized for any other reason (OUTDATED, …) is not ours to chase.
        | select(((.isMinimized // false) == false)
                 or (((.minimizedReason // "") | ascii_downcase) == "resolved"))
        | edit_state as $e
        | select($e != "never" and $e != "unreadable")
        | (.id // "") as $cid
        | select($cid != "")
        | latest_cover($all; $cid) as $cov
        | select($cov != null)
        | select($e > $cov.createdAt)
        | {id: $cid, login: $lbare, lastEditedAt: $e, dispositionAt: $cov.createdAt} ]
  ' 2>/dev/null
}

# maintainer_gate_stale_disposition_facts <comments_array_json> [bot_user]
#   The #2008 re-open rule as facts for a dev-lead prompt (#2166). The harness
#   states these before the model runs, instead of asking the model to compare
#   timestamps itself: on .github PR 1276 the model read a disposition older than
#   the last edit as current and posted nothing. One markdown bullet per comment
#   maintainer_gate_stale_dispositions returns, naming the comment id, its last
#   edit time and the time of the stale disposition. Echoes nothing when no
#   disposition is stale. Unreadable input echoes nothing and returns 1, so the
#   caller never tells the model "none" on a guess.
maintainer_gate_stale_disposition_facts() {
  local stale
  stale=$(maintainer_gate_stale_dispositions "${1:-}" "${2:-donpetry-bot}") || return 1
  [[ -n "$stale" ]] || return 1
  printf '%s' "$stale" | jq -r '
    .[] | "- `\(.id)` (\(.login)): edited \(.lastEditedAt), after the newest disposition reply for it (posted \(.dispositionAt)). That disposition judged an older body and no longer covers the comment."
  ' 2>/dev/null
}

# The trusted rejection tags (#2521), shared by maintainer_gate_rejected_dispositions
# and maintainer_gate_newest_rejection_reason (#2529). rejection_tags($all; $hidden_only) is an
# array of {cid, reason, at, disposition, sha}, one per tag on a reply that is
# ours (minimized only when $hidden_only; the verification readers pass false so a
# tag whose minimization failed still counts) (bot_user, or an OWNER / MEMBER / COLLABORATOR) and that sits on a
# disposition reply for the same comment. Needs _MAINTAINER_GATE_DISP_JQ_DEFS.
readonly _MAINTAINER_GATE_REJ_JQ_DEFS='
  def ours_tagger($hidden_only):
    (if $hidden_only then .isMinimized == true else true end)
    and ((.createdAt // "") | tostring | iso)
    and (
      ((.author?.login // "") as $l | $l == $botuser or $l == bot_stripped)
      or (((.authorAssociation // "") | tostring | ascii_upcase) as $a
        | ["OWNER", "MEMBER", "COLLABORATOR"] | index($a) != null)
    );
  def checked($re): (. // "") | tostring | if test($re) then . else "" end;
  def rejection_tags($all; $hidden_only):
    [ $all[] | select(ours_tagger($hidden_only))
        | (.body // "" | tostring) as $b
        | .createdAt as $c
        | ([$b | scan("<!-- dev-lead:comment-disposition ([^>]*?) -->") | .[0]] | first // "") as $d
        | $b | scan("<!-- dev-lead:disposition-rejected ([^>]*?) -->") | .[0]
        # Only a tag the resolver wrote counts: it sits on the rejected disposition
        # reply for the same comment, so a bare marker in any other comment never does.
        | select(attr("id") == ($d | attr("id")))
        | {cid: (attr("id") | checked("^[-A-Za-z0-9_+/=]+$")),
           reason: (attr("reason") | checked("^[a-z][a-z0-9:-]*$")), at: $c,
           disposition: ($d | attr("disposition")
                         | checked("^(fixed|answered|invalid|out-of-scope|informational)$")),
           sha: ($d | attr("sha") | checked("^[0-9a-f]{40}$"))}
        | select(.cid != "" and .reason != "") ];
'

# maintainer_gate_rejected_dispositions <comments_array_json> [bot_user]
#   The open bot comments whose newest disposition reply the resolver rejected
#   (#2521). The resolver tags a rejected reply
#     <!-- dev-lead:disposition-rejected id=<comment id> reason=<code> -->
#   and minimizes it OUTDATED (#2507). A comment is listed only while all of
#   these hold, so the prompt never sends a pass after a comment that needs no
#   reply:
#     • it is a Bot comment, not minimized for any reason, and not a no-finding
#       summary (the gate clears those, as the stale reader skips them);
#     • its newest tagged reply is newer than every visible disposition covering
#       it, so a fresh answer posted since takes it off the list;
#     • it was not edited after that reply: the reason judged an older body.
#   Only a minimized reply that is ours (bot_user, or an OWNER / MEMBER /
#   COLLABORATOR, as trusted_reply) is read, and only a tag that sits on a
#   disposition reply for the same comment: anyone else's marker, or a bare
#   marker, never counts.
#   Every value read from a marker is checked before it can reach a prompt: the
#   id and reason by format, the disposition against the known kinds and the sha
#   as 40 hex digits; anything else reads as "" (and a bad id or reason drops the
#   marker). Echoes a compact JSON array of
#     {id, login, reason, disposition, sha, rejectedReplyAt}
#   oldest reply first. Empty or unreadable input, or a node that is not an
#   object, echoes nothing and returns non-zero.
maintainer_gate_rejected_dispositions() {
  local comments="${1:-}" bot_user="${2:-donpetry-bot}" finding_re
  [[ -n "$comments" ]] || return 1
  finding_re="$(_maintainer_gate_finding_re)"
  printf '%s' "$comments" | jq -c \
    --arg botuser "$bot_user" \
    --arg findre "$finding_re" "$_MAINTAINER_GATE_DISP_JQ_DEFS$_MAINTAINER_GATE_NO_FINDING_JQ_DEFS$_MAINTAINER_GATE_REJ_JQ_DEFS"'
    . as $all
    | if type != "array" then error("not an array") else . end
    | if any(.[]; type != "object") then error("not an object") else . end
    | rejection_tags($all; true) as $rej
    | [ $all[]
        | (.author?.login // "" | tostring | if endswith("[bot]") then .[0:-5] else . end) as $lbare
        | select((.author?.__typename // "") == "Bot")
        | select((.isMinimized // false) == false)
        | select(no_finding_summary | not)
        | (.id // "") as $cid
        | select($cid != "")
        | ([ $rej[] | select(.cid == $cid) ] | sort_by(.at) | last) as $r
        | select($r != null)
        | edit_state as $e
        | select($e == "never" or ($e != "unreadable" and $e <= $r.at))
        | latest_cover($all; $cid) as $cov
        | select($cov == null or $cov.createdAt <= $r.at)
        | {id: $cid, login: $lbare, reason: $r.reason, disposition: $r.disposition,
           sha: $r.sha, rejectedReplyAt: $r.at} ]
    | sort_by(.rejectedReplyAt)
  ' 2>/dev/null
}

# maintainer_gate_rejected_disposition_facts <comments_array_json> [bot_user]
#   maintainer_gate_rejected_dispositions as facts for a dev-lead prompt (#2521),
#   one markdown bullet per comment: its id and author, the rejected reply's
#   disposition (and sha, for `fixed`), when it was posted, and the reason code.
#   Echoes nothing when none is listed. Unreadable input echoes nothing and
#   returns 1, so the caller never tells the model "none" on a guess.
maintainer_gate_rejected_disposition_facts() {
  local rejected
  rejected=$(maintainer_gate_rejected_dispositions "${1:-}" "${2:-donpetry-bot}") || return 1
  [[ -n "$rejected" ]] || return 1
  printf '%s' "$rejected" | jq -r '
    .[] | (.disposition // "") as $d | (.sha // "") as $s
        | "- `\(.id)` (\(.login)): your `\(if $d == "" then "?" else $d end)` reply"
          + (if $s != "" then " citing `\($s)`" else "" end)
          + ", posted \(.rejectedReplyAt), was rejected: `\(.reason)`."
  ' 2>/dev/null
}

# maintainer_gate_newest_rejection_reason <comments_array_json> <comment_id> [bot_user]
#   The reason on the newest trusted rejection tag for <comment_id> (#2529), by
#   the tagged reply's createdAt; empty when no tag names it. Unlike
#   maintainer_gate_rejected_dispositions it ignores later visible dispositions:
#   the resolver asks this about the very `answered` reply that follows the
#   rejection. Unreadable input, or a node that is not an object, echoes nothing
#   and returns non-zero, so the caller can fail closed.
maintainer_gate_newest_rejection_reason() {
  local comments="${1:-}" cid="${2:-}" bot_user="${3:-donpetry-bot}"
  [[ -n "$comments" && -n "$cid" ]] || return 1
  printf '%s' "$comments" | jq -r \
    --arg botuser "$bot_user" --arg cid "$cid" "$_MAINTAINER_GATE_DISP_JQ_DEFS$_MAINTAINER_GATE_REJ_JQ_DEFS"'
    . as $all
    | if type != "array" then error("not an array") else . end
    | if any(.[]; type != "object") then error("not an object") else . end
    | [ rejection_tags($all; false)[] | select(.cid == $cid) ] | sort_by(.at) | last | .reason // ""
  ' 2>/dev/null
}

# maintainer_gate_rejection_reasons <comments_array_json> <comment_id> [bot_user]
#   Every reason on a trusted rejection tag for <comment_id>, oldest first, one
#   per line (#2529). Lets the resolver see a rejected `fixed` even when a later
#   `no-evidence` rejection is the newest tag. Same failure contract as
#   maintainer_gate_newest_rejection_reason.
maintainer_gate_rejection_reasons() {
  local comments="${1:-}" cid="${2:-}" bot_user="${3:-donpetry-bot}"
  [[ -n "$comments" && -n "$cid" ]] || return 1
  printf '%s' "$comments" | jq -r \
    --arg botuser "$bot_user" --arg cid "$cid" "$_MAINTAINER_GATE_DISP_JQ_DEFS$_MAINTAINER_GATE_REJ_JQ_DEFS"'
    . as $all
    | if type != "array" then error("not an array") else . end
    | if any(.[]; type != "object") then error("not an object") else . end
    | [ rejection_tags($all; false)[] | select(.cid == $cid) ] | sort_by(.at) | .[].reason
  ' 2>/dev/null
}

# maintainer_gate_head_committer_date <pr_url>
#   Echo the committer.date of the PR's head commit via a single GraphQL query.
#   Uses committer.date (not the deprecated, now-null push timestamp) so a cherry-pick
#   or rebase reflects when it was applied rather than the original author date —
#   the same cherry-pick-safe semantics advisory-review-gate.sh uses (#577). This
#   gate no longer decides "addressed" from push time; the helper is retained only
#   for the sibling review-thread gate, which sources this file for it. Echoes
#   empty on any API failure.
maintainer_gate_head_committer_date() {
  local pr_url="${1:-}"
  [[ -z "$pr_url" ]] && return 0
  # shellcheck disable=SC2016  # $url is a GraphQL variable placeholder, not shell
  local _gql='query($url:URI!){resource(url:$url){...on PullRequest{commits(last:1){nodes{commit{committer{date}}}}}}}'
  gh api graphql -f query="$_gql" -f url="$pr_url" \
    --jq '.data.resource.commits.nodes[0].commit.committer.date // empty' 2>/dev/null || true
}

# maintainer_gate_open_comment_ids <comments_array_json> [bot_user] [head_sha]
#   dev-lead's candidate list for resolve_dispositioned_comments (#2209). Echoes one
#   node id per line for every comment in the gate's scope (in_gate_scope) that is
#   not minimized RESOLVED, so the harness never tries to disposition a comment the
#   gate does not count. <comments_array_json> is the harness's issue-comment nodes,
#   each {id, author{login,__typename}, authorAssociation, body, isMinimized,
#   minimizedReason}. Filters out clean registered info-status comments and no-finding
#   summaries with the same info_status_clear and no_finding_summary definitions
#   check_maintainer_comments uses, so the gate and candidate filter never disagree.
#   A node without author.__typename "Bot" is never filtered as either. With
#   [head_sha], a CI analysis of an earlier head (stale_ci_analysis, #2537) is
#   filtered too; without it none is. Unreadable input echoes nothing and returns
#   non-zero.
maintainer_gate_open_comment_ids() {
  local comments="${1:-}" bot_user="${2:-donpetry-bot}" head_sha="${3:-}" info_patterns finding_re
  info_patterns="$(_maintainer_gate_info_patterns_json)"
  finding_re="$(_maintainer_gate_finding_re)"
  printf '%s' "$comments" | jq -r \
    --arg botuser "$bot_user" \
    --arg markers "$_MAINTAINER_GATE_AGENT_MARKERS" \
    --arg findre "$finding_re" \
    --arg headsha "$head_sha" \
    --argjson infopatterns "$info_patterns" "$_MAINTAINER_GATE_SCOPE_JQ_DEFS$_MAINTAINER_GATE_INFO_JQ_DEFS$_MAINTAINER_GATE_NO_FINDING_JQ_DEFS$_MAINTAINER_GATE_CI_ANALYST_JQ_DEFS"'
      if type != "array" then error("not an array") else . end
      | [ .[] | objects
          | select(in_gate_scope)
          | select(info_status_clear | not)
          | select(no_finding_summary | not)
          | select(stale_ci_analysis($headsha) | not)
          | select(((.isMinimized // false) == true)
                   and (((.minimizedReason // "") | ascii_downcase) == "resolved") | not)
          | .id ]
      | .[]
    ' 2>/dev/null
}

# maintainer_gate_no_finding_ids <comments_array_json>
#   Echoes one node id per line for every no-finding Codex or CodeRabbit summary
#   (no_finding_summary). dev-lead's resolver skips these when it builds its
#   re-verify list: the gate clears them whatever their edit history, so there is
#   nothing to verify and nothing to unminimize. Unreadable input echoes nothing
#   and returns non-zero.
maintainer_gate_no_finding_ids() {
  local comments="${1:-}" finding_re
  finding_re="$(_maintainer_gate_finding_re)"
  printf '%s' "$comments" | jq -r \
    --arg findre "$finding_re" "$_MAINTAINER_GATE_NO_FINDING_JQ_DEFS"'
      if type != "array" then error("not an array") else . end
      | .[] | objects | select(no_finding_summary) | (.id // empty)
    ' 2>/dev/null
}

# check_maintainer_comments <pr_snapshot_json> [bot_user]
#   The snapshot's own headRefOid, when present, decides which CI Failure Analyst
#   comments are superseded (stale_ci_analysis, #2537).
check_maintainer_comments() {
  local json="${1:-}"
  local bot_user="${2:-donpetry-bot}"

  # Count non-agent issue comments that are NOT yet resolved. A comment is
  # "cleared" when it is outside the gate's scope (in_gate_scope: our own account,
  # a registered marker, or a trusted author's exact review request or opt-out,
  # #2209), OR has been minimized
  # with classifier RESOLVED (the harness's verified-disposition signal). Anything
  # else — a bot or human comment without a verified disposition — blocks.
  # A jq failure (malformed snapshot, or a value that can't be indexed with
  # .comments) exits non-zero → return 2 so undeterminable input fails closed
  # rather than silently reading as "no findings".
  # Data-driven info-status classifier (#1918): {login: pattern} of KNOWN CLEAN
  # informational status comments (e.g. sonarqubecloud → "Quality Gate passed"),
  # read from the reviewer-source registry. A comment authored by a listed login
  # (a Bot author only, see info_status_clear) whose body matches its pattern
  # carries no finding and is treated as addressed.
  # An unreadable registry yields "{}" → no comment is auto-cleared (fail closed).
  local info_patterns
  info_patterns="$(_maintainer_gate_info_patterns_json)"
  # #2008: the finding-bearing-section regex (fails closed to "every body has
  # findings") and the registered reviewer logins (fails closed to `null`, meaning
  # the edit re-open check applies to every RESOLVED comment).
  local finding_re registered
  finding_re="$(_maintainer_gate_finding_re)"
  registered="$(_maintainer_gate_registered_logins_json)"

  # Per non-agent comment, classify: "clear" | "block" | "unreadable".
  #   • A KNOWN CLEAN info-status comment (Bot author + registered login + its
  #     pattern) is clear,
  #     unless its body carries a finding-bearing section (#2008). A rate-limit or
  #     status notice never clears the findings beside it.
  #   • A comment not minimized RESOLVED blocks.
  #   • A RESOLVED comment by a registered reviewer bot (#2008) is re-checked
  #     against its LATEST covering disposition (see _MAINTAINER_GATE_DISP_JQ_DEFS):
  #       – edit time unreadable → unreadable (fail closed, rc 2);
  #       – edited, and no covering disposition or edited strictly after it → block.
  #         The bot changed the body after it was judged, so a fresh disposition
  #         must cover the current body;
  #       – covered by `informational` while the body is finding-bearing → block.
  #         Dispositioning only a notice never clears findings;
  #       – otherwise clear.
  #   • Any other RESOLVED comment is clear (the #1813 verified-disposition signal).
  local verdict
  verdict=$(printf '%s' "$json" | jq -c \
    --arg markers "$_MAINTAINER_GATE_AGENT_MARKERS" \
    --arg botuser "$bot_user" \
    --arg findre "$finding_re" \
    --argjson registered "$registered" \
    --argjson infopatterns "$info_patterns" "$_MAINTAINER_GATE_DISP_JQ_DEFS$_MAINTAINER_GATE_SCOPE_JQ_DEFS$_MAINTAINER_GATE_INFO_JQ_DEFS$_MAINTAINER_GATE_NO_FINDING_JQ_DEFS$_MAINTAINER_GATE_CI_ANALYST_JQ_DEFS"'
      (.comments // []) as $all
      # #2537: the PR head the snapshot was taken at; "" when the caller did not
      # fetch headRefOid, and then no CI analysis is treated as superseded.
      | ((.headRefOid // "") | tostring) as $headsha
      | [ $all[] | objects
        | (.author?.login // "" | tostring | if endswith("[bot]") then .[0:-5] else . end) as $lbare
        # #2209: our login, registered markers, review requests, opt-outs.
        | select(in_gate_scope)
        # Drop KNOWN CLEAN info-status comments: a Bot author that is a registered
        # source, its body matches that source pattern, and it carries no
        # finding-bearing section. Anything else (a failing status, an
        # unrecognised body, a bot with no pattern, a human, a User account
        # holding a bot login) is still evaluated.
        | select(info_status_clear | not)
        # Drop a no-finding Codex or CodeRabbit summary: the bot reports, in its
        # own structured state, that its review found nothing. It clears whether
        # or not it is minimized and however often the bot has edited it, so a
        # hands-off PR (no dev-lead to re-disposition each edit) keeps approval.
        | select(no_finding_summary | not)
        # Drop a CI Failure Analyst comment about an earlier head (#2537): the
        # commit it analysed is no longer the head, and nothing dispositions it.
        | select(stale_ci_analysis($headsha) | not)
        | if ((.isMinimized // false) == true)
             and (((.minimizedReason // "") | ascii_downcase) == "resolved") | not
          then "block"
          elif ($registered != null and ($registered | index($lbare)) == null) then "clear"
          else resolved_verdict($all; $findre)
          end
      ]
      | {blockers: (map(select(. == "block")) | length),
         unreadable: (map(select(. == "unreadable")) | length)}
    ' 2>/dev/null) || {
    log_warn "could not parse PR snapshot — failing closed (blocking approval)"
    return 2
  }

  # A registered info-status login with no author type can never clear as
  # info-status (info_status_clear fails closed). Say so, so a stall on clean
  # notices (e.g. the edit-time/author-type lookup failed) is diagnosable.
  local untyped
  untyped=$(printf '%s' "$json" | jq -r --argjson infopatterns "$info_patterns" '
    [ (.comments // [])[]? | objects
      | select(((.author?.__typename // null) | type) != "string")
      | (.author?.login // "" | tostring | if endswith("[bot]") then .[0:-5] else . end) as $l
      | select($infopatterns[$l] != null) ] | length
  ' 2>/dev/null || echo 0)
  if [[ "$untyped" =~ ^[0-9]+$ && "$untyped" -gt 0 ]]; then
    log_warn "$untyped comment(s) from a registered info-status login carry no author type — not cleared as info-status (author-type lookup missing or failed)"
  fi

  local blockers unreadable
  blockers=$(printf '%s' "$verdict" | jq -r '.blockers // empty' 2>/dev/null || true)
  unreadable=$(printf '%s' "$verdict" | jq -r '.unreadable // empty' 2>/dev/null || true)

  if [[ -n "$unreadable" && "$unreadable" -gt 0 ]]; then
    log_warn "$unreadable RESOLVED reviewer-bot comment(s) have an unreadable edit time — cannot tell whether they changed after their disposition; failing closed (blocking approval) (#2008)"
    return 2
  fi

  # Empty output (jq produced nothing at all) is undeterminable → fail closed.
  if [[ -z "$blockers" ]]; then
    log_warn "PR snapshot produced no verdict — failing closed (blocking approval)"
    return 2
  fi

  if [[ "$blockers" -eq 0 ]]; then
    log_info "no undispositioned PR issue comments"
    return 0
  fi

  log_warn "$blockers PR issue comment(s) lack a verified disposition (not minimized RESOLVED) — withholding approval (#1813)"
  return 1
}

# Run standalone against a PR URL (only if executed, not sourced).
if [[ "${BASH_SOURCE[0]}" = "${0}" ]]; then
  _pr_url="${1:-}"
  if [[ -z "$_pr_url" ]]; then
    echo "usage: maintainer-comment-gate.sh <pr-url>" >&2
    exit 2
  fi
  _snap=$(gh pr view "$_pr_url" --json comments,reviews,headRefOid 2>/dev/null) || {
    echo "[maintainer-gate] ERROR: gh pr view failed for $_pr_url" >&2
    exit 2
  }
  # #2008: merge each comment's lastEditedAt (gh pr view does not expose it).
  _snap=$(maintainer_gate_merge_edit_times "$_pr_url" "$_snap")
  check_maintainer_comments "$_snap" "${BOT_USER:-donpetry-bot}"
  exit $?
fi
