#!/usr/bin/env bash
# shellcheck shell=bash
set -euo pipefail
# scripts/lib/alert-adapters.sh — the blocked-session alert adapter framework
# (#2815, epic #2812). Doc: docs/otel-laptop-setup.md, "Blocked-session phone
# alerts".
#
# A harness (Claude Code, Antigravity, ...) reaches the maintainer's phone through
# its OWN native alert channel. There is no shared transport: each harness has one
# adapter file, scripts/hooks/alerts/<name>.sh, that turns its channel on. The
# adapter is sourced in a subshell and sets four things:
#
#   ALERT_ADAPTER_STATUS   onboarded | experimental
#   alert_detect           exit 0 when the harness is installed on this machine
#   alert_configure [1]    turn the native channel on, idempotently, touching no
#                          unrelated key; "1" means dry run (print, write nothing)
#   alert_verify_steps     print the exit-check steps for the maintainer
#
# `otel-laptop-setup.sh alerts` is the only caller of the selection; adapters use
# the settings helpers below. Selection is pure (ADR-0004): it takes the choice
# and an inventory and prints a plan, and touches nothing.

# alert_name_valid <name>
#   A plain adapter name: lower-case letters, digits, '-' and '_'. Anything else
#   (a '/', '..', upper case) is never looked up as a file.
alert_name_valid() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9_-]*$ ]]
}

# alert_select <choice> <inventory>
#   <choice>     the ALERT_HARNESSES value: comma-separated names, spaces allowed.
#                Empty means the default: every detected onboarded adapter.
#   <inventory>  one line per adapter file: NAME<TAB>STATUS<TAB>DETECTED(1|0)
#   Prints one line per decision, in inventory order for the default and in the
#   order given for a named list:
#     run<TAB>NAME
#     skip<TAB>NAME<TAB>REASON
#   An experimental adapter runs only when named. A named harness with no
#   adapter, or one that is not installed, is skipped with a reason.
alert_select() {
  local choice="$1" inventory="$2" name status detected raw found inv_name inv_status inv_detected
  local -a names=() seen=()
  if [[ -z "${choice//[[:space:],]/}" ]]; then
    while IFS=$'\t' read -r name status detected; do
      [[ -n "$name" ]] || continue
      _alert_decide "$name" "$status" "$detected" default
    done <<<"$inventory"
    return 0
  fi
  IFS=',' read -r -a names <<<"$choice"
  for raw in "${names[@]}"; do
    name="${raw//[[:space:]]/}"
    [[ -n "$name" ]] || continue
    # A name given twice is decided once.
    if [[ " ${seen[*]-} " == *" ${name} "* ]]; then
      continue
    fi
    seen+=("$name")
    if ! alert_name_valid "$name"; then
      printf 'skip\t%s\tno adapter (not a valid adapter name)\n' "$name"
      continue
    fi
    # A plain read loop: no awk process per named harness.
    found=0
    while IFS=$'\t' read -r inv_name inv_status inv_detected; do
      if [[ "$inv_name" == "$name" ]]; then
        status="$inv_status"
        detected="$inv_detected"
        found=1
        break
      fi
    done <<<"$inventory"
    if ((!found)); then
      printf 'skip\t%s\tno adapter in scripts/hooks/alerts/\n' "$name"
      continue
    fi
    _alert_decide "$name" "$status" "$detected" named
  done
}

# _alert_decide <name> <status> <detected> <default|named>
_alert_decide() {
  local name="$1" status="$2" detected="$3" mode="$4"
  case "$status" in
    onboarded|experimental) ;;
    *) printf 'skip\t%s\tinvalid status %s (want onboarded or experimental)\n' "$name" "'${status}'"; return 0 ;;
  esac
  if [[ "$mode" == default && "$status" == experimental ]]; then
    printf 'skip\t%s\texperimental; name it in ALERT_HARNESSES to run it\n' "$name"
  elif [[ "$detected" != 1 ]]; then
    printf 'skip\t%s\tnot installed on this machine\n' "$name"
  else
    printf 'run\t%s\n' "$name"
  fi
}

# _alert_settings_doc <file>
#   The file's JSON object, or {} when it does not exist. Fails when the file
#   exists but is not exactly one JSON object (a stream of values is rejected).
_alert_settings_doc() {
  local file="$1"
  if [[ ! -e "$file" ]]; then
    echo '{}'
    return 0
  fi
  if ! jq -e -s 'length == 1 and (.[0] | type == "object")' "$file" >/dev/null 2>&1; then
    echo "alerts: ${file} exists but is not a JSON object; fix or move it, then rerun" >&2
    return 3
  fi
  jq . "$file"
}

# alert_merge_keys <file> <json-object>
#   Print the file's document with the object's top-level keys set. Every other
#   key is kept as it was.
alert_merge_keys() {
  local file="$1" add="$2" doc
  jq -e 'type == "object"' <<<"$add" >/dev/null 2>&1 \
    || { echo "alerts: keys to merge must be a JSON object" >&2; return 2; }
  doc="$(_alert_settings_doc "$file")" || return $?
  jq --argjson add "$add" '. + $add' <<<"$doc"
}

