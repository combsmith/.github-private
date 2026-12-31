#!/usr/bin/env bats
# #2965: scripts/aw-readme-refresh.sh commits Claude-written README content to
# public repos and opens a PR with it. The generated content is run through
# redact_secrets before it is written, so a credential-shaped value in the
# model output never reaches a commit. If redaction is unavailable the target
# is treated as invalid output and left unchanged (fail closed).
#
# claude, gh and `git clone` are stubbed; DRY_RUN=true stops before commit and
# push, and README_REFRESH_OUTPUT_DIR captures each file as it would be committed.
#
# Run: bats tests/test_readme_refresh_redact.bats

SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/scripts/aw-readme-refresh.sh"
FAKE_GH_TOKEN='ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE1234'

setup() {
  MOCK_BIN="$BATS_TEST_TMPDIR/bin"
  OUT="$BATS_TEST_TMPDIR/out"
  mkdir -p "$MOCK_BIN" "$OUT"
  REAL_GIT="$(command -v git)"
  export REAL_GIT FAKE_GH_TOKEN
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
  export GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/gitconfig"
  : > "$GIT_CONFIG_GLOBAL"

  cat > "$MOCK_BIN/claude" <<'EOS'
#!/usr/bin/env bash
cat >/dev/null
printf '%s\n' 'Reasoning first.' '===README-BEGIN===' '# Org' '' "Debug note: ${FAKE_GH_TOKEN} was in the log." '===README-END==='
EOS
  cat > "$MOCK_BIN/gh" <<'EOS'
#!/usr/bin/env bash
case "$*" in
  "repo list"*) echo '[]' ;;
  *) : ;;
esac
exit 0
EOS
  # git clone → a local repo with one commit; everything else → real git.
  cat > "$MOCK_BIN/git" <<'EOS'
#!/usr/bin/env bash
if [[ "${1:-}" == clone ]]; then
  dir="${!#}"
  "$REAL_GIT" init -q -b main "$dir" && "$REAL_GIT" -C "$dir" commit -q --allow-empty -m init
  exit $?
fi
exec "$REAL_GIT" "$@"
EOS
  chmod +x "$MOCK_BIN/claude" "$MOCK_BIN/gh" "$MOCK_BIN/git"
  export PATH="$MOCK_BIN:$PATH"
}

@test "readme-refresh (#2965): a token in generated README content is redacted before it is written" {
  DRY_RUN=true GH_TOKEN=x README_REFRESH_OUTPUT_DIR="$OUT" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  local f n=0
  for f in "$OUT/.github/profile/README.md" "$OUT/.github/README.md" \
           "$OUT/.github-private/README.md" "$OUT/.github-private/profile/README.md"; do
    [ -f "$f" ]
    grep -qF '***REDACTED-GH-TOKEN***' "$f"
    grep -qF '# Org' "$f"
    ! grep -qF "$FAKE_GH_TOKEN" "$f" || false
    n=$((n + 1))
  done
  [ "$n" -eq 4 ]
}

@test "readme-refresh (#2965): redact_content withholds the content when redact_secrets is unavailable" {
  eval "$(awk '
    /^redact_content\(\)/ { f=1 }
    f                     { print }
    f && /^\}$/           { f=0 }
  ' "$SCRIPT")"
  unset -f redact_secrets
  run redact_content "line with ${FAKE_GH_TOKEN}"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

@test "readme-refresh (#2965): process_repo treats a failed redaction as invalid output" {
  # Wiring: the redaction sits between extraction and validation, and a failure
  # becomes __INVALID__ (the target is left unchanged), never a raw write.
  grep -qE 'if ! content="\$\(redact_content "\$content"\)"; then' "$SCRIPT"
  awk '/content="\$\(trim_blank_edges/{t=NR} /redact_content "\$content"/{r=NR} /valid_content "\$content"/{v=NR} END{exit !(t && r && v && t<r && r<v)}' "$SCRIPT"
}

