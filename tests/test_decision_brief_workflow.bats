#!/usr/bin/env bats
# Invariants of the decision-brief stage's three workflow files
# (combsmith/incubator#3): the central .github/workflows/decision-brief.yml,
# the hosted fleet-dispatch reusable decision-brief-reusable.yml, and the thin
# caller stub standards/workflows/decision-brief.yml. Mirrors
# tests/test_feature_ideation.bats: structural greps, no network.
#
# Run with: bats tests/test_decision_brief_workflow.bats

ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
CENTRAL="$ROOT/.github/workflows/decision-brief.yml"
REUSABLE="$ROOT/.github/workflows/decision-brief-reusable.yml"
STUB="$ROOT/standards/workflows/decision-brief.yml"
REUSABLE_REF="combsmith/.github-private/.github/workflows/decision-brief-reusable.yml"
CHANNEL="decision-brief/v1-stable"

setup() { cd "$ROOT"; }

# ── the central workflow ──────────────────────────────────────────────────────

@test "central: exists, is org-private automation (claude-code-action pinned to a SHA), and resolves a model FAMILY" {
  [ -f "$CENTRAL" ]
  grep -qE 'uses: anthropics/claude-code-action@[0-9a-f]{40}' "$CENTRAL"
  grep -q 'source scripts/lib/engine-models.sh' "$CENTRAL"
  grep -q 'ai_model_for_family' "$CENTRAL"
  # No concrete model id anywhere in the file (#1979).
  ! grep -qE 'claude-(opus|sonnet|haiku)-[0-9]' "$CENTRAL" || false
}

@test "central: the needs-brief label fires a redispatch bridge that runs only on the discussion event" {
  grep -qE '^[[:space:]]+redispatch:' "$CENTRAL"
  grep -qE "github\.event_name[[:space:]]*==[[:space:]]*'discussion'[[:space:]]*&&[[:space:]]*github\.event\.label\.name[[:space:]]*==[[:space:]]*'needs-brief'" "$CENTRAL"
  grep -q 'run: bash scripts/decision-brief/redispatch.sh' "$CENTRAL"
  # The bridge needs a PAT — GITHUB_TOKEN never starts a workflow_dispatch run.
  grep -q 'secrets.GH_PAT_DON_PETRY || secrets.GH_PAT_WORKFLOWS' "$CENTRAL"
}

@test "central: the model job runs only under workflow_dispatch, never inline on the discussion event" {
  # brief job: paused-first `if:` then the workflow_dispatch filter (#2249 shape).
  grep -qE "if: vars\.AGENTS_PAUSED != 'true' && github\.event_name == 'workflow_dispatch' && inputs\.from_queue != true" "$CENTRAL"
  # The notice job is the exact complement.
  grep -qE "^[[:space:]]+fleet-paused:" "$CENTRAL"
  grep -qE "vars\.AGENTS_PAUSED == 'true' &&" "$CENTRAL"
}

@test "central: the provenance gate and the Discussion post run in a separate land job, isolated from the model step" {
  # The brief job ends with the artifact upload: nothing privileged runs after
  # the model step in its (model-writable) workspace.
  brief="$(sed -n '/^  brief:/,/^  # ── validate + land/p' "$CENTRAL")"
  grep -q 'uses: anthropics/claude-code-action' <<<"$brief"
  ! grep -q 'name: Provenance + structure gate' <<<"$brief" || false
  ! grep -q 'run: bash scripts/decision-brief/post-discussion.sh' <<<"$brief" || false
  ! grep -qE 'GH_PAT_(DON_PETRY|WORKFLOWS)' <<<"$(sed -n '/uses: anthropics\/claude-code-action/,$p' <<<"$brief")" || false
  # The land job: needs brief, fresh checkout, downloads only the artifact, gate before the post.
  land="$(sed -n '/^  land:/,/^  fleet-paused:/p' "$CENTRAL")"
  grep -q 'needs: \[brief\]' <<<"$land"
  grep -q 'uses: actions/checkout@' <<<"$land"
  grep -qE 'uses: actions/download-artifact@[0-9a-f]{40}' <<<"$land"
  gate_line="$(grep -n 'name: Provenance + structure gate' <<<"$land" | cut -d: -f1)"
  pr_line="$(grep -n 'run: bash scripts/decision-brief/post-discussion.sh' <<<"$land" | cut -d: -f1)"
  co_line="$(grep -n 'uses: actions/checkout@' <<<"$land" | cut -d: -f1)"
  [ "$co_line" -lt "$gate_line" ] && [ "$gate_line" -lt "$pr_line" ]
  # Its inputs come from the gather step's outputs, not from $GITHUB_ENV the model could append to.
  grep -q 'SLUG: ${{ needs.brief.outputs.slug }}' <<<"$land"
  # Landing is serialized per (target, slug) so same-slug ideas cannot race.
  grep -q 'group: decision-brief-land-${{ github.event.inputs.target_repo || github.repository }}-${{ needs.brief.outputs.slug }}' <<<"$land"
  grep -q 'slug: ${{ steps.gather.outputs.slug }}' "$CENTRAL"
  grep -q 'id: gather' "$CENTRAL"
  # The validator is run by the model (prompt) and by the land job.
  [ "$(grep -c 'scripts/decision-brief/validate-package.sh' "$CENTRAL")" -ge 2 ]
}

