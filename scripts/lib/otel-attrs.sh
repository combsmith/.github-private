# shellcheck shell=bash
# scripts/lib/otel-attrs.sh — build OTEL_RESOURCE_ATTRIBUTES for an agent session
# (#2707, epic #2703, ADR-0019 decision 4).
#
# Every record Claude Code exports carries these resource attributes, and the
# skill-behavior analytics join on them. The collector config (otel/collector.yaml)
# keeps exactly these keys on its redaction allowlist; a key added here must be
# added there too (tests/otel_attrs.bats checks it).
#
#   source              claude-code-ci | claude-code-laptop (OTEL_SOURCE overrides,
#                       e.g. a later surface such as Antigravity adds its own value)
#   persona             OTEL_PERSONA (the persona/agent running the session)
#   ring                release ring of the reusable that ran the session, see
#                       otel_ring_from_ref below
#   github.repository   GITHUB_REPOSITORY
#   github.workflow     GITHUB_WORKFLOW (the workflow NAME, not its ref)
#   github.run_id       GITHUB_RUN_ID
#   github.run_attempt  GITHUB_RUN_ATTEMPT
#   github.pr_number    extracted from GITHUB_REF (refs/pull/<n>/merge)
#   github.issue_number ISSUE_NUMBER
#   tier                OTEL_TIER: the task tier (triage, deep, action, ...), set by
#                       a job whose one Claude call has a fixed tier. engine.sh adds
#                       it per call instead (_claude_chain_invoke, #3044)
#
# Ring source. The decision record takes the ring from the OIDC `job_workflow_ref`
# claim: it names the CALLED reusable and the ref it ran at, e.g.
# `combsmith/.github-private/.github/workflows/dev-lead-reusable.yml@refs/tags/dev-lead/v1-ring0`.
# Actions does not put that claim in the job env, so the caller of this function
# passes it in OTEL_JOB_WORKFLOW_REF. FALLBACK: when OTEL_JOB_WORKFLOW_REF is unset
# or empty, the ring is derived from GITHUB_WORKFLOW_REF (`github.workflow_ref`).
# Inside a reusable workflow that names the CALLER's workflow file and ref (for a
# caller stub, usually `@refs/heads/main` -> ring "main"), not the channel the
# reusable was pinned at, so the fallback tells "ran from a branch/PR" apart but
# cannot tell ring0 from stable. Story 5 (workflow wiring) should set
# OTEL_JOB_WORKFLOW_REF wherever the claim is available.
#
# Encoding follows the OTel env-var format: `key=value` pairs joined by commas,
# values percent-encoded as W3C Baggage values. An attribute whose env var is unset
# or empty is omitted (never `key=`).
#
# All functions are PURE: args / env -> stdout, no network, no files, no exported
# or modified variables. Sourcing defines functions only; it runs nothing and does
# not call `set`. Unit-tested in tests/otel_attrs.bats.

# Longest encoded value the OpenTelemetry JS SDK (which Claude Code uses) accepts
# is 255 characters (otel_attr_escape's local max_len). A longer value makes it
# reject the WHOLE attribute list, so values are cut to fit. Kept function-local so
# sourcing this file sets no variable in the caller.

