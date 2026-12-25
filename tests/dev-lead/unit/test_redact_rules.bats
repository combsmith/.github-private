#!/usr/bin/env bats
# scripts/lib/redact.sh rule changes: the sk- rule on kebab-case words (#2964)
# and a private-key header with no footer (#2963).
#
# Hard rule for both: never redact less key material than the rule they
# replace. _old_redact_secrets below is a frozen copy of that rule (origin/main
# before #2963/#2964); the "never less" and "same as the old rule" tests run
# both over the same input, under the same sed. Every test that compares runs
# under each distinct sed found: the one on PATH, gsed, and /usr/bin/sed and
# /bin/sed by full path, so BSD sed is covered on macOS even when
# scripts/test-local.sh puts GNU sed first on PATH.
#
# Fixtures are fake and built from pieces, so no line of this file looks like
# a key: D is the five dashes, KEY_LINES are made-up text, sk- values are
# letter patterns.

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"

_old_redact_secrets() {
  sed -E \
    -e 's/(gh[opsu]|ghr)_[A-Za-z0-9_]{20,}/***REDACTED-GH-TOKEN***/g' \
    -e 's/github_pat_[A-Za-z0-9_]{20,}/***REDACTED-GH-PAT***/g' \
    -e 's/sk-(ant-)?[A-Za-z0-9_-]{20,}/***REDACTED-API-KEY***/g' \
    -e 's/AKIA[A-Z0-9]{16}/***REDACTED-AWS-KEY***/g' \
    -e 's/AIza[A-Za-z0-9_-]{35}/***REDACTED-GOOGLE-KEY***/g' \
    -e 's|ya29\.[A-Za-z0-9_-]+|***REDACTED-GOOGLE-OAUTH***|g' \
    -e 's/[Bb]earer [A-Za-z0-9._-]{20,}/Bearer ***REDACTED***/g' \
    -e "/${D}BEGIN [A-Z ]*PRIVATE KEY${D}/,/${D}END [A-Z ]*PRIVATE KEY${D}/c\\
***REDACTED-PRIVATE-KEY***"
}

setup() {
  # shellcheck source=../../../scripts/lib/redact.sh
  source "$REPO_ROOT/scripts/lib/redact.sh"
  D='-----'
  HDR="${D}BEGIN RSA PRIV""ATE KEY${D}"
  FTR="${D}END RSA PRIV""ATE KEY${D}"
  MARK='***REDACTED-PRIVATE-KEY***'
  # 20 made-up 64-byte body lines, then a short last line, as a real key has.
  KEY_LINES=()
  local i pad='FakeBodyNotAKeyAbCdEfGhIjKlMnOpQrStUvWxYz0123456789+/AbCdEfGhIjKl'
  for i in $(seq 10 29); do KEY_LINES+=("Fk${i}${pad:0:60}"); done
  KEY_LINES+=("Fk30tail=")
  PROSE_BEFORE='Here is the output the run printed:'
  PROSE_AFTER='Thanks for the review, I will fix the nits.'

  # One shim dir per distinct sed on this machine, each with only `sed` in it.
  SED_DIRS=()
  local cand path real seen=' ' k=0
  for cand in sed gsed /usr/bin/sed /bin/sed; do
    path="$(command -v "$cand" 2>/dev/null)" || continue
    real="$(readlink -f "$path" 2>/dev/null || echo "$path")"
    case "$seen" in *" $real "*) continue ;; esac
    seen="$seen$real "
    k=$((k + 1))
    mkdir -p "$BATS_TEST_TMPDIR/sed-$k"
    ln -s "$real" "$BATS_TEST_TMPDIR/sed-$k/sed"
    SED_DIRS+=("$BATS_TEST_TMPDIR/sed-$k")
  done
}

# new_under DIR / old_under DIR < input: the new / old rule with that sed first on PATH.
new_under() { PATH="$1:$PATH" redact_secrets; }
old_under() { PATH="$1:$PATH" _old_redact_secrets; }

@test "redact: every sed installed is tested, /usr/bin/sed included" {
  [ "${#SED_DIRS[@]}" -ge 1 ]
  local dir want found=no
  if [ -x /usr/bin/sed ]; then
    want="$(readlink -f /usr/bin/sed 2>/dev/null || echo /usr/bin/sed)"
    for dir in "${SED_DIRS[@]}"; do [ "$(readlink "$dir/sed")" = "$want" ] && found=yes; done
    [ "$found" = yes ]
  fi
}