@test "central: the brief lands on the Discussion (#2698) — no incubate/ branch, commit or PR anywhere in the land path" {
  land="$(sed -n '/^  land:/,/^  fleet-paused:/p' "$CENTRAL")"
  code="$(grep -vE '^[[:space:]]*#' <<<"$land")"
  grep -q 'run: bash scripts/decision-brief/post-discussion.sh' <<<"$code"
  ! grep -q 'open-pr.sh' <<<"$code" || false
  ! grep -qE 'incubate/|gh pr |git/refs|pull-requests: write|contents: write' <<<"$code" || false
  # The post needs the Discussion's node id, fixed by the gather step before the model ran.
  grep -q 'DISCUSSION_NODE_ID: ${{ needs.brief.outputs.discussion_node_id }}' <<<"$land"
  grep -q 'discussion_node_id: ${{ steps.gather.outputs.discussion_node_id }}' "$CENTRAL"
  # The header and README describe the new pipeline position.
  grep -q 'posts the brief on the Discussion' "$CENTRAL"
  readme="$ROOT/scripts/decision-brief/README.md"
  grep -q 'post-discussion.sh' "$readme"
  grep -q 'validate-package.sh → post-discussion.sh' "$readme"
  ! grep -q 'PR in the fleet repo: incubate/' "$readme" || false
}

@test "central: Mary is told the provenance rule and the overlay, and may research the web" {
  grep -q 'cat prompts/incubation/shared.md' "$CENTRAL"
  grep -q 'cat prompts/incubation/decision-brief-stage.md' "$CENTRAL"
  grep -q 'unknown — needs discovery' "$CENTRAL"
  grep -q 'No fabrication' "$CENTRAL"
  grep -qE -- '--allowedTools .*WebSearch' "$CENTRAL"
}

@test "central: never applies idea:approved — the human gate stays human" {
  # The label is named only in prose/the prompt, never in a label mutation.
  ! grep -E 'gh (label|discussion).*idea:approved|--add-label.*idea:approved|addLabelsToLabelable' "$CENTRAL" | grep -vq '#' || false
  grep -q 'NEVER applies' "$CENTRAL"
}

@test "central: target_repo parameterizes reads + writes; the write token is the PAT on every path, per step" {
  grep -q "REPO: \${{ github.event.inputs.target_repo || github.repository }}" "$CENTRAL"
  # gather-context and post-discussion carry the PAT in their OWN env; no job asks for contents: write.
  gather="$(sed -n '/name: Gather brief context/,/name: Resolve model/p' "$CENTRAL")"
  grep -q 'GH_TOKEN: ${{ secrets.GH_PAT_DON_PETRY || secrets.GH_PAT_WORKFLOWS }}' <<<"$gather"
  openpr="$(sed -n '/name: Post the brief on the source Discussion/,/name: Upload dry-run comment log/p' "$CENTRAL")"
  grep -q 'GH_TOKEN: ${{ secrets.GH_PAT_DON_PETRY || secrets.GH_PAT_WORKFLOWS }}' <<<"$openpr"
  ! sed -n '/^  brief:/,$p' "$CENTRAL" | grep -qE '^\s+contents: write' || false
}

