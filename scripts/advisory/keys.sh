#!/usr/bin/env bash
# keys.sh — make pr-review's own Azure and Bedrock reader keys and store them as
# repository secrets (epic #3083). A maintainer runs it from a signed-in machine;
# no workflow does.
#
#   keys.sh status             what exists now; changes nothing
#   keys.sh azure              Azure resource + Astra deployment -> ADVISORY_AZURE_KEY
#   keys.sh bedrock            IAM user + policy + API key       -> ADVISORY_BEDROCK_KEY
#   keys.sh bedrock --rotate   the same with a new key; the old one goes once the new one answers
#   keys.sh all                azure, then bedrock
#   --dry-run                  print each change instead of making it
#
# Sign in first: `az login`, `aws login --profile root --remote`, `gh auth login`.
# A key never reaches the terminal, a file or a command line: it goes to gh and curl
# on stdin. Nothing is kept locally. AWS shows a Bedrock key only when it is made, so
# a lost one is replaced with --rotate.
set -euo pipefail

REPO="${ADVISORY_REPO:-combsmith/.github-private}"
AZ_GROUP="${ADVISORY_AZ_GROUP:-rg-pr-review}"
AZ_ACCOUNT="${ADVISORY_AZ_ACCOUNT:-combsmith-pr-review}"
AZ_LOCATION="${ADVISORY_AZ_LOCATION:-northcentralus}"
AWS_ADMIN_PROFILE="${ADVISORY_AWS_PROFILE:-root}"
IAM_USER="${ADVISORY_IAM_USER:-pr-review-advisory-reader}"
IAM_POLICY="advisory-reader-invoke"
AZ_ASTRA="gpt-6.2-astra"
BEDROCK_REGION="us-west-2"
BEDROCK_PROFILE="global.moonshotai.kimi-k3.1"
BEDROCK_MODEL="moonshotai.kimi-k3.1"
VERIFY_TRIES="${ADVISORY_VERIFY_TRIES:-12}"
VERIFY_WAIT="${ADVISORY_VERIFY_WAIT:-10}"
DRY_RUN=false
ROTATE=false

say() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# change <cmd...> — run a command that changes something, or print it under --dry-run.
change() {
  if [[ "$DRY_RUN" = true ]]; then say "would run: $*"; else "$@" >/dev/null; fi
}

aws_admin() { aws --profile "$AWS_ADMIN_PROFILE" "$@"; }

need_gh() { gh repo view "$REPO" --json name >/dev/null || die "gh cannot read $REPO: run 'gh auth login'"; }
need_az() { az account show >/dev/null 2>&1 || die "not signed in to Azure: run 'az login'"; }
need_aws() {
  aws_admin sts get-caller-identity >/dev/null 2>&1 \
    || die "not signed in to AWS: run 'aws login --profile $AWS_ADMIN_PROFILE --remote'"
}

# store <name> <value> — set a repository secret, the value on stdin.
store() {
  printf '%s' "$2" | gh secret set "$1" --repo "$REPO" >/dev/null || return 1
  say "set $1 on $REPO"
}

# answers <header> <url> [json] — true when the host answers 200 within the tries. A new
# key or resource takes a little while to work. The header, which holds the key, is on stdin.
answers() {
  local header="$1" url="$2" body="${3:-}" n code=""
  local -a data=()
  [[ -z "$body" ]] || data=(-H 'content-type: application/json' --data "$body")
  for ((n = 1; n <= VERIFY_TRIES; n++)); do
    code="$(printf 'header = "%s"\n' "$header" \
      | curl -sS -o /dev/null -w '%{http_code}' --max-time 60 -K - ${data[@]+"${data[@]}"} "$url")" || true
    [[ "$code" != 200 ]] || return 0
    [[ "$n" -eq "$VERIFY_TRIES" ]] || sleep "$VERIFY_WAIT"
  done
  say "last answer: HTTP ${code:-none}" >&2
  return 1
}

# deploy <deployment> <format> <model> <version> <capacity>
deploy() {
  if az cognitiveservices account deployment show -g "$AZ_GROUP" -n "$AZ_ACCOUNT" \
    --deployment-name "$1" >/dev/null 2>&1; then
    say "deployment $1 exists"
    return 0
  fi
  change az cognitiveservices account deployment create -g "$AZ_GROUP" -n "$AZ_ACCOUNT" \
    --deployment-name "$1" --model-format "$2" --model-name "$3" --model-version "$4" \
    --sku-name GlobalStandard --sku-capacity "$5"
}

