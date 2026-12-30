# Gemini quota metering and availability

Moved word for word from [`AGENTS.md`](../../AGENTS.md) to keep that file a short core (#2838).
Heading anchors are unchanged; headings sit one level higher than they did there.

## Gemini quota metering & per-key cooldown (#2030)

Gemini is the fallback the fleet degrades to when the Claude budget trips. Its quota
is checked from the fleet's **own token ledger**, not by a provider probe. The goal
is to keep degrading from moving the outage onto an unmetered provider.

- **Caps are data.** `scripts/lib/gemini-quota-caps.tsv` (next to `model-pricing.tsv`)
  holds one row per key index × model: `tier`, `rpm`, `tpm`, `rpd`. It also holds the
  `daily_reset_time` / `daily_reset_tz` and `default_cooldown_sec` settings.
  Never hard-code a Gemini limit in a script.
- **The shipped caps are self-imposed (#2146).** They are not Google's limits for
  these keys. They equal Google's Free Tier limits and are the same for key indexes
  1 to 4:
  - `gemini-3.8-flash`: 5 requests/minute, 250000 tokens/minute, 20 requests/day;
  - `gemini-3.1-pro-preview`: 0 on every window, so Pro is never called. A tier whose
    first choice is Pro (deep, audit, single) runs on its Flash fallback.

  Each key holds $1 of prepaid credit, paid once. Google's real Tier 1 limits are far
  higher, so metering against them would make the keys look healthy until the money
  is gone. The numbers are a maintainer decision and change only by a reviewed PR;
  nobody measures them by calling the Gemini API. A row set back to `unknown` is
  treated as constrained again.
- **Keys are named by index only:** `1` is the primary slot
  (`GEMINI_API_KEY` / `GOOGLE_API_KEY`; a `GOOGLE_API_KEY` holding a different
  credential is `1b`) and `N` is `GOOGLE_API_KEY_N`. A key value
  never appears in a log, a ledger record, or cooldown state.
- **Metering.** Gemini token records from calls that go through configured API-key rotation carry the
  `key_index` that served them; calls with no configured API key bypass rotation and do not record `key_index`.
  `check_provider_headroom gemini` (`scripts/lib/gemini-quota.sh`) sums the ledger (`GEMINI_LEDGER_FILE`, default
  `TOKEN_LOG_FILE`) per key over three windows: the last minute (requests and
  tokens) and the current day (requests, counted since the configured reset, or a
  rolling 24h while the reset is unknown). Each sum is compared with its cap. The
  call makes no network request.
- **Result.** `0` means some key is below `DEV_LEAD_USAGE_THRESHOLD`.
  `1` (skip) means every key is metered and at or above the threshold.
  `2` (**constrained**) means the limits are unknown, a key has no caps row, or the
  ledger is unreadable or corrupt.
  A caps row with a cap of 0 excludes that model on the key (#2041), so the gate leaves
  the row out of the key's percent (#2146): with Pro at 0, a key is judged on Flash
  alone. A key whose every row has a cap of 0 has nothing left to run and reads 100%.
  `2` is deliberately **not** fail-open, unlike Claude's probe. It logs a
  `::warning::` naming `limits unknown` or `ledger unreadable` and never prints
  the `ok` line. The engine still runs on `2`, because refusing to degrade onto a
  constrained Gemini is the actuation follow-up (after #2029). Rotation tries
  constrained keys after keys with measured headroom.
- **Cooldown memory.** When a key rate-limits or returns `RESOURCE_EXHAUSTED`, the
  rotation appends a `kind:"gemini_key_cooldown"` record (`key_index`, `model`,
  `until`) to the same ledger. The deadline comes from the error's retry hint
  (`retryDelay` / "retry in Ns"), or from `default_cooldown_sec` if the error gives
  none. Later calls in the same job, which read that ledger, skip the key on that model
  until the deadline. **Scope:** the ledger defaults to the per-job `TOKEN_LOG_FILE`
  (`/tmp/token-usage-${run_id}.jsonl`), so cooldown and metering state does **not**
  yet persist across jobs; a new job starts metering from zero. Cross-job persistence
  (#2030 scope item 3) needs the fleet-state mechanism and is a follow-up. If every
  key on a model is cooling down, no call is made, and the
  chain moves to the next model and then to the cross-provider fallback. These
  records share the Token Observatory channel, and cost reports count only
  `token_usage` records.
- **Visibility.** `scripts/token_report.sh` (fleet monitor and the weekly digest)
  renders a **Gemini quota (per key index)** section next to the per-model usage.
  It shows the peak requests/min, tokens/min, and requests/day against each cap,
  plus the cooldowns recorded.

**Dry-run budget poller (shipped, #2029: slice 2 of #1565). It is dry-run only and has no
write path.** `.github/workflows/budget-poller.yml` runs on two hourly cron slots (`:17` and `:47`) with read-only `permissions:` (`contents: read`, `actions: read`).
It is schedule-only (no `workflow_dispatch`). The second slot exists because GitHub delivers only about 40% of
scheduled ticks in this repo (#2160); the `budget-poller` concurrency group keeps the slots from overlapping.
It authenticates with the existing `CLAUDE_CODE_OAUTH_TOKEN` secret. It does **not**
set, clear, or write any Actions variable (org or repo) under any input, and there
is no flag to make it do so. `tests/dev-lead/unit/test_budget_poller.bats` asserts
that statically. Arming (the write, auto-resume, the trip notification) stays under #1565
pending the pause-vs-degrade decision.
- **What it does** (`scripts/budget_poller.sh` + `scripts/lib/budget-poller.sh`):
  reads the envelope via `scripts/lib/usage-telemetry.sh`, publishes it on the
  existing `AGENT_TOKEN_BUDGET_TELEMETRY_FILE` seam, and evaluates the shipped public
  `arl_token_budget_gate session` and `arl_token_weekly_glide_gate`. It checks the
  public library and config out of `combsmith/.github@main`. The public config
  ships the glide breaker inert (`weekly_all.enabled=false`), so the glide gate is
  evaluated against a **temp armed copy** of that config. The decision therefore
  says what the breaker *would* do. The real arm state is recorded as
  `weekly_glide_config_enabled`.
- **Where the log lives:** each run appends one JSON line to `budget-poller-log.jsonl`
  and uploads it as the **`budget-poller-log`** artifact (14-day retention). Each run
  downloads the previous artifact first, so the newest artifact holds the rolling
  history (bounded to 720 records ≈ 15 days at two slots an hour). The run's **job summary** shows the same
  record as a table.
- **How to read it:** each record carries `ts`, `http_status`, `retry_after`,
  `session_pct`, `weekly_all_pct`, both windows' `*_resets_at`, `session_decision`,
  `weekly_glide_decision` (`allow`/`defer`/`unavailable`), `would_pause`,
  `decision_window` (`session` / `weekly_all` / `session,weekly_all` / `transport-429` / `none`),
  `decision_pct`, and `burn_session_pph` / `burn_weekly_all_pph`. The burn fields
  are percentage points per hour against the previous OK record and are logged only.
  They are `null` on the first-ever poll or when the window reset in between, and
  no gate uses them. Liveness is greppable:
  `telemetry read OK, session=N% weekly_all=M%` on success, and
  `telemetry read DEGRADED, status=S reason=R` on any failure (`transport-error`,
  `http-<status>`, `malformed-body`, `public-library-unavailable`). A degraded
  poll is a `::warning::`, never a red run (fail-open), and never reads as OK.
  Example: `jq -c 'select(.poll=="ok") | [.ts,.session_pct,.weekly_all_pct,.decision_window]' budget-poller-log.jsonl`.
- **Measured delivery (#2160):** each record also carries `trigger_event` (`GITHUB_EVENT_NAME`),
  `trigger_cron` (the cron that fired, from `github.event.schedule`), `scheduled_for` /
  `scheduled_epoch` (the `:17` or `:47` slot the run was meant for), and `start_delay_s`
  (poll time `ts` minus that slot). A delay over an hour aliases onto a later slot, so it is a
  lower bound. Records written before #2160 lack these fields and still parse. Example:
  `jq -c '[.scheduled_for,.ts,.start_delay_s,.trigger_cron]' budget-poller-log.jsonl`.
- **Fleet monitor:** `scripts/fleet_monitor.sh` reads the newest `budget-poller-log`
  artifact and adds a **Budget poller (dry-run)** section to its report. The section shows
  the age of the last OK record, the latest record, the dry-run decision (window and
  percent), and the burn rate. It also shows the runs received in the last 24 hours against
  the 48 expected, with the median start delay. When the last OK record is older than
  `BUDGET_POLLER_STALE_HOURS` (default **6**), or there is none, it raises a
  `::warning::`. **Why 6 hours:** at about 40% tick delivery, a gap of more than 3 hours is
  routine, so a 3-hour window would raise false alarms much of the time. The weekly window
  moves slowly, so a 6-hour-old reading is still meaningful. A stale record still fails open:
  a consumer that finds no fresh record proceeds as if there were no reading.

## Gemini CLI version (#3143)

Four workflows install the Gemini CLI: `pr-review.yml`, `model-ab.yml`, `gh-aw-cross-org.yml` and
`dev-lead-reusable.yml`. All four take it from one committed lockfile, `requirements/ci/npm/gemini-cli/`,
with `npm ci --ignore-scripts`. Never install it with `npm install`: Google keys are in reach of that
code. `tests/test_npm_lockfile_pinning.bats` fails if a workflow does, or if the installing step holds
a Google key.

**Who moves the version.** Dependabot opens pull requests here for security advisories only. For
anything else, nothing moves the version by itself. Whoever adds a Gemini model to the fleet's model
lists checks that the pinned CLI supports it, and moves the version in the same or an earlier pull
request if it does not. A maintainer can also ask for a newer version in an issue.

**How to move it.**

1. Read the release notes of the new version. Choose a stable release, not a nightly or a preview.
2. Update both files. Use the exact version, not a range:

   ```bash
   npm install --package-lock-only --ignore-scripts --save-exact \
     --prefix requirements/ci/npm/gemini-cli @google/gemini-cli@<version>
   ```

3. Check that it installs and starts, and run the guard:

   ```bash
   npm ci --ignore-scripts --prefix requirements/ci/npm/gemini-cli
   requirements/ci/npm/gemini-cli/node_modules/.bin/gemini --version
   bats tests/test_npm_lockfile_pinning.bats
   ```

4. Open a pull request with both files. After the merge, dispatch `model-ab.yml` with
   `provider: gemini`: it makes real model calls with the new CLI.

`pr-review.yml` and `dev-lead-reusable.yml` read the lockfile from the agent's channel ref, so a
channel gets the new version only when its tag moves (see [`release-channels.md`](release-channels.md)).

**When the install fails.** A missing lockfile or a failed install gives a warning, and a Claude run
continues without the Gemini fallback. Two cases stop the job, because Gemini is the engine asked for:
a failed install in `pr-review.yml` when `REVIEW_ENGINE` is `gemini`, and any failure in a Gemini run
of `model-ab.yml`.

**The review sandbox.** The model user cannot enter the checkout, so `scripts/model-sandbox-setup.sh`
copies the installed CLI into the sandbox.

## Gemini availability per task tier (#2041)

Slice 2 of the metering. It shows what Gemini capacity is **left**, so you can see that a
capped model blocks a tier **before** that tier's work runs and fails. It uses the same
ledger and caps file (`scripts/lib/gemini-quota.sh`). It gates and defers nothing: acting
on it is the follow-up actuation work.

- **Remaining capacity** (`gq_remaining <key> <model>`) is computed for the current
  windows. The day window runs from the configured reset (Pacific midnight) to the next
  reset, counted by local calendar day, so a DST change day lasts 23h or 25h. The minute
  window is rolling. The states are checked in this order:
  - `unavailable`: a cap is 0;
  - `unknown`: no caps row, a limit is not filled, or the ledger is unreadable;
  - `exhausted`: requests today are at or above the daily cap, until the reset;
  - `cooling`: there is an active cooldown, or the minute window is full, until it ends;
  - `available`: N requests are left today.

  Remaining values are never negative.
- **Tier view** (`gq_tier_view`). Each tier (triage, action, deep, audit, single, duck)
  takes its chain from `ai_models_gemini_chain`; the tier code names no model. The view
  walks the chain in order and stops at the first model that decides the status:
  - first model has a usable key: `available`;
  - a later model has a usable key: `degraded`, and `degraded_to` names that model,
    because it is a quality change;
  - a model with an `unknown` key comes before any usable model: `unknown`;
  - no model is usable and none is unknown: `unavailable`.

  The view also lists the usable (model, key index) pairs and the total remaining calls.
- **Snapshot and history.** On every fleet-monitor run, `scripts/gemini_tier_report.sh`
  does the following:
  - It merges the Gemini records that `token_report.sh` collected (`GEMINI_RECORDS_OUT`)
    into a history store. The store persists across runs through `actions/cache`, has
    duplicates removed, and keeps today plus `history_days` previous days
    (`GEMINI_HISTORY_DAYS`, default 7).
  - It writes `snapshot.json`, which follows `scripts/lib/gemini-tier-snapshot.schema.json`
    and holds key indexes only. The snapshot is uploaded as the `gemini-tier-snapshot`
    artifact. The dry-run poller (#2029) asks "can tier T run on Gemini now?" by calling
    `gq_tier_can_run <snapshot> <tier>`.
  - It renders the report. The report has the tier table, remaining capacity per key and
    model with the ledger count, and a per-Pacific-day matrix. The matrix columns are
    calls, rejected attempts, peak per minute, rate-limit events and whether the cap was
    hit. The report ends with the redacted rejection messages.
  - It emits one `::warning::` per tier that is `degraded` or `unavailable`, at most once
    per tier per Pacific day. A `gemini_tier_notice` record in the store prevents repeats.
- **Only records from trusted runs (#2147).** A token-usage artifact is untrusted input: a
  pull request from a fork runs the fork's copy of a workflow and can upload an artifact of
  any name and content, and a record says nothing about its origin but a run id it wrote
  itself. `scripts/token_report.sh` decides trust from the Actions API, never from the
  artifact:
  - **trusted:** the uploading run's head repository is the repository itself, and either
    the run was on the default branch (read from the artifact listing's `workflow_run`, no
    extra call), or the run, looked up, confirms the head repository and was not started by
    Dependabot. These are the runs GitHub gives the repository's secrets to.
  - **not trusted:** a fork run, a Dependabot run, an artifact with no `workflow_run`, and a
    run that cannot be looked up or does not match. A look-up that *failed* (timeout, 403,
    rate limit) is also counted as a failed read (`run_lookups_failed`), because that run
    may have been a trusted one.

  Every collected record is stamped `provenance: {run_id, trusted, basis}`, replacing
  anything the artifact wrote under that name. Only trusted records are handed to the tier
  report. The ignored ones are counted in the log, in a `::warning::` and in the job summary
  ("Gemini ledger provenance"). The cost report is not filtered. The history cache was
  renamed (`gemini-tier-history-v2-`), so nothing collected before the filter is restored.
- **The snapshot is not yet a basis for a dispatch decision (#2147).** A forged record can
  only make a tier look less available. Usage that is missing, or records that are not real
  calls, are the other half, and the snapshot records both in `collection`:
  - **Missing usage** makes a tier look *more* available: a repository listing, an
    artifact, a run look-up or a record file that could not be read (each is counted, and
    any of them makes `collection.complete` false), or simply the time since the snapshot
    (it is written once a day, at 06:27 UTC, shortly before the Pacific reset).
  - **Test fixtures are in the real ledger.** An agent session that runs this repository's
    engine tests passes them the job's `TOKEN_LOG_FILE`, so the tests append their fixture
    calls, rejections and cooldowns to the ledger the job then uploads. They arrive from a
    trusted run and some look exactly like real calls. The collector counts the visible
    part (`gemini_records_unlisted`: records for a key index and model the caps file does
    not list) and raises a `::warning::`. The fix belongs at the source (tests must not
    inherit the ledger path); until then the tier view over-counts Gemini usage.

  A dispatch decision must read the snapshot with
  `gq_tier_decision <snapshot> <tier> [max_age_sec]`, not `gq_tier_can_run`. It answers
  `unknown` (return 2: do not start the work) when the snapshot is unreadable, older than
  the limit (default 3600 s, `GEMINI_DECISION_MAX_AGE_SEC`), for a quota day that is over,
  not marked `trusted-runs-only`, or built from a collection that was incomplete or held
  unlisted records. Nothing calls it yet. Tests: `tests/token_report_trust.bats`.
- **Rejected attempts count.** Google counts rejected calls against the limits. So a call
  rejected as rate-limited or quota-exceeded appends a `kind:"gemini_attempt"`
  (`rejected:true`) record, which holds the key index, model and timestamp only. Metering
  counts these as requests. Each distinct rejection message is also kept once, redacted,
  as `kind:"gemini_rejection_sample"`, so the report shows what Google actually sent.
- **Escalating cooldown** (`gq_escalated_cooldown`). The first rejection waits for the
  retry hint, or `default_cooldown_sec` if there is no hint. The cooldown then doubles for
  each consecutive rejection of the same key and model, up to the next Pacific reset. A
  success, or the daily reset, restarts the streak. If the ledger already shows the daily
  cap reached, the cooldown runs straight to the reset. If the error text has Google's
  documented daily wording (`quota_exceeded`, "daily quota"), it is also treated as daily
  and cools to the reset. Any other text is treated as per-minute. No error-body format is
  relied on.
- **Rotation drops keys that cannot run.** For the model being called,
  `gq_rotation_plan` reports a key that is `unavailable` (cap 0), `exhausted`, or
  `cooling` (its rolling minute is full, until a stated time) as `skip`, with the
  reason, and does not call it. The same key is still used for another
  model it has capacity for. Keys that are only over the threshold, and `unknown` keys,
  are still tried last; an unfilled caps file never becomes a hard block. If every key is
  dropped, the rule for "all keys cooling down" applies and the chain moves to the next
  model.
- **Known limitation.** All of this comes from the fleet's own ledger. The ledger cannot
  see other use of the same Google project, such as manual use, AI Studio or other tools.
  It also misses any rejected attempt that was not recorded. So the AI Studio viewer can
  show more usage than the ledger count. The report says so and shows the ledger count for
  comparison. **No probe or reconciliation call** to the Gemini API is ever made:
  - Google documents no API that reports usage or remaining quota.
  - A probe would spend a request out of a daily cap that can be as small as 20.

  Calibrating against the AI Studio viewer is a manual maintainer step.