@test "central: the model step never sees the write PAT — not in its block, not via a job-level env" {
  step="$(sed -n '/name: Draft the decision brief (BMAD Analyst)/,/name: Upload the drafted package/p' "$CENTRAL")"
  grep -q 'github_token: ${{ secrets.GITHUB_TOKEN }}' <<<"$step"
  grep -q 'GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}' <<<"$step"
  ! grep -qE 'GH_PAT_(DON_PETRY|WORKFLOWS)|TARGET_GH_TOKEN' <<<"$step" || false
  # A job-level (or workflow-level) env reaches every step, so the PAT must not
  # be declared there: every PAT reference in the brief job sits under a step's
  # own `env:` (indent 10), never under the job's `env:` (indent 6).
  jobenv="$(sed -n '/^  brief:/,/^    steps:/p' "$CENTRAL")"
  ! grep -vE '^\s*#' <<<"$jobenv" | grep -qE 'GH_PAT_(DON_PETRY|WORKFLOWS)' || false
  ! grep -vE '^\s*#' <<<"$jobenv" | grep -qE '^      TARGET_GH_TOKEN:' || false
  ! sed -n '1,/^jobs:/p' "$CENTRAL" | grep -vE '^\s*#' | grep -qE 'GH_PAT_(DON_PETRY|WORKFLOWS)' || false
}

@test "central: the gate and Mary both receive the target package-spec (--spec)" {
  grep -q 'SPEC_PATH=${{ runner.temp }}/package-spec.json' "$CENTRAL"
  gate="$(sed -n '/name: Provenance + structure gate/,/name: Post the brief on the source Discussion/p' "$CENTRAL")"
  grep -q -- '--spec "$SPEC_PATH"' <<<"$gate"
  # The land job re-fetches the spec from the target, not from the model's workspace,
  # and fails closed on anything but a 404.
  spec="$(sed -n '/name: Fetch the target package spec/,/name: Provenance + structure gate/p' "$CENTRAL")"
  grep -q 'HTTP 404|Not Found' <<<"$spec"
  grep -q 'is not valid JSON' <<<"$spec"
  grep -q 'could not read' <<<"$spec"
  prompt="$(sed -n '/name: Draft the decision brief (BMAD Analyst)/,/name: Upload the drafted package/p' "$CENTRAL")"
  grep -q -- '--spec "$SPEC_PATH"' <<<"$prompt"
}

@test "central: max_briefs and slug are dispatch inputs; the sweep honours the cap" {
  grep -qE '^      max_briefs:' "$CENTRAL"
  grep -qE '^      slug:' "$CENTRAL"
  grep -q "MAX_BRIEFS: \${{ github.event.inputs.max_briefs || '3' }}" "$CENTRAL"
  grep -q 'SLUG: ${{ github.event.inputs.slug }}' "$CENTRAL"
}

@test "central: one lane per (target repo, discussion); sweep takes the queue lane; never cancels" {
  # #2719: a land run takes the `approve-` lane (the prefix below), every other run the brief lane.
  # The group is folded (`>-`) for line length; compare the value YAML reads.
  group="$(python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["concurrency"]["group"])' "$CENTRAL")"
  grep -q "^decision-brief-\${{ (github.event.label.name == 'idea:approved' || inputs.land_approved == true) && 'approve-' || '' }}\${{ github.event.inputs.target_repo || github.repository }}-\${{ github.event.inputs.discussion || github.event.discussion.number || 'queue' }}$" <<<"$group"
  grep -q 'cancel-in-progress: false' "$CENTRAL"
}

@test "central: the queue sweep dispatches per-idea runs with no model call of its own" {
  grep -qE '^[[:space:]]+sweep:' "$CENTRAL"
  grep -q 'bash scripts/decision-brief/ripe-from-queue.sh' "$CENTRAL"
  # Between `sweep:` and `brief:` there is no model credential or action.
  ! sed -n '/^  sweep:/,/^  brief:/p' "$CENTRAL" | grep -qE 'CLAUDE_CODE_OAUTH_TOKEN|claude-code-action' || false
}

@test "central: a dry run uploads the drafted package and the intended-comment log" {
  grep -q "name: decision-brief-\${{ steps.gather.outputs.slug || 'package' }}" "$CENTRAL"
  grep -q 'dry-run.jsonl' "$CENTRAL"
  grep -qE 'default: true' "$CENTRAL"   # dry_run defaults to true on manual dispatch
}

# ── the hosted reusable (fleet dispatch bridge) ───────────────────────────────

@test "reusable: workflow_call with central_repo defaulting to this repo; no model credential" {
  [ -f "$REUSABLE" ]
  grep -q 'workflow_call:' "$REUSABLE"
  grep -q 'default: "combsmith/.github-private"' "$REUSABLE"
  # Outside comments: no model credential, no model action.
  ! grep -vE '^[[:space:]]*#' "$REUSABLE" | grep -q 'CLAUDE_CODE_OAUTH_TOKEN' || false
  ! grep -vE '^[[:space:]]*#' "$REUSABLE" | grep -q 'claude-code-action' || false
}

