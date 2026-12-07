#!/usr/bin/env bash
set -euo pipefail
# otel-shipper.sh — the central OTel shipper (#2728, epic #2703, ADR-0019
# decision 9, option b).
#
# Agent jobs never hold `id-token: write`. Each dev-lead run uploads its redacted
# collector output as the artifact `otel-<run_id>-<run_attempt>` (otel-logs.jsonl
# and/or otel-metrics.jsonl, kept 1 day). This sweep, run by
# .github/workflows/otel-shipper.yml under the `otel-shipper` Environment (the
# only OIDC principal), finds those artifacts across the org and writes them to
# S3. Every artifact is UNTRUSTED: a fork's workflow can upload one with the same
# name. For each candidate, in this order (cheap checks first):
#
#   1. name       must be otel-<run_id>-<attempt> (bad-name)
#   2. origin     the listing's workflow_run must be from the repository itself,
#                 not a fork (fork; run-unknown when the listing does not say)
#   3. run id     the run id in the name must equal workflow_run.id (run-id-mismatch)
#   4. size       size_in_bytes at most SHIP_MAX_ARTIFACT_BYTES (oversize)
#   5. dedup      skip when state/shipper/<owner>/<repo>/<run_id>-<attempt>.json
#                 exists (live only)
#   6. caps       at most SHIP_MAX_ARTIFACTS downloads and SHIP_MAX_SWEEP_BYTES per
#                 sweep; the rest is deferred to the next sweep, never marked
#   7. provenance the Actions API must show a run from the repository itself,
#                 not by Dependabot, with an attempt at least the one named, that
#                 satisfies a per-caller rule in SHIP_PROVENANCE_RULES (fork,
#                 dependabot, attempt-mismatch, ...). The run's own path picks
#                 the rules by exact caller match (none: unknown-caller); a rule
#                 then requires its reusable in `referenced_workflows` (at a ref
#                 matching its tag regex when it has one: not-<name>-run) and,
#                 when set, the run repository (wrong-repository), the event
#                 (wrong-event) and the repository's default branch as
#                 head_branch (not-default-branch). The defaults:
#                   dev-lead.yml, agent-ingress.yml -> dev-lead-reusable.yml at a
#                     channel tag dev-lead/v<N>-<channel>, any repository
#                   persona-runner.yml -> persona-runner-reusable.yml (called by
#                     local path, so no tag), only in combsmith/.github-private,
#                     event repository_dispatch, on the default branch
#                 Never the artifact's name or content.
#   8. validation scripts/otel-ship-validate.py: entries, uncompressed size cap,
#                 OTLP JSON, and re-redaction with the rules read from
#                 otel/collector.yaml must change nothing
#   9. upload     raw/source=ci/dt=<artifact created date>/signal=<logs|metrics>/
#                 <owner>.<repo>.<run_id>-<attempt>.jsonl, then the marker (outcome
#                 "shipped"). The keys are fixed per attempt, so a re-ship after a
#                 failed marker write overwrites the same objects.
#
# A reject at step 7 or 8 is marked (outcome "rejected"), so the artifact is not
# downloaded again. A reject at steps 1-4 costs nothing to repeat and is NOT
# marked: before step 7 the run id is not verified, and a marker keyed on an
# unverified id could pre-empt a real run's telemetry. A failure that may be
# transient (listing, run look-up, download) is logged, never marked, and retried
# next sweep.
#
# DRY-RUN is the default and makes no AWS call at all (no marker read, no write):
# it lists, checks provenance, downloads, validates and logs what it would ship.
# Live needs SHIP_DRY_RUN=false AND OTEL_S3_BUCKET, plus AWS credentials in the
# environment (the workflow's configure-aws-credentials step).
#
# Usage: otel-shipper.sh   (stdout: a markdown summary for $GITHUB_STEP_SUMMARY;
#                           stderr: the per-artifact log)
#
# Environment (names only; this repository is public):
#   GH_TOKEN                 org token used only for Actions reads (the PAT scripts/token_report.sh uses)
#   ORG                      org to sweep (default combsmith)
#   SHIP_DRY_RUN             "false" for live; anything else is dry-run (default true)
#   OTEL_S3_BUCKET           target bucket (an Environment secret on otel-shipper, masked in logs)
#   SHIP_PROVENANCE_RULES    JSON array of per-caller rules (default: SHIP_DEFAULT_PROVENANCE_RULES
#                            below). Each rule: name, caller, reusable (strings, required);
#                            ref (tag regex), repository (owner/repo), event (strings) and
#                            head_branch ("default"), all optional. Malformed: exit 1.
#   SHIP_COLLECTOR_CONFIG    default otel/collector.yaml next to this script
#   SHIP_LOOKBACK_HOURS      artifacts created within this window (default 48;
#                            they are kept 1 day)
#   SHIP_MAX_PAGES           artifact listing pages per repo (default 10, 100 per page)
#   SHIP_MAX_ARTIFACT_BYTES  per-artifact cap, listed and uncompressed (default 16 MiB)
#   SHIP_MAX_ARTIFACTS       downloads per sweep (default 300)
#   SHIP_MAX_SWEEP_BYTES     listed bytes per sweep (default 256 MiB)
#   ARTIFACT_OP_TIMEOUT      per gh call timeout in seconds (default 60; 0 = none)
#   SHIP_NOW                 the current time, ISO 8601 (tests)
#
# Exit codes: 0 the sweep ran (rejects and transient read failures are in the
# summary); 1 org discovery failed, the collector config could not be read, or an
# S3 call failed in live mode; 2 a required tool is missing.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ORG="${ORG:-combsmith}"
# Per-caller provenance rules (#2751). A trusted run's own workflow path must be
# a rule's caller exactly, and the run must satisfy every check that rule sets.
# The dev-lead stubs pin the reusable at a channel tag in any org repository; the
# persona stub calls its reusable by local path from a repository_dispatch on the
# default branch of this repository, so it has no tag and is pinned by
# repository, event and branch instead.
SHIP_DEFAULT_PROVENANCE_RULES='[
  {"name": "dev-lead", "caller": ".github/workflows/dev-lead.yml",
   "reusable": "combsmith/.github-private/.github/workflows/dev-lead-reusable.yml",
   "ref": "^(refs/tags/)?dev-lead/v[0-9]+-[a-z0-9]+$"},
  {"name": "dev-lead", "caller": ".github/workflows/agent-ingress.yml",
   "reusable": "combsmith/.github-private/.github/workflows/dev-lead-reusable.yml",
   "ref": "^(refs/tags/)?dev-lead/v[0-9]+-[a-z0-9]+$"},
  {"name": "persona", "caller": ".github/workflows/persona-runner.yml",
   "reusable": "combsmith/.github-private/.github/workflows/persona-runner-reusable.yml",
   "repository": "combsmith/.github-private", "event": "repository_dispatch",
   "head_branch": "default"}
]'
SHIP_PROVENANCE_RULES="${SHIP_PROVENANCE_RULES:-$SHIP_DEFAULT_PROVENANCE_RULES}"
SHIP_COLLECTOR_CONFIG="${SHIP_COLLECTOR_CONFIG:-${SCRIPT_DIR}/../otel/collector.yaml}"
SHIP_LOOKBACK_HOURS="${SHIP_LOOKBACK_HOURS:-48}"
SHIP_MAX_PAGES="${SHIP_MAX_PAGES:-10}"
SHIP_MAX_ARTIFACT_BYTES="${SHIP_MAX_ARTIFACT_BYTES:-16777216}"
SHIP_MAX_ARTIFACTS="${SHIP_MAX_ARTIFACTS:-300}"
SHIP_MAX_SWEEP_BYTES="${SHIP_MAX_SWEEP_BYTES:-268435456}"
ARTIFACT_OP_TIMEOUT="${ARTIFACT_OP_TIMEOUT:-60}"

