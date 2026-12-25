#!/usr/bin/env bats
# A re-dispatched issue resumes from the branch a timed-out pass saved, or says
# why it starts over (#1706, #1784, #1785).
#
# The end-to-end tests use real git against a local bare remote and a depth-1
# clone, as actions/checkout makes. The saved branch is made by the script's own
# timeout path, not by hand, so both halves of the contract are tested together.

ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../../.." && pwd)"
FIX_ISSUE_SCRIPT="$ROOT/scripts/dev-lead-fix-issue.sh"

setup() {
  T="$BATS_TEST_TMPDIR"
  export GITHUB_ENV="$T/env" GITHUB_OUTPUT="$T/out" DEV_LEAD_SIDECAR_DIR="$T/sidecar"
  mkdir -p "$DEV_LEAD_SIDECAR_DIR" "$T/bin"
  export HOME="$T/home"; mkdir -p "$HOME"
  export GIT_CONFIG_NOSYSTEM=1
  git config --global user.name t; git config --global user.email t@example.com
  git config --global init.defaultBranch main
  export PATH="$T/bin:$PATH"
  export PROMPTS_DIR="$ROOT/prompts/dev-lead"
  export ISSUE_NUMBER=100 REPO=combsmith/example GITHUB_REPOSITORY=combsmith/example
  export REVIEW_ENGINE=claude AI_ENGINES=claude DEV_LEAD_DRY_RUN=false
  export COPILOT_GITHUB_TOKEN=ghp_stub ACTION_TIMEOUT_SEC=2100 LINT_SCRIPT="$T/no-lint"
  unset GEMINI_API_KEY GOOGLE_API_KEY CHECKPOINT_MAX_AGE_DAYS GITHUB_STEP_SUMMARY BASE_REF
  export T
  # What the gh stub serves; a test changes these files.
  echo null > "$T/edited"; echo '[]' > "$T/comments.json"; echo '[]' > "$T/prs.json"

  printf '#!/usr/bin/env bash\nexit 0\n' > "$T/bin/curl"
  cat > "$T/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$1" in
  copilot) echo "rate limit exceeded"; exit 1 ;;
  label) exit 0 ;;
  pr) echo "https://github.com/combsmith/example/pull/42"
      while [ $# -gt 0 ]; do case "$1" in
        --head) echo "$2" > "$T/pr-head" ;; --body-file) cp "$2" "$T/pr-body" ;; esac; shift; done ;;
  issue) while [ $# -gt 0 ]; do [ "$1" = --body ] && printf '%s\n' "$2" >> "$T/posted"; shift; done ;;
  api) case "$*" in
      *graphql*)          [ -f "$T/graphql-fails" ] && exit 1
                          printf '{"data":{"repository":{"issue":{"lastEditedAt":%s}}}}\n' "$(cat "$T/edited")" ;;
      *"state=open"*)     echo 0 ;;
      *"state=all"*)      [[ "$*" == *--paginate* ]] || { head -n 1 "$T/prs.json" > "$T/p1"; mv "$T/p1" "$T/prs.json"; }
                          while [ "$1" != --jq ]; do shift; done; jq -r "$2" "$T/prs.json" ;;
      *"/labels"*)        printf '%s\n' "$*" >> "$T/labels"; echo '[]' ;;
      *comments*)         cat "$T/comments.json" ;;
      *"users/"*)         echo 12345 ;;
      *"issues/"*)        case "$*" in *--jq*) ;; *) echo '{"title":"Test Issue","body":"body"}' ;; esac ;;
      *)                  echo '{}' ;;
    esac ;;
esac
GH
  chmod +x "$T/bin/curl" "$T/bin/gh"

  git init -q --bare "$T/remote.git"
  git init -q "$T/seed"
  ( cd "$T/seed" && echo base > base.txt && git add -A && git commit -qm base \
    && echo two >> base.txt && git commit -qam two \
    && git remote add origin "$T/remote.git" && git push -q origin main )
}

# engine <shell code> — what the stub engine does. It gets the prompt as an
# argument or on stdin; either way it is saved to $T/prompt.
engine() {
  { echo '#!/usr/bin/env bash'
    echo '{ printf "%s\n" "$@"; [ -t 0 ] || cat; } > "$T/prompt" 2>/dev/null'
    echo "$1"; } > "$T/bin/claude"
  chmod +x "$T/bin/claude"
}

# pass — run the script in a new depth-1 clone, as a new runner would.
pass() {
  local clone; clone=$(mktemp -d "$T/run.XXXXXX")
  : > "$T/posted"
  git clone -q --depth 1 "file://$T/remote.git" "$clone"
  cd "$clone"
  run bash "$FIX_ISSUE_SCRIPT"
}