# --- #2964: the sk- rule

@test "#2964: kebab-case words containing sk- are left alone" {
  local w dir out
  for w in 'Add risk-based-prioritization-for-deps' 'the disk-usage-monitoring-alerts job' \
    'task-queue-retry-backoff-policy' 'a risk-task-management-long-enough-name, then more' \
    'risk-based-prioritization-for-deps risk-based-prioritization-for-deps risk-based-prioritization-for-deps' \
    '(risk-based-prioritization-for-deps),"disk-usage-monitoring-alerts-job"' \
    'see desk-booking-system-rollout-plan.' \
    "the one deliberate gap: ab""sk-demo-value-for-the-docs is a word"; do
    for dir in "${SED_DIRS[@]}"; do
      out="$(printf '%s\n' "$w" | new_under "$dir")"
      [ "$out" = "$w" ] || { echo "redacted under $dir: $w -> $out"; return 1; }
    done
  done
}

@test "#2964: keys are still redacted after any separator or escape" {
  local k pre dir out
  for k in "s""k-AbCdEfGhIjKlMnOpQrStUvWxYz012345" "s""k-abcdefghij-klmnopqrstuvwxyz"; do
    for pre in 'KEY_' '"' ':' '/' '=' ' ' '' '\n' '\t' '\r' '\\n' '%0A' '`n' 'OPENAI_API_KEY='; do
      for dir in "${SED_DIRS[@]}"; do
        out="$(printf '%s%s rest\n' "$pre" "$k" | new_under "$dir")"
        [ "$out" = "$pre***REDACTED-API-KEY*** rest" ] || { echo "pre=[$pre] k=$k -> $out"; return 1; }
      done
    done
  done
  out="$(printf '%s,%s,%s\n' "$k" "$k" "$k" | redact_secrets)"
  [ "$out" = '***REDACTED-API-KEY***,***REDACTED-API-KEY***,***REDACTED-API-KEY***' ]
}

@test "#2964: the exemption is decided on the whole token, not the run up to an inner sk-" {
  local t dir
  # A digit, capital or `_` anywhere in the token, a token that starts with
  # sk-, or a token right after a backslash or backtick: the old rule applies.
  for t in "xxs""k-a1b2-cccc-ddd-task-e3f4-ghij" "xxs""k-1234-ab-task-gh-ij-kl-mn-op" \
    "xxs""k-1234-abcdefgh-ijklm-task-gh-ij-kl" "xxs""k-ggggg-hhhhh-task-1234-gh" \
    "risk-task-desk-as""k-Abcdefghijklmnopqrstuv" "risk-based-prioritization-for-deps2" \
    "Risk-based-prioritization-for-deps" "risk-based-prioritization_for-deps" \
    "s""k-abcdefghij-klmnopqrstuvwxyz" "risk-based-prioritization-for-deps-" \
    "risk--based-prioritization-for-deps" "\\risk-based-prioritization-for-deps" \
    "\`risk-based-prioritization-for-deps" "ab$(printf 's''k-ab%.0s' $(seq 50))9"; do
    for dir in "${SED_DIRS[@]}"; do
      [ "$(printf 'x %s y\n' "$t" | new_under "$dir")" = "$(printf 'x %s y\n' "$t" | old_under "$dir")" ] ||
        { echo "differs from the old rule under $dir: $t"; return 1; }
      printf 'x %s y\n' "$t" | new_under "$dir" | grep -qF 'REDACTED-API-KEY' || { echo "kept: $t"; return 1; }
    done
  done
}

@test "#2964: a key run on from letters is redacted unless the whole token is a kebab-case word" {
  local k out
  for k in "s""k-AbCdEfGhIjKlMnOpQrStUvWxYz012345" "s""k-0123456789abcdef0123456789abcdef" \
    "s""k-or-v1-0123456789abcdef0123456789abcdef0123456789abcdef" "s""k-abcdefghij_klmnopqrstuv" \
    "s""k-ant-AbCdEfGhIjKlMnOpQrStUvWxYz" "s""k-123e4567-e89b-12d3-a456-426614174000" \
    "s""k-lf-123e4567-e89b-12d3-a456-426614174000"; do
    out="$(printf 'token%s\n' "$k" | redact_secrets)"
    [ "$out" = 'token***REDACTED-API-KEY***' ] || { echo "$k -> $out"; return 1; }
  done
}

