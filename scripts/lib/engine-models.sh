# shellcheck shell=bash
# scripts/lib/engine-models.sh — the model list of each provider (AI_MODELS_<PROVIDER>).
#
# One Actions variable per provider holds every model it uses, so a retired or
# renamed model is a variable edit rather than a code change and a release:
#
#   AI_MODELS_CLAUDE   triage=… ; deep=… ; audit=… ; action=… ; single=… ; duck=… ; fable=…
#   AI_MODELS_GEMINI   (the same keys)
#   AI_MODELS_COPILOT  (the same keys)
#
# Each entry is <key>=<model>[,<fallback>,…]. Entries are separated by ';' or
# newlines; spaces are ignored; keys are case-insensitive. A key that is left out
# keeps its default (ai_models_default). Chains are walked left to right on a
# rate limit, before any cross-provider fallback (AI_ENGINES).
#
# Every provider takes the same keys, one per task:
#   triage  classify the PR            deep    agentic review
#   audit   security audit             action  dev-lead writer
#   single  single-reviewer mode
#   duck    the model used when this provider is the rubber duck (one model;
#           default: Claude sonnet 5.5, Gemini and Copilot the triage model)
# Claude also takes one family key, which no engine tier runs:
#   fable   the id `ai_model_for_family fable` returns (one model; default
#           claude-fable-5-2)
# Copilot takes one model per key: the GitHub Models client has no in-engine
# chain. A duck or fable key, or any Copilot key, given several models warns and
# keeps the first.
#
# Precedence per key, highest first:
#   1. the env vars kept for existing callers:
#        Claude   CLAUDE_<TIER>_MODEL_CHAIN (the whole chain);
#        Gemini   GEMINI_FLASH_MODEL_CHAIN (triage + action) and
#                 GEMINI_PRO_MODEL_CHAIN (deep + audit + single) replace the
#                 whole chain; GEMINI_FLASH_MODEL / GEMINI_PRO_MODEL replace
#                 only its first model;
#        Copilot  COPILOT_API_MODEL (every key);
#   2. AI_MODELS_<PROVIDER>;
#   3. ai_models_default.
# An unknown key or a malformed model id drops that entry (its default applies);
# ai_models_problems reports it so engine.sh can warn once.
#
# Sourced by engine.sh. Defines functions only; runs nothing at source time.

# ai_models_default <provider> <key> — the built-in chain for <provider>/<key>.
#
# Claude notes:
#   - Sonnet 5.5 (#1978, epic #1095 Phase 3) is the default sonnet across triage,
#     deep, action and duck. In triage and action it replaces claude-sonnet-5 as
#     the sonnet hop and sonnet-5 stays one hop behind it as the known-good
#     sonnet safety hop (its id is bare `claude-sonnet-5`: the `claude-sonnet-5-0`
#     spelling shipped by #1100 404s, so every hop to it silently fell through —
#     #1957). Deep's known-good hop is opus-4-8 (see below), so its sonnet tail is
#     sonnet 5.5 alone, as #1978 AC-2 specifies. audit/single are opus tiers and
#     keep sonnet out entirely.
#   - Deep swapped opus-4-8 → opus-5-5 (#1898, epic #1895 Phase 2). opus-4-8 is
#     the known-good 2nd hop (#1957), so a throttled or unavailable opus-5-5
#     degrades to the model it replaced instead of failing; sonnet 5.5 is last.
#   - Audit and single swapped fable-5 → opus-5-5 (#1901, epic #1895 Phase 3),
#     deprecating Fable 5: the engine no longer depends on Fable, which opus-5-5
#     outperforms at lower cost, so reviews run one current model family end to
#     end. Both keep opus-4-8 as the known-good 2nd hop and opus-4-7 as the last.
#   - Action's last (cross-family) hop swapped opus-4-8 → opus-5-5 (#1900, epic
#     #1895 Phase 3) once the deep-tier canary passed (#1899): the writer's last
#     resort is the cheaper, proven model.
#   - opus-5-5's CLI/API default reasoning effort is `medium` (levels
#     low/medium/high/xhigh/max); the deep, audit and single tiers pin
#     `--effort high` in engine.sh's run_agentic so moving off Fable does not
#     silently lower their reasoning effort (triage/action keep the default).
#     Min cacheable prefix opus-4-8 = 4096 tok.
#   - Fable 5 and 5.1 are deprecated but not removed: a chain that still names
#     claude-fable-5 or claude-fable-5-1 (AI_MODELS_CLAUDE or
#     CLAUDE_<TIER>_MODEL_CHAIN) is honoured as a stop-gap and warns once per run
#     (ai_models_fable_deprecation); their price rows stay in model-pricing.tsv
#     for historical token records.
#   - Fable 5.2 is the preferred Fable: the `fable` key (and so
#     `ai_model_for_family fable`) defaults to claude-fable-5-2, and a chain that
#     names it does not warn. No engine tier defaults to Fable — audit/single stay
#     on opus-5-5 (#1901) — so Fable runs only where a caller asks for it.
#   - The subscription cap is shared across Claude models (#206), so an
#     in-Claude chain only helps with per-model RPM/TPM limits.
ai_models_default() {
  case "${1:-}:${2:-}" in
    claude:triage) printf '%s' "claude-haiku-4-5-20251001,claude-sonnet-5-5,claude-sonnet-5" ;;
    claude:deep)   printf '%s' "claude-opus-5-5,claude-opus-4-8,claude-sonnet-5-5" ;;
    claude:audit)  printf '%s' "claude-opus-5-5,claude-opus-4-8,claude-opus-4-7" ;;
    claude:action) printf '%s' "claude-sonnet-5-5,claude-sonnet-5,claude-opus-5-5" ;;
    claude:single) printf '%s' "claude-opus-5-5,claude-opus-4-8,claude-opus-4-7" ;;
    claude:duck)   printf '%s' "claude-sonnet-5-5" ;;
    claude:fable)  printf '%s' "claude-fable-5-2" ;;
    # gemini-2.5-pro is withdrawn for new keys ("no longer available to new
    # users … use models/gemini-3.1-pro-preview", #1960), so the quality tier
    # uses 3.1-pro-preview and degrades to the flash model that is known to work.
    # No gemini/copilot duck default: the duck follows the triage model.
    gemini:triage|gemini:action)
      printf '%s' "gemini-3.8-flash,gemini-3.1-pro-preview" ;;
    gemini:deep|gemini:audit|gemini:single)
      printf '%s' "gemini-3.1-pro-preview,gemini-3.8-flash" ;;
    copilot:triage|copilot:deep|copilot:audit|copilot:action|copilot:single)
      printf '%s' "openai/o4-mini" ;;
  esac
}

