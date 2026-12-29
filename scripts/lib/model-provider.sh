# shellcheck shell=bash
# scripts/lib/model-provider.sh — what differs between the providers in model onboarding
# (#2131, epic #2113). The stages take a provider argument and ask here, so that no stage
# holds its own list of providers.
#
# Every function is PURE (ADR-0004): arguments, files named in them and stdin in, stdout
# and exit status out; no network. Tests: tests/test_model_provider.bats.
#
# The parsers of each provider's pages stay with their stage: md_normalize_<provider>
# (model-detection.sh), mpp_rates_<provider> (model-price-pr.sh) and the probe results
# (model-preflight.sh).

# mv_in_pipeline <provider> — can a rollout of this provider's models run? Copilot cannot:
# detection.disabled in config/model-rollout-policy.yml says why.
mv_in_pipeline() {
  case "${1:-}" in claude | gemini) return 0 ;; *) return 1 ;; esac
}

# mv_name <provider> — the name to print.
mv_name() {
  case "${1:-}" in
    claude) echo Claude ;;
    gemini) echo Gemini ;;
    copilot) echo Copilot ;;
    *) return 1 ;;
  esac
}

# mv_override_var <provider> — the break-glass variable that wins over the file's chains.
mv_override_var() {
  case "${1:-}" in
    claude) echo AI_MODELS_CLAUDE ;;
    gemini) echo AI_MODELS_GEMINI ;;
    copilot) echo AI_MODELS_COPILOT ;;
    *) return 1 ;;
  esac
}

# mv_price_glob <provider> <model id> <id without a release date> — what a price row of the
# model is named after. A Claude row also covers the dated ids of the model. A Gemini row
# names one id: `gemini-3.8-flash*` would price gemini-3.8-flash-tts too (#1141).
mv_price_glob() {
  case "$1" in
    claude) printf '%s*\n' "$3" ;;
    gemini) printf '%s\n' "$2" ;;
    *) return 1 ;;
  esac
}

# mv_rate_group <provider> <model id> — the rate-limit group, when it needs no lookup: Google
# counts each Gemini model on its own. Empty for a provider that publishes shared limits.
mv_rate_group() {
  if [[ "$1" = gemini ]]; then printf '%s' "$2"; fi
}

# mv_status <provider> <model id> — the catalog status of a promoted model. A preview is
# never chosen as a fallback (ADR-0023).
mv_status() {
  if [[ "$1" = gemini && "$2" =~ -preview(-|$) ]]; then echo preview; else echo active; fi
}

# mv_plan <provider>   (stdin: mg_plan output) — the A/Bs the provider needs. engine.sh sends
# Gemini no reasoning effort, so its tasks all run alike and share one A/B.
mv_plan() {
  if [[ "$1" != gemini ]]; then cat; return; fi
  jq -c '[{effort: "", tasks: (map(.tasks[]) | unique),
           sets: (reduce .[].sets[] as $s ([]; if index($s) then . else . + [$s] end))}]'
}

# mv_has_shadow <provider> — can shadow triage run its models? It runs one more Claude call
# next to Claude's triage, and compares the two (scripts/lib/triage-shadow.sh).
mv_has_shadow() {
  [[ "$1" = claude ]]
}

# mv_without_quota <caps.tsv> <model id>... — the first of the models that no key may call: it
# has no row in gemini-quota-caps.tsv, or every row has a cap of 0. Prints nothing when each
# can be called.
mv_without_quota() {
  local caps="$1" model index glob tier rpm tpm rpd ok
  shift
  [[ -r "$caps" ]] || return 1
  for model in "$@"; do
    ok=0
    while IFS=$'\t' read -r index glob tier rpm tpm rpd; do
      [[ "$index" =~ ^[0-9]+$ ]] || continue
      # shellcheck disable=SC2053  # the table holds globs: match, do not compare
      if [[ "$model" == $glob && -n "$tier" && "$rpm" != 0 && "$tpm" != 0 && -n "$rpd" && "$rpd" != 0 ]]; then ok=1; fi
    done < "$caps"
    [[ "$ok" = 1 ]] || { printf '%s\n' "$model"; return 0; }
  done
}