# alert_merge_hooks <file> <hooks-json>
#   Print the file's document with hook entries merged into its `hooks` key.
#   <hooks-json> has the settings shape: {"<Event>": [{"matcher": "...",
#   "hooks": [{"type": "command", "command": "..."}]}]}. A group whose matcher is
#   already present gains only the hook entries it lacks; any other group is
#   appended. An entry already present is never added twice, so a re-run is a
#   no-op. Other events, groups, hooks and keys are kept.
alert_merge_hooks() {
  local file="$1" add="$2" doc
  jq -e 'type == "object" and all(.[]; type == "array" and all(.[]; type == "object" and ((.hooks // []) | type) == "array"))' \
    <<<"$add" >/dev/null 2>&1 \
    || { echo "alerts: hooks must be an object of event arrays of matcher groups" >&2; return 2; }
  doc="$(_alert_settings_doc "$file")" || return $?
  jq --argjson add "$add" '
    def merge_group($g):
      # Hooks already present in ANY group with this matcher are not added again.
      ([.[] | select((.matcher // "") == ($g.matcher // "")) | (.hooks // [])[]]) as $have
      | ([($g.hooks // [])[] | select(. as $h | any($have[]; . == $h) | not)]) as $new
      | (first(range(length) as $k | select((.[$k].matcher // "") == ($g.matcher // "")) | $k) // null) as $i
      | if $i == null then . + [$g]
        elif ($new | length) == 0 then .
        else .[$i].hooks = ((.[$i].hooks // []) + $new)
        end;
    .hooks = (reduce ($add | to_entries[]) as $e ((.hooks // {});
      .[$e.key] = reduce $e.value[] as $g ((.[$e.key] // []); merge_group($g))))
  ' <<<"$doc"
}

# _alert_snapshot <file>
#   A checksum of the file's bytes, or "absent"; compared to detect a concurrent save.
_alert_snapshot() {
  if [[ -e "$1" ]]; then cksum <"$1"; else echo absent; fi
}

# alert_write_settings <file> <document> [dry-run: 1] [snapshot]
#   Write <document> to <file>, idempotently. When the file already holds the
#   same JSON, nothing is written and no backup is made. Otherwise an existing
#   file is backed up to <file>.bak.<timestamp>.<random> (unique per write, so an
#   earlier backup is never overwritten) and replaced atomically, keeping
#   its mode; a symlink is written through, so it stays a link. A dry run prints the target and the document and writes nothing.
alert_write_settings() {
  local file="$1" doc="$2" dry="${3:-0}" snap="${4-}" through_link=0 dir tmp bak
  if [[ "$dry" == 1 ]]; then
    echo "# target: ${file}"
    printf '%s\n' "$doc"
    return 0
  fi
  if [[ -e "$file" ]] && [[ "$(jq -S . "$file" 2>/dev/null)" == "$(jq -S . <<<"$doc")" ]]; then
    echo "alerts: ${file} unchanged (already configured)" >&2
    return 0
  fi
  if [[ -L "$file" ]]; then
    # A symlinked settings file (a dotfiles checkout, say) is written through
    # the link: resolve it and stage, back up and rename beside the real target,
    # so the link survives and a failure before the rename leaves it untouched.
    file="$(readlink -f "$file")" || { echo "alerts: cannot resolve ${file}" >&2; return 3; }
    through_link=1
  fi
  dir="$(dirname "$file")"
  mkdir -p "$dir" || { echo "alerts: cannot create ${dir}" >&2; return 3; }
  tmp="$(mktemp "${dir}/.$(basename "$file").XXXXXX")" || { echo "alerts: cannot write ${dir}" >&2; return 3; }
  if [[ -e "$file" ]]; then
    # cp -p first, then truncate-and-write, so the new file keeps the old mode.
    # chmod u+w: a read-only original must not make the temp file unwritable.
    # The backup name carries a random suffix: two writes in one second must not
    # share a backup, or the second would overwrite the first's recovery copy.
    bak="$(mktemp "${file}.bak.$(date +%Y%m%d%H%M%S).XXXXXX")" || bak=""
    if ! { [[ -n "$bak" ]] && cp -p "$file" "$tmp" && chmod u+w "$tmp" && cp -p "$file" "$bak"; }; then
      rm -f "$tmp" "$bak"
      echo "alerts: cannot back up ${file}" >&2
      return 3
    fi
  fi
  # Fail rather than replace an edit the merge did not include (a save made
  # since the file was read). This is a best-effort check, not a lock: a save
  # between this comparison and the rename below is lost from the target AND the
  # backup. Stop the harness and other settings editors before running alerts.
  if [[ -n "$snap" && "$(_alert_snapshot "$file")" != "$snap" ]]; then
    rm -f "$tmp"
    echo "alerts: ${file} changed while it was being updated; nothing replaced, rerun" >&2
    return 3
  fi
  # Re-apply the original's read-only bit once the content is in.
  if ! { printf '%s\n' "$doc" > "$tmp" && { [[ -w "$file" ]] || [[ ! -e "$file" ]] || chmod u-w "$tmp"; } && mv -f "$tmp" "$file"; }; then
    rm -f "$tmp"
    echo "alerts: cannot write ${file}" >&2
    return 3
  fi
  if ((through_link)); then
    echo "alerts: wrote ${file} (through its symlink)" >&2
  else
    echo "alerts: wrote ${file}" >&2
  fi
}

# alert_install_keys <file> <json-object> [dry-run: 1]
#   Merge top-level keys into a harness settings file and write it idempotently.
alert_install_keys() {
  local doc snap
  snap="$(_alert_snapshot "$1")"
  doc="$(alert_merge_keys "$1" "$2")" || return $?
  alert_write_settings "$1" "$doc" "${3:-0}" "$snap"
}

# alert_install_hooks <file> <hooks-json> [dry-run: 1]
#   The installer for hook entries (groundwork for #2816): merge them into a
#   harness settings file without duplicating any, and write it idempotently.
alert_install_hooks() {
  local doc snap
  snap="$(_alert_snapshot "$1")"
  doc="$(alert_merge_hooks "$1" "$2")" || return $?
  alert_write_settings "$1" "$doc" "${3:-0}" "$snap"
}