# _ai_models_keys <provider> — the keys AI_MODELS_<PROVIDER> accepts: the task
# keys every provider shares, plus Claude's `fable` family key.
_ai_models_keys() {
  case "${1:-}" in
    claude)         printf '%s' "triage deep audit action single duck fable" ;;
    gemini|copilot) printf '%s' "triage deep audit action single duck" ;;
  esac
}

# _ai_models_trim <text> — <text> without leading/trailing whitespace. Whitespace
# inside a model id is kept, so the id is then rejected rather than glued together.
_ai_models_trim() {
  local t="${1:-}"
  t="${t#"${t%%[![:space:]]*}"}"
  t="${t%"${t##*[![:space:]]}"}"
  printf '%s' "$t"
}

# _ai_models_var <provider> — the variable name, e.g. AI_MODELS_CLAUDE.
# (tr, not ${var^^}: scripts stay runnable on Bash 3.2, as engine-chain.sh is.)
_ai_models_var() {
  printf 'AI_MODELS_%s' "$(printf '%s' "${1:-}" | tr '[:lower:]' '[:upper:]')"
}

# _ai_models_scan <provider> <mode> [key]
#   mode=get      prints the normalised chain for [key] ("" when not configured)
#   mode=problems prints one line per unusable entry
# The last entry for a key wins; when it is unusable, the default applies.
_ai_models_scan() {
  local provider="$1" mode="$2" want="${3:-}" var spec entry key value m chain found=""
  local -a entries=() models=()
  var="$(_ai_models_var "$provider")"
  spec="${!var:-}"
  [[ -n "${spec//[[:space:];]/}" ]] || return 0
  spec="${spec//$'\r'/;}"
  spec="${spec//$'\n'/;}"
  IFS=';' read -r -a entries <<< "$spec"
  for entry in ${entries[@]+"${entries[@]}"}; do
    entry="$(_ai_models_trim "$entry")"
    [[ -n "$entry" ]] || continue
    if [[ "$entry" != *=* ]]; then
      [[ "$mode" = problems ]] && printf "%s: '%s' is not <key>=<models> — ignored\n" "$var" "$entry"
      continue
    fi
    key="$(_ai_models_trim "${entry%%=*}" | tr '[:upper:]' '[:lower:]')"
    value="${entry#*=}"
    if [[ " $(_ai_models_keys "$provider") " != *" $key "* ]]; then
      [[ "$mode" = problems ]] && printf "%s: unknown key '%s' (expected: %s) — ignored\n" \
        "$var" "$key" "$(_ai_models_keys "$provider")"
      continue
    fi
    IFS=',' read -r -a models <<< "$value"
    chain=""
    for m in ${models[@]+"${models[@]}"}; do
      m="$(_ai_models_trim "$m")"
      [[ -n "$m" ]] || continue
      if [[ ! "$m" =~ ^[A-Za-z0-9][A-Za-z0-9._:/@-]*$ ]]; then
        chain=""
        [[ "$mode" = problems ]] && printf "%s: '%s' has an invalid model id '%s' — default used\n" "$var" "$key" "$m"
        break
      fi
      [[ ",$chain," == *",$m,"* ]] || chain="${chain:+$chain,}$m"
    done
    if [[ -z "$chain" ]]; then
      [[ "$mode" = problems ]] && [[ "$value" =~ ^[,[:space:]]*$ ]] && printf "%s: '%s' lists no model — default used\n" "$var" "$key"
      # The last entry for a key wins even when unusable: drop an earlier one so
      # the default applies, as the warning says.
      [[ "$key" = "$want" ]] && found=""
      continue
    fi
    if [[ "$chain" == *,* ]] && { [[ "$key" = duck ]] || [[ "$key" = fable ]] || [[ "$provider" = copilot ]]; }; then
      [[ "$mode" = problems ]] && printf "%s: '%s' takes one model — only '%s' is used\n" "$var" "$key" "${chain%%,*}"
      chain="${chain%%,*}"
    fi
    [[ "$key" = "$want" ]] && found="$chain"
  done
  [[ "$mode" = get ]] && printf '%s' "$found"
  return 0
}

# ai_models_configured <provider> <key> — the chain AI_MODELS_<PROVIDER> sets for
# <key>, or nothing when it is not configured (or unusable).
ai_models_configured() {
  _ai_models_scan "${1:-}" get "${2:-}"
}

# ai_models_chain <provider> <key> — the configured chain, else the default.
ai_models_chain() {
  local c
  c="$(ai_models_configured "$1" "$2")"
  [[ -n "$c" ]] || c="$(ai_models_default "$1" "$2")"
  printf '%s' "$c"
}

# ai_models_replace_first <first> <chain> — <chain> with its first model replaced
# by <first> (the GEMINI_FLASH_MODEL / GEMINI_PRO_MODEL override: swap the primary,
# keep the rest of the chain as fallbacks, so a retired primary is not retried).
ai_models_replace_first() {
  local first="$1" chain="$2" out="$1" m
  local -a others=()
  IFS=',' read -r -a others <<< "$chain"
  for m in ${others[@]+"${others[@]:1}"}; do
    [[ -n "$m" ]] && [[ "$m" != "$first" ]] && out="$out,$m"
  done
  printf '%s' "$out"
}

# ai_models_gemini_chain <key> — the Gemini chain for <key>, resolved when it is
# used rather than stored, so a child shell that re-sources engine.sh gets the
# same answer. triage and action honour GEMINI_FLASH_MODEL_CHAIN /
# GEMINI_FLASH_MODEL; deep, audit and single honour GEMINI_PRO_MODEL_CHAIN /
# GEMINI_PRO_MODEL; duck is AI_MODELS_GEMINI duck=…, else the triage chain's
# first model.
ai_models_gemini_chain() {
  local key="${1:-}" group first c
  case "$key" in
    triage|action)      group="${GEMINI_FLASH_MODEL_CHAIN:-}"; first="${GEMINI_FLASH_MODEL:-}" ;;
    deep|audit|single)  group="${GEMINI_PRO_MODEL_CHAIN:-}";   first="${GEMINI_PRO_MODEL:-}" ;;
    duck)
      c="$(ai_models_configured gemini duck)"
      [[ -n "$c" ]] || { c="$(ai_models_gemini_chain triage)"; c="${c%%,*}"; }
      printf '%s' "$c"
      return 0 ;;
    *) return 0 ;;
  esac
  if [[ -n "${group//[[:space:],]/}" ]]; then
    printf '%s' "${group//[[:space:]]/}"
    return 0
  fi
  c="$(ai_models_chain gemini "$key")"
  first="${first//[[:space:]]/}"
  [[ -z "$first" ]] || c="$(ai_models_replace_first "$first" "$c")"
  printf '%s' "$c"
}