@test "reusable: fires on the needs-brief label, schedule and manual dispatch; label path needs a trusted actor" {
  grep -q "github.event.action == 'labeled' && github.event.label.name == inputs.label" "$REUSABLE"
  grep -q "github.event_name == 'schedule'" "$REUSABLE"
  grep -q 'collaborators/${ACTOR}/permission' "$REUSABLE"
  grep -q "if: steps.trust.outputs.trusted == 'true'" "$REUSABLE"
  # maintain counts as trusted; a failed lookup is fatal, not "untrusted".
  grep -qE '^\s+admin\|maintain\|write\)' "$REUSABLE"
  grep -q "could not read @\${ACTOR}'s permission" "$REUSABLE"
  ! grep -q '|| echo "none"' "$REUSABLE" || false
}

@test "reusable: dispatches the central workflow with target_repo=caller, dry_run=false; sweep uses from_queue=true" {
  grep -q 'gh workflow run decision-brief.yml' "$REUSABLE"
  # Dispatched at the pinned channel, never implicitly at main.
  [ "$(grep -c -- '--repo "${CENTRAL_REPO}" --ref "${CENTRAL_REF}"' "$REUSABLE")" -eq 3 ]
  grep -q 'default: "decision-brief/v1-stable"' "$REUSABLE"
  grep -qE -- '-f discussion="\$\{DISCUSSION_NUMBER\}"' "$REUSABLE"
  grep -qE -- '-f target_repo="\$\{TARGET_REPO\}"' "$REUSABLE"
  grep -q -- '-f dry_run=false' "$REUSABLE"
  grep -q -- '-f from_queue=true' "$REUSABLE"
  # The caller's max_briefs cap reaches the central sweep.
  grep -q -- '-f max_briefs="${MAX_BRIEFS}"' "$REUSABLE"
  grep -q 'TARGET_REPO: ${{ github.repository }}' "$REUSABLE"
  grep -q 'positive integer' "$REUSABLE"
}

# ── the thin caller stub ──────────────────────────────────────────────────────

@test "stub: pins the hosted reusable to the decision-brief/v1-stable channel with the S7637 marker" {
  [ -f "$STUB" ]
  grep -qF "uses: ${REUSABLE_REF}@${CHANNEL}" "$STUB"
  # central_ref travels with the pin (agent_ref convention).
  grep -qF "central_ref: ${CHANNEL}" "$STUB"
  grep -q 'NOSONAR(githubactions:S7637)' "$STUB"
  grep -q 'secrets: inherit' "$STUB"
  grep -qE '^permissions: \{\}' "$STUB"
}

@test "stub: a thin caller — no steps, no run:, forwards only inputs the reusable declares" {
  ! grep -qE '^[[:space:]]+(steps|run):' "$STUB" || false
  # Every `with:` key is a declared workflow_call input of the reusable.
  declared="$(awk '/^    inputs:/{f=1;next} /^    secrets:/{f=0} f && /^      [a-z_]+:/{sub(/^      /,""); sub(/:.*/,""); print}' "$REUSABLE")"
  forwarded="$(awk '/^    with:/{f=1;next} /^    secrets:/{f=0} f && /^      [a-z_]+:/{sub(/^      /,""); sub(/:.*/,""); print}' "$STUB")"
  [ -n "$forwarded" ]
  while IFS= read -r k; do
    grep -qx "$k" <<<"$declared" || { echo "stub forwards undeclared input: $k"; return 1; }
  done <<<"$forwarded"
}

@test "stub: validate-caller-inputs accepts the stub against the reusable (pair mode)" {
  run bash "$ROOT/scripts/validate-caller-inputs.sh" --pair "$STUB" "$REUSABLE"
  [ "$status" -eq 0 ]
}

@test "stub: triggers are discussion:labeled + an off-peak weekly schedule + workflow_dispatch; #571-safe inputs" {
  grep -qE '^  discussion:' "$STUB"
  grep -qE '^    types: \[labeled\]' "$STUB"
  cron="$(grep -oE "cron: '[^']+'" "$STUB" | head -1 | sed "s/cron: '//; s/'$//")"
  [ -n "$cron" ]
  [ "${cron%% *}" != "0" ]
  grep -qE '^  workflow_dispatch:' "$STUB"
  # The reusable `with:` reads github.event.inputs.*, never the `inputs` context.
  grep -q 'discussion: ${{ github.event.inputs.discussion }}' "$STUB"
  ! grep -qE '\$\{\{[[:space:]]*inputs\.' "$STUB" || false
}

