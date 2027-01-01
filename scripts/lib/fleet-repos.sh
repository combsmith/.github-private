# shellcheck shell=bash
# scripts/lib/fleet-repos.sh — the repositories fleet automation reads
# (ADR-0027, #3185). One definition, so the callers cannot drift apart again.
#
#   fleet_repos <owner>
#     READ-ONLY network (one listing call). Prints one "owner/name" per line.
#     Returns 1, with the reason on stderr and nothing on stdout, when the
#     listing fails or is not one JSON array. An owner that really has no
#     repositories prints nothing and returns 0; each caller decides what that
#     means to it.
#
# Two kinds of repository are left out, each with a `::notice::` on stderr:
#   - archived ones: they are read-only, so no work can be done there;
#   - GHSA temporary private forks (#2562). GitHub creates one per security
#     advisory, without the fork flag or a parent. Issues and Actions are
#     disabled there, and a review cannot complete. No single field marks one, so
#     a repository is left out only when ALL of these hold: it is private, its
#     issues are disabled, and its name is another repository in the listing plus
#     `-ghsa-` and a GHSA id (TalkTerm-ghsa-pc5f-cw67-7cmm next to TalkTerm).
#
# GitHub's fork flag is deliberately not read: an adopted fork is served like any
# other repository. Being listed only means being read. Dev-lead acts only where
# the repository has its own dev-lead.yml.
#
# Sourced. Definitions only: sourcing it changes no shell option.

_FLEET_REPOS_JQ='"-ghsa(-[23456789cfghjmpqrvwx]{4}){3}$" as $ghsa
  | [.[].nameWithOwner] as $names
  | .[]
  | (if .isArchived == true then "archived"
     elif (.isPrivate == true and .hasIssuesEnabled == false
           and (.nameWithOwner | test($ghsa))
           and ((.nameWithOwner | sub($ghsa; "")) as $p | any($names[]; . == $p)))
     then "ghsa-temporary-private-fork"
     else "" end) + "\t" + .nameWithOwner'

fleet_repos() {
  local owner="${1:-}" raw rows reason repo
  [[ -n "$owner" ]] || { echo "fleet-repos: no owner given" >&2; return 1; }
  if ! raw=$(gh repo list "$owner" --limit 1000 \
      --json nameWithOwner,isArchived,isPrivate,hasIssuesEnabled 2>/dev/null); then
    echo "fleet-repos: listing the repositories of ${owner} failed" >&2
    return 1
  fi
  # jq exits 0 with no output on blank input, which would read as "no
  # repositories", so slurp and check the shape explicitly.
  if ! jq -s -e 'length == 1 and (.[0] | type == "array")' <<< "$raw" >/dev/null 2>&1 \
      || ! rows=$(jq -r "$_FLEET_REPOS_JQ" <<< "$raw" 2>/dev/null); then
    echo "fleet-repos: the repository listing of ${owner} is not one JSON array of repositories" >&2
    return 1
  fi
  # Split by hand: `read` with a tab in IFS would drop the empty first field.
  while IFS= read -r repo; do
    [[ -n "$repo" ]] || continue
    reason="${repo%%$'\t'*}"
    repo="${repo#*$'\t'}"
    if [[ -n "$reason" ]]; then
      echo "::notice::fleet-repos: skipped repo ${repo} (reason: ${reason})" >&2
    else
      printf '%s\n' "$repo"
    fi
  done <<< "$rows"
}