# free_quota <usage name> — unused capacity for a model, 0 when it cannot be read.
free_quota() {
  az cognitiveservices usage list -l "$AZ_LOCATION" -o json 2>/dev/null \
    | jq -r --arg n "$1" '[.[] | select(.name.value == $n) | .limit - .currentValue] | (first // 0) | floor' \
    || say 0
}

azure_key() {
  need_gh; need_az
  local key free body
  if [[ "$(az group exists -n "$AZ_GROUP")" != true ]]; then
    change az group create -n "$AZ_GROUP" -l "$AZ_LOCATION"
  fi
  if az cognitiveservices account show -g "$AZ_GROUP" -n "$AZ_ACCOUNT" >/dev/null 2>&1; then
    say "Azure resource $AZ_ACCOUNT exists"
  else
    change az cognitiveservices account create -g "$AZ_GROUP" -n "$AZ_ACCOUNT" -l "$AZ_LOCATION" \
      --kind AIServices --sku S0 --custom-domain "$AZ_ACCOUNT" --yes
  fi
  deploy "$AZ_ASTRA" OpenAI gpt-6.2-astra 2026-11-17 125
  # The Azure quota for Kimi is one pool for the whole subscription, and software-factory
  # may hold all of it. Never take it from there: leave the fallback out and say so.
  free="$(free_quota AIServices.GlobalStandard.Kimi-K3.1-Pro)"
  if [[ "$free" =~ ^[0-9]+$ ]] && [[ "$free" -gt 0 ]]; then
    deploy kimi-k3.1-pro MoonshotAI Kimi-K3.1-Pro 2026-11-04 "$((free < 100 ? free : 100))"
  else
    say "no free Azure quota for Kimi: its fallback is not deployed (Bedrock still serves Kimi)"
  fi
  if [[ "$DRY_RUN" = true ]]; then say "would set ADVISORY_AZURE_KEY on $REPO"; return 0; fi
  key="$(az cognitiveservices account keys list -g "$AZ_GROUP" -n "$AZ_ACCOUNT" --query key1 -o tsv)"
  [[ -n "$key" ]] || die "Azure gave no key; the secret was not changed"
  # One short real answer: listing models would not show that the deployment serves requests.
  body="$(jq -nc --arg m "$AZ_ASTRA" '{model: $m, max_output_tokens: 16, input: "Reply with: ready"}')"
  answers "api-key: $key" "https://$AZ_ACCOUNT.services.ai.azure.com/openai/v1/responses" "$body" \
    || die "$AZ_ASTRA did not answer, so the secret was not changed; run 'keys.sh azure' again in a few minutes"
  say "Azure key answers for $AZ_ASTRA"
  store ADVISORY_AZURE_KEY "$key" || die "GitHub did not take ADVISORY_AZURE_KEY"
}

# policy <account id> — invoke the one reader model, by API key, from one region.
policy() {
  jq -n --arg arn "arn:aws:bedrock:$BEDROCK_REGION:$1:inference-profile/$BEDROCK_PROFILE" \
    --arg model "$BEDROCK_MODEL" --arg region "$BEDROCK_REGION" '{
      Version: "2012-10-17",
      Statement: [
        {Sid: "BearerTokenOnly", Effect: "Allow", Action: "bedrock:CallWithBearerToken", Resource: "*"},
        {Sid: "KimiProfile", Effect: "Allow", Action: "bedrock:InvokeModel", Resource: $arn},
        {Sid: "KimiModelThroughProfile", Effect: "Allow", Action: "bedrock:InvokeModel",
         Resource: ["arn:aws:bedrock:*::foundation-model/\($model)", "arn:aws:bedrock:::foundation-model/\($model)"],
         Condition: {StringEquals: {"bedrock:InferenceProfileArn": $arn}}},
        {Sid: "OneRegion", Effect: "Deny", Action: "bedrock:*", Resource: "*",
         Condition: {StringNotEquals: {"aws:RequestedRegion": [$region, "unspecified"]}}}
      ]}'
}

bedrock_ids() {
  aws_admin iam list-service-specific-credentials --user-name "$IAM_USER" \
    --service-name bedrock.amazonaws.com --query 'ServiceSpecificCredentials[].ServiceSpecificCredentialId' --output text
}