# ai_models_copilot_model <key> — the one GitHub Models id Copilot uses for
# <key>: COPILOT_API_MODEL when the caller set it (every key), else
# AI_MODELS_COPILOT, else the default; duck falls back to the triage model.
# engine.sh defaults COPILOT_API_MODEL to the triage model and records that
# default in COPILOT_API_MODEL_DEFAULTED, so a value it set itself (inherited by
# a child shell) is not mistaken for the caller's.
ai_models_copilot_model() {
  local key="${1:-}" m=""
  if [[ -n "${COPILOT_API_MODEL:-}" ]] && [[ "$COPILOT_API_MODEL" != "${COPILOT_API_MODEL_DEFAULTED:-}" ]]; then
    m="$COPILOT_API_MODEL"
  else
    m="$(ai_models_configured copilot "$key")"
    [[ -n "$m" ]] || [[ "$key" != duck ]] || key=triage
    [[ -n "$m" ]] || m="$(ai_models_chain copilot "$key")"
  fi
  m="${m%%,*}"
  printf '%s' "${m//[[:space:]]/}"
}

# ai_models_problems — one line per unusable AI_MODELS_* entry, all providers.
ai_models_problems() {
  local p
  for p in claude gemini copilot; do
    _ai_models_scan "$p" problems
  done
}

