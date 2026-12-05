# decision-brief tooling

Backs `.github/workflows/decision-brief.yml` — the BMAD Analyst ("Mary") that
turns one ripe idea (an Ideas Discussion) into the decision brief a human
approves `idea:approved` on (brief, market research, opportunity-solution tree)
and posts the brief on the Discussion, where the human decides (#2698). No
branch, commit or PR is created: the `ideas/<slug>/` package PR is a later step,
after `idea:approved`. Closes the gap named in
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
| `post-discussion.sh` | Land the package **on the source Discussion**: one comment per file (brief, market research, OST), each headed by `<!-- decision-brief:<slug>:<file> -->`. A file over the comment size limit is split into numbered parts (`…:<file>:part-N`), with code fences kept balanced. A re-run **edits** the marker comments (`updateDiscussionComment`) instead of adding duplicates. `DRY_RUN=1` logs the intended mutations as JSONL. **Never applies `idea:approved`.** |
| `open-pr.sh` | *Not called by the workflow since #2698; kept for the follow-up that opens the `ideas/<slug>/` package PR after `idea:approved`.* Land the package on `incubate/<slug>` in the target via the Git Data API (one commit, author = the business-analyst persona's runtime account), open or refresh the PR (label `decision-brief`), link it from the Discussion. Idempotent; `DRY_RUN=1` logs instead. **Never applies `idea:approved`.** |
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
fleet repo: ★ human reads the brief, adds idea:approved to the Discussion → initiative-planner
```
