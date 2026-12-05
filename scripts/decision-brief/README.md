# decision-brief tooling

Backs `.github/workflows/decision-brief.yml` — the BMAD Analyst ("Mary") that
turns one ripe idea (an Ideas Discussion) into the decision brief a human
approves `idea:approved` on (brief, market research, opportunity-solution tree)
and posts the brief on the Discussion, where the human decides (#2698). No
branch, commit or PR is created at that stage. The `ideas/<slug>/` package PR
is a later step: once the Discussion is labelled `idea:approved`, the
`land-approved` job rebuilds the approved brief from its comments and opens the
PR (#2699). Closes the gap named in
[combsmith/incubator#3](https://github.com/combsmith/incubator/issues/3); the
full pipeline is in
[`docs/initiatives/idea-to-initiative-pipeline.md`](../../docs/initiatives/idea-to-initiative-pipeline.md).

Mary follows the **vendored BMAD analysis skills by path** (`frameworks/bmad-method/…/1-analysis/`)
through the headless overlays in [`prompts/incubation/`](../../prompts/incubation/README.md)
(`decision-brief-stage.md` orchestrates `producer-market-research.md`,
`producer-ost.md`, `producer-brief.md` under the `shared.md` contract).

| File | Role |
|------|------|
| `redispatch.sh` | Bridge the `discussion [labeled needs-brief]` trigger to `workflow_dispatch` (claude-code-action rejects `discussion` event contexts). Fired with a PAT so the dispatch actually starts a run. |
| `gather-context.sh` | Fetch the Discussion + comments, the feature-ideation enhancement comment, the idea-triage queue verdict, the TARGET repo's `ideas/_TEMPLATE/*` (or, when it has none, the bundled `templates/`, with a `::notice::`) and `package-spec.json`, anything already under `ideas/<slug>/`, and referenced issues → `$CONTEXT_PATH`; export `DISCUSSION_NODE_ID`, `SLUG`, `IDEA_TITLE`. |
| `lib/slug.sh` | Pure, deterministic slug from the Discussion title (`💡 DemandRadar — …` → `demand-radar`), so a re-brief keys the same marker comments (and, later, the same `ideas/<slug>/` folder). |
| `templates/` | Vendored copies of `combsmith/incubator`'s `ideas/_TEMPLATE/{brief,market-research,ost}.md`: the fallback when the target has no templates of its own. |
| `validate-package.sh` | The **provenance + structure gate** (#1160): frontmatter, required sections (gate-compatible prefix match, plus `package-spec.json`), no placeholders, a RICE/ICE line with Confidence, a filled riskiest-assumption + cheapest-test row, a go/no-go that names `idea:approved`, and — the hard rule — every quantified market claim cited (URL / `[^n]`), tagged `[ASSUMPTION]`, or "unknown — needs discovery"; `market-research.md` ends with `## Sources`. Mary runs it; the workflow runs it again in the isolated `land` job (clean checkout, artifact download). |
| `post-discussion.sh` | Land the package **on the source Discussion**: one comment per file (brief, market research, OST), each headed by `<!-- decision-brief:<slug>:<file> -->`. A file over the comment size limit is split into numbered parts (`…:<file>:part-N`), with code fences kept balanced. A re-run **edits** the marker comments (`updateDiscussionComment`) instead of adding duplicates, and withdraws the previous run's `:complete` marker before its first edit (re-added on the last comment), so a re-brief that fails part-way never leaves a mix of old and new comments marked complete. `DRY_RUN=1` logs the intended mutations as JSONL. **Never applies `idea:approved`.** |
| `land-approved.sh` | **After `idea:approved`** (#2699): read the Discussion's marker comments (only ones this token authored), pick the slug of the newest `:complete` marker, and rebuild `brief.md`, `market-research.md` and `ost.md`. The rebuild joins the `:part-N` comments and strips the heading, the footer, the completion marker and the split repairs. Then fetch the target's `package-spec.json`, run `validate-package.sh`, and call `open-pr.sh` with `APPROVED=1`. No brief comment, or an unfinished post, gives a `::notice::` and exit 0. A missing part, a failed read or a gate failure gives `::error::` and no PR; every such message ends with the manual retry (`land_approved=true`, below). **Never touches a Discussion label.** |
| `open-pr.sh` | *Called by `land-approved.sh` after `idea:approved` (`APPROVED=1`: the PR body says the brief was approved on the Discussion; the Discussion back-link is posted only when the PR is new).* Land the package on `incubate/<slug>` in the target via the Git Data API (one commit, author = the business-analyst persona's runtime account), open or refresh the PR (label `decision-brief`), link it from the Discussion. Idempotent; `DRY_RUN=1` logs instead. **Never applies `idea:approved`.** |
| `ripe-from-queue.sh` | The sweep: read the target's "🧭 Idea Promotion Queue" Ripe table and dispatch one central brief run per idea that has no brief yet: no `<!-- decision-brief:` marker comment on the Discussion, no `ideas/<slug>/brief.md` and no open `incubate/<slug>` PR (the last two cover packages landed the old way) (skips `idea:approved`; capped by `MAX_BRIEFS`). |

Tests: `tests/test_decision_brief.bats` (tooling, gh mocked) and
`tests/test_decision_brief_workflow.bats` (workflow, reusable and stub
invariants), both run via `lint.yml`. Fixtures: `tests/fixtures/decision-brief/`
(a passing package, the untouched incubator template, a queue body).

## Fleet wiring

```
fleet repo: ★ needs-brief on an Ideas Discussion   ·   weekly post-triage schedule
   │
   ▼
decision-brief.yml (stub, standards/workflows/) ──> decision-brief-reusable.yml (@decision-brief/v1-stable, hosted here)
   │   trusted-actor guard; re-DISPATCHES the central workflow (PAT) with target_repo=<fleet repo>
   ▼
combsmith/.github-private  decision-brief.yml  -f discussion=N  -f target_repo=<fleet repo>  [-f from_queue=true]
   │   brief job: gather (PAT) → Mary (read-only GITHUB_TOKEN) → artifact
   │   land job (clean checkout, PAT): validate-package.sh → post-discussion.sh
   ▼
fleet repo, same Discussion: brief / market research / OST as marker comments (edited in place on a re-brief)
   │
   ▼
fleet repo: ★ human reads the brief, adds idea:approved to the Discussion → initiative-planner (its own workflow)
   │   the same stub → decision-brief-reusable.yml: trusted-actor guard, then re-DISPATCHES
   ▼
combsmith/.github-private  decision-brief.yml  -f land_approved=true  -f discussion=N  -f target_repo=<fleet repo>
   │   (this repo, dogfood: the idea:approved label fires the same job inline, after the same guard)
   │   land-approved job, lane decision-brief-approve-<repo>-<discussion>, no model call
   │   land-approved.sh: rebuild from the marker comments → validate-package.sh → open-pr.sh
   ▼
incubate/<slug> PR in the fleet repo with ideas/<slug>/ (body: approved on the Discussion); re-approval refreshes it
```

The fleet stub subscribes to every `discussion: labeled` event and the reusable
picks `needs-brief` and `idea:approved` (#2719), so the stub needs no change.
The reusable dispatches the central workflow at `decision-brief/v1-stable`, so
fleet approvals reach the land step only once that channel carries #2719.

**Manual land.** When a land fails (a gate failure, a transient API error, or
an approval that arrived while a re-brief was still posting), retry it without
re-labelling the Discussion, since re-labelling also re-fires initiative-planner:

```bash
gh workflow run decision-brief.yml --repo combsmith/.github-private \
  -f land_approved=true -f discussion=N -f target_repo=<owner/repo> -f dry_run=false
```

Leave out `dry_run=false` to see the intended PR in a `dry-run.jsonl` artifact first.