ship_log() { printf 'otel-shipper: %s\n' "$*" >&2; }

# _ship_gh <gh-args...> — gh under a per-call timeout (same pattern as
# token_report.sh's _gh_timeout). gh runs through `bash -c` so a stub on PATH is
# still found under `timeout`.
_ship_gh() {
  if [[ "${ARTIFACT_OP_TIMEOUT:-0}" -gt 0 ]] && command -v timeout >/dev/null 2>&1; then
    timeout "$ARTIFACT_OP_TIMEOUT" bash -c 'gh "$@"' _ "$@"
  else
    gh "$@"
  fi
}

# ship_cutoff — the oldest created_at kept, ISO 8601 UTC.
ship_cutoff() {
  local now
  now="$(date -u -d "${SHIP_NOW:-now}" +%s)"
  date -u -d "@$(( now - SHIP_LOOKBACK_HOURS * 3600 ))" +%Y-%m-%dT%H:%M:%SZ
}

# ship_list_repo <owner/repo>
# Prints one line per candidate artifact:
#   <repo> <artifact_id> <name> <run_id|-> <size> <created_at> <origin>
# origin: same (the run's head repository is the repository), foreign (a fork),
# unknown (workflow_run missing or incomplete). Candidates are unexpired
# artifacts named otel-* (except the otel-probe-* family) created since the
# cutoff. A name outside [A-Za-z0-9._-] is printed as "invalid-name" so the line
# keeps its seven fields. Pages stop at a short page or once a page reaches
# artifacts older than the cutoff (the listing is newest first).
# Returns 1 when a page could not be read.
ship_list_repo() {
  local repo="$1" cutoff page body
  cutoff="$(ship_cutoff)"
  for (( page = 1; page <= SHIP_MAX_PAGES; page++ )); do
    body="$(_ship_gh api "repos/${repo}/actions/artifacts?per_page=100&page=${page}" 2>/dev/null)" || {
      ship_log "WARN ${repo}: artifact listing page ${page} could not be read"
      return 1
    }
    jq -e '(.artifacts | type) == "array"' <<< "$body" >/dev/null 2>&1 || {
      ship_log "WARN ${repo}: artifact listing page ${page} is not a listing"
      return 1
    }
    # shellcheck disable=SC2016 # jq program
    jq -r --arg repo "$repo" --arg cutoff "$cutoff" '
      .artifacts[]
      | select((.name | type) == "string" and (.name | startswith("otel-")) and (.name | startswith("otel-probe-") | not))
      | select(.expired == false and (.created_at | type) == "string" and .created_at >= $cutoff)
      | (.workflow_run // {}) as $w
      | (($w.id | type) == "number" and ($w.repository_id | type) == "number"
         and ($w.head_repository_id | type) == "number") as $known
      | [ $repo,
          (.id | tostring),
          (if (.name | test("^[A-Za-z0-9._-]+$")) then .name else "invalid-name" end),
          (if ($w.id | type) == "number" then ($w.id | tostring) else "-" end),
          ((.size_in_bytes // -1) | tostring),
          .created_at,
          (if ($known | not) then "unknown"
           elif $w.head_repository_id == $w.repository_id then "same"
           else "foreign" end) ]
      | join(" ")' <<< "$body"
    if [[ "$(jq '.artifacts | length' <<< "$body")" -lt 100 ]] \
      || jq -e --arg cutoff "$cutoff" '[.artifacts[].created_at | strings | select(. < $cutoff)] | length > 0' \
           <<< "$body" >/dev/null; then
      break
    fi
  done
  return 0
}

# ship_check_rules — 0 when SHIP_PROVENANCE_RULES is a non-empty array of
# well-formed rules whose ref regexes compile; otherwise prints why, returns 1.
ship_check_rules() {
  local err
  # shellcheck disable=SC2016 # jq program
  if ! err="$(jq -r '
      def str: type == "string" and length > 0;
      if type != "array" or length == 0 then error("not a non-empty array") else . end
      | .[] | if type != "object" then error("a rule is not an object")
        elif (keys - ["name", "caller", "reusable", "ref", "repository", "event", "head_branch"]) != []
          then error("unknown rule field in \(keys)")
        elif ((.name | str) and (.caller | str) and (.reusable | str)) | not
          then error("name, caller and reusable must be non-empty strings")
        elif (has("ref") and ((.ref | str) | not)) or (has("repository") and ((.repository | str) | not))
             or (has("event") and ((.event | str) | not))
          then error("ref, repository and event must be non-empty strings when set")
        elif has("head_branch") and .head_branch != "default" then error("head_branch must be \"default\"")
        else (if has("ref") then (.ref as $re | "" | test($re)) else true end) end
      | empty' <<< "$SHIP_PROVENANCE_RULES" 2>&1)"; then
    echo "${err:-not JSON}"
    return 1
  fi
  return 0
}

# ship_run_verdict <repo> <run_id> <attempt> [<default branch>]
# Asks the Actions API about the run. Prints the reason; returns
#   0  a run from the repository itself, not by Dependabot, whose attempt is at
#      least <attempt>, that satisfies a SHIP_PROVENANCE_RULES rule for its caller
#   1  the API answered and the run does not qualify
#   2  the API could not be asked or did not answer usably (transient)
# <default branch> is <repo>'s, from org discovery; empty fails a rule that
# requires the default branch.
ship_run_verdict() {
  local repo="$1" run_id="$2" attempt="$3" default_branch="${4:-}" run verdict
  run="$(_ship_gh api "repos/${repo}/actions/runs/${run_id}" 2>/dev/null)" || { echo "run-lookup-failed"; return 2; }
  jq -e 'type == "object" and (.id | type) == "number"' <<< "$run" >/dev/null 2>&1 || { echo "run-lookup-failed"; return 2; }
  # shellcheck disable=SC2016 # jq program
  verdict="$(jq -r --arg id "$run_id" --argjson attempt "$attempt" --arg repo "$repo" \
    --arg default_branch "$default_branch" --argjson rules "$SHIP_PROVENANCE_RULES" '
    # rule_reason($r): "ok" when the run satisfies rule $r, else the first failing check.
    def rule_reason($r):
      if ($r | has("repository"))
         and ($repo != $r.repository or .repository.full_name != $r.repository) then "wrong-repository"
      elif ($r | has("event")) and .event != $r.event then "wrong-event"
      elif $r.head_branch == "default"
           and ($default_branch == "" or .head_branch != $default_branch) then "not-default-branch"
      elif ([(.referenced_workflows // [])[]
             | select((.path | type) == "string" and (.path | startswith($r.reusable + "@")))
             | (.ref // (.path | sub("^[^@]*@"; ""))) | strings
             | select(($r | has("ref") | not) or test($r.ref))] | length) == 0 then "not-\($r.name)-run"
      else "ok" end;
    if (.id | tostring) != $id then "run-id-mismatch"
    elif ((.repository.id | type) != "number") or ((.head_repository.id | type) != "number")
         or (.head_repository.id != .repository.id) then "fork"
    elif ((.actor.login | type) != "string") or .actor.login == "" then "no-actor"
    elif ([.actor.login, .triggering_actor.login] | map(strings | ascii_downcase) | any(. == "dependabot[bot]")) then "dependabot"
    elif (.path | type) != "string" then "unknown-caller"
    else
      (.path | split("@")[0]) as $p
      | [$rules[] | select(.caller == $p)] as $mine
      | if ($mine | length) == 0 then "unknown-caller"
        else
          . as $run | [$mine[] | . as $r | $run | rule_reason($r)] as $reasons
          | if ($reasons | any(. == "ok")) | not then $reasons[0]
            elif ((.run_attempt | type) != "number") or (.run_attempt < $attempt) then "attempt-mismatch"
            else "trusted" end
        end
    end' <<< "$run" 2>/dev/null)" || { echo "run-lookup-failed"; return 2; }
  echo "$verdict"
  [[ "$verdict" == "trusted" ]]
}

ship_marker_key() { printf 'state/shipper/%s/%s-%s.json' "$1" "$2" "$3"; }

# ship_marker_exists <key> — 0 exists, 1 absent, 2 could not be checked.
# Uses ListObjectsV2 with the exact key as prefix: the shipper role may list only
# its own prefixes, and the .json suffix keeps 201-1 from matching 201-10.
ship_marker_exists() {
  local n
  n="$(aws s3api list-objects-v2 --bucket "$OTEL_S3_BUCKET" --prefix "$1" --max-keys 1 \
        --query KeyCount --output text 2>/dev/null)" || return 2
  case "$n" in
    0) return 1 ;;
    [1-9]*) return 0 ;;
    *) return 2 ;;
  esac
}

# ship_put <key> <file> <content-type>
ship_put() {
  aws s3api put-object --bucket "$OTEL_S3_BUCKET" --key "$1" --body "$2" \
    --content-type "$3" >/dev/null 2>&1
}

# ship_write_marker <key> <file> <repo> <run_id> <attempt> <artifact_id> <outcome> <reason> [<data key>...]
ship_write_marker() {
  local key="$1" file="$2" repo="$3" run_id="$4" attempt="$5" id="$6" outcome="$7" reason="$8"
  shift 8
  # Not `jq ... > file` alone: callers use this in a condition, where errexit is
  # off, so a failed jq would still upload an empty marker.
  jq -n --arg repo "$repo" --argjson run "$run_id" --argjson attempt "$attempt" \
    --argjson artifact "$id" --arg outcome "$outcome" --arg reason "$reason" \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg sweep "${GITHUB_RUN_ID:-local}" \
    '{repo: $repo, run_id: $run, run_attempt: $attempt, artifact_id: $artifact,
      outcome: $outcome, reason: $reason, at: $at, sweep_run_id: $sweep,
      keys: $ARGS.positional}' --args "$@" > "$file" || return 1
  [[ -s "$file" ]] || return 1
  ship_put "$key" "$file" application/json
}

# _ship_items <item>... — one markdown list line per item, as inline code.
_ship_items() {
  local item
  # shellcheck disable=SC2016 # the backticks are markdown, not an expansion
  for item in "$@"; do printf -- '- `%s`\n' "$item"; done
}

main() {
  local tool
  for tool in gh jq python3; do
    command -v "$tool" >/dev/null 2>&1 || { ship_log "ERROR: $tool is required"; return 2; }
  done

  local live=false mode_note=""
  if [[ "${SHIP_DRY_RUN:-true}" == "false" ]]; then
    if [[ -n "${OTEL_S3_BUCKET:-}" ]]; then
      live=true
      command -v aws >/dev/null 2>&1 || { ship_log "ERROR: aws is required in live mode"; return 2; }
    else
      mode_note="OTEL_S3_BUCKET is not set"
      ship_log "WARN: live requested but ${mode_note}; running dry-run"
    fi
  else
    mode_note="SHIP_DRY_RUN is not false"
  fi

  local check
  if ! check="$(python3 "${SCRIPT_DIR}/otel-ship-validate.py" --config "$SHIP_COLLECTOR_CONFIG" --check-config 2>&1)"; then
    ship_log "ERROR: the collector config cannot be read as redaction rules: ${check}"
    return 1
  fi

  if ! check="$(ship_check_rules)"; then
    ship_log "ERROR: SHIP_PROVENANCE_RULES is malformed: ${check}"
    return 1
  fi

  # One line per repository: <full_name> <default_branch|->. The default branch
  # feeds the rules that require it; "-" (unknown) fails them closed.
  local repos
  # shellcheck disable=SC2016 # jq program
  if ! repos="$(_ship_gh api "orgs/${ORG}/repos?per_page=100&type=all" --paginate 2>/dev/null \
      | jq -r '.[] | select(.archived == false)
               | select((.full_name | type) == "string" and (.full_name | test("^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")))
               | "\(.full_name) \(if (.default_branch | type) == "string" and (.default_branch | test("^[A-Za-z0-9._/-]+$"))
                                then .default_branch else "-" end)"')"; then
    ship_log "ERROR: org repo discovery for '${ORG}' failed; check that GH_TOKEN can read the org"
    return 1
  fi

  local work
  work="$(mktemp -d)"
  # shellcheck disable=SC2064 # expand now: $work is local
  trap "rm -rf '$work'" RETURN

  local -a rejected=() failed=() deferred=() shipped_list=()
  local n_shipped=0 n_seen=0 n_rejected=0 n_deferred=0 n_failed=0 n_list_failed=0
  local downloads=0 sweep_bytes=0 s3_error=false
  local -A verdict_cache=()

  local repo branch
  local -A default_branch=()
  : > "${work}/candidates"
  while IFS=' ' read -r repo branch; do
    [[ -n "$repo" ]] || continue
    # A temporary private security-advisory fork (<repo>-ghsa-xxxx-xxxx-xxxx)
    # has no Actions artifacts and the org token cannot list it: skip it rather
    # than warn on every sweep (#2748).
    [[ "$repo" =~ -ghsa-[a-z0-9]{4}-[a-z0-9]{4}-[a-z0-9]{4}$ ]] && continue
    [[ "${branch:--}" == "-" ]] || default_branch[$repo]="$branch"
    if ! ship_list_repo "$repo" >> "${work}/candidates"; then
      n_list_failed=$(( n_list_failed + 1 ))
    fi
  done <<< "$repos"

  local id name run_id size created origin
  while IFS=' ' read -r repo id name run_id size created origin; do
    [[ -n "${origin:-}" ]] || continue
    local tag="${repo} ${name}"

    # 1-4: cheap checks, never marked
    if ! [[ "$name" =~ ^otel-([1-9][0-9]{0,18})-([1-9][0-9]{0,8})$ ]]; then
      rejected+=("${tag}: bad-name"); n_rejected=$(( n_rejected + 1 ))
      ship_log "REJECT ${tag}: bad-name"; continue
    fi
    local name_run="${BASH_REMATCH[1]}" attempt="${BASH_REMATCH[2]}"
    case "$origin" in
      foreign)
        rejected+=("${tag}: fork"); n_rejected=$(( n_rejected + 1 ))
        ship_log "REJECT ${tag}: fork"; continue ;;
      unknown)
        failed+=("${tag}: run-unknown"); n_failed=$(( n_failed + 1 ))
        ship_log "SKIP ${tag}: the listing does not say which run uploaded it"; continue ;;
    esac
    if [[ "$name_run" != "$run_id" ]]; then
      rejected+=("${tag}: run-id-mismatch"); n_rejected=$(( n_rejected + 1 ))
      ship_log "REJECT ${tag}: run-id-mismatch (uploaded by run ${run_id})"; continue
    fi
    if ! [[ "$size" =~ ^[0-9]+$ ]] || (( size > SHIP_MAX_ARTIFACT_BYTES )); then
      rejected+=("${tag}: oversize"); n_rejected=$(( n_rejected + 1 ))
      ship_log "REJECT ${tag}: oversize (${size} bytes listed, cap ${SHIP_MAX_ARTIFACT_BYTES})"; continue
    fi
    if ! [[ "$created" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2})T ]]; then
      rejected+=("${tag}: bad-created-at"); n_rejected=$(( n_rejected + 1 ))
      ship_log "REJECT ${tag}: bad-created-at"; continue
    fi
    local dt="${BASH_REMATCH[1]}"
    local marker
    marker="$(ship_marker_key "$repo" "$run_id" "$attempt")"

    # 5: dedup
    if [[ "$live" == true ]]; then
      local mrc=0
      ship_marker_exists "$marker" || mrc=$?
      if [[ "$mrc" -eq 0 ]]; then
        n_seen=$(( n_seen + 1 )); continue
      elif [[ "$mrc" -eq 2 ]]; then
        failed+=("${tag}: marker-check-failed"); n_failed=$(( n_failed + 1 )); s3_error=true
        ship_log "SKIP ${tag}: the marker could not be checked"; continue
      fi
    fi

    # 6: per-sweep caps
    if (( downloads >= SHIP_MAX_ARTIFACTS || sweep_bytes + size > SHIP_MAX_SWEEP_BYTES )); then
      deferred+=("${tag}"); n_deferred=$(( n_deferred + 1 ))
      ship_log "DEFER ${tag}: per-sweep cap reached"; continue
    fi

    # 7: provenance
    local verdict vrc=0
    if [[ -n "${verdict_cache[$repo/$run_id/$attempt]:-}" ]]; then
      verdict="${verdict_cache[$repo/$run_id/$attempt]}"
    else
      verdict="$(ship_run_verdict "$repo" "$run_id" "$attempt" "${default_branch[$repo]:-}")" || vrc=$?
      [[ "$vrc" -eq 2 ]] || verdict_cache[$repo/$run_id/$attempt]="$verdict"
    fi
    if [[ "$vrc" -eq 2 ]]; then
      failed+=("${tag}: ${verdict}"); n_failed=$(( n_failed + 1 ))
      ship_log "SKIP ${tag}: ${verdict}"; continue
    fi
    if [[ "$verdict" != "trusted" ]]; then
      rejected+=("${tag}: ${verdict}"); n_rejected=$(( n_rejected + 1 ))
      ship_log "REJECT ${tag}: ${verdict}"
      if [[ "$live" == true ]] && ! ship_write_marker "$marker" "${work}/marker.json" \
          "$repo" "$run_id" "$attempt" "$id" rejected "$verdict"; then
        s3_error=true; ship_log "WARN ${tag}: the rejected marker could not be written"
      fi
      continue
    fi

    # 8: download + validate
    downloads=$(( downloads + 1 )); sweep_bytes=$(( sweep_bytes + size ))
    local zip="${work}/a-${id}.zip" out="${work}/x-${id}"
    if ! _ship_gh api "repos/${repo}/actions/artifacts/${id}/zip" > "$zip" 2>/dev/null; then
      failed+=("${tag}: download-failed"); n_failed=$(( n_failed + 1 ))
      ship_log "SKIP ${tag}: download failed or timed out"; rm -f "$zip"; continue
    fi
    local vout vrc2=0
    vout="$(python3 "${SCRIPT_DIR}/otel-ship-validate.py" --config "$SHIP_COLLECTOR_CONFIG" \
              --max-bytes "$SHIP_MAX_ARTIFACT_BYTES" --out-dir "$out" "$zip" 2>&1)" || vrc2=$?
    rm -f "$zip"
    if [[ "$vrc2" -ne 0 ]]; then
      local reason
      # The reason can name keys from the artifact: keep it to plain characters.
      reason="$(printf '%s\n' "$vout" | grep -m1 '^REJECT: ' | sed 's/^REJECT: //' \
                | sed 's/[^][A-Za-z0-9 ._:/()=,?-]/?/g' | cut -c1-200 || true)"
      [[ -n "$reason" ]] || reason="validator exit ${vrc2}"
      if [[ "$vrc2" -ne 1 ]]; then
        # Not a verdict on the artifact (config or internal error): retry later.
        failed+=("${tag}: validator-error"); n_failed=$(( n_failed + 1 ))
        ship_log "SKIP ${tag}: the validator failed (exit ${vrc2}): ${reason}"
        rm -rf "$out"; continue
      fi
      rejected+=("${tag}: ${reason}"); n_rejected=$(( n_rejected + 1 ))
      ship_log "REJECT ${tag}: ${reason}"
      if [[ "$live" == true ]] && ! ship_write_marker "$marker" "${work}/marker.json" \
          "$repo" "$run_id" "$attempt" "$id" rejected "validation"; then
        s3_error=true; ship_log "WARN ${tag}: the rejected marker could not be written"
      fi
      rm -rf "$out"; continue
    fi

    # 9: upload, then the marker
    local -a keys=()
    local f signal
    for f in otel-logs.jsonl otel-metrics.jsonl; do
      [[ -f "${out}/${f}" ]] || continue
      signal="${f#otel-}"; signal="${signal%.jsonl}"
      keys+=("raw/source=ci/dt=${dt}/signal=${signal}/${repo//\//.}.${run_id}-${attempt}.jsonl")
    done
    if [[ "$live" != true ]]; then
      shipped_list+=("${tag}: would ship ${keys[*]}")
      n_shipped=$(( n_shipped + 1 ))
      ship_log "DRY-RUN would ship ${tag} -> ${keys[*]}"
      rm -rf "$out"; continue
    fi
    local ok=true k
    for k in "${keys[@]}"; do
      signal="${k#*/signal=}"; signal="${signal%%/*}"
      if ! ship_put "$k" "${out}/otel-${signal}.jsonl" application/x-ndjson; then
        ok=false; break
      fi
    done
    if [[ "$ok" == true ]] && ship_write_marker "$marker" "${work}/marker.json" \
        "$repo" "$run_id" "$attempt" "$id" shipped "" "${keys[@]}"; then
      shipped_list+=("${tag}: ${keys[*]}")
      n_shipped=$(( n_shipped + 1 ))
      ship_log "SHIPPED ${tag} -> ${keys[*]}"
    else
      failed+=("${tag}: upload-failed"); n_failed=$(( n_failed + 1 )); s3_error=true
      ship_log "FAIL ${tag}: upload failed; no marker written, retried next sweep"
    fi
    rm -rf "$out"
  done < "${work}/candidates"

  # Summary (stdout)
  printf '## OTel shipper\n\n'
  if [[ "$live" == true ]]; then
    printf 'Mode: **LIVE**\n\n'
  else
    printf 'Mode: **DRY-RUN** (%s). Nothing was written to S3.\n\n' "$mode_note"
  fi
  printf -- '- %s: %d\n' "shipped" "$n_shipped" "already shipped" "$n_seen" \
    "rejected" "$n_rejected" "deferred" "$n_deferred" "failed" "$n_failed" \
    "repo listings failed" "$n_list_failed"
  if (( ${#shipped_list[@]} )); then
    printf '\n### %s\n\n' "$([[ "$live" == true ]] && echo Shipped || echo 'Would ship')"
    _ship_items "${shipped_list[@]}"
  fi
  if (( ${#rejected[@]} )); then
    printf '\n### Rejected\n\n'
    _ship_items "${rejected[@]}"
  fi
  if (( ${#deferred[@]} )); then
    printf '\n### Deferred to the next sweep\n\n'
    _ship_items "${deferred[@]}"
  fi
  if (( ${#failed[@]} )); then
    printf '\n### Failed (retried next sweep)\n\n'
    _ship_items "${failed[@]}"
  fi

  if [[ "$s3_error" == true ]]; then
    ship_log "ERROR: at least one S3 call failed"
    return 1
  fi
  return 0
}

# Only run main when executed directly (not when sourced by tests).
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
