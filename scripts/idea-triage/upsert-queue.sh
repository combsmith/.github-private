#!/usr/bin/env bash
# upsert-queue.sh — find-or-create the single "Idea Promotion Queue" tracking
# issue and replace its body with the freshly-ranked shortlist. Idempotent:
# one issue, rewritten each run. Honors DRY_RUN.
#
# The queue issue is purely informational — a human reads it and decides which
# ideas to bless by adding `idea:approved` to the corresponding Discussion
# (which then fires initiative-planner.yml). Triage never auto-approves.
#
# Env:
#   REPO             owner/repo (required)
#   QUEUE_BODY_PATH  file holding the new issue body markdown (required)
#   QUEUE_TITLE      tracking issue title (default below)
#   QUEUE_LABEL      tracking issue label (default: idea-triage)
#   DRY_RUN / DRY_RUN_LOG  "1" => log instead of mutate
set -euo pipefail

REPO="${REPO:?REPO required}"
QUEUE_BODY_PATH="${QUEUE_BODY_PATH:?QUEUE_BODY_PATH required}"
QUEUE_TITLE="${QUEUE_TITLE:-🧭 Idea Promotion Queue}"
QUEUE_LABEL="${QUEUE_LABEL:-idea-triage}"

[[ -s "$QUEUE_BODY_PATH" ]] || { echo "::error::queue body '$QUEUE_BODY_PATH' missing or empty" >&2; exit 1; }

# Private-key header (#2965): redact.sh drops everything after a BEGIN ...
# PRIVATE KEY header that has no footer, so a footerless header mid-body would
# overwrite the queue issue with only the text above it. A queue body never
# needs one, so reject any such header before redaction and before any gh call,
# as aw-readme-refresh.sh's redact_content does (same pattern as redact.sh).
# grep exits 1 for no match and 2 for an error; only 1 lets the run go on. It
# reads the body through `<`, as the redaction does, so both see the same file
# (a path of `-` would otherwise make grep read stdin). A failed redirect also
# exits 1, so the body must first be a readable regular file.
if [[ ! -f "$QUEUE_BODY_PATH" || ! -r "$QUEUE_BODY_PATH" ]]; then
  echo "::error::could not scan queue body for a private-key header; not posting" >&2
  exit 1
fi
key_rc=0
grep -qE -- '-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----' < "$QUEUE_BODY_PATH" || key_rc=$?
if [[ "$key_rc" -ne 1 ]]; then
  if [[ "$key_rc" -eq 0 ]]; then
    echo "::error::queue body holds a private-key header; not posting" >&2
  else
    echo "::error::could not scan queue body for a private-key header; not posting" >&2
  fi
  exit 1
fi

# redact_for_markdown (#2965, #3196): Claude writes the queue body and it lands in a
# public issue, so the script posts a redacted copy, without HTML comments (one can
# split a token that GitHub then shows whole). Fail closed: if redact.sh cannot
# be loaded or redaction fails, `set -e` stops the script before any gh write.
# shellcheck source=../lib/redact.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/redact.sh"
REDACTED_BODY="$(mktemp)"
trap 'rm -f "$REDACTED_BODY"' EXIT
# A comment can also split a key header, which the scan above then misses (#3196).
redact_strip_html_comments < "$QUEUE_BODY_PATH" > "$REDACTED_BODY"
key_rc=0
grep -qE -- '-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----' < "$REDACTED_BODY" || key_rc=$?
if [[ "$key_rc" -ne 1 ]]; then
  echo "::error::queue body holds a private-key header once its HTML comments are removed (or could not be scanned); not posting" >&2
  exit 1
fi
redact_for_markdown < "$QUEUE_BODY_PATH" > "$REDACTED_BODY"
grep -q '[^[:space:]]' "$REDACTED_BODY" || { echo "::error::queue body is empty after redaction; not posting" >&2; exit 1; }

_is_dry_run() { [[ "${DRY_RUN:-0}" = "1" ]]; }
_dry_log() { printf '%s\n' "$1" >>"${DRY_RUN_LOG:-./dry-run.jsonl}"; }

# Locate an existing open queue issue by exact title (scoped by label).
existing=""
if ! _is_dry_run; then
  if ! existing="$(gh issue list --repo "$REPO" --label "$QUEUE_LABEL" --state open \
    --json number,title --jq \
    --arg t "$QUEUE_TITLE" 'map(select(.title == $t)) | (.[0].number // "")' 2>/dev/null)"; then
    echo "::error::failed to query existing queue issues in ${REPO}" >&2
    exit 1
  fi
fi

if _is_dry_run; then
  _dry_log "$(jq -nc --arg op upsert_queue --arg title "$QUEUE_TITLE" \
    --arg label "$QUEUE_LABEL" --rawfile body "$REDACTED_BODY" \
    '{op:$op, title:$title, label:$label, body_len:($body|length)}')"
  echo "[dry-run] would upsert queue issue '${QUEUE_TITLE}'"
  exit 0
fi

if [[ -n "$existing" ]]; then
  gh issue edit "$existing" --repo "$REPO" --body-file "$REDACTED_BODY" >/dev/null
  echo "updated queue issue #${existing}"
else
  # Ensure the label exists (ignore failure if it already does).
  gh label create "$QUEUE_LABEL" --repo "$REPO" \
    --description "Idea-triage tracking issue" --color ededed 2>/dev/null || true
  url="$(gh issue create --repo "$REPO" --title "$QUEUE_TITLE" \
    --label "$QUEUE_LABEL" --body-file "$REDACTED_BODY")"
  echo "created queue issue ${url}"
fi