# timed_out_pass [engine code] — a pass that writes work and hits the budget.
# Its branch is renamed to look 30 minutes old: two test passes share a minute.
timed_out_pass() {
  engine "${1:-echo saved > feature.txt}; exit 124"
  pass
  [ "$status" -eq 1 ]
  local ref; ref=$(git -C "$T/remote.git" for-each-ref --format='%(refname)' 'refs/heads/dev-lead/*')
  SAVED="dev-lead/issue-100-$(date -u -d '30 minutes ago' +%Y%m%d-%H%M)"
  git -C "$T/remote.git" update-ref "refs/heads/$SAVED" "$ref"
  git -C "$T/remote.git" update-ref -d "$ref"
}

advance_main() { ( cd "$T/seed" && echo "$2" > "$1" && git add -A && git commit -qm "advance" && git push -q origin main ); }

# assert_clean_start <text> — the second pass ignored the saved work and said why.
assert_clean_start() {
  [[ "$(cat "$T/posted")" == *"starting over on issue #100"* ]]
  [[ "$(cat "$T/posted")" == *"$1"* ]]
  [[ "$(cat "$T/posted")" == *"$SAVED"* ]]
  [[ "$(cat "$T/prompt")" != *"You are resuming earlier work"* ]]
  [ ! -e "$T/saw-saved" ]
  # The saved branch is still there for a person to use.
  git -C "$T/remote.git" rev-parse -q --verify "refs/heads/$SAVED"
}

SECOND='[ -f feature.txt ] && touch "$T/saw-saved"; echo rest > rest.txt; exit 0'

# ── end to end ────────────────────────────────────────────────────────────────

@test "resume: a second pass continues from the saved work and opens a PR with both parts" {
  timed_out_pass
  advance_main other.txt unrelated   # main moved on: behind is not diverged
  engine "$SECOND"
  pass
  [ "$status" -eq 0 ]
  [ -e "$T/saw-saved" ]
  [[ "$(cat "$T/posted")" == *"resuming issue #100 from saved work"* ]]
  [[ "$(cat "$T/posted")" == *"$SAVED"* ]]
  [[ "$(cat "$T/prompt")" == *"You are resuming earlier work"* ]]
  [[ "$(cat "$T/prompt")" == *"$SAVED"* ]]
  [[ "$(cat "$T/prompt")" == *"partial and unreviewed"* ]]

  local head; head=$(cat "$T/pr-head")
  [ "$head" != "$SAVED" ]
  run git -C "$T/remote.git" diff --name-only "main...$head"
  [ "$output" = $'feature.txt\nrest.txt' ]
  # The INCOMPLETE commit never reaches the PR.
  run git -C "$T/remote.git" log --format=%s "main..$head"
  [[ "$output" == "feat: implement issue #100"* ]]
  [[ "$output" != *INCOMPLETE* ]]
  [[ "$(cat "$T/pr-body")" == *"resumed work"*"$SAVED"* ]]
}

@test "resume: saved work the pass checked but did not need to change reaches a PR that closes the issue" {
  timed_out_pass
  # The engine's own plan, posted during the pass.
  engine 'date -u -d "+2 seconds" +"[{\"author_association\":\"OWNER\",\"created_at\":\"%Y-%m-%dT%H:%M:%SZ\",\"body\":\"## Dev-Lead Implementation Plan\nChecked every criterion.\"}]" > "$T/comments.json"; exit 0'
  pass
  [ "$status" -eq 0 ]
  run git -C "$T/remote.git" diff --name-only "main...$(cat "$T/pr-head")"
  [ "$output" = feature.txt ]
  [[ "$(cat "$T/pr-body")" == *"Closes #100"* ]]
}

@test "resume: a pass that changes nothing and says nothing does not close the issue" {
  timed_out_pass
  engine 'exit 0'
  pass
  [ "$status" -eq 0 ]
  [[ "$(cat "$T/pr-body")" == *"Refs #100"* ]]
  [[ "$(cat "$T/pr-body")" != *"Closes #100"* ]]
  [[ "$(cat "$T/pr-body")" == *"did not confirm that it is complete"* ]]
}

@test "clean start: CHECKPOINT_MAX_AGE_DAYS=0 turns resuming off" {
  timed_out_pass
  export CHECKPOINT_MAX_AGE_DAYS=0
  sleep 1
  engine "$SECOND"
  pass
  [ "$status" -eq 0 ]
  assert_clean_start "limit 0 days"
}