@test "#2964: never less than the old rule on sk- values in any context" {
  local k pre post tail dir in="$BATS_TEST_TMPDIR/sk" keys="$BATS_TEST_TMPDIR/sk.keys" found
  : > "$in"; : > "$keys"
  for k in "AbCdEfGhIjKlMnOpQrStUvWxYz012345" "0123456789abcdef0123456789abcdef" \
    "proj-AbCdEfGhIjKlMnOpQrStUvWxYz" "or-v1-0123456789abcdef0123456789abcdef" \
    "lf-123e4567-e89b-12d3-a456-426614174000" "123e4567-e89b-12d3-a456-426614174000" \
    "a1b2-cccc-ddd-task-e3f4-ghij" "1234-ab-task-gh-ij-kl-mn-op" "abcdefghij-klmnopqrstuvwxyz"; do
    for pre in '' ' ' 'KEY_' '"' ':' '/' '=' ',' '\n' '\t' '\r' '\\n' '%0A' '%3D' '`n' '`' 'ab' 'token' 'risk'; do
      for post in '' ' ' ',' '"' '\n' '.' '-task-ab' '-task-ab1'; do
        # A lowercase kebab word after letters is the intended carve-out.
        tail="${post%%[!A-Za-z0-9_-]*}"
        case "$pre" in risk|ab|token) case "$k$tail" in *[!a-z-]*) ;; *) continue ;; esac ;; esac
        printf 'x %s%s%s y\n' "$pre" "s""k-$k" "$post" >> "$in"
        printf '%s\n' "$k" >> "$keys"
      done
    done
  done
  # The rule works line by line, so one run over all the cases is the same as
  # one run per case. Line N of each output belongs to line N of the keys.
  for dir in "${SED_DIRS[@]}"; do
    found="$(old_under "$dir" < "$in" | paste -d '\t' "$keys" - <(new_under "$dir" < "$in") |
      awk -F '\t' '{ for (i = 1; i + 8 <= length($1) + 1; i++) { w = substr($1, i, 8)
                       if (!index($2, w) && index($3, w)) { print NR ": " $3; break } } }')"
    [ -z "$found" ] || { echo "LEAK under $dir: $found"; return 1; }
    [ "$(wc -l < "$in")" -eq "$(new_under "$dir" < "$in" | wc -l)" ]
  done
}

@test "#2964: linear in the line length, in a UTF-8 locale too" {
  local f="$BATS_TEST_TMPDIR/long" bad="$BATS_TEST_TMPDIR/bad" dir loc start utf8
  # The earlier loop took 13 s on 25 KB of this shape.
  { printf 'ab'; for _ in $(seq 20000); do printf 's''k-ab'; done; printf '\n'; } > "$f"
  for _ in $(seq 2000); do printf '%s ' 'risk-based-prioritization-for-deps'; done >> "$f"
  printf '\n' >> "$f"
  # A long run that reads as a word until its last byte, at the start of a
  # line and after a space: `(^|...)` in one pattern made GNU sed quadratic on
  # it in a UTF-8 locale (2.3 s on 400 KB, 24 s on 1.2 MB; now well under 1 s).
  { yes a- | head -n 500000 | tr -d '\n'; printf 'a1\n '; yes ab- | head -n 200000 | tr -d '\n'; printf 'Q\n'; } > "$bad"
  utf8="$(locale -a 2>/dev/null | grep -i -m 1 -E '^(C|en_US)\.utf-?8$' || true)"
  for loc in C $utf8; do
    for dir in "${SED_DIRS[@]}"; do
      start=$SECONDS
      [ "$(LC_ALL=$loc new_under "$dir" < "$f")" = "$(cat "$f")" ]
      [ "$(LC_ALL=$loc new_under "$dir" < "$bad")" = "$(LC_ALL=$loc old_under "$dir" < "$bad")" ]
      [ $((SECONDS - start)) -lt 5 ] || { echo "slow under $dir in $loc"; return 1; }
    done
  done
}
