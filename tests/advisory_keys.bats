#!/usr/bin/env bats
# scripts/advisory/keys.sh (epic #3083), with az, aws, gh and curl stubbed: no network.

setup() {
  T="$(mktemp -d)"; export T
  SCRIPT="${BATS_TEST_DIRNAME}/../scripts/advisory/keys.sh"
  export ADVISORY_VERIFY_TRIES=1 ADVISORY_VERIFY_WAIT=0
  export OLD_IDS="" USER_EXISTS=0 KIMI_USED=100 CODE=200 GH_FAIL=0 AZ_EXISTS=0 FAIL_FIRST=0
  mkdir "$T/bin"
  cat > "$T/bin/az" <<'E'
#!/usr/bin/env bash
echo "az $*" >> "$T/log"
case "$*" in
  "group exists"*) if [ "$AZ_EXISTS" = 1 ]; then echo true; else echo false; fi ;;
  *"deployment show"* | *"account show -g"*) [ "$AZ_EXISTS" = 1 ] ;;
  *"usage list"*) echo "[{\"name\":{\"value\":\"AIServices.GlobalStandard.Kimi-K3.1-Pro\"},\"currentValue\":$KIMI_USED,\"limit\":100.0}]" ;;
  *"keys list"*) echo AZKEY-secret ;;
esac
E
  cat > "$T/bin/aws" <<'E'
#!/usr/bin/env bash
echo "aws $*" >> "$T/log"
case "$*" in
  *"--query Account"*) echo 111122223333 ;;
  *get-user\ *) [ "$USER_EXISTS" = 1 ] ;;
  *list-service-specific*) echo "$OLD_IDS" ;;
  *create-service-specific*) echo '{"ServiceSpecificCredential":{"ServiceSpecificCredentialId":"NEWID","ServiceCredentialSecret":"BRKEY-secret"}}' ;;
esac
E
  cat > "$T/bin/gh" <<'E'
#!/usr/bin/env bash
echo "gh $*" >> "$T/log"
if [ "$1 $2" = "secret set" ]; then [ "$GH_FAIL" = 0 ] || exit 1; cat > "$T/secret.$3"; fi
E
  cat > "$T/bin/curl" <<'E'
#!/usr/bin/env bash
echo "curl $*" >> "$T/log"; cat > "$T/curl.stdin"
if [ "$(grep -c '^curl' "$T/log")" -le "$FAIL_FIRST" ]; then printf 403; else printf '%s' "$CODE"; fi
E
  chmod +x "$T"/bin/*
  export PATH="$T/bin:$PATH"
}

teardown() { rm -rf "$T"; }

@test "azure: makes the resource and Astra, stores key1, and shows the key nowhere" {
  run "$SCRIPT" azure
  [ "$status" -eq 0 ]
  [ "$(cat "$T/secret.ADVISORY_AZURE_KEY")" = AZKEY-secret ]
  grep -q 'account create .*combsmith-pr-review' "$T/log"
  grep -q 'deployment create .*gpt-6.2-astra' "$T/log"
  grep -q 'api-key: AZKEY-secret' "$T/curl.stdin"
  grep -q '^curl .*"model":"gpt-6.2-astra".*/openai/v1/responses' "$T/log"
  [[ "$output" != *AZKEY* ]]
  run grep -c AZKEY "$T/log"
  [ "$output" = 0 ]
}

@test "azure: with no free quota Kimi is left out; with some it is deployed at what is free" {
  run "$SCRIPT" azure
  [[ "$output" == *"no free Azure quota for Kimi"* ]]
  run grep -c 'deployment create .*Kimi' "$T/log"
  [ "$output" = 0 ]
  KIMI_USED=60 run "$SCRIPT" azure
  [ "$status" -eq 0 ]
  grep -q 'deployment create .*Kimi-K3.1-Pro .*--sku-capacity 40' "$T/log"
}

@test "bedrock: makes the user, its policy and a key, stores it, and shows it nowhere" {
  run "$SCRIPT" bedrock
  [ "$status" -eq 0 ]
  [ "$(cat "$T/secret.ADVISORY_BEDROCK_KEY")" = BRKEY-secret ]
  grep -q 'iam create-user --user-name pr-review-advisory-reader' "$T/log"
  grep -q 'inference-profile/global.moonshotai.kimi-k3.1' "$T/log"
  [[ "$output" != *BRKEY* ]]
  run grep -c BRKEY "$T/log"
  [ "$output" = 0 ]
}