@test "resume: a second timeout saves the old and new work together and claims nothing" {
  timed_out_pass
  engine 'echo more > more.txt; exit 124'
  pass
  [ "$status" -eq 1 ]
  [ ! -e "$T/pr-head" ]
  # The completion gate stays closed: no claim, still held for a person.
  [[ "$(cat "$T/posted")" != *"status=completed"* ]]
  [[ "$(cat "$T/posted")" == *"reason=timeout"* ]]
  local newest; newest=$(git -C "$T/remote.git" for-each-ref --format='%(refname:short)' 'refs/heads/dev-lead/*' | sort | tail -1)
  [ "$newest" != "$SAVED" ]
  run git -C "$T/remote.git" diff --name-only "main...$newest"
  [ "$output" = $'feature.txt\nmore.txt' ]
  run git -C "$T/remote.git" log -1 --format=%s "$newest"
  [[ "$output" == "checkpoint(dev-lead): INCOMPLETE"* ]]
}

@test "resume: an engine failure on a resumed pass makes no completion claim" {
  timed_out_pass
  engine 'echo boom; exit 1'
  pass
  [ "$status" -ne 0 ]
  [ ! -e "$T/pr-head" ]
  [[ "$(cat "$T/posted")" != *"status=completed"* ]]
}

@test "resume: work the engine had committed itself is found and resumed too" {
  timed_out_pass 'echo saved > feature.txt; git add -A; git commit -qm "engine commit"'
  engine "$SECOND"
  pass
  [ "$status" -eq 0 ]
  [ -e "$T/saw-saved" ]
}

@test "resume: no saved branch → no notice, prompt unchanged" {
  engine "$SECOND"
  pass
  [ "$status" -eq 0 ]
  [[ "$(cat "$T/posted")" != *"dev-lead-checkpoint"* ]]
  [[ "$(cat "$T/prompt")" != *"You are resuming earlier work"* ]]
}

@test "resume: an ordinary leftover branch, or one for issue 1001, is not a checkpoint" {
  ( cd "$T/seed" && git checkout -qb "dev-lead/issue-100-20260101-0000" && echo x > x && git add -A \
    && git commit -qm "feat: implement issue #100" && git push -q origin HEAD \
    && git commit -q --allow-empty -m "checkpoint(dev-lead): INCOMPLETE — x" \
    && git push -q origin HEAD:refs/heads/dev-lead/issue-1001-20260101-0000 )
  engine "$SECOND"
  pass
  [ "$status" -eq 0 ]
  [[ "$(cat "$T/posted")" != *"dev-lead-checkpoint"* ]]
}

@test "clean start: the saved work conflicts with the current target branch" {
  timed_out_pass 'echo mine > base.txt; echo saved > feature.txt'
  advance_main base.txt theirs
  engine "$SECOND"
  pass
  [ "$status" -eq 0 ]
  assert_clean_start "base diverged"
  run git -C "$T/remote.git" diff --name-only "main...$(cat "$T/pr-head")"
  [ "$output" = rest.txt ]
}

@test "clean start: the issue body was edited after the saved pass started" {
  timed_out_pass
  date -u -d '10 minutes ago' +'"%Y-%m-%dT%H:%M:%SZ"' > "$T/edited"
  engine "$SECOND"
  pass
  assert_clean_start "issue body was edited"
}

@test "resume: an issue body edited well before the saved pass is not drift" {
  timed_out_pass
  echo '"2026-01-01T00:00:00Z"' > "$T/edited"
  engine "$SECOND"
  pass
  [ -e "$T/saw-saved" ]
}

@test "clean start: the body-edit time cannot be read" {
  timed_out_pass
  touch "$T/graphql-fails"
  engine "$SECOND"
  pass
  assert_clean_start "error — could not tell whether the issue body changed"
}

@test "clean start: a pull request was already opened from the saved branch" {
  timed_out_pass
  # GitHub ignored the head filter, and the match is on the second page.
  printf '[{"number":7,"head":{"ref":"main"}}]\n[{"number":8,"head":{"ref":"%s"}}]\n' "$SAVED" > "$T/prs.json"
  engine "$SECOND"
  pass
  assert_clean_start "a pull request was already opened from it"
}

@test "resume: PRs from other branches do not count, even when GitHub ignores the head filter" {
  timed_out_pass
  echo '[{"head":{"ref":"dev-lead/issue-7-20260101-0000"}},{"head":{"ref":"main"}}]' > "$T/prs.json"
  engine "$SECOND"
  pass
  [ -e "$T/saw-saved" ]
}

@test "clean start: a later pass completed the issue" {
  timed_out_pass
  date -u -d '1 minute' +'[{"created_at":"%Y-%m-%dT%H:%M:%SZ","body":"<!-- dev-lead-issue 100 status=completed pr=7 -->"}]' > "$T/comments.json"
  engine "$SECOND"
  pass
  assert_clean_start "a later pass already completed"
}