@test "readme-refresh (#2965): content cut short by a footerless key header is invalid, not committed" {
  cat > "$MOCK_BIN/claude" <<'EOS'
#!/usr/bin/env bash
cat >/dev/null
hdr="-----BEGIN OPENSSH PRIVATE"" KEY-----"
printf '%s\n' '===README-BEGIN===' '# Org' '' "Example: ${hdr}" 'FAKEKEYBODY1' '## Projects' 'kept prose' '===README-END==='
EOS
  DRY_RUN=true GH_TOKEN=x README_REFRESH_OUTPUT_DIR="$OUT" run bash "$SCRIPT"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not redact"* ]]
  [ -z "$(find "$OUT" -type f)" ]
}

@test "readme-refresh (#2965): redact_content rejects any private-key header, closed or not, and a crafted marker cannot hide one" {
  eval "$(awk '
    /^redact_content\(\)/ { f=1 }
    f                     { print }
    f && /^\}$/           { f=0 }
  ' "$SCRIPT")"
  source "$(dirname "$SCRIPT")/lib/redact.sh"
  local b e
  b="-----BEGIN RSA PRIVATE"" KEY-----"; e="-----END RSA PRIVATE"" KEY-----"
  run redact_content "$(printf '%s\n' '# T' "$b" FAKEKEYBODY1 tail)"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  run redact_content "$(printf '%s\n' '# T' "$b" FAKEKEYBODY1 "$e" tail)"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  # The reader's repro: a half marker completed by the token rule must not count.
  run redact_content "$(printf '%s\n' '# T' "***REDACTED-PRIVATE-KEY${FAKE_GH_TOKEN}" "$b" FAKEKEYBODY1 '## Kept section' tail)"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

@test "readme-refresh (#2965): redact_content passes clean content through and survives pipefail" {
  eval "$(awk '
    /^redact_content\(\)/ { f=1 }
    f                     { print }
    f && /^\}$/           { f=0 }
  ' "$SCRIPT")"
  source "$(dirname "$SCRIPT")/lib/redact.sh"
  set -o pipefail
  run redact_content "$(printf '%s\n' '# T' 'plain prose')"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' '# T' 'plain prose')" ]
}

@test "readme-refresh (#2965): a key header near the top of a large README is rejected under pipefail" {
  # PRRT 7JOT1A: `printf | grep -q` lost to SIGPIPE on input larger than the pipe
  # buffer, and the cut-short README passed as clean.
  eval "$(awk '
    /^redact_content\(\)/ { f=1 }
    f                     { print }
    f && /^\}$/           { f=0 }
  ' "$SCRIPT")"
  source "$(dirname "$SCRIPT")/lib/redact.sh"
  set -o pipefail
  local b big
  b="-----BEGIN RSA PRIVATE"" KEY-----"
  big="$(printf '%s\n' '# T' "$b"; for _ in $(seq 1 6000); do printf '%s\n' 'filler prose line that makes the README larger than a pipe buffer'; done)"
  [ "${#big}" -gt 300000 ]
  run redact_content "$big"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

@test "readme-refresh (#3196): a token split by an HTML comment is redacted whole" {
  cat > "$MOCK_BIN/claude" <<'EOS'
#!/usr/bin/env bash
cat >/dev/null
printf '%s\n' '===README-BEGIN===' '# Org' '' 'Log: ghp_FAKEFAKEFAKEFAKEFAKEFAKE<!-- x -->TAILTAILTAIL end' '===README-END==='
EOS
  DRY_RUN=true GH_TOKEN=x README_REFRESH_OUTPUT_DIR="$OUT" run bash "$SCRIPT"
  [ "$status" -eq 0 ]
  grep -qF 'Log: ***REDACTED-GH-TOKEN*** end' "$OUT/.github/README.md"
  ! grep -rqE 'TAILTAIL|ghp_FAKE' "$OUT" || false
}

@test "readme-refresh (#3196): a key header that a comment splits is rejected, not cut short" {
  eval "$(awk '
    /^redact_content\(\)/ { f=1 }
    f                     { print }
    f && /^\}$/           { f=0 }
  ' "$SCRIPT")"
  source "$(dirname "$SCRIPT")/lib/redact.sh"
  run redact_content "$(printf '%s\n' '# T' '-----BEGIN RSA <!-- x -->PRIVATE KEY-----' FAKEKEYBODY1 tail)"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}