@test "bedrock: an existing key stops it unless --rotate, which deletes the old one last" {
  export USER_EXISTS=1 OLD_IDS=OLDID
  run "$SCRIPT" bedrock
  [ "$status" -ne 0 ]
  run grep -c create-service-specific "$T/log"
  [ "$output" = 0 ]
  run "$SCRIPT" bedrock --rotate
  [ "$status" -eq 0 ]
  [[ "$(tail -1 "$T/log")" == *delete-service-specific-credential*OLDID* ]]
}

@test "bedrock: a new key that does not answer is deleted; the secret and the old key stay" {
  export USER_EXISTS=1 OLD_IDS=OLDID CODE=403
  run "$SCRIPT" bedrock --rotate
  [ "$status" -ne 0 ]
  [ ! -e "$T/secret.ADVISORY_BEDROCK_KEY" ]
  grep -q 'delete-service-specific-credential.*NEWID' "$T/log"
  run grep -c 'delete-service-specific-credential.*OLDID' "$T/log"
  [ "$output" = 0 ]
}

@test "azure: what exists already is not made again, and the key is still stored" {
  export AZ_EXISTS=1 KIMI_USED=0
  run "$SCRIPT" azure
  [ "$status" -eq 0 ]
  [ -e "$T/secret.ADVISORY_AZURE_KEY" ]
  run grep -c ' create ' "$T/log"
  [ "$output" = 0 ]
}

@test "a new key that is refused at first is asked again" {
  export ADVISORY_VERIFY_TRIES=3 FAIL_FIRST=2
  run "$SCRIPT" bedrock
  [ "$status" -eq 0 ]
  [ -e "$T/secret.ADVISORY_BEDROCK_KEY" ]
  [ "$(grep -c '^curl' "$T/log")" = 3 ]
}

@test "bedrock: the policy allows the one model from the one region, by bearer token" {
  sed '/^main "\$@"/d' "$SCRIPT" > "$T/keys-lib.sh"
  source "$T/keys-lib.sh"
  policy 111122223333 > "$T/policy.json"
  profile=arn:aws:bedrock:us-west-2:111122223333:inference-profile/global.moonshotai.kimi-k3.1
  jq -e --arg p "$profile" '
    ([.Statement[] | select(.Effect == "Allow") | .Action] | flatten | unique) == ["bedrock:CallWithBearerToken", "bedrock:InvokeModel"]
    and ([.Statement[] | select(.Effect == "Allow" and .Action != "bedrock:CallWithBearerToken") | .Resource] | flatten | unique)
      == (["arn:aws:bedrock:*::foundation-model/moonshotai.kimi-k3.1", "arn:aws:bedrock:::foundation-model/moonshotai.kimi-k3.1", $p] | unique)
    and ([.Statement[] | select(.Sid == "KimiModelThroughProfile") | .Condition.StringEquals["bedrock:InferenceProfileArn"]] == [$p])
    and ([.Statement[] | select(.Effect == "Deny")] | length == 1 and (.[0].Action == "bedrock:*") and (.[0].Condition | tostring | contains("us-west-2")))
  ' "$T/policy.json"
}

@test "azure: a key that does not answer is not stored" {
  CODE=401 run "$SCRIPT" azure
  [ "$status" -ne 0 ]
  [ ! -e "$T/secret.ADVISORY_AZURE_KEY" ]
}

@test "bedrock: when the secret cannot be set the new key is deleted" {
  export GH_FAIL=1
  run "$SCRIPT" bedrock
  [ "$status" -ne 0 ]
  grep -q 'delete-service-specific-credential.*NEWID' "$T/log"
}

@test "dry run changes nothing" {
  run "$SCRIPT" all --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"would set ADVISORY_AZURE_KEY"* ]]
  run grep -cE ' create|put-user-policy|secret set|keys list|curl' "$T/log"
  [ "$output" = 0 ]
}
