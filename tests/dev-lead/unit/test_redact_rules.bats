#!/usr/bin/env bats
# scripts/lib/redact.sh rule changes: the sk- rule on kebab-case words (#2964)
# and a private-key header with no footer (#2963).
#
# Hard rule for both: never redact less key material than the rule they
# replace. _old_redact_secrets below is a frozen copy of that rule (origin/main
# at 6086695b, after #2953); the "never less" and "same as the old rule" tests
# run both over the same input, under the same sed. _pre2953_redact_secrets is
# the rule before #2953 (origin/main before #2963/#2964): no key piece it
# removed may be kept either. Every test that compares runs
# under each distinct sed found: the one on PATH, gsed, and /usr/bin/sed and
# /bin/sed by full path, so BSD sed is covered on macOS even when
# scripts/test-local.sh puts GNU sed first on PATH.
#
# Fixtures are fake and built from pieces, so no line of this file looks like
# a key: D is the five dashes, KEY_LINES are made-up text, sk- values are
# letter patterns.

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"

# _old_redact_secrets: a frozen copy of origin/main's redact_secrets at
# 6086695b (#2953 merged), the rule this PR now replaces. The dashes are ${D}.
_old_redact_secrets() {
  sed -E \
    -e "s/${D}BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?${D}/\\
&/g" \
    -e 's/(gh[opsu]|ghr)_[A-Za-z0-9_]{20,}/***REDACTED-GH-TOKEN***/g' \
    -e 's/github_pat_[A-Za-z0-9_]{20,}/***REDACTED-GH-PAT***/g' \
    -e 's/sk-(ant-)?[A-Za-z0-9_-]{20,}/***REDACTED-API-KEY***/g' \
    -e 's/AKIA[A-Z0-9]{16}/***REDACTED-AWS-KEY***/g' \
    -e 's/AIza[A-Za-z0-9_-]{35}/***REDACTED-GOOGLE-KEY***/g' \
    -e 's|ya29\.[A-Za-z0-9_-]+|***REDACTED-GOOGLE-OAUTH***|g' \
    -e 's/[Bb]earer [A-Za-z0-9._-]{20,}/Bearer ***REDACTED***/g' \
    -e "s/([Bb]earer )?[A-Za-z0-9._-]*\\n(${D}BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?${D}([^-]|-{1,4}[^-])*${D}END [A-Z ]*PRIVATE KEY( BLOCK)?${D})(([^-]|-{1,4}[^-])*${D}BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?${D}([^-]|-{1,4}[^-])*${D}END [A-Z ]*PRIVATE KEY( BLOCK)?${D})*/***REDACTED-PRIVATE-KEY***/g" \
    -e "/${D}BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?${D}/,/${D}END [A-Z ]*PRIVATE KEY( BLOCK)?${D}[^-]*\$/c\\
***REDACTED-PRIVATE-KEY***" \
    -e 's/\n//g'
}