# ai_models_fable_deprecation — one deprecation line when a *configured* Claude
# chain still names a retired Fable (claude-fable-5 or claude-fable-5-1), else
# nothing. Fable 5 was deprecated in #1901 (audit/single moved to opus-5-5) and
# Fable 5.1 is superseded by Fable 5.2, the preferred Fable; a chain naming
# claude-fable-5-2 does not warn. Both match only as a whole id: the bare id, its
# -YYYYMMDD snapshot, or either with a [...] context suffix (never a prefix, so
# 5-2 and 5-10 … 5-19 do not warn). A configured old Fable is still HONOURED as a
# stop-gap (this warns, it does not reject), so an operator can pin it while
# migrating. Sources checked: the per-tier CLAUDE_<TIER>_MODEL_CHAIN envs (including
# CLAUDE_FABLE_MODEL_CHAIN) and AI_MODELS_CLAUDE.
ai_models_fable_deprecation() {
  local key env all=""
  # Per key, the chain that actually runs: a CLAUDE_<TIER>_MODEL_CHAIN env wins
  # (engine.sh only falls back to AI_MODELS_CLAUDE when it is empty), so a
  # superseded AI_MODELS_CLAUDE entry does not warn. AI_MODELS_CLAUDE goes through
  # the same parser that honours it, so an unknown key (ignored there) does not
  # warn and a padded id (trimmed there) does. duck has no env override.
  for key in $(_ai_models_keys claude); do
    # Static tier→var map (not printf|tr): pure parameter expansion. Bash 3.2-safe.
    case "$key" in
      triage) env="${CLAUDE_TRIAGE_MODEL_CHAIN:-}" ;;
      deep)   env="${CLAUDE_DEEP_MODEL_CHAIN:-}" ;;
      audit)  env="${CLAUDE_AUDIT_MODEL_CHAIN:-}" ;;
      action) env="${CLAUDE_ACTION_MODEL_CHAIN:-}" ;;
      single) env="${CLAUDE_SINGLE_MODEL_CHAIN:-}" ;;
      fable)  env="${CLAUDE_FABLE_MODEL_CHAIN:-}" ;;
      *)      env="" ;;
    esac
    if [[ -n "$env" ]]; then
      all="$all,$env"
    elif [[ -n "${AI_MODELS_CLAUDE:-}" ]]; then
      all="$all,$(ai_models_configured claude "$key")"
    fi
  done
  # One tr subshell to fold to lowercase (${var,,} is Bash 4+).
  all="$(printf '%s' "$all" | tr '[:upper:]' '[:lower:]')"
  local found="" d8='[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]'
  # Whole-id matches only (#2518): Fable 5.1 is the bare id, its -YYYYMMDD
  # snapshot, or either with a [...] context suffix — never a prefix, so a
  # later claude-fable-5-10 … 5-19 does not warn. $d8 is unquoted to glob.
  case "${all//[[:space:]]/}," in
    *,claude-fable-5,*|*,claude-fable-5-$d8,*) found=1 ;;
    *,claude-fable-5-1,*|*,claude-fable-5-1-$d8,*) found=1 ;;
    *,claude-fable-5"["*"]",*|*,claude-fable-5-$d8"["*"]",*) found=1 ;;
    *,claude-fable-5-1"["*"]",*|*,claude-fable-5-1-$d8"["*"]",*) found=1 ;;
  esac
  [[ -n "$found" ]] || return 0
  printf '%s' "claude-fable-5 and claude-fable-5-1 are deprecated (#1901): audit/single default to claude-opus-5-5 (chain claude-opus-5-5,claude-opus-4-8,claude-opus-4-7), and claude-fable-5-2 is the preferred Fable. The configured model is still honoured as a stop-gap — repoint it to claude-opus-5-5, or to claude-fable-5-2 where Fable is wanted."
}

