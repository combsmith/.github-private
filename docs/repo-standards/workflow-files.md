# Workflow files, the merge queue and scheduled workflows

Moved word for word from [`AGENTS.md`](../../AGENTS.md) to keep that file a short core (#2838).
Heading anchors are unchanged; headings sit one level higher than they did there.

## Workflow Files

- Do **not** modify `.github/workflows/agent-shield.yml` — this is exempted from agent modification per
  [`standards/agent-standards.md`](https://github.com/combsmith/.github/blob/main/standards/agent-standards.md). If a policy change is needed, raise it with a human maintainer.
- `.github/workflows/dev-lead.yml` is a thin caller stub that delegates to
  `dev-lead-reusable.yml` (the canonical org standard). To change behavior for
  all org repos, edit `dev-lead-reusable.yml`. Repo-specific trigger adjustments
  may be made to `dev-lead.yml` per the stub's header comment. When adding a `with:`
  forward to this (or any) channel-pinned caller stub, follow the input-change
  sequencing in "Release channel tags & the mutable-ref exception" →
  ["Caller-stub input forwarding across channel pins"](release-channels.md#caller-stub-input-forwarding-across-channel-pins):
  never forward an input the pinned channel does not yet declare.
- **dev-lead ingests the issue's human comments, not just its title/body (#1566).**
  `dev-lead-fix-issue.sh` fetches `issues/<n>/comments` and renders them into the
  `ISSUE_COMMENTS` prompt variable via the pure renderer `scripts/lib/issue-comments.sh`
  (tests: `tests/dev-lead/unit/test_issue_comments.bats`). The prompt template treats
  comments as **refinements that may supersede the body**, read in chronological order,
  with later **human** comments outranking the body and earlier comments. This is how a
  maintainer steers an in-flight issue: post a comment answering an open question or
  correcting a wrong assumption, and it reaches the engine. **Only comments from users with
  repository write access are surfaced** — the renderer keeps `author_association` of
  `OWNER`, `MEMBER`, or `COLLABORATOR` and drops everyone else (`CONTRIBUTOR`, `NONE`, …),
  so a drive-by outside commenter cannot redirect an implementation. **Also deliberately
  excluded from the rendered block:** `Bot`-type authors (CI bots, third-party reviewers)
  and dev-lead's own automation comments — any comment whose body *begins* with an
  `<!-- dev-lead…` HTML marker or a `## Dev-Lead …` plan/progress/completion heading is
  treated as automation and dropped (the match is anchored to the start of the body,
  regardless of author), so automation chatter never crowds out human steering. The block is
  **size-bounded** (`ISSUE_COMMENTS_MAX`, `ISSUE_COMMENTS_CHAR_BUDGET`) applied newest-first
  so the freshest steering always survives; the character budget is a **hard bound** — if
  the single newest comment alone exceeds it, that comment is **truncated** to the budget
  rather than emitted in full. Any comments dropped, and any truncation, are **counted and
  stated** in the block, never silently discarded.
- All other workflow changes must use templates from
  [`standards/workflows/`](https://github.com/combsmith/.github/tree/main/standards/workflows) verbatim.
- **Note:** `.github/workflows/auto-rebase.yml` pins the reusable workflow at the `@auto-rebase/v2-next`
  moving channel tag — the major-scoped dogfood channel this repo rides ahead of the canonical
  `@auto-rebase/v2-stable` org stub in `standards/workflows/auto-rebase.yml`. Do not
  repoint it to a frozen `@vX` tag, `@main`, or a SHA — `tests/dev-lead/integration/test_auto_rebase_stub.py`
  (#139) enforces this. The repo-specific `auto-rebase-retry.yml` and `auto-rebase-health.yml` workflows
  depend on the sentinel-trigger behavior provided by the current channel; downgrading to a pre-sentinel
  frozen tag is a behavioral regression. As a channel-pinned caller stub it is also subject to
  ["Caller-stub input forwarding across channel pins"](release-channels.md#caller-stub-input-forwarding-across-channel-pins):
  do not add a `with:` forward for an input the pinned channel does not yet declare.
- **Exception:** The `gh-aw-compile` job in `lint.yml` is a documented repo-specific addition that gates
  agentic workflow compilation. It is not covered by the org template and must not be removed by template
  syncs. If the org template gains a `gh-aw-compile` equivalent, remove this exception and defer to the
  template instead.
- **Exception:** the `lint.yml` `paths:` filters (pull_request and push) carry the repo-specific entry
  `docs/initiatives/agent-ingress-collapse-markets.md`, which is read by
  `tests/agent_ingress_markets_package.bats` (#2038). It must not be removed as template drift on a sync;
  without it, documentation-only edits to the package skip the suite that validates it.
- **Exception:** `token-report.yml` (weekly Token Cost Observatory report) is a documented repo-specific
  workflow with no corresponding org template in `standards/workflows/`. It must not be removed by template
  syncs. If the org template gains a token-report equivalent, remove this exception and defer to the
  template instead.
- **Exception:** `otel-shipper.yml` (#2728, ADR-0019 decision 9, option b) is a documented repo-specific
  workflow with no org template. It is the central OTel shipper, one of exactly **four** OIDC principals of the
  observability pipeline (the others are `otel-parquet.yml`, #2710, whose `convert` job declares its own
  `otel-parquet` Environment, main only, and assumes the separate `otel-parquet` role, and
  `otel-grafana-apply.yml`, #2841, and the read-only `otel-anomaly-report.yml`, #2889, both below; ADR-0019 amendments of 2026-12-13 and 2026-12-19). Only the shipper and the Parquet
  conversion write telemetry storage. Its single `ship` job declares the `otel-shipper` Environment (main only) and is the
  only job of the shipper with `id-token: write`. Every 3 hours it sweeps the redacted `otel-<run_id>-<attempt>` artifacts
  across the org, using the org PAT `token-report.yml` uses (a broad token, used here only for Actions reads), and writes them to S3 under
  `raw/source=ci/`. It accepts an artifact only when the Actions API shows a same-repo `dev-lead-reusable`
  run and re-redaction with the rules read from `otel/collector.yaml` changes nothing
  (`scripts/otel-shipper.sh`, `scripts/otel-ship-validate.py`, tests: `tests/otel_shipper.bats`, details in
  `otel/README.md`). Without the Environment's role variables it runs dry-run and makes no AWS call. It makes
  no model call. It must not be removed by template syncs.
- **Exception:** `otel-grafana-apply.yml` (#2841) is a documented repo-specific workflow with no org template.
  On a push to `main` touching `otel/grafana/**`, `otel/athena/queries/**` or `scripts/otel-grafana-apply.py`
  (and on dispatch) it assumes the `otel-grafana-deployer` role (`otel/aws/grafana.yaml`) through GitHub OIDC,
  mints a 10-minute workspace service-account token, runs `scripts/otel-grafana-apply.py`, and always deletes
  the token. The script ends by running every panel's query once, read-only, and a query error fails the job (#3003, tests:
  `tests/otel_grafana_smoke.bats`). Its single `apply` job declares the `otel-grafana` Environment (main only), and the role's trust is
  `<repository subject prefix>:environment:otel-grafana`, so only that Environment's jobs can assume it. It is the
  pipeline's third OIDC principal (ADR-0019 amendment of 2026-12-13). It holds only Grafana token and describe
  permissions on the one workspace, no storage access. Without the Environment secrets `OTEL_GRAFANA_ROLE_ARN`,
  `OTEL_GRAFANA_WORKSPACE_ID`, `OTEL_GRAFANA_SA_ID` and the Environment variable `OTEL_AWS_REGION` it skips with a notice (tests:
  `tests/otel_grafana_apply_workflow.bats`, `tests/otel_aws_grafana.bats`). It must not be removed by template
  syncs.
- **Exception:** `otel-anomaly-report.yml` (#2889, part of #2882) is a documented repo-specific workflow with no
  org template. Weekly (and on dispatch) it runs the five OTel anomaly analyses over the 14 newest settled days and
  opens or updates one `OTel anomaly report <Monday>` issue, labelled `otel-anomaly-report`. Its `analyse` job declares
  its own `otel-anomaly-report` Environment (main only) and assumes the read-only `otel-anomaly-report` role
  (`otel/aws/foundation.yaml` `AnomalyReportRole`): it queries `otel_agent` in its own `otel-report` workgroup and
  writes only that workgroup's results and its results table, `parquet/anomaly_results/` (#2907). It is the pipeline's fourth OIDC principal and holds no issues permission;
  the separate `publish` job holds `issues: write` and no AWS identity. Without the Environment secret
  `OTEL_ANOMALY_REPORT_ROLE_ARN` and variable `OTEL_AWS_REGION` it runs dry-run and makes no AWS call. It makes no
  model call (logic: `scripts/otel-anomaly-report.sh`, `scripts/otel/anomaly_report.py`; tests:
  `tests/otel_anomaly_report.bats`). Since #2910 `publish` also plans and, when `GH_PAT_DON_PETRY` is available (otherwise it only prints the plan and files nothing), opens, updates or closes one `OTel anomaly:`
  investigation issue per detection over its threshold in `otel/anomaly-thresholds.json` (label `otel-anomaly`,
  sub-issues of #2882, at most `max_new_issues_per_week` new ones), and routes each new one to dev-lead with a
  separate `dev-lead` label call made with dev-lead's credential `GH_PAT_DON_PETRY` (a PAT bridge, §5 of the
  agentic interaction model); it holds `actions: read` to check a dev-lead run started (logic:
  `scripts/otel/anomaly_issues.py`; tests: `tests/otel_anomaly_issues.bats`). It must not be removed by template syncs.
- **Exception:** `otel-daily-surge.yml` (#3042, part of #2882) is a documented repo-specific workflow with no org
  template. Daily, when a scheduled `otel-parquet.yml` run succeeds on the default branch (`workflow_run`), with a late
  cron fallback (`37 15 * * *`) whose rerun writes nothing new, and on dispatch, it compares each persona's runs and
  list-price cost on the newest UTC day the conversion has written
  with the trailing 14-day median, from one Athena query over unsettled data, and samples how long this repository's jobs
  waited for a runner. Over a threshold (`daily_surge` in `otel/anomaly-thresholds.json`) it opens or updates one
  `OTel surge:` issue per persona, or for the queue, per week, labelled `otel-surge` (a sub-issue of the OTel anomaly
  parent) and not `dev-lead`. Its `analyse`
  job declares the weekly report's `otel-anomaly-report` Environment and assumes the same read-only role, so it adds no
  OIDC principal; the separate `publish` job holds `issues: write` and no AWS identity. It makes no model call and is
  paused with the fleet (logic: `scripts/otel-daily-surge.sh`, `scripts/otel/daily_surge.py`; tests:
  `tests/otel_daily_surge.bats`). It must not be removed by template syncs.
- **Exception:** `test-deletion-guard.yml` (#823) is a documented repo-specific workflow with no org template.
  It is one half of the #655 **stale-base / semantic-revert** guard: it fails a PR that deletes any file under
  `tests/` unless a maintainer adds the `ack-test-deletion` label, so a silent test removal becomes a deliberate,
  reviewable decision. Deletions are measured from the merge base of the PR, so a test file `main` gained after
  the branch point is not read as deleted by a PR that is behind (#2254; logic in `scripts/test-deletion-guard.sh`).
  The other half is the **"require branches up to date before merging"** ruleset on `main`
  (already enabled). Together they close the gap behind #655, where a PR merged from a stale base reverted a
  shipped fix and deleted its regression test in the same green-CI diff. Do not remove either guard.
  Because this is a **gate** workflow whose `failure` conclusion is intentional enforcement (it blocks a
  bad PR), it is exempt from the Fleet Monitor's high-failure issue tracking via `FLEET_GATE_WORKFLOWS`
  in `scripts/fleet_report.sh` (#941) — otherwise a guard doing its job produces false-positive trackers.
  `holdout-guard.yml` and `sync-scope-guard.yml` (which fails closed on a sync PR with no declared-paths
  manifest or an out-of-scope diff, #1700/#2373) and `nosonar-marker-gate.yml` (rejects invalid inline
  SonarCloud suppression markers, combsmith/.github#1669) are exempt for the same reason. Add new gate workflows of
  this class to that list.
- **Exception:** `pr-review-sweep.yml` (stuck-review sweep, #573/#898) is a documented repo-specific
  workflow with no corresponding org template in `standards/workflows/`. It re-dispatches reviews for PRs
  that went green after a ci-pending/ci-failing skip, via two triggers: a scheduled cron (the EVENTUAL
  backstop — best-effort only, since GitHub drops crons under load, #1952) and a `workflow_run: completed`
  fast path (#898) that scopes the sweep to the completing CI run's PR(s) for near-instant re-review. It must
  not be removed by template syncs. If the org template gains an equivalent re-trigger sweep, remove this
  exception and defer to the template instead.
- **Exception:** `pr-review-delayed-retry.yml` (deterministic rate-limit retry, #1994) is a documented
  repo-specific workflow with no corresponding org template in `standards/workflows/`. It is a Class-1
  (`workflow_dispatch`-only) companion to `pr-review-sweep.yml`: when the sweep defers a PR on an un-elapsed
  rate-limit marker whose `reset` is within a bounded horizon, it arms this workflow, which sleeps until the
  reset, re-checks the marker still applies at the same head, then re-dispatches through the sweep — so a
  rate-limited review retries within minutes of its reset instead of waiting for the best-effort cron. Since
  #2533 the sweep also arms it for the advisory gate's head-age wait (`waiting-for-advisory-bots`, deadline =
  head commit time + `ADVISORY_HEAD_AGE_TIMEOUT_SEC`), and for PRs in any pr-review consumer repo; the retry
  re-enters the sweep, which dispatches the consumer's own entrypoint. Its
  in-run sleep is an armed delay, not an `on: schedule` timer, so it is Class 1 by declaration. It must not be
  removed by template syncs. If the org template gains an equivalent, remove this exception and defer to it.
- **Exception:** `readme-refresh.yml` (weekly org README refresh) is a documented repo-specific workflow
  with no corresponding org template in `standards/workflows/`. It regenerates the four org "meta-repo"
  READMEs (public + member-only org profiles, and the `.github` / `.github-private` repo landing pages)
  from live org state via `scripts/aw-readme-refresh.sh` + `prompts/aw/readme-refresh.md`, then opens or
  updates one rolling PR (`chore/readme-refresh`, label `readme-refresh`) per repo for human review. It
  never direct-pushes. It must not be removed by template syncs. If the org template gains an equivalent,
  remove this exception and defer to the template instead.
- **Exception:** The `pull_request`/`push` `paths:` filters in `lint.yml` are extended with `prompts/**`
  beyond the org template baseline (#1919). The dev-lead prompt files under `prompts/dev-lead/` are now
  guarded by bats tests in the lint suite (e.g. `tests/dev-lead/unit/test_agent_marker_convention.bats`),
  so a prompt-only change must trigger this workflow or the guard never runs and the CI gap it closes
  silently reopens. Template syncs must not drop `prompts/**` from these path filters. If the org template
  adds `prompts/**` to its baseline, remove this exception and defer to the template instead.
- **Exception:** The `bats` test list in `lint.yml` is extended with repo-specific test files (e.g.
  `tests/test_push_protection.bats`) beyond the org template baseline. When adding new test files to this
  repo, add them to this list. Template syncs must not reset it to the base template list. This includes
  `tests/test_downstream_impact_regression.bats` (#753, epic #748) — the golden-fixture regression guard
  that pins the pure downstream-impact mapper (`scripts/lib/downstream-impact.sh`) against a frozen manifest
  and expected outputs under `tests/fixtures/downstream-impact/golden/`. The golden manifest is intentionally
  independent of the live `scripts/lib/consumer-manifest.json` so a legitimate manifest refresh does not break
  the guard — only a change to the mapper's output does, which then requires an explicit fixture update visible
  in the diff. It runs in the always-run `bats` job (no `paths:` filter) so it stays a stable check.
- **Exception:** The `bats-negation` job in `lint.yml` (#2263) is a repo-specific lint with no org template
  equivalent. It runs `scripts/check-bats-negation.sh` (tests: `tests/test_check_bats_negation.bats`), which
  fails on a negated command in a `.bats` file that can never fail its test. Template syncs must not remove
  it. If the org template gains an equivalent, remove this exception and defer to the template instead.
- **Exception:** The `validate-ai-engines` job in `lint.yml` (#2631, part 1 of #1973) is a repo-specific
  gate with no org template equivalent. It validates `config/ai-engines.json` with
  `scripts/validate-ai-engines.py` (tests: `tests/test_validate_ai_engines.bats`;
  `tests/test_ai_engines_parity.bats` checks that every chain in the file is one the lib asks for). Since #2630
  the engine libs read the file (`ai_models_default`, tests: `tests/dev-lead/unit/test_ai_engines_config.bats`). For the same reason the
  `pull_request`/`push` `paths:` filters include `config/**`. Template syncs must not remove the job or the
  path. If the org template gains an equivalent, remove this exception and defer to the template instead.
- **Exception:** The `validate-advisory-readers` job in `lint.yml` (#3086, epic #3083) is a repo-specific
  gate with no org template equivalent. It validates `config/advisory-readers.json` with
  `scripts/validate-advisory-readers.py` (tests: `tests/test_validate_advisory_readers.bats`). Template syncs
  must not remove it. If the org template gains an equivalent, remove this exception and defer to the
  template instead.
- **Exception:** `holdout-guard.yml` (#692, epic #581) is a documented repo-specific workflow with no
  corresponding org template in `standards/workflows/`. It is the hard CI enforcement behind the advisory
  `.github/CODEOWNERS` rule over `evals/`: it fails any PR authored by the automated skill-proposer identity
  that changes a held-out path, keyed on PR author + changed paths. It runs on every PR (no `paths:` filter)
  so it stays a stable required status check. The author/path decision lives in
  `scripts/lib/holdout-guard.sh` (tests: `tests/test_holdout_guard.bats`). It must not be removed by template
  syncs. If the org template gains a held-out immutability equivalent, remove this exception and defer to the
  template instead.
- **Exception:** `model-ab.yml` (#1950, epic #1895) is a documented repo-specific workflow with no
  corresponding org template in `standards/workflows/`. It is a `workflow_dispatch`-ONLY (no schedule, no
  `pull_request`) maintainer action that runs the Opus 5.6-vs-5.5 (default inputs) held-out non-regression A/B
  (`scripts/evals/model-ab.sh` via the testable wrapper `scripts/evals/model-ab-dispatch.sh`, tests in
  `tests/test_model_ab_dispatch.bats`) plus a candidate preflight (compatibility, liveness, headroom, effort levels, triage parse;
  `scripts/model-preflight.sh`, tests in `tests/test_model_preflight.bats`). It is in the same
  org-private-automation class as `skill-eval-report.yml` (runs eval scripts against a frozen held-out
  corpus with a fixed judge), not a thin caller stub. It is dispatched only from `main` (a ref guard fails
  any other ref) so the A/B always scores the merged tree, and its inputs are validated offline before any
  paid model call. It must not be removed by template syncs. If the org template gains a model A/B
  equivalent, remove this exception and defer to the template instead.
- **Exception:** `hooks-probe.yml` (#2813, epic #2812) is a documented repo-specific workflow with no
  corresponding org template in `standards/workflows/`. It is a `workflow_dispatch`-ONLY (no schedule, no
  `pull_request`, not a required check) evidence probe for the #2796 ADR on where CI hooks load. It runs
  `scripts/hooks-probe.sh all` (pure logic in `scripts/lib/hooks-probe.sh`, loopback 429/529 stub in
  `scripts/hooks-probe-stub.py`, tests in `tests/hooks_probe.bats`) and uploads one JSON results file
  recording the Claude Code CLI version. The probe writes `/etc/claude-code/managed-settings.json` only on an
  ephemeral GitHub-hosted runner (`GITHUB_ACTIONS=true` and `RUNNER_ENVIRONMENT=github-hosted`), refuses on
  any other host, and removes the file afterwards. It changes no engine behaviour. It must not be removed by
  template syncs.
- **Exception:** `auto-rebase-retry.yml` is a documented repo-specific workflow with no corresponding org
  template in `standards/workflows/`. It covers two recovery paths: (1) a `workflow_run` handler that
  self-heals a *failed* Auto-rebase run by re-running its failed jobs (bounded by `run_attempt`) — the gap
  left by the conflict-only sentinel path, which the thin-caller `auto-rebase.yml` and central reusable
  cannot cover; and (2) a `workflow_dispatch` trigger (#1890 AC #4/#5) taking a `pr_number`, the
  manually-invocable surface for conflict recovery the conflict-only sentinel never had — it routes a PR
  stuck in CONFLICTING/DIRTY straight into dev-lead's `rebase` intent via a `dev-lead-reviews-retry`
  `repository_dispatch` (rather than widening the `workflow_run` scope to conflict sentinels). It must not
  be removed by template syncs. If the org template gains a retry equivalent, remove this exception and
  defer to the template instead.
- **Exception:** `auto-rebase-health.yml` (#737, epic #736) is a documented repo-specific workflow with no
  corresponding org template in `standards/workflows/`. It is a daily (≤1/day) + `workflow_dispatch` report
  that quantifies the agentic-conflict-resolution rate (conflict-sentinel fires vs. dev-lead `rebase`
  responses, both HTML-comment markers GitHub search cannot index) and estimates auto-rebase fan-out CI
  volume from `auto-rebase.yml` run telemetry. It is a no-LLM gh-API + jq report (logic in
  `scripts/auto_rebase_health.sh`, tests in `tests/auto_rebase_health.bats`) and runs on `github.token`
  only — no cross-org PAT. It must not be removed by template syncs. If the org template gains an
  auto-rebase instrumentation equivalent, remove this exception and defer to the template instead.
- **Exception:** `decision-brief.yml` (combsmith/incubator#3) is a documented repo-specific workflow with
  no corresponding org template in `standards/workflows/`. It is org-private automation in the same class as
  `initiative-planner.yml` / `idea-triage.yml`: the BMAD Analyst (Mary) drafts `ideas/<slug>/brief.md`
  (+ `market-research.md`, `ost.md`) for ONE ripe Ideas Discussion of a `target_repo` from that repo's own
  `ideas/_TEMPLATE/`, scored RICE/ICE with a riskiest-assumption + cheapest-test table and a go/no-go, and
  opens the package as a PR there. Its `needs-brief` `discussion:[labeled]` trigger is bridged to
  `workflow_dispatch` by a `redispatch` job (claude-code-action aborts on `discussion` contexts); its
  `from_queue` sweep briefs every idea idea-triage ranked Ripe that has no brief yet. The **provenance
  guard** (`scripts/decision-brief/validate-package.sh`, #1160) runs in a separate `land` job from a
  clean checkout after the model job (the only job holding the org PAT; the model step gets the
  read-scoped `GITHUB_TOKEN`): an
  unsourced market figure, a missing score/Confidence, an empty assumptions table or a positionless
  recommendation fails the run before any PR exists. It never applies `idea:approved`. Tooling in
  `scripts/decision-brief/` (tests: `tests/test_decision_brief.bats`,
  `tests/test_decision_brief_workflow.bats`). Its companion **`decision-brief-reusable.yml`** is a
  first-party reusable HOSTED HERE (like `dev-lead-reusable.yml`): the fleet dispatch bridge that caller
  stubs pin at `@decision-brief/v1-stable` (cut with `scripts/cut-release.sh decision-brief …`; the
  `release-channel-tags` ruleset must gain the `decision-brief/**` namespace — an admin step). The thin
  caller stub lives at `standards/workflows/decision-brief.yml` as a **staging copy** until it is promoted
  to `combsmith/.github/standards/workflows/` (org standards belong there; this repo only hosts it so
  the stub and the reusable ship in one reviewed change). Neither file must be removed by template syncs.
- **Exception:** `initiative-planner-canary.yml` (#822, closes #655 item 3) is a documented repo-specific
  workflow with no corresponding org template in `standards/workflows/`. It is a daily (≤1/day) +
  `workflow_dispatch` post-merge canary that fires a **dry-run** dispatch of `initiative-planner.yml`
  against a fixture Ideas Discussion and alerts if the run fails or surfaces the `Unsupported event type:
  discussion` regression fingerprint — the silent-revert class of failure from #655 on the live
  `idea:approved` trigger. Logic lives in `scripts/initiative_canary.sh` (tests:
  `tests/test_initiative_canary.bats`); the fixture Discussion is configured via the repo variable
  `INITIATIVE_CANARY_DISCUSSION`. It must not be removed by template syncs. If the org template gains a
  live-trigger canary equivalent, remove this exception and defer to the template instead.
- **Exception:** `premature-closure-audit.yml` (#1077) is a documented repo-specific workflow with no
  corresponding org template in `standards/workflows/`. It is a weekly (≤1/week) + `workflow_dispatch`
  backstop for the dev-lead premature-closure defect: dev-lead closed tracking issues as `completed`
  without the fix landing on `main` (no merged closing PR). It flags issues closed as `completed` within
  `PC_MAX_OPEN_MINUTES` of opening with **no merged closing PR** and, in live mode, re-opens them +
  applies `dev-lead:needs-human` so an attempted-but-unresolved issue stays visibly open. It is a no-LLM
  gh-API + jq audit (pure logic in `scripts/lib/premature-closure-detect.sh`, tests in
  `tests/test_premature_closure_detect.bats`; wrapper in `scripts/premature-closure-audit.sh`). It is
  **staged**: read-only permissions with a `LIVE_MODE` repo-variable gate (mirrors `stale-manager.yml`) —
  writes require setting `LIVE_MODE=true` and adding `issues: write`. It must not be removed by template
  syncs. If the org template gains a closure-audit equivalent, remove this exception and defer to the
  template instead.
- **Exception:** `engine-token-liveness.yml` (#1587) is a documented repo-specific workflow with no
  corresponding org template in `standards/workflows/`. It is a daily off-peak (`23 7 * * *`) +
  `workflow_dispatch` monitor for the fleet-wide engine-token outage class: dev-lead failed 100% of runs
  across 8 repos for seven days — every run died at the **"Engine token preflight"** step
  (`CLAUDE_CODE_OAUTH_TOKEN is not provided`) — and nothing escalated to a human, while pr-review (which had
  no preflight) failed **open**, reviewing nothing yet reporting success. For every repo hosting a dev-lead
  or pr-review caller stub it inspects the most-recent run(s) of that stub and asserts they did **not** fail
  at the preflight step, escalating on breadth: `AGENTS_PAUSED=true` → silent (a deliberate pause is never a
  false alarm); **≥2 consecutive preflight failures in ≥2 repos → a distinct `engine-outage` fleet-alert
  issue** (find-or-refresh a single standing issue, not a per-day digest); an isolated single-repo failure →
  routine run-summary reporting only. The failure signal is **recency-bounded** (#1600): runs older than
  `ENGINE_LIVENESS_LOOKBACK_DAYS` (default **3**) are ignored when computing the streak, a stub whose newest
  run predates that window is reported as a distinct **STALE** (unverified) state that does **not** fail the
  run, and the run is failed red only on a within-window OUTAGE — so a low-traffic repo's resolved
  pre-incident failure streak is no longer reported as a live outage that holds every scheduled run red. It
  also audits the `GH_PAT_DON_PETRY` classic-PAT scope/expiry — a
  silent single point of failure whose rotation surfaces only as an opaque 401/403 on the next run. It is a
  no-LLM gh-API + jq monitor (pure logic in `scripts/lib/engine_liveness_detect.sh`, tests in
  `tests/test_engine_liveness_detect.bats`; network wrapper in `scripts/engine_liveness.sh`). It must not be
  removed by template syncs. If the org template gains an engine-token liveness equivalent, remove this
  exception and defer to the template instead.
- **Exception:** `model-detection.yml` (#2125, epic #2113) is a documented repo-specific workflow with no
  corresponding org template in `standards/workflows/`. It is a daily (`11 8 * * *`) + `workflow_dispatch`
  job that compares Anthropic's `GET /v1/models` and Google's `GET /v1beta/models` with the chains in `config/ai-engines.json` and opens
  one `model-onboarding` issue per line, for the newest model newer than the current one of that line. It makes no model
  call. A refused or incomplete comparison fails the run; it never reports "no new models". The kill
  switch and the one-in-flight limit come from `config/model-rollout-policy.yml` (ADR-0022). Pure logic is
  in `scripts/lib/model-detection.sh`, I/O in `scripts/model-detection.sh`, tests in
  `tests/test_model_detection.bats`. Its `price` job (#2126) then opens an append-only pricing pull request
  for each started rollout without a price, reports agreement when the merged price matches the price
  source, and pauses the rollout when it differs or the source has no price
  (`scripts/model-price-pr.sh`, tests in `tests/test_model_price_pr.bats`; see
  [`docs/token-report.md`](../token-report.md#pricing-a-new-model)). Its `gate` job (#2127) then takes each
  priced rollout through the held-out A/B and, for triage, a shadow window, against the policy's spend cap
  (checked before each A/B and once a day in shadow, so one run or one day can overshoot it). It is
  off unless the repository variable `MODEL_ONBOARDING_GATES` is `true` (pure logic in `scripts/lib/model-gates.sh`,
  I/O in `scripts/model-gates.sh`, tests in `tests/test_model_gates.bats`; see
  [`docs/evals/model-ab-regression.md`](../evals/model-ab-regression.md#the-onboarding-pipeline-runs-both-gates)).
  Its `promote` job (#2128) opens the pull request that makes a model that passed every gate the current one,
  watches it through the rings, closes the finished record and starts the next queued one. It also runs alone
  every 4 hours (`51 */4 * * *`). It is off unless the repository variable `MODEL_ONBOARDING_PROMOTION` is
  `true`, and it never moves a channel tag (pure logic in `scripts/lib/model-promote.sh` and
  `scripts/lib/model-queue.sh`, I/O in `scripts/model-promote.sh`, tests in `tests/test_model_promote.bats`; see
  [`docs/evals/model-ab-regression.md`](../evals/model-ab-regression.md#the-pipeline-promotes-a-model-that-passed)).
  Its `watch` job (#2129) runs after `promote` on both schedules. It compares a promoted model's real calls with the
  previous model's, and on a regression pauses, opens the pull request that restores the previous chains and
  dispatches the channel rollback in `combsmith/.github`. It is off unless the repository variable
  `MODEL_ONBOARDING_WATCH` is `true` (pure logic in `scripts/lib/model-watch.sh`, I/O in `scripts/model-watch.sh`,
  tests in `tests/test_model_watch.bats`; see
  [`docs/evals/model-ab-regression.md`](../evals/model-ab-regression.md#the-pipeline-watches-a-promoted-model)).
  The same daily run also watches for
  retiring models (#2130): a retiring current model starts or links its successor's onboarding with the
  deadline, and the `fallback` job opens a pull request that replaces a retiring fallback (see
  [`docs/engine-configuration.md`](../engine-configuration.md#when-a-configured-model-is-retiring)).
  Every stage takes the provider as an argument or reads it from the record (#2131). What differs between Claude
  and Gemini is in `scripts/lib/model-provider.sh` (tests in `tests/test_model_provider.bats`). Copilot is off; the
  policy file records why.
  It must not be removed by template syncs.
- **Exception:** `initiative-driver-canary.yml` (#885, epic #882) is a documented repo-specific workflow
  with no corresponding org template in `standards/workflows/`. It is a daily (≤1/day) +
  `workflow_dispatch` post-merge canary that fires a **dry-run** dispatch of `initiative-driver.yml`
  against a fixture target repo + epic and alerts if the run fails OR — for a configured fixture — if the
  run surfaces no `READY (dry-run, not labeling)` decision (a HOLLOW GREEN: the cross-repo
  gate/`blocked_by` resolved to nothing, so the release path is silently broken even though CI is green).
  Logic lives in `scripts/initiative_driver_canary.sh` (tests:
  `tests/test_initiative_driver_canary.bats`); the fixture is configured via the repo variables
  `INITIATIVE_DRIVER_CANARY_TARGET` / `INITIATIVE_DRIVER_CANARY_EPIC` (the fixture epic must carry
  `initiative:auto` with ≥1 ready open sub-issue). It must not be removed by template syncs. If the org
  template gains a cross-repo release-path canary equivalent, remove this exception and defer to the
  template instead.
- **Exception:** `pr-review-canary.yml` (#1256, epic #1052 Part D) is a documented repo-specific workflow
  with no corresponding org template in `standards/workflows/`. It is a post-merge (`push` to `main` on the
  pr-review stub/reusable paths) + daily off-peak cron + `workflow_dispatch` canary that fires a **dry-run**
  dispatch of `pr-review-trigger.yml` (the ring-0 self-host caller stub) and **fails loud if the run ends in
  `startup_failure`** — the exact conclusion of the #1034 channel-skew defect (a `with:` forward the pinned
  then-current `pr-review/next` channel — now `pr-review/v1-next` — did not declare), which nothing in PR CI exercises. It complements the
  `validate-caller-inputs` (#1253) and `caller-stub-freeze` (#1255) static guards with a live post-merge
  signal. Logic lives in `scripts/pr_review_canary.sh` (tests: `tests/pr_review_canary.bats`); the dispatch
  requires `GH_PAT_WORKFLOWS` (a `workflow_dispatch` fired with `GITHUB_TOKEN` never starts a run). It must
  not be removed by template syncs. If the org template gains a self-host caller-stub canary equivalent,
  remove this exception and defer to the template instead.

- **Exception:** `dismiss-stale-bot-reviews.yml` (#617, blocker 3) is a documented repo-specific
  workflow with no corresponding org template in `standards/workflows/`. It fires on
  `pull_request: synchronize` and auto-dismisses allow-listed bot `CHANGES_REQUESTED` reviews
  that are attached to a superseded (non-head) commit — GitHub's built-in
  `dismiss_stale_reviews_on_push` only clears stale *approvals*, so bot CHANGES_REQUESTED
  reviews blocked merges after a re-review was already approved. The allow-list is a
  space-delimited `BOTS` env var in the workflow (currently `coderabbitai`); only same-repo PRs
  are processed (fork PRs receive a read-only token). It must not be removed by template syncs.
  If the org template gains an equivalent stale-bot-review dismissal, remove this exception and
  defer to the template instead.

## Required-check workflows must trigger on `merge_group`

Every workflow that provides a **required status check** on `main` must include `merge_group` in its
`on:` triggers (#1871). A merge queue only merges a PR once its required checks report on the queue's
temporary `gh-readonly-queue/*` ref, and a check reports there only if its providing workflow triggers
on `merge_group`. A required check that never runs on the queue ref leaves every queued PR permanently
`BLOCKED` — strictly worse than no queue at all — which is why the queue approved in #1864 was gated on
this. Adding `merge_group` is trigger-only: **never rename the job whose name is the required-check
context**, because the ruleset matches by context string and a rename silently un-requires the check,
leaving the old context name unsatisfied and the merge queue permanently blocked.

- **The inventory (2026-12-27).** The live required set on `main`, read from
  `GET repos/combsmith/.github-private/rules/branches/main`, is six contexts. Every providing workflow
  has a bare top-level `merge_group:` trigger:

  | Required context | Workflow | Owner |
  |---|---|---|
  | `SonarCloud` | `sonarcloud.yml` | this repo |
  | `CodeQL` | `codeql.yml` (advanced setup; aggregation job `CodeQL`) | this repo |
  | `duplicate-decl-gate` | `duplicate-decl-gate.yml` | this repo |
  | `agent-shield / AgentShield` | `agent-shield.yml` | caller stub; reusable in `combsmith/.github` |
  | `dependency-audit / Audit gate` | `dependency-audit.yml` | caller stub; reusable in `combsmith/.github` |
  | `nosonar-marker-gate / nosonar-marker-gate` | `nosonar-marker-gate.yml` | caller stub; source of truth in `combsmith/.github` |

  This repo declares no further checks (no `.github/required-checks.json`). CodeQL must use **advanced
  setup**, not GitHub default setup: default setup analyzes `push`/`pull_request` only and cannot post to
  the `merge_group` ref (github/codeql-action#1537).
- **CI enforcement.** `tests/test_required_check_inventory.bats` (in `lint.yml`'s bats list) holds the
  table above. It fails when a listed workflow loses its bare `merge_group:` trigger, or could cancel a
  merge-group run. It also fails when the workflow's job stops resolving to the context string: for a
  locally owned check that is the job's name; for a caller stub, only the caller's effective name (its `name:`, else its job id) as the context
  prefix and the `uses:` call (the reusable's job name is checked upstream). It fails on any `push` trigger that can
  fire on the `gh-readonly-queue/*` branches the queue creates: no `branches` filter (paths or
  `branches-ignore` alone), or a `branches` list with a pattern that can match any name starting
  `gh-readonly-queue/` under GitHub's glob rules (`**`, `*`, `?`, `+`, `[...]`, `\` escapes, and `!` negation in
  order). The check reads the patterns, not sample names; a `!` negation excludes only when it matches every
  such name (as `!gh-readonly-queue/**` does). A `[...]` class other than plain letters, digits and ascending
  ranges of them is read as "anything" in a pattern and "nothing" in a `!` pattern, so it fails closed. `tests/test_merge_group_required_checks.bats` keeps its detailed pins on the three workflows
  this repo owns. The coverage is **not automatic**: when a ruleset adds a required context here, add
  its row to the inventory test, or a check missing the `merge_group` trigger slips through and wedges
  the queue. Nor can it see a `concurrency` block inside the reusable workflows the caller stubs call
  (`agent-shield`, `dependency-audit`, `nosonar-marker-gate` in `combsmith/.github`): the rule holds
  there only if the upstream reusables follow it.
- **Never cancel a merge-group run.** A required workflow's concurrency may let a newer push cancel a
  PR's or `main`'s run, but never a merge group's (Factory decision 0206; merge-queue ruling 2026-12-27).
  Key the group per ref (`github.ref`, which is unique per merge group; the test accepts `github.ref`,
  `github.ref_name`, `github.sha` or `github.run_id` when a `${{ }}` expression is exactly that key, or
  that key after a `||` chain of fallbacks that are empty on `merge_group` (`github.head_ref`,
  `github.event.pull_request.number`), written in lowercase dot form. Any other expression fails closed,
  since `a && 'shared' || github.ref` is the constant `'shared'` whenever `a` holds, and so does a group
  whose `${{ }}` pieces have unbalanced quotes): a shared group cancels a pending
  run even with `cancel-in-progress: false`. A per-ref key is enough only because no `push` trigger fires
  on `gh-readonly-queue/*`, which the push check below enforces. Set `cancel-in-progress:
  ${{ github.event_name != 'merge_group' }}`. `nosonar-marker-gate.yml` still has
  `cancel-in-progress: true`; its group is keyed on `github.ref`, so it cannot cancel another group's run
  today. The file is template-managed, so the fix belongs in its source of truth in `combsmith/.github`
  (not yet tracked there). The test names it as an exception to the `cancel-in-progress` rule only (its
  group must still be keyed per ref), and fails once the exception is no longer needed.
- **Unfiltered `push` triggers.** Only `copilot-setup-steps.yml`, which is template-managed,
  paths-filtered to its own file and not a required check. Every other `push` trigger is limited to
  `main`, which never matches `gh-readonly-queue/main/...`.

**Cutover + verification before the queue is enabled (#1864 gate).** Enabling the merge queue is out of
scope of #1871 and must not be switched on until this is confirmed:

1. **Manual cutover (repository setting, not a file change):** disable code-scanning **default setup** in
   Settings → Code security → Code scanning at the moment `codeql.yml` merges, so default and advanced
   setup do not both run.
2. **Verify all six required contexts in the inventory above report on a `merge_group` run** by inspecting an actual `gh-readonly-queue/*` run (e.g. a
   throwaway PR routed through a test queue). Do **not** enable the queue on the assumption that it works;
   a required check missing from the queue ref wedges every merge.

## The merge queue checks reviews only at enqueue — the fleet dequeues on a withdrawn approval (#2174)

GitHub evaluates the `code-quality` ruleset's review requirement when a PR **joins** the merge queue
and does **not** re-evaluate it when the queue merges. A dismissal after enqueue therefore no longer
stops the merge: PR 2084 was approved, enqueued, had that approval dismissed, and merged while showing
`REVIEW_REQUIRED`. So the disposition gate's withdrawn approval could be outrun by the queue.

- **The fleet dequeues when it withdraws the last approval.** `mq_dequeue_if_unapproved`
  (`scripts/lib/merge-queue-dequeue.sh`) runs after every dismissal in the run **and** after the run's
  new verdict is posted, in `scripts/post-pr-review.sh` (approve and fix-request paths) and in
  `scripts/invalidate-standing-approval.sh` (live mode, when it dismissed something), and in
  `scripts/review-one-pr.sh` after its comment-gate and maintainer-thread-gate dismissals. It reads the
  **live** PR: if the PR is open, has a `mergeQueueEntry`, and no writer's latest review is `APPROVED`
  on the current head commit (bot **or** human), it calls the GraphQL `dequeuePullRequest` mutation and
  posts one comment carrying `<!-- pr-review-agent dequeued sha=<head> -->` (a failed dequeue uses
  `<!-- pr-review-agent dequeue-failed sha=<head> -->`, so a success notice never masks it). A re-review that dismisses
  the old approval and posts a new one leaves an approval standing, so the PR stays queued.
- **It never fails the run.** A PR that is not queued, already merged, or left the queue before the
  call is a no-op. A failed dequeue logs a `::warning::` and posts one comment asking a maintainer to
  remove the PR from the queue by hand. An unreadable live state logs a `::warning::` and takes no
  action. The marker is posted at most once per head SHA.
- **A failed state read is retried, then surfaced.** The live read is tried `MQ_READ_ATTEMPTS` times
  (default 3, `MQ_READ_RETRY_DELAY_SEC` apart, default 2). If every attempt fails the helper cannot tell
  whether a queued PR lost its last approval: it logs a `::warning::`, writes the unknown state to the job
  step summary so a maintainer can check the queue, makes no dequeue call and posts no PR comment (most PRs
  that reach this path are not queued), and never fails the run (#2186).
- **Auto-merge after a dequeue.** A dequeue consumes the PR's auto-merge request. dev-lead's idempotent
  `try_enable_auto_merge` re-enables it on its next pass; once an approval stands again, the PR
  rejoins the queue. This is intended.
- **Out of scope:** `.github/workflows/dismiss-stale-bot-reviews.yml` only dismisses stale
  `CHANGES_REQUESTED` reviews, which helps a merge, so it must not dequeue (pinned by
  `tests/test_merge_queue_dequeue.bats`).
- **Rollout channel.** `post-pr-review.sh` runs from the pr-review channel, not `main`
  (`pr-review-trigger.yml` pins `pr-review.yml@pr-review/v1-next`). The change rides the next Release
  Manager autocut to `pr-review/v1-next` and reaches `pr-review/v1-stable` through ring promotion. Until
  `next` carries it, a queued PR whose approval is withdrawn can still merge.
  `invalidate-standing-approval.sh` has no workflow caller; an operator runs it from a checkout, so it
  dequeues as soon as the checkout includes this change.

## Agentic interaction model

How agentic roles are triggered and how they interact is a **normative repo-local standard**,
[`docs/agentic-interaction-model.md`](../agentic-interaction-model.md). It codifies the
event-first principle, the three trigger classes (event-driven / backstop-timer /
scheduled-origin), the `GITHUB_TOKEN` event-boundary rule and its two sanctioned bridges, the
timer contract, and the #860 runaway rules. Read it before adding or changing an agentic
workflow's `on:` block, a `schedule.cron`, or a cross-workflow dispatch — a new role must add a
row to its §4 classification table and declare a machine-readable per-role interaction contract
(`interaction-contracts/<name>.yml` and/or `personas/<id>/interaction.yml`), both CI-verified.

- **Adding a role?** Follow the step-by-step runbook
  [`docs/adding-an-agentic-role.md`](../adding-an-agentic-role.md); each step cites the
  governing section of the standard.
- This section is consistent with, not competing with, "Scheduled workflows" below (which now
  defers to the org-wide off-peak timing standard governing *when* a timer may fire) and the
  ["Ring-0 caller-stub freeze"](caller-stubs-and-template.md#ring-0-caller-stub-freeze-caller-stub-freeze)
  in `caller-stubs-and-template.md` (which byte-freezes the self-host caller stubs the standard
  classifies as Class 1). This section is still **repo-local first**, shaped for promotion into an
  org-wide `standards/agent-standards.md` in
  [`combsmith/.github`](https://github.com/combsmith/.github) — the same repo-local → org
  path the off-peak scheduling standard has already completed.

## Scheduled workflows

> **Promoted — defer to the org standard.** The off-peak scheduling rule (never
> schedule at minute 0; pick a staggered, non-round minute; idempotent sweeps may
> run more often but still off the top of the hour) is now the **canonical,
> org-wide standard**. Read it in
> [standards/ci-standards.md in combsmith/.github](https://github.com/combsmith/.github/blob/main/standards/ci-standards.md)
> → **Scheduled Workflow Timing**, which was
> promoted out of this repo-local section under epic #722 / story #726 and now
> names this repo as its origin. That section is the single source of truth for
> the rule and its rationale; this repo defers to it — there is no separate
> repo-local copy to keep in sync. (Same repo-local → org promotion path the
> Cost-reporting section documents.)

- **CI enforcement (repo-local).** This repo enforces the org rule above with its
  own check: the `validate-workflow-schedules` job in `lint.yml` (backed by
  `scripts/validate-workflow-schedules.sh`, tests in
  `tests/test_validate_workflow_schedules.bats`) fails any PR that introduces a
  minute-0 `schedule.cron` in `.github/workflows/*.yml`, `.github/workflows/*.md`,
  or `docs/aw/*.md`. The `frameworks/` subtrees are upstream-owned knowledge docs,
  not our schedules, and are intentionally out of scope. This is a distinct
  implementation from the org standard's own reference check
  (`scripts/check-cron-timing.sh`), so it is retained here rather than deferred.