drop_id() {
  aws_admin iam delete-service-specific-credential --user-name "$IAM_USER" --service-specific-credential-id "$1"
}

# abandon <id> <why> — delete a key that was made but not put to use, and stop.
abandon() {
  if drop_id "$1"; then say "deleted the unused key" >&2
  else say "could not delete the unused key $1 of $IAM_USER: delete it by hand" >&2; fi
  die "$2; the secret and any earlier key are as they were"
}

bedrock_key() {
  need_gh; need_aws
  local account old="" made id key one body
  account="$(aws_admin sts get-caller-identity --query Account --output text)"
  if aws_admin iam get-user --user-name "$IAM_USER" >/dev/null 2>&1; then
    say "IAM user $IAM_USER exists"
    old="$(bedrock_ids)"
    [[ "$old" != None ]] || old=""
  else
    change aws_admin iam create-user --user-name "$IAM_USER" --tags Key=purpose,Value=pr-review-advisory-reads
  fi
  if [[ -n "$old" ]] && [[ "$ROTATE" != true ]]; then
    die "$IAM_USER already has a Bedrock key, which AWS will not show again; use 'keys.sh bedrock --rotate' to replace it"
  fi
  [[ "$(wc -w <<< "$old")" -lt 2 ]] || die "$IAM_USER already has two Bedrock keys, the most AWS allows; delete one first"
  change aws_admin iam put-user-policy --user-name "$IAM_USER" --policy-name "$IAM_POLICY" \
    --policy-document "$(policy "$account")"
  if [[ "$DRY_RUN" = true ]]; then say "would make a Bedrock key and set ADVISORY_BEDROCK_KEY on $REPO"; return 0; fi
  made="$(aws_admin iam create-service-specific-credential --user-name "$IAM_USER" \
    --service-name bedrock.amazonaws.com --output json)"
  id="$(jq -r '.ServiceSpecificCredential.ServiceSpecificCredentialId // empty' <<< "$made")"
  key="$(jq -r '.ServiceSpecificCredential.ServiceCredentialSecret // empty' <<< "$made")"
  made=""
  [[ -n "$id" ]] && [[ -n "$key" ]] || die "AWS gave no key; look at the keys of $IAM_USER before trying again"
  # One short chat: well under a cent, and it proves the key, the policy and the model.
  body="$(jq -nc --arg m "$BEDROCK_PROFILE" '{model: $m, max_completion_tokens: 16, messages: [{role: "user", content: "Reply with: ready"}]}')"
  answers "Authorization: Bearer $key" "https://bedrock-runtime.$BEDROCK_REGION.amazonaws.com/openai/v1/chat/completions" "$body" \
    || abandon "$id" "the new Bedrock key did not answer"
  say "Bedrock key answers for $BEDROCK_PROFILE"
  store ADVISORY_BEDROCK_KEY "$key" || abandon "$id" "GitHub did not take ADVISORY_BEDROCK_KEY"
  for one in $old; do
    drop_id "$one"
    say "deleted the earlier Bedrock key"
  done
}

status() {
  local ids
  need_gh
  say "Secrets on $REPO:"
  gh secret list --repo "$REPO" | awk '/^ADVISORY_/ {print "  " $1, $2; n++} END {if (!n) print "  none"}'
  say "Azure $AZ_ACCOUNT:"
  if ! az account show >/dev/null 2>&1; then say "  not signed in"
  else
    az cognitiveservices account deployment list -g "$AZ_GROUP" -n "$AZ_ACCOUNT" \
      --query '[].name' -o tsv 2>/dev/null | sed 's/^/  deployment /' || say "  not found"
  fi
  say "Bedrock $IAM_USER:"
  if ! aws_admin sts get-caller-identity >/dev/null 2>&1; then say "  not signed in"
  elif ids="$(bedrock_ids 2>/dev/null)"; then say "  keys: $(wc -w <<< "$ids" | tr -d ' ')"
  else say "  not found"; fi
}

main() {
  local cmd="${1:-}" arg
  [[ $# -eq 0 ]] || shift
  for arg in "$@"; do
    case "$arg" in
      --dry-run) DRY_RUN=true ;;
      --rotate) ROTATE=true ;;
      *) die "unknown option: $arg" ;;
    esac
  done
  case "$cmd" in
    status) status ;;
    azure) azure_key ;;
    bedrock) bedrock_key ;;
    all) azure_key; bedrock_key ;;
    *) sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
}

main "$@"
