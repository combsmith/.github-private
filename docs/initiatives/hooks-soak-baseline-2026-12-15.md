# Hooks soak: frozen pre-canary baseline (2026-12-15)

Story [#2821](https://github.com/combsmith/.github-private/issues/2821) ("[Phase 2] Freeze the
pre-canary baseline for the hooks soak, before any hook reaches the canary ring"), part of epic
[#2812](https://github.com/combsmith/.github-private/issues/2812) ("Claude Code hooks as in-session
sensors and mistake-guards ... (pilot)").

This file is the "before" that the Phase 3 go or no-go compares against. It records four figures over
one fixed window that ended before any hook reached the canary ring, and for each one the source, the
exact command or query, the definition, the denominator and the caveats, so the same measurement can
be re-run on the soak window.

> **This file is frozen.** It is not edited after it merges (AC 3 of #2821). A correction goes in a
> new dated file, for example `hooks-soak-baseline-correction-YYYY-MM-DD.md`, that names this file
> and says what changed and why. The window below is fixed and is not moved to change a figure.

## Window and scope

| Field | Value |
|---|---|
| Window | **2026-12-01T00:00:00Z to 2026-12-15T00:00:00Z**, 14 days, end excluded |
| Captured | 2026-12-15, between about 20:35Z and 21:20Z (comments first, run history last). Comments are read as they stood then |
| Repositories | every non-archived, non-fork repository of `combsmith` (the security-advisory forks have no dev-lead runs and contribute nothing) |
| Hooks in the window | none. No hook story of epic #2812 had merged; this file merges before stories 6 and 7 |
| Claude Code CLI in the window | dev-lead installs the latest npm release per run, so the version changed inside the window. Observed in OTel, by sub-window: **Dec 1 to Dec 5: no recorded version** (no OTel data; it was older than 2.1.337); Dec 6 to Dec 10: 2.1.337; Dec 10 to Dec 12: 2.1.341; Dec 12 to Dec 13: 2.1.346. Dec 14 had not been converted when queried, so it has no recorded version either. See "CLI version and the 2.1.345 minimum" below |
| Engines | `AI_ENGINES` is `claude,gemini`. In the dev-lead outcome records (Dec 7 to Dec 13), no run lists Gemini or Copilot among the engines used: Gemini appears only as a rate-limited fallback attempt. Before Dec 7 there are no outcome records (see Figure 2, "Claude hops") |

**CLI version and the 2.1.345 minimum.** The 2.1.345 minimum in #2821 applies to measurements of
hooks, the treatment. This baseline measures the fleet before any hook existed, so it is not held to
that minimum; it records instead the versions that were actually observed in each sub-window (table
above). That is the maintainer's position, given in the review of this file
([PR #2856 thread](https://github.com/combsmith/.github-private/pull/2856#discussion_r4937417346)).
The figures below are the pre-hook baseline only, not pilot evidence beyond that. The soak comparison
must state the CLI versions of its own window, by sub-window in the same way.

## The four figures

| # | Figure | Baseline | Denominator | Measured as worded? |
|---|---|---|---|---|
| 1 | Not-applied share of dev-lead fix-reviews passes | **7.3%** (18 of 246) | 246 claim-gated passes that pushed a commit (`applied` 119, `partial` 109, `not-applied` 18), on 108 PRs in 11 repositories | **Lower bound.** dev-lead deletes a PR's `not-applied` markers when a later pass on it applies, so deleted ones cannot be counted |
| 2 | "Fixed" claims with an empty diff on Claude hops | **179** (21.5% of 833 Fixed claims) | 833 dev-lead replies that claimed a fix (a commit claim on a review thread, or a `fixed` disposition on a PR comment). The retractions are on 40 PRs | **Proxy.** Counted as Fixed claims the dev-lead harness retracted because the cited commit is not on the PR branch (`not-on-ref`, 154) or no commit was cited (`unverifiable`, 25). The engine is not recorded on the reply |
| 3 | Regex-only budget-breaker trip count | **0 actual trips**; **1** trip in a replay of the breaker as if armed | 12 quota markers on 12 items in the window | Yes for actual trips (the breaker was disarmed). The replay is labelled as such. Every trip, real or replayed, is regex-only: no structured rate-limit source exists yet |
| 4 | p95 dev-lead run time | **1,682 s** (28.0 min); p50 163 s | 1,286 completed Dev-Lead Agent runs (success or failure) that called an engine, in 13 repositories | **Close proxy.** "Called an engine" is read from the run's token-usage artifact; OTel confirms Claude served them for Dec 7 to Dec 13 (p95 1,577 s over the 691 Claude-served runs, 1,649 s by this definition) |

Each figure is explained below. The commands assume a checkout of this repository at the commit that
added this file.

## How to re-run on the soak window

`scripts/hooks-soak-baseline.sh` (added with this file) makes every GitHub read and computes Figures 1
to 4. It needs bash 5, GNU `date` and `awk`, `jq` and an authenticated `gh` that can read the
organisation's repositories and Actions. On macOS, put the GNU tools first on `PATH`:

```sh
export PATH="/opt/homebrew/opt/gawk/libexec/gnubin:/opt/homebrew/bin:/opt/homebrew/opt/coreutils/libexec/gnubin:$PATH"

# 1. Collect (read-only, paced at about one call a second; about 800 REST calls for this window).
scripts/hooks-soak-baseline.sh collect /tmp/hooks-soak-data 2026-12-01T00:00:00Z 2026-12-15T00:00:00Z

# 2. Report (no network).
scripts/hooks-soak-baseline.sh report /tmp/hooks-soak-data 2026-12-01T00:00:00Z 2026-12-15T00:00:00Z
```

For the soak window, pass its own start and end. Two timing rules keep the re-run comparable:

- **Collect within 30 days of the window start.** The `token-usage-<run_id>` artifacts that Figure 4
  uses expire 30 days after upload.
- **Collect soon after the window ends, and at a similar delay.** Figures 1 and 2 read comments as they
  stand at collection time. dev-lead deletes and edits some markers later (see the caveats), so a
  later collection sees fewer of them. This baseline was collected 0.9 days after its window ended.

The OTel cross-checks below need credentials that can run queries in the `otel` Athena workgroup
(`otel_agent` database, [`otel/athena/README.md`](../../otel/athena/README.md)). They are cross-checks
only: the OTel store has no data before 2026-12-06, so it cannot cover this window by itself.

---

## Figure 1: not-applied share of dev-lead fix-reviews passes

**Baseline: 7.3%, 18 of 246 claim-gated passes. A lower bound (see caveats).**

| Field | Value |
|---|---|
| Window | 2026-12-01T00:00:00Z to 2026-12-15T00:00:00Z, by the marker comment's `created_at` |
| Source | dev-lead's fix-reviews terminal markers: PR conversation comments whose first line is `<!-- dev-lead-fix-reviews pr=<N> sha=<SHA> intent=<i> status=<s> ... -->` (shapes in [`scripts/lib/rate-limit-markers.sh`](../../scripts/lib/rate-limit-markers.sh); writer `post_reviews_terminal` in [`scripts/dev-lead-fix-reviews.sh`](../../scripts/dev-lead-fix-reviews.sh)) |
| Query | `scripts/hooks-soak-baseline.sh report ...`, function `report_fig1` (reads `<repo>.issues.jsonl` from `collect`) |
| Definition | A **claim-gated pass** is a pass of intent `fix-reviews` or `review-changes` that pushed a commit and so went through `finalize_review_application`, the evidence gate ([`scripts/lib/review-change-evidence.sh`](../../scripts/lib/review-change-evidence.sh)). The gate posts exactly one of `applied`, `partial` or `not-applied`. **Not-applied** means the pushed commit touched none of the regions the review named, or made no substantive change |
| Numerator | 18 markers with `status=not-applied` |
| Denominator | 246 markers with `status` in `applied` (119), `partial` (109), `not-applied` (18), on 108 PRs in 11 repositories |

Other statuses of the same two intents in the window, for context (not in the denominator, because
they did not reach the gate): `no-changes` 223, `blocked` 157, `rate-limited` 10. The intents
`fix-bot-comment`, `on-mention` and `rebase` post `applied` without the gate, so they are left out.
With `partial` counted as not fully applied, the share of gated passes that were not fully applied is
51.6% (127 of 246).

All 18 surviving `not-applied` markers have the same body: "A commit was pushed, but it did not touch
any region the review named". None says "no substantive change" (a whitespace-only commit).

### Caveats

- **The figure is a lower bound, and the gap cannot be measured from the comments.**
  `clear_not_applied_markers` deletes every `not-applied` marker of the same intent on the PR as soon
  as a later pass there reports `applied` or `partial`, so that the non-convergence counter resets.
  Only `not-applied` markers that no later applying pass followed survive. The issue timeline does
  not list deleted comments. The job log of the pass shows only the comment's URL, not its status,
  so the deleted markers cannot be rebuilt from logs either. The soak re-run has the same bias as long
  as `clear_not_applied_markers` is unchanged, so the before and after are comparable; the absolute
  rate is not.
- `expire_stale_terminal_markers` also deletes `applied`, `no-changes` and `failed` markers when a new
  pass runs on the same head SHA. An applied pass moves the head, so this mostly removes
  `no-changes` markers, which are outside the denominator.
- No escalation comment ("Review changes not converging", three consecutive `not-applied` passes) was
  posted in the window.
- The engine is not recorded on the marker. See Figure 2, "Claude hops", for what the outcome records
  show about engines.
- The `markets` pilot repository runs dev-lead inside its Agent Ingress workflow (ADR-0007). Its
  markers are counted here (1 gated pass); its runs are not in Figure 4.

## Figure 2: "Fixed" claims with an empty diff on Claude hops

**Baseline: 179 Fixed claims retracted, 21.5% of 833 Fixed claims, on 40 PRs. A proxy (see below).**

| Field | Value |
|---|---|
| Window | 2026-12-01T00:00:00Z to 2026-12-15T00:00:00Z, by the reply's `created_at` |
| Source | dev-lead's claim replies on PR review threads (REST `pulls/comments`) and on PR conversation comments (REST `issues/comments`), as they stood at collection time |
| Query | `scripts/hooks-soak-baseline.sh report ...`, function `report_fig2` (reads `<repo>.issues.jsonl` and `<repo>.pulls.jsonl`) |
| Definition | A **Fixed claim** is a dev-lead reply that carries a commit claim (`<!-- dev-lead:claim {...} -->`, [`scripts/lib/addressed-claim-verify.sh`](../../scripts/lib/addressed-claim-verify.sh)), a `fixed` disposition (`<!-- dev-lead:comment-disposition ... disposition=fixed ... -->`), or the harness's retraction marker `<!-- dev-lead:retracted reason=<r> -->` (a retracted reply was one of the first two). A **Fixed claim with an empty diff** is a retracted one |
| Numerator | 179 retracted replies: `not-on-ref` 154 (the cited commit is not on the PR branch: the push did not land, or the commit was never pushed) and `unverifiable` 25 (no commit was cited). 154 are review-thread replies and 25 are PR conversation comments |
| Denominator | 833 Fixed claims: 547 with a live commit claim, 107 with a live `fixed` disposition and 179 retracted. All 833 were posted by the dev-lead account |

**Why this is a proxy.** The success metric is "a fix pass ends with a Fixed claim and an empty diff".
Nothing records the pass's own diff next to its claims, but the harness checks each claim against the
pushed branch at the end of the pass (`retract_unlanded_claims`) and again at the start of the next
pass (`sweep_earlier_claims`, `sweep_fixed_dispositions`), and retracts a claim whose commit is not on
the branch. A retraction therefore means the claim's fix is absent from what was pushed: the PR's diff
for that claim is empty. It is the closest recorded signal. It differs from the wording in two ways:

- It counts **claims**, not passes. One pass can post several retracted claims. The 179 retractions are
  on 40 PRs.
- The harness also retracts for reasons that are not an empty diff (`no-file-intersection`: the
  commit landed but did not touch the claimed files; `predates-pass`, `predates-finding`). The script
  counts every retraction and lists the reasons. In this window only `not-on-ref` and `unverifiable`
  occurred, so the count is all empty-diff retractions. On the soak window, read the reasons line and
  count only `not-on-ref` and `unverifiable` as empty diffs.

**Claude hops.** The reply does not record which engine produced it, so the figure cannot be
restricted to Claude hops directly. The dev-lead outcome records in the OTel store (`run_outcomes`,
[`scripts/lib/dev-lead-outcome.sh`](../../scripts/lib/dev-lead-outcome.sh)) exist from 2026-12-07.
Over Dec 7 to Dec 13, `engines_used` never lists Gemini or Copilot: every dev-lead run that called an
engine called Claude, and Gemini appears only in `fallback_reason` as rate-limited. So for Dec 7 to
Dec 13 (114 of the 179 retractions) every Fixed claim came from a Claude hop. For Dec 1 to Dec 6 (41)
and Dec 14 (24, not yet converted to Parquet when queried) the engine is **not measurable from
available data**; nothing suggests another engine served those runs, but that is not shown.

```sql
-- Cross-check: engines on dev-lead runs (OTel outcome records). Run in the `otel` workgroup.
SELECT coalesce(engines_used, '(none)') AS engines_used,
       coalesce(fallback_reason, '-') AS fallback_reason,
       conclusion, count(*) AS runs
FROM otel_agent.run_outcomes
WHERE event_date BETWEEN '2026-12-01' AND '2026-12-14'
  AND persona = 'dev-lead'
GROUP BY 1, 2, 3
ORDER BY runs DESC;
```

Result on 2026-12-15 (762 records, Dec 7 to Dec 13): `claude` with no fallback 691 (681 success, 10
failure); `claude` with `claude:rate-limited,gemini:rate-limited[,copilot:unconfigured]` 13;
`claude` with `gemini:rate-limited` 1; no engine 57 (56 with no fallback, 1 with every engine
rate-limited).

### Caveats

- Comments are read as they stood at collection time. A retracted reply whose fix later landed is
  restored by the next pass (`cl_restore_body`) and stops counting as retracted, so a later collection
  can show fewer retractions for the same window.
- The retraction count depends on the harness running its sweeps. A run cancelled before its sweep
  leaves its false claims standing until the next pass on that PR; if no pass follows, they are never
  retracted and are not counted.

## Figure 3: regex-only budget-breaker trip count

**Baseline: 0 actual trips. A replay of the breaker as if armed gives 1 trip. Both are regex-only.**

| Field | Value |
|---|---|
| Window | 2026-12-01T00:00:00Z to 2026-12-15T00:00:00Z, by the quota marker's `created_at` |
| Source | Actual trips: the organisation Actions variables the breaker writes (`AGENTS_PAUSED`, `AGENTS_PAUSE_SOURCE`, `AGENTS_PAUSE_UNTIL`) and its tracking issue "Budget breaker: automatic fleet pauses (tracking)". Replay: the quota markers the breaker reads, decided by the breaker's own `bb_decide` ([`scripts/lib/budget-breaker.sh`](../../scripts/lib/budget-breaker.sh)) |
| Query | see below; replay is `report_fig3` in `scripts/hooks-soak-baseline.sh` |
| Definition | A **trip** is the breaker setting `AGENTS_PAUSED=true` with its own source `rate-limit-observed`. It trips when at least 3 distinct items carry a quota marker (`status=rate-limited` on the first line of a `dev-lead-fix-ci`, `dev-lead-fix-reviews` or `dev-lead-issue` marker, by an owner, member or collaborator) created in the last 30 minutes. A trip is **regex-only** when the markers behind it come from output-regex matching |
| Denominator | 12 quota markers on 12 distinct items in the window (all `dev-lead-fix-reviews`) |

**Actual trips: 0.** The breaker was disarmed for the whole window, so it could log the write it would
make but not make it. Evidence, read on 2026-12-15:

```sh
# The repository variable that arms the breaker is absent (unset means disarmed).
gh variable list --repo combsmith/.github-private --json name --jq '.[].name' | grep -x BUDGET_BREAKER_ARMED || echo "BUDGET_BREAKER_ARMED not set"
# The pause switch was last written before the window.
gh api orgs/combsmith/actions/variables --paginate \
  --jq '.variables[] | select(.name | test("^AGENTS_PAUSE")) | "\(.name)=\(.value) updated \(.updated_at)"'
# The breaker's tracking issue has never been created.
gh issue list --repo combsmith/.github-private --state all --search 'in:title "Budget breaker: automatic fleet pauses"' --json number,title
```

`BUDGET_BREAKER_ARMED` was not set; `AGENTS_PAUSED=false` was last updated 2026-11-02T23:39:59Z, before
the window; `AGENTS_PAUSE_SOURCE` and `AGENTS_PAUSE_UNTIL` did not exist; the tracking issue did not
exist. A trip would have written all three variables and posted on the tracking issue.

**Replay as if armed: 1 trip.** The replay reads the same markers the breaker reads and asks `bb_decide`
at each marker's creation time (and at each resume time) what it would do, keeping the pause it
would have set. It found one trip: at 2026-12-01T07:02:33Z, the third of 12 `status=rate-limited`
markers posted across 10 repositories between 07:01:43Z and 07:10:05Z, none with a reset time, so the
pause would have lasted the 2-hour probe interval. All 12 quota markers in the window are in that
burst, so the rest fall inside the pause and no second trip follows.

**Why every trip is regex-only.** A quota marker is posted when `engine.sh` exits 2 for every engine in
the chain, and `engine.sh` decides a call was rate-limited with `is_rate_limited`, a regular expression
over the engine's output (`_rate_limit_pattern` in [`scripts/engine.sh`](../../scripts/engine.sh)). No
structured rate-limit source (a `StopFailure` hook event, an OTel `api_error`) feeds the breaker yet; that
is the epic's Phase 2 work. So the structured-source share of trips is 0% at baseline, and the
regex-only count is the whole count.

### Caveats

- Quota markers can be deleted or masked before collection. `post_reviews_rate_limited` deletes the
  older hold marker for the same SHA and intent when it posts a new one, and a later `status=blocked`
  hold replaces a `status=rate-limited` one. In the OTel outcome records (Dec 7 to Dec 13), 14 dev-lead
  runs had Claude classified as rate-limited by the regex, all in `combsmith/.github-private`, yet no
  `status=rate-limited` marker from those dates survives. On the PRs checked (#2754, #2773 and #2798)
  the surviving hold markers are `status=blocked`.
  Even if all 14 had left a quota marker, no 30-minute span holds three of them on distinct items
  (the closest are two items 5 minutes apart on Dec 8 and two 12 minutes apart on Dec 10), so the
  replay count would not change. This is a data-quality finding for the soak, not a correction.
- The replay decides at marker times, not at the breaker's actual run times. The breaker runs on
  `workflow_run` wake-ups and on a 10-minute schedule, so it would have decided within minutes of the
  third marker. The decision itself is the breaker's own code.
- A second burst of quota markers began at 2026-12-15T11:41Z. It is after the window and is not
  counted.

## Figure 4: p95 dev-lead run time

**Baseline: p95 1,682 s (28.0 min) over 1,286 runs; p50 163 s.**

| Field | Value |
|---|---|
| Window | runs **created** 2026-12-01T00:00:00Z to 2026-12-15T00:00:00Z |
| Source | GitHub Actions run history of the **Dev-Lead Agent** caller workflow (`.github/workflows/dev-lead.yml`) in every repository that has it (13 repositories, 25,189 runs in the window), joined to the `token-usage-<run_id>` artifacts the reusable workflow uploads (`Upload token usage log` in [`dev-lead-reusable.yml`](../../.github/workflows/dev-lead-reusable.yml)) |
| Query | `scripts/hooks-soak-baseline.sh report ...`, function `report_fig4` (reads `<repo>.runs.jsonl` and `<repo>.artifacts.jsonl`) |
| Definition | **Run time** is `updated_at - run_started_at` of the run: the whole run, dispatch through test-suite and push jobs. **Runs that count** are completed runs that concluded `success` or `failure` and have a `token-usage-<run_id>` artifact. The artifact is uploaded only when the run's token ledger has a record, that is, when at least one engine call succeeded, so it marks a run that called an engine and leaves out the many runs that only classified an event and skipped. p95 is nearest-rank |
| Denominator | 1,286 runs (success 1,231, failure 55). No run with an artifact was cancelled, and no run in the window had a second attempt |

Of the 25,189 runs in the window, 12,385 succeeded, 10,403 were cancelled (superseded by a newer event
in the same lane), 2,297 were skipped and 104 failed. Most succeeded runs only classified the event
and stopped, in seconds; they have no artifact and are not counted.

**Claude only.** The artifact shows that an engine was called, not which one. The OTel outcome records
cross-check it for Dec 7 to Dec 13, where they exist. The query lists dev-lead runs that called Claude
and did not record Claude as rate-limited:

```sql
-- Cross-check: dev-lead runs Claude served (OTel outcome records). Run in the `otel` workgroup.
SELECT repository, run_id, max(run_attempt) AS run_attempt, max(conclusion) AS conclusion
FROM otel_agent.run_outcomes
WHERE event_date BETWEEN '2026-12-01' AND '2026-12-15'
  AND event_ts >= TIMESTAMP '2026-12-01 00:00:00'
  AND event_ts <  TIMESTAMP '2026-12-15 00:00:00'
  AND persona = 'dev-lead'
  AND raw_source = 'ci'
  AND engines_used LIKE '%claude%'
  AND coalesce(fallback_reason, '') NOT LIKE '%claude:%'
GROUP BY 1, 2;
```

It returned 692 runs (Dec 7 to Dec 13; Dec 14 was not yet converted). 691 of them are in the GitHub run
list (the other is outside `dev-lead.yml`), and 689 of those have a token-usage artifact. Over the same
creation days (Dec 7 to Dec 13):

| Population | Runs | p50 | p95 |
|---|---:|---:|---:|
| Claude-served, from OTel outcome records | 691 | 161 s | 1,577 s |
| Token-usage artifact (this figure's definition) | 756 | 156 s | 1,649 s |

The two agree within 5% at p95. The artifact population is a little wider (it also holds runs whose
writer was refused but another engine call succeeded), and its p95 is the higher of the two, so the
baseline is not flattered by the definition. For the soak window, which is fully inside the OTel store,
report both.

### Caveats

- `updated_at` is the last change to the run record, normally its completion. A run whose record changes
  later (for example, a re-run) would read longer. No run in the window had a second attempt.
- Runs in `markets` are not counted: that pilot repository runs dev-lead as one job of its Agent
  Ingress workflow (ADR-0007), whose run time includes other agents.
- The window selects runs by **creation** time, so a run created just before the end and finished after
  it counts.
- token-usage artifacts expire after 30 days. Collect the soak window within 30 days of its start.

---

## Data-quality findings for the soak

1. **`not-applied` markers are deleted on convergence** (Figure 1). The share from surviving markers is a
   lower bound. If the soak needs the true rate, dev-lead would have to keep a record that is not
   deleted, for example a field in the outcome record. That is out of scope here.
2. **Quota refusals can be masked** (Figure 3). Runs whose Claude call the regex classified as
   rate-limited left `status=blocked` markers instead of `status=rate-limited`, so the breaker cannot
   count them. The structured source the epic adds should be compared against the outcome records'
   `fallback_reason`, not only against the markers.
3. **The engine is not recorded on comments** (Figures 1 and 2). Restricting to Claude hops needs the
   outcome records, which start on 2026-12-07.
4. **The OTel store starts on 2026-12-06** and its newest day lags by one daily conversion run. The soak
   window is fully inside it, so the soak can also be measured from OTel; this baseline cannot.