@test "clean start: someone committed on top of the saved work" {
  timed_out_pass
  ( cd "$T/seed" && git fetch -q origin "$SAVED" && git checkout -q FETCH_HEAD && echo hi > hi && git add -A \
    && git commit -qm "by hand" && git push -q origin "HEAD:refs/heads/$SAVED" )
  engine "$SECOND"
  pass
  assert_clean_start "commits were added on top"
}

@test "clean start: a checkpoint commit dev-lead did not make is not trusted" {
  SAVED="dev-lead/issue-100-$(date -u -d '30 minutes ago' +%Y%m%d-%H%M)"
  ( cd "$T/seed" && git checkout -qb forged && echo x > feature.txt && git add -A \
    && git commit -qm "checkpoint(dev-lead): INCOMPLETE — partial work for issue #100" \
    && git push -q origin "HEAD:refs/heads/$SAVED" )
  engine "$SECOND"
  pass
  assert_clean_start "not recorded as dev-lead's own"
}

@test "clean start: the resume instructions are missing" {
  timed_out_pass
  mkdir "$T/prompts"; cp "$PROMPTS_DIR/fix-issue.md" "$T/prompts/"
  export PROMPTS_DIR="$T/prompts"
  engine "$SECOND"
  pass
  assert_clean_start "the resume instructions could not be read"
}

@test "clean start: the remote branch list cannot be read" {
  engine "$SECOND"
  cat > "$T/bin/git" <<GIT
#!/usr/bin/env bash
[ "\$1" = ls-remote ] && exit 128
exec "$(command -v git)" "\$@"
GIT
  chmod +x "$T/bin/git"
  pass
  [ "$status" -eq 0 ]
  [[ "$(cat "$T/posted")" == *"could not list the branches"* ]]
  [[ "$(cat "$T/posted")" == *"could not check whether an earlier one left saved work"* ]]
}

@test "apply: a failed merge leaves nothing of the checkpoint behind" {
  cd "$T/seed"
  echo d > del.txt; git add -A; git commit -qm more
  git checkout -qb cp; echo cp > base.txt; echo n > new.txt; git rm -q del.txt; git add -A; git commit -qm cp
  git checkout -q main; echo ours > base.txt; git commit -qam ours
  source "$ROOT/scripts/lib/checkpoint-resume.sh"
  CHECKPOINT_SHA=$(git rev-parse cp)
  run apply_checkpoint
  [ "$status" -eq 1 ]
  [ -z "$(git status --porcelain)" ]
  [ "$(cat base.txt)" = ours ]
}

# ── the policy, as a pure function ────────────────────────────────────────────

ev() { ( source "$ROOT/scripts/lib/checkpoint-resume.sh"; evaluate_checkpoint "$@" ); }
D=86400

@test "evaluate: safe only when every fact is good" {
  run ev ok $((10*D)) $((9*D)) 7 $((9*D)) 0 clean
  [[ "$output" == safe$'\t'* ]]
}

@test "evaluate: over the age limit → skipped, with its age and the limit" {
  run ev ok $((20*D)) $((11*D)) 7 $((11*D)) 0 clean
  [ "$output" = $'skipped\tcheckpoint is 9 days old (limit 7 days)' ]
  run ev ok $((20*D)) $((13*D)) 7 $((13*D)) 0 clean   # exactly 7 days is allowed
  [[ "$output" == safe$'\t'* ]]
}

@test "evaluate: a body edit counts from 300 seconds before the saved pass started" {
  local start=$((9*D))
  run ev ok $((10*D)) "$start" 7 "$start" $((start - 299)) clean
  [[ "$output" == unsafe$'\t'*"edited"* ]]
  run ev ok $((10*D)) "$start" 7 "$start" $((start - 300)) clean
  [[ "$output" == safe$'\t'* ]]
  run ev ok $((10*D)) "$start" 7 "$start" $((start - 301)) clean
  [[ "$output" == safe$'\t'* ]]
}

@test "evaluate: nothing left to resume → skipped" {
  run ev ok $((10*D)) $((9*D)) 7 $((9*D)) 0 empty
  [[ "$output" == skipped$'\t'* ]]
}

@test "evaluate: any missing or malformed fact → error, never safe" {
  local -a good=(ok $((10*D)) $((9*D)) 7 $((9*D)) 0 clean) f
  local i bad
  for i in 0 1 2 3 4 5 6; do
    for bad in "" "junk"; do
      f=("${good[@]}"); f[i]="$bad"
      run ev "${f[@]}"
      [[ "$output" != safe* ]] || { echo "fact $i='$bad' gave: $output"; false; }
      [[ "$output" == error* || "$i" -eq 0 ]] || { echo "fact $i='$bad' gave: $output"; false; }
    done
  done
}
