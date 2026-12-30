#!/usr/bin/env bash
# foundation-prompt.sh — split a prompt template into the text that is the same on
# every run and the text that is not (#3038, epic #2703).
#
# Policy and rationale: docs/prompt-foundation-prefix.md.
#
# A template marks its stable blocks with two lines, each alone on its line:
#
#   <!-- FOUNDATION:BEGIN -->
#   ...instructions that are the same on every run...
#   <!-- FOUNDATION:END -->
#
# From a template T and a prompt path P the caller renders up to three files:
#
#   P         the complete prompt, markers dropped. Every engine can use it.
#   P.system  the stable blocks, VERBATIM: nothing is substituted, so the bytes are
#             the same for every run. engine.sh appends it to Claude's system prompt.
#   P.run     everything else, with this run's values. Claude's user message.
#
# The TEMPLATE is split, before any value is substituted. Issue bodies, comments
# and logs are therefore never scanned for markers and cannot reach P.system.
#
# Sourced library: no top-level side effects and no `set -euo pipefail`, which would
# change the caller's shell options (same exception as issue-comments.sh).

FP_BEGIN='<!-- FOUNDATION:BEGIN -->'
FP_END='<!-- FOUNDATION:END -->'

# fp_has_foundation <template>: true when the template has at least one stable
# block and every marker is paired. An unpaired marker means "do not split".
fp_has_foundation() {
  awk -v b="$FP_BEGIN" -v e="$FP_END" '
    $0 == b { if (open) bad = 1; open = 1; n++; next }
    $0 == e { if (!open) bad = 1; open = 0 }
    END { exit !(n > 0 && !open && !bad) }' "$1" 2>/dev/null
}

# fp_full_template <template>: the template without the marker lines.
fp_full_template() {
  awk -v b="$FP_BEGIN" -v e="$FP_END" '$0 != b && $0 != e' "$1"
}

# _fp_blocks <template>: the stable blocks, verbatim.
_fp_blocks() {
  awk -v b="$FP_BEGIN" -v e="$FP_END" '
    $0 == b { open = 1; next }
    $0 == e { open = 0; print ""; next }
    open' "$1"
}

# fp_declared_vars <template>: the names in its <!-- VARIABLES: --> header, one per line.
fp_declared_vars() {
  sed -n 's/^<!-- VARIABLES: \(.*\) -->$/\1/p' "$1" | head -n 1 | tr ',' '\n' | tr -d ' ' | sed '/^$/d'
}

# fp_foundation_vars <template>: the declared names its stable blocks mention.
fp_foundation_vars() {
  local blocks name
  blocks="$(_fp_blocks "$1")"
  while IFS= read -r name; do
    if grep -qE "\\\$(\\{${name}[^A-Za-z0-9_]|${name}([^A-Za-z0-9_]|\$))" <<< "$blocks"; then
      printf '%s\n' "$name"
    fi
  done < <(fp_declared_vars "$1")
}

# fp_system_text <template>: the content of P.system.
fp_system_text() {
  cat <<'EOF'
# Standing instructions

These instructions are the same on every run. The user message holds this run's context: the work item, its data, and a "Run values" list.

- A placeholder such as `${REPO}` stands for the value of that name in "Run values". Write the value itself wherever you use it, above all inside single quotes, where a shell does not expand it.
- "Above" and "below" can point at a section of the user message.

EOF
  _fp_blocks "$1"
}

# fp_run_template <template>: the template for P.run. It still has to be rendered.
fp_run_template() {
  local names name
  awk -v b="$FP_BEGIN" -v e="$FP_END" '
    $0 == b { skip = 1; next }
    $0 == e { skip = 0; next }
    !skip' "$1"
  names="$(fp_foundation_vars "$1")"
  printf '\n## Run values\n\n'
  printf 'Follow the standing instructions in your system prompt. Their placeholders have these values:\n\n'
  while IFS= read -r name; do
    # shellcheck disable=SC2016  # a literal ${NAME}, substituted when P.run is rendered
    [[ -z "$name" ]] || printf -- '- `%s`: `${%s}`\n' "$name" "$name"
  done <<< "$names"
}

# fp_render <render_fn> <template> <prompt_file>
# Writes P, and P.system + P.run when the template has stable blocks. <render_fn>
# is the caller's own substitution: `render_fn <template> <output>`. A failure to
# write the split leaves P alone, and the run uses the complete prompt.
fp_render() {
  local render_fn="$1" template="$2" prompt="$3" tmp rc=0
  rm -f "$prompt.system" "$prompt.run"
  tmp="$(mktemp "${TMPDIR:-/tmp}/foundation-prompt.XXXXXX")" || return 1
  { fp_full_template "$template" > "$tmp" && "$render_fn" "$tmp" "$prompt"; } || rc=$?
  if [[ "$rc" -eq 0 ]] && fp_has_foundation "$template"; then
    if ! { fp_system_text "$template" > "$prompt.system" \
           && fp_run_template "$template" > "$tmp" \
           && "$render_fn" "$tmp" "$prompt.run"; }; then
      echo "::warning::could not split $(basename "$template") for the prompt cache; using the complete prompt" >&2
      rm -f "$prompt.system" "$prompt.run"
    fi
  fi
  rm -f "$tmp"
  return "$rc"
}

# fp_cleanup <prompt_file>: remove a rendered prompt and its split.
fp_cleanup() {
  [[ -n "${1:-}" ]] || return 0
  rm -f "$1" "$1.system" "$1.run"
}