@test "stub: adoption notes name the two labels the incubator must create" {
  grep -q 'needs-brief' "$STUB"
  grep -q 'idea:approved' "$STUB"
  grep -q 'ideas/_TEMPLATE' "$STUB"
}

# ── wiring in this repo ───────────────────────────────────────────────────────

@test "wiring: the fleet-pause registry gates the brief job; the §4 table classifies both workflows" {
  grep -qE '^decision-brief\.yml	job-gate	brief	' "$ROOT/scripts/lib/fleet-pause-registry.tsv"
  grep -q '`.github/workflows/decision-brief.yml` | 1 |' "$ROOT/docs/agentic-interaction-model.md"
  grep -q '`.github/workflows/decision-brief-reusable.yml` | Reusable workflow' "$ROOT/docs/agentic-interaction-model.md"
}

@test "wiring: lint.yml runs both decision-brief suites; cut-release knows the agent" {
  grep -q 'tests/test_decision_brief.bats' "$ROOT/.github/workflows/lint.yml"
  grep -q 'tests/test_decision_brief_workflow.bats' "$ROOT/.github/workflows/lint.yml"
  source "$ROOT/scripts/cut-release.sh"
  run valid_agent "decision-brief"
  [ "$status" -eq 0 ]
  export GITHUB_REPOSITORY="combsmith/.github-private"
  run agent_host_repo "decision-brief"
  [ "$output" = "combsmith/.github-private" ]
}

@test "wiring: the overlay prompt exists and names the four inputs, ICE-by-default and the provenance rule" {
  f="$ROOT/prompts/incubation/decision-brief-stage.md"
  [ -f "$f" ]
  grep -q 'Riskiest assumption' "$f"
  grep -qi 'ICE.*by default' "$f"
  grep -q 'unknown — needs discovery' "$f"
  grep -q 'validate-package.sh' "$f"
  [ -f "$ROOT/prompts/incubation/producer-ost.md" ]
}

@test "central: idea:approved fires the land-approved job inline — no model, gate before PR, never touches Discussion labels" {
  job="$(sed -n '/^  land-approved:/,$p' "$CENTRAL")"
  [ -n "$job" ]
  grep -qE "\(github\.event_name == 'discussion' && github\.event\.label\.name == 'idea:approved'\)" <<<"$job"
  grep -q 'run: bash scripts/decision-brief/land-approved.sh' <<<"$job"
  grep -q 'uses: actions/checkout@' <<<"$job"
  # Deterministic: no model credential or action, and no label mutation.
  ! grep -qE 'CLAUDE_CODE_OAUTH_TOKEN|claude-code-action' <<<"$job" || false
  ! grep -vE '^[[:space:]]*#' <<<"$job" | grep -qE 'Labelable|--add-label|--remove-label|gh label' || false
  # The PAT is per step, never job-level; GITHUB_TOKEN gets no write permission.
  grep -q 'GH_TOKEN: ${{ secrets.GH_PAT_DON_PETRY || secrets.GH_PAT_WORKFLOWS }}' <<<"$job"
  ! grep -qE '^\s+(contents|pull-requests|discussions): write' <<<"$job" || false
  # The script runs the existing gate and opener.
  grep -q 'validate-package.sh' "$ROOT/scripts/decision-brief/land-approved.sh"
  grep -q 'open-pr.sh' "$ROOT/scripts/decision-brief/land-approved.sh"
  # initiative-planner is untouched: it still fires on the label in its own workflow.
  grep -qE '^  discussion:$' "$ROOT/.github/workflows/initiative-planner.yml"
  ! grep -q 'land-approved' "$ROOT/.github/workflows/initiative-planner.yml" || false
}

# ── #2719: fleet path, own lane, trusted actor, manual land ───────────────────

@test "central (#2719): land_approved is a boolean dispatch input, off by default" {
  inp="$(sed -n '/^      land_approved:/,/^      [a-z_]*:$/p' "$CENTRAL")"
  [ -n "$inp" ]
  grep -q 'type: boolean' <<<"$inp"
  grep -q 'default: false' <<<"$inp"
}