# ai_model_for_family <family> — the current concrete model id for a Claude model
# FAMILY (opus|sonnet|haiku|fable), so callers name a family and never pin a version
# (#1979, companion combsmith/.github#1199). The families map to the tiers
# whose primary is that family, and the id is that tier's chain FIRST model — the
# existing chains stay the single source of truth:
#     opus   → deep    (default primary claude-opus-5-5)
#     sonnet → action  (default primary claude-sonnet-5-5)
#     haiku  → triage  (default primary claude-haiku-4-5-20251001)
#     fable  → fable   (no engine tier; the AI_MODELS_CLAUDE `fable` key,
#                      default claude-fable-5-2)
# Overrides are honoured with the same precedence engine.sh uses: the per-tier
# CLAUDE_<TIER>_MODEL_CHAIN env first (ai_models_chain does not read it), then
# AI_MODELS_CLAUDE (via ai_models_chain), then the built-in default. An unknown
# family warns and returns non-zero. Bash 3.2-safe.
ai_model_for_family() {
  local family="${1:-}" tier var chain model
  case "$family" in
    opus)   tier=deep;   var=CLAUDE_DEEP_MODEL_CHAIN ;;
    sonnet) tier=action; var=CLAUDE_ACTION_MODEL_CHAIN ;;
    haiku)  tier=triage; var=CLAUDE_TRIAGE_MODEL_CHAIN ;;
    fable)  tier=fable;  var=CLAUDE_FABLE_MODEL_CHAIN ;;
    *)
      printf '::warning::ai_model_for_family: unknown family %s (expected opus|sonnet|haiku|fable)\n' "$family" >&2
      return 1 ;;
  esac
  chain="${!var:-}"
  # Only an EMPTY per-tier var counts as absent (engine.sh's ${VAR:-…} rule). A
  # set-but-malformed value (",") must not let AI_MODELS_CLAUDE win; it fails the
  # id check below and falls back to the built-in default.
  [[ -n "$chain" ]] || chain="$(ai_models_chain claude "$tier")"
  model="$(_ai_models_trim "${chain%%,*}")"
  # Validate the resolved id. ai_models_chain paths already validate via
  # _ai_models_scan, but the per-tier CLAUDE_<TIER>_MODEL_CHAIN override is read
  # raw above — a malformed value like "bad id" would otherwise reach the caller
  # and fail the Claude invocation. Fall back to the built-in default on a bad id.
  if [[ ! "$model" =~ ^[A-Za-z0-9][A-Za-z0-9._:/@-]*$ ]]; then
    printf '::warning::ai_model_for_family: %s has an invalid model id %s — default used\n' "$var" "$model" >&2
    chain="$(ai_models_default claude "$tier")"
    model="$(_ai_models_trim "${chain%%,*}")"
  fi
  printf '%s' "${model//[[:space:]]/}"
}

# ai_model_label <model> — a short name for log lines:
#   claude-haiku-4-5-20251001 → haiku 4.5, claude-opus-5-5 → opus 5.5,
#   claude-sonnet-5 → sonnet 5, openai/o4-mini → o4-mini; others unchanged.
ai_model_label() {
  local m="${1:-}" family ver
  m="${m#*/}"
  case "$m" in
    claude-*)
      m="${m#claude-}"
      [[ "$m" =~ -[0-9]{8}$ ]] && m="${m%-*}"
      family="${m%%-*}"
      ver="${m#"$family"}"
      ver="${ver#-}"
      if [[ -n "$ver" ]]; then printf '%s %s' "$family" "${ver//-/.}"; else printf '%s' "$family"; fi
      ;;
    *) printf '%s' "$m" ;;
  esac
}

# ai_models_label_chain <chain> — "first [fallback, …]" for log lines.
ai_models_label_chain() {
  local chain="${1:-}" first fallbacks="" m
  local -a ms=()
  IFS=',' read -r -a ms <<< "$chain"
  first="$(ai_model_label "${ms[0]:-}")"
  for m in ${ms[@]+"${ms[@]:1}"}; do
    [[ -n "$m" ]] && fallbacks="${fallbacks:+$fallbacks, }$(ai_model_label "$m")"
  done
  if [[ -n "$fallbacks" ]]; then printf '%s [%s]' "$first" "$fallbacks"; else printf '%s' "$first"; fi
}