# otel_attr_escape <value>
#   Percent-encode <value> for OTEL_RESOURCE_ATTRIBUTES. Unreserved characters
#   [A-Za-z0-9._~-] and '/', ':', '@' pass through; every other byte, including
#   ',', '=', ';', space, '"', '\', '%', control characters and each byte of a
#   non-ASCII UTF-8 character, becomes %XX. The result is cut to at most
#   255 characters at a character boundary: a %XX escape or a
#   multi-byte UTF-8 character is never split (a split one fails to decode, and
#   the SDK then drops every resource attribute).
otel_attr_escape() {
  local value="${1:-}" out="" char piece code i n
  local -r max_len=255
  local LC_ALL=C
  n="${#value}"
  i=0
  while (( i < n )); do
    char="${value:i:1}"
    if [[ "$char" == [A-Za-z0-9._~/:@-] ]]; then
      piece="$char"
      i=$(( i + 1 ))
    else
      # Encode the whole UTF-8 character: this byte plus any continuation bytes
      # (0x80-0xBF) that follow it, so the cap below drops it whole or not at all.
      printf -v code '%d' "'$char"
      (( code < 0 )) && code=$(( code + 256 ))
      printf -v piece '%%%02X' "$code"
      i=$(( i + 1 ))
      if (( code >= 0xC0 )); then
        while (( i < n )); do
          printf -v code '%d' "'${value:i:1}"
          (( code < 0 )) && code=$(( code + 256 ))
          (( code >= 0x80 && code < 0xC0 )) || break
          printf -v piece '%s%%%02X' "$piece" "$code"
          i=$(( i + 1 ))
        done
      fi
    fi
    (( ${#out} + ${#piece} <= max_len )) || break
    out+="$piece"
  done
  printf '%s\n' "$out"
}

# otel_ring_from_ref <workflow_ref>
#   Classify a workflow ref (`<owner>/<repo>/<path>@<ref>`, the shape of both the
#   `job_workflow_ref` claim and GITHUB_WORKFLOW_REF) into a ring:
#     refs/tags/<name>/v<M>-<tier>  -> <tier>    (stable|next|ring0|ring1, ADR-0002)
#     refs/tags/<name>/<tier>       -> <tier>    (legacy bare-tier channel)
#     refs/tags/<name>/vX.Y.Z       -> release   (immutable release pin)
#     refs/heads/main               -> main
#     refs/heads/<other>            -> branch
#     refs/pull/<n>/...             -> pr
#     <40-hex sha>                  -> sha
#     anything else                 -> unknown
#   An empty ref prints nothing, so the attribute is omitted.
otel_ring_from_ref() {
  local ref="${1:-}" at tier
  [[ -n "$ref" ]] || return 0
  if [[ "$ref" != *@* ]]; then
    printf 'unknown\n'
    return 0
  fi
  at="${ref##*@}"
  case "$at" in
    refs/tags/*)
      if [[ "$at" =~ ^refs/tags/[^/]+/v[0-9]+-(stable|next|ring0|ring1)$ ]]; then
        tier="${BASH_REMATCH[1]}"
      elif [[ "$at" =~ ^refs/tags/[^/]+/v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        tier="release"
      elif [[ "$at" =~ ^refs/tags/[^/]+/(stable|next|ring0|ring1)$ ]]; then
        tier="${BASH_REMATCH[1]}"
      else
        tier="unknown"
      fi ;;
    refs/heads/main) tier="main" ;;
    refs/heads/*) tier="branch" ;;
    refs/pull/*) tier="pr" ;;
    *)
      if [[ "$at" =~ ^[0-9a-f]{40}$ ]]; then tier="sha"; else tier="unknown"; fi ;;
  esac
  printf '%s\n' "$tier"
}

# otel_attrs_encode <key> <value> [<key> <value> ...]
#   Join the pairs, in argument order, as `key=<escaped value>` separated by
#   commas. A pair with an empty value is skipped. Keys are emitted as given (the
#   callers pass fixed, safe keys). Prints nothing when every value is empty.
#   Exit 2 on an odd number of arguments.
otel_attrs_encode() {
  if (( $# % 2 != 0 )); then
    echo "otel_attrs_encode: expected <key> <value> pairs, got $# arguments" >&2
    return 2
  fi
  local out="" key value
  while (( $# > 0 )); do
    key="$1" value="$2"
    shift 2
    [[ -n "$value" ]] || continue
    out+="${out:+,}${key}=$(otel_attr_escape "$value")"
  done
  printf '%s\n' "$out"
}

# otel_resource_attributes
#   Print the OTEL_RESOURCE_ATTRIBUTES value for this session, built from the
#   GitHub env described at the top of this file. The caller exports it; this
#   function does not, and it does not merge with an existing value.
otel_resource_attributes() {
  local source="${OTEL_SOURCE:-}" ref="${OTEL_JOB_WORKFLOW_REF:-}" pr_number="${PR_NUMBER:-}"
  if [[ -z "$source" ]]; then
    if [[ "${GITHUB_ACTIONS:-}" = "true" ]]; then
      source="claude-code-ci"
    else
      source="claude-code-laptop"
    fi
  fi
  [[ -n "$ref" ]] || ref="${GITHUB_WORKFLOW_REF:-}"
  # An explicit PR_NUMBER wins (dispatch and comment-triggered runs have no pull
  # ref). Otherwise take it from GITHUB_REF (refs/pull/<n>/merge or /head).
  # Matched in a subshell so the caller's BASH_REMATCH is left untouched.
  if [[ -z "$pr_number" ]]; then
    pr_number="$(
      if [[ "${GITHUB_REF:-}" =~ ^refs/pull/([0-9]+)/ ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
      fi
    )"
  fi
  otel_attrs_encode \
    source "$source" \
    persona "${OTEL_PERSONA:-}" \
    ring "$(otel_ring_from_ref "$ref")" \
    github.repository "${GITHUB_REPOSITORY:-}" \
    github.workflow "${GITHUB_WORKFLOW:-}" \
    github.run_id "${GITHUB_RUN_ID:-}" \
    github.run_attempt "${GITHUB_RUN_ATTEMPT:-}" \
    github.pr_number "$pr_number" \
    github.issue_number "${ISSUE_NUMBER:-}" \
    tier "${OTEL_TIER:-}"
}