@test "central (#2719): land-approved runs on the label OR a land_approved dispatch, and reads the TARGET repo" {
  job="$(sed -n '/^  land-approved:/,$p' "$CENTRAL")"
  grep -qE "\(github\.event_name == 'workflow_dispatch' && inputs\.land_approved == true\)" <<<"$job"
  step="$(sed -n '/name: Rebuild the approved brief/,/run: bash scripts\/decision-brief\/land-approved.sh/p' <<<"$job")"
  grep -q 'REPO: ${{ github.event.inputs.target_repo || github.repository }}' <<<"$step"
  grep -q 'DISCUSSION_NUMBER: ${{ github.event.inputs.discussion || github.event.discussion.number }}' <<<"$step"
  # No hardcoded self target in the land step any more (the trust guard reads
  # this repo's collaborators on purpose: the label path is this repo's own).
  ! grep -qE '^\s+REPO: \$\{\{ github\.repository \}\}' <<<"$step" || false
  # A manual land defaults to a dry run like every other dispatch; the log is uploaded.
  grep -q "DRY_RUN: \${{ inputs.dry_run == true && '1' || '0' }}" <<<"$job"
  grep -q 'dry-run.jsonl' <<<"$job"
  grep -qE 'uses: actions/upload-artifact@[0-9a-f]{40}' <<<"$job"
}

@test "central (#2719): a land dispatch starts no brief, sweep or pause notice" {
  grep -qE "if: vars\.AGENTS_PAUSED != 'true' && github\.event_name == 'workflow_dispatch' && inputs\.from_queue != true && inputs\.land_approved != true" "$CENTRAL"
  sweep="$(sed -n '/^  sweep:/,/^    runs-on:/p' "$CENTRAL")"
  grep -q 'inputs.land_approved != true' <<<"$sweep"
  paused="$(sed -n '/^  fleet-paused:/,/^    runs-on:/p' "$CENTRAL")"
  grep -q 'inputs.land_approved != true' <<<"$paused"
}

@test "central (#2719): land-approved acts on the label only for a write collaborator; a failed lookup is fatal" {
  job="$(sed -n '/^  land-approved:/,$p' "$CENTRAL")"
  grep -q 'name: Guard — trusted actor' <<<"$job"
  grep -q 'collaborators/${ACTOR}/permission' <<<"$job"
  grep -qE '^\s+admin\|maintain\|write\)' <<<"$job"
  grep -q "could not read @\${ACTOR}'s permission" <<<"$job"
  grep -q 'ACTOR: ${{ github.event.sender.login || github.actor }}' <<<"$job"
  # The PAT-using land step is gated on the verdict, and the guard runs before it.
  land_step="$(sed -n '/name: Rebuild the approved brief/,/run: bash scripts\/decision-brief\/land-approved.sh/p' <<<"$job")"
  grep -q "if: steps.trust.outputs.trusted == 'true'" <<<"$land_step"
  guard_line="$(grep -n 'name: Guard — trusted actor' <<<"$job" | cut -d: -f1)"
  land_line="$(grep -n 'name: Rebuild the approved brief' <<<"$job" | cut -d: -f1)"
  [ "$guard_line" -lt "$land_line" ]
}

@test "reusable (#2719): idea:approved is forwarded as a land_approved dispatch, behind the same trust guard" {
  grep -qE '^      approved_label:' "$REUSABLE"
  grep -q 'default: "idea:approved"' "$REUSABLE"
  grep -q "github.event.action == 'labeled' && github.event.label.name == inputs.approved_label" "$REUSABLE"
  disp="$(sed -n '/name: Dispatch central decision-brief for this repo/,$p' "$REUSABLE")"
  grep -q "if: steps.trust.outputs.trusted == 'true'" <<<"$disp"
  grep -q -- '-f land_approved=true' <<<"$disp"
  # The land dispatch carries the Discussion and the caller as the target, at the pinned channel.
  land="$(sed -n '/-f land_approved=true/,/-f dry_run=false/p' <<<"$disp")"
  grep -qE -- '-f discussion="\$\{DISCUSSION_NUMBER\}"' <<<"$land"
  grep -qE -- '-f target_repo="\$\{TARGET_REPO\}"' <<<"$land"
  grep -B3 -- '-f land_approved=true' <<<"$disp" | grep -q -- '--repo "${CENTRAL_REPO}" --ref "${CENTRAL_REF}"'
}

@test "stub (#2719): subscribes to every discussion label, so idea:approved reaches the reusable without a stub change" {
  on="$(sed -n '/^on:/,/^permissions:/p' "$STUB")"
  grep -qE '^    types: \[labeled\]' <<<"$on"
  # No label-name filter in the stub: the reusable decides which labels act.
  ! grep -qE 'label\.name|names:' "$STUB" || false
}