_pre2953_redact_secrets() {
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
pre2953_under() { PATH="$1:$PATH" _pre2953_redact_secrets; }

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

@test "#2964: the exemption is decided before any other rule changes the token" {
  local sk gh other t dir out
  # A GitHub token or PAT substitution used to run first and leave a lowercase
  # kebab-looking prefix, so `tokensk-<letters>ghp_...` kept `sk-<letters>`.
  sk="tokens""k-abcdefghijklmnopqrstuv"
  gh="ABCDEFGHIJKLMNOPQRST"
  for other in "gh""p_$gh" "gh""o_$gh" "gh""s_$gh" "gh""u_$gh" "gh""r_$gh" "github""_pat_$gh" \
    "AK""IA$gh" "AI""za${gh}abcdefghijklmno" "ya""29.Abc_def" "xo""xb-1234-abcd" "Bearer" \
    "${D}BEGIN" "PRIVATE"; do
    # Joined by nothing, `-` or `_`, so the whole token is not a kebab word.
    for t in "$sk$other" "$other$sk" "$sk-$other" "$other-$sk" "${sk}_$other" "${other}_$sk"; do
      for dir in "${SED_DIRS[@]}"; do
        out="$(printf 'x %s y\n' "$t" | new_under "$dir")"
        [ "$out" = "$(printf 'x %s y\n' "$t" | old_under "$dir")" ] ||
          { echo "differs from the old rule under $dir: $t -> $out"; return 1; }
      done
    done
  done
  for dir in "${SED_DIRS[@]}"; do
    out="$(printf '%s\n' "${sk}gh""p_$gh" | new_under "$dir")"
    [ "$out" = 'token***REDACTED-API-KEY******REDACTED-GH-TOKEN***' ] || { echo "under $dir: $out"; return 1; }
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

# --- #2963: a private-key header with no footer

# key_doc FOOTER: prose, header, key lines, footer (if FOOTER=yes), prose.
key_doc() {
  printf '%s\n%s\n' "$PROSE_BEFORE" "$HDR"
  printf '%s\n' "${KEY_LINES[@]}"
  if [ "$1" = yes ]; then printf '%s\n' "$FTR"; fi
  printf '%s\n' "$PROSE_AFTER"
}

# The layouts the #2953 security read found leaking under an earlier rewrite.
t_lf() { cat; }
t_crlf() { sed 's/$/\r/'; }
t_trailing_space() { sed -e "s/\(PRIV.*KEY${D}\)\$/\1 /"; }
t_trailing_tab() { sed -e "s/\(PRIV.*KEY${D}\)\$/\1	/"; }
t_collapsed() { tr '\r\n' '  '; }
t_crlf_collapsed() { t_crlf | tr '\r\n' '  '; }
t_quoted() { sed 's/^/> /'; }
t_json_array() { awk 'BEGIN { print "[" } { printf "  \"%s\",\n", $0 } END { print "]" }'; }
t_json_escaped() { awk 'BEGIN { printf "{\"text\":\"" } { printf "%s\\n", $0 } END { print "\"}" }'; }
t_json_tab_escaped() { awk 'BEGIN { printf "{\"text\":\"" } { printf "\\t%s\\n", $0 } END { print "\"}" }'; }
t_double_escaped() { awk 'BEGIN { printf "\"{\\\"text\\\":\\\"" } { printf "%s\\\\n", $0 } END { print "\\\"}\"" }'; }
t_jsonl() { awk '{ printf "{\"type\":\"text\",\"text\":\"%s\"}\n", $0 }'; }
t_rewrapped_hard() { t_collapsed | fold -w 70; }
t_rewrapped_soft() { t_collapsed | fold -s -w 40; }
t_narrow() { fold -w 12; }
t_nul_before() { sed "s/^${D}BEGIN/pre@&/" | tr '@' '\000'; }
t_no_final_newline() { awk 'NR > 1 { printf "\n" } { printf "%s", $0 }'; }
LAYOUTS="t_lf t_crlf t_trailing_space t_trailing_tab t_collapsed t_crlf_collapsed t_quoted t_json_array t_json_escaped t_json_tab_escaped t_double_escaped t_jsonl t_rewrapped_hard t_rewrapped_soft t_narrow t_nul_before t_no_final_newline"

# key_pieces: every 8-byte piece of every key line (step 3), and the short last line.
key_pieces() {
  local line i
  for line in "${KEY_LINES[@]}"; do
    for ((i = 0; i + 8 <= ${#line}; i += 3)); do printf '%s\n' "${line:i:8}"; done
  done
  printf '%s\n' "${KEY_LINES[${#KEY_LINES[@]} - 1]}"
}

# leaks PIECES OLD NEW...: print each piece absent from OLD but present in
# one of the NEW files. One awk run, so it stays fast. Empty files are fine.
leaks() {
  LC_ALL=C awk 'FILENAME == ARGV[1] { w[$0]; next }
       { t[FILENAME] = t[FILENAME] $0 "\n" }
       END { for (p in w) { if (index(t[ARGV[2]], p)) continue
               for (g = 3; g < ARGC; g++) if (index(t[ARGV[g]], p)) print p } }' "$@"
}

# assert_old_or_marker FILE: under every sed, the new output is the old
# rule's, or the old rule's with lines dropped and marker lines added (a
# header with no footer after it, or a block on one line, fails closed), and
# no piece of a key line that the old rule or the
# rule before #2953 removed is kept.
assert_old_or_marker() {
  local f="$1" dir old="$BATS_TEST_TMPDIR/out.old" new="$BATS_TEST_TMPDIR/out.new" found
  local pre="$BATS_TEST_TMPDIR/out.pre2953"
  key_pieces > "$BATS_TEST_TMPDIR/pieces"
  for dir in "${SED_DIRS[@]}"; do
    old_under "$dir" < "$f" > "$old"
    pre2953_under "$dir" < "$f" > "$pre"
    new_under "$dir" < "$f" > "$new"
    found="$(leaks "$BATS_TEST_TMPDIR/pieces" "$old" "$new")"
    [ -z "$found" ] || { echo "LEAK from $f under $dir: $found"; return 1; }
    found="$(leaks "$BATS_TEST_TMPDIR/pieces" "$pre" "$new")"
    [ -z "$found" ] || { echo "LEAK (vs the rule before #2953) from $f under $dir: $found"; return 1; }
    cmp -s "$old" "$new" && continue
    # Fail closed (owner ruling after #2953): a block on one line no longer
    # closes itself, so the new rule may drop lines the old one kept, and
    # print a marker where the old one did. It never adds any other line, and
    # it drops a line only in place of a marker or after one.
    old_with_markers "$old" "$new" ||
      { echo "not the old output with lines turned into or dropped after a marker, under $dir:"
        diff -a "$old" "$new" | head -20; return 1; }
  done
}

# old_with_markers OLD NEW: NEW is OLD, line for line, except that a run of
# OLD's lines may be replaced by one marker line, and lines may be dropped
# right after a marker line. Any other added, changed or dropped line fails.
# NUL bytes are mapped first, so a binary file is compared as text too.
old_with_markers() {
  LC_ALL=C awk -v mark="$MARK" '
    FILENAME == ARGV[1] { o[++no] = $0; next }
    { n[++nn] = $0 }
    END {
      i = 1
      for (j = 1; j <= nn; j++) {
        if (i <= no && o[i] == n[j]) { i++; continue }
        if (j > 1 && n[j - 1] == mark) {
          while (i <= no && o[i] != n[j]) i++
          if (i <= no) { i++; continue }
        }
        if (n[j] == mark) continue
        exit 1
      }
      if (i <= no && !(nn > 0 && n[nn] == mark)) exit 1
    }' <(LC_ALL=C tr '\000' '\001' < "$1") <(LC_ALL=C tr '\000' '\001' < "$2")
}

@test "old_with_markers: fails on a dropped, changed or added line, a NUL file too" {
  local o="$BATS_TEST_TMPDIR/o" n="$BATS_TEST_TMPDIR/n"
  # `! cmd` never fails a bats test, so a rejection is checked this way.
  rej() { if old_with_markers "$o" "$n"; then echo "accepted: $(cat -v "$n")"; return 1; fi; }
  printf '%s\n' a b c > "$o"
  printf '%s\n' a b c > "$n"; old_with_markers "$o" "$n"
  printf '%s\n' a "$MARK" > "$n"; old_with_markers "$o" "$n"
  printf '%s\n' a "$MARK" c > "$n"; old_with_markers "$o" "$n"
  printf '%s\n' "$MARK" c > "$n"; old_with_markers "$o" "$n"
  printf '%s\n' a c > "$n"; rej
  printf '%s\n' a b > "$n"; rej
  printf '%s\n' a b X c > "$n"; rej
  printf '%s\n' a B c > "$n"; rej
  : > "$o"
  printf '%s\n' "$MARK" > "$n"; old_with_markers "$o" "$n"
  printf '%s\n' a > "$n"; rej
  printf 'a\0x\nb\nc\n' > "$o"
  printf 'a\0x\nb\nc\n' > "$n"; old_with_markers "$o" "$n"
  printf 'a\0y\nb\nc\n' > "$n"; rej
  printf 'a\0x\nc\n' > "$n"; rej
}

@test "#2963: no footer: the marker is printed and the rest of the input still goes" {
  local dir out
  for dir in "${SED_DIRS[@]}"; do
    out="$(key_doc no | new_under "$dir")"
    [ "$out" = "$(printf '%s\n%s' "$PROSE_BEFORE" "$MARK")" ] || { echo "under $dir: $out"; return 1; }
    out="$(printf '%s\n' "$PROSE_BEFORE" "$HDR" | new_under "$dir")"
    [ "$out" = "$(printf '%s\n%s' "$PROSE_BEFORE" "$MARK")" ]
    out="$(printf '%s' "$HDR" | new_under "$dir")"
    [ "$out" = "$MARK" ]
    # A second header later, with no footer after either: one marker.
    out="$({ key_doc no; key_doc no; } | new_under "$dir")"
    [ "$out" = "$(printf '%s\n%s' "$PROSE_BEFORE" "$MARK")" ]
  done
}

@test "#2963: with a footer the output is the old rule's, byte for byte" {
  local dir layout f="$BATS_TEST_TMPDIR/in"
  # Layouts that keep the footer on a line after the header's. (Collapsed onto
  # one line, no footer line follows the header, so the marker is printed.)
  for layout in t_lf t_crlf t_trailing_space t_trailing_tab t_quoted t_json_array t_jsonl t_nul_before t_no_final_newline; do
    key_doc yes | "$layout" > "$f"
    for dir in "${SED_DIRS[@]}"; do
      cmp -s <(new_under "$dir" < "$f") <(old_under "$dir" < "$f") || { echo "$layout under $dir"; return 1; }
    done
  done
}

@test "#2963: blocks that end and start again, and a header on a footer line, as the old rule" {
  local dir f="$BATS_TEST_TMPDIR/in" doc
  for doc in \
    "$HDR|K1|$FTR|between|$HDR|K2|$FTR|after" \
    "$HDR$FTR|K1|$FTR|after" \
    "$HDR|K1|$FTR$HDR|K2|$FTR|after" \
    "$HDR|K1|$FTR|$HDR$FTR|K2|$FTR|after" \
    "$HDR|K1|$FTR -- $HDR|K2|$FTR|after" \
    "$FTR|$HDR|$FTR|$FTR|after" \
    "x|$HDR|$HDR|K1|$FTR|after" \
    "$HDR|K1|$FTR|$HDR|K2|after" \
    "$HDR$FTR|K1|after" \
    "$HDR|$FTR|$HDR"; do
    printf '%s\n' "$doc" | tr '|' '\n' > "$f"
    assert_old_or_marker "$f"
  done
}

@test "#2963: every layout, with and without a footer, and under head -c truncation" {
  local layout footer c full="$BATS_TEST_TMPDIR/full" f="$BATS_TEST_TMPDIR/in"
  for layout in $LAYOUTS; do
    for footer in yes no; do
      key_doc "$footer" | "$layout" > "$full"
      assert_old_or_marker "$full"
      for c in 1000 150 700; do
        head -c "$c" "$full" > "$f"
        assert_old_or_marker "$f"
        # A caller appending its own marker after the truncated text (planner idem key).
        printf '\n<!-- idem: plan-key -->\n' >> "$f"
        assert_old_or_marker "$f"
      done
    done
  done
}

@test "#2963: a NUL byte before the header does not let the key through" {
  local dir footer f="$BATS_TEST_TMPDIR/in" empty="$BATS_TEST_TMPDIR/empty"
  : > "$empty"
  key_pieces > "$BATS_TEST_TMPDIR/pieces"
  for footer in yes no; do
    key_doc "$footer" | t_nul_before > "$f"
    for dir in "${SED_DIRS[@]}"; do
      new_under "$dir" < "$f" > "$BATS_TEST_TMPDIR/out.new"
      [ -z "$(leaks "$BATS_TEST_TMPDIR/pieces" "$empty" "$BATS_TEST_TMPDIR/out.new")" ] ||
        { echo "key kept under $dir, footer=$footer"; return 1; }
    done
  done
}

@test "#2963: text without a header is unchanged, final newline or not" {
  local dir f="$BATS_TEST_TMPDIR/plain"
  for dir in "${SED_DIRS[@]}"; do
    printf 'one\r\ntwo\n\nthree\n' > "$f"
    [ "$(new_under "$dir" < "$f" | od -c)" = "$(od -c < "$f")" ]
    printf 'one\n' > "$f"
    [ "$(new_under "$dir" < "$f" | od -c)" = "$(od -c < "$f")" ]
    [ -z "$(printf '' | new_under "$dir")" ]
    printf 'one' > "$f"
    [ "$(new_under "$dir" < "$f" | od -c)" = "$(od -c < "$f")" ]
    printf 'one\ntwo' > "$f"
    [ "$(new_under "$dir" < "$f" | od -c)" = "$(od -c < "$f")" ]
  done
}

@test "#2963: the exit status is sed's, as before" {
  local dir s_old s_new f="$BATS_TEST_TMPDIR/in"
  { key_doc yes; printf '\377\376 bytes\n'; } > "$f"
  for dir in "${SED_DIRS[@]}"; do
    s_old=0; old_under "$dir" < "$f" > /dev/null 2>&1 || s_old=$?
    s_new=0; new_under "$dir" < "$f" > /dev/null 2>&1 || s_new=$?
    [ "$s_old" -eq "$s_new" ] || { echo "under $dir: old $s_old new $s_new"; return 1; }
  done
}

@test "#2963: linear in the input: 20000 blocks, then a header with no footer" {
  local f="$BATS_TEST_TMPDIR/many" dir start
  for _ in $(seq 20000); do printf '%s\n%s\n%s\n%s\n' "$HDR" "${KEY_LINES[0]}" "$FTR" 'some plain words here'; done > "$f"
  printf '%s\n%s\n' "$HDR" 'tail' >> "$f"
  for dir in "${SED_DIRS[@]}"; do
    start=$SECONDS
    [ "$(new_under "$dir" < "$f" | grep -c 'some plain words here')" -eq 20000 ]
    [ "$(new_under "$dir" < "$f" | tail -n 1)" = "$MARK" ]
    [ $((SECONDS - start)) -lt 20 ]
  done
}

# --- #2963/#2964 with #2953's key-header fence: both put newlines in sed's
# pattern space (word marks and key placeholders here, a fence before each
# key header there).

@test "#2953 merge: kebab words, sk- keys and the key-header fence on one line, as the old rule" {
  local doc f="$BATS_TEST_TMPDIR/in" k
  k="sk-$(printf 'A%.0s' $(seq 24))"
  for doc in \
    "x ${k}${HDR}|K1|${FTR}|after" \
    "x ${k}${HDR}K1${FTR} y" \
    "x ${k}	${HDR}K1${FTR} y" \
    "a ${k}|${HDR}|K1|${FTR}|b" \
    "pre foo-bar ${HDR}K1${FTR} post" \
    "foo-bar	${HDR}|K1|${FTR}|after" \
    "foo-bar${HDR}K1${FTR} z" \
    "${HDR}K1${FTR} foo-bar ${k} ask-for-help" \
    "Bearer ${k}${HDR}|K1|${FTR}|after" \
    "***REDACTED-API-KEY***${HDR}|K1|${FTR}|after"; do
    printf '%s\n' "$doc" | tr '|' '\n' > "$f"
    assert_old_or_marker "$f"
  done
}

@test "#2953 merge: a kept kebab word next to a key header, and the block is still redacted" {
  local dir out w='task-list-manager-for-everything'
  for dir in "${SED_DIRS[@]}"; do
    out="$(printf '%s\n' "$w ${HDR}K1${FTR} $w" | new_under "$dir")"
    # A block on one line drops its line and, with no footer line after it,
    # the rest (fail closed, owner ruling after #2953).
    [ "$out" = "$MARK" ] || { echo "one line under $dir: $out"; return 1; }
    out="$(printf '%s\n' "$w	$HDR" K1 "$FTR" "$w" | new_under "$dir")"
    [ "$out" = "$(printf '%s\n%s' "$MARK" "$w")" ] || { echo "range under $dir: $out"; return 1; }
  done
}

@test "#2953 merge: an sk- key before a byte the locale cannot read still leaves the key marker" {
  local dir loc out st k
  k="sk-$(printf 'A%.0s' $(seq 24))"
  for dir in "${SED_DIRS[@]}"; do
    for loc in C en_US.UTF-8 C.UTF-8; do
      st=0
      out="$(printf 'x %s\377tail\n' "$k" | LC_ALL="$loc" new_under "$dir" 2> /dev/null)" || st=$?
      # BSD sed refuses the byte in a UTF-8 locale and exits non-zero, as the old rule does.
      [ "$st" -eq 0 ] || continue
      [[ "$out" == *'***REDACTED-API-KEY***'* && "$out" != *AAAAAAAA* ]] ||
        { echo "$loc under $dir:"; printf '%s' "$out" | od -c | head -5; return 1; }
    done
  done
}
