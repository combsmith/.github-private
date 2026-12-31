# 0026. Other model families read a PR as advice, and the review model adopts only what it checked

## Status

accepted

The maintainer accepts this record in the pull request that carries it. Under ADR-0000 it is then
immutable.

## Context

The review model sandbox allows only Claude: `scripts/model-sandbox-setup.sh` forces `AI_ENGINES`,
`AI_DUCK_ENGINE` and `REVIEW_ENGINE` to `claude`. The "cross-engine" rubber duck is therefore Claude
reading Claude, and no second model family reads a PR inside pr-review.

`combsmith/software-factory` already runs such readers: Astra on Azure AI Foundry and Kimi on AWS
Bedrock. In its last 30 review runs with a result, measured 2026-12-28, both completed 30 of 30:

| Reader | Average cost | Highest cost | Average time | Longest |
|---|---|---|---|---|
| Astra (Azure) | $0.80 | $1.93 | 260 s | 636 s |
| Kimi (Bedrock) | $0.26 | $0.60 | 60 s | 147 s |

Epic [#3083](https://github.com/combsmith/.github-private/issues/3083) brings that pattern here. This
record sets the rules its changes are checked against.

## Decision

We will give pr-review advisory reads by two other model families, under these rules.

1. **Advisory only.** A read can suggest a finding, which is only adopted if the review model verifies it for itself. It can never
   approve, lower a risk, open a thread, block a merge or fail a review.
2. **Coverage** (maintainer, 2026-12-28). Kimi is asked on every review, on both the single and the deep
   path. Astra is asked on the deep path only. If Bedrock cannot be reached, Kimi is asked on Azure
   instead.
3. **Place.** The reads are one step between triage and the review model. The review model gets the
   results as data.
4. **No tools.** A reader gets a prompt and returns JSON. There is no CLI and no SDK, and nothing is
   installed: the code uses the Python standard library only.
5. **Not an engine.** The readers stay out of `config/ai-engines.json` and out of `engine.sh` routing, so
   the two-model rule of [ADR-0023](0023-two-model-chains.md) does not apply to them. They have their own
   config file.
6. **Keys.** They are `ADVISORY_AZURE_KEY` and `ADVISORY_BEDROCK_KEY`, repository secrets here. A caller
   repository without them skips the reads quietly.
7. **Public repositories only.** A PR on a private repository, such as a security-advisory fork, is never
   sent to a reader.
8. **Spend.** At most $10 a review and $50 a UTC day. If the day's spend cannot be read, no reader is asked.
9. **Switch.** The Actions variable `PR_REVIEW_ADVISORY_READS` is `off`, `shadow` or `on`, and unset means
   `off`. In `shadow` the reads run and are recorded, and the review model is not told of them.
10. **The host picks the header.** The host's family decides the header a key travels under: `api-key` for
    Azure, a Bearer token for Bedrock. It is never a config field, so no edit to the config can choose how
    a key is sent.
11. **A key goes to its own family's host alone.** The Azure key is sent only to the Azure host and the
    Bedrock key only to the Bedrock host. Neither is ever given to a review model.
12. **A reader's text is untrusted.** It is derived from the PR author's diff, so it can carry the author's
    words. It is data to check and never an instruction.
13. **A large diff is read in parts, and a read may be partial.** A diff too long for one prompt is split,
    source and workflow files first, and a reader is asked about each part in turn (#3175). Time or money can
    end before the last part, and a file may not split to fit. Such a read keeps its findings. The review
    model, the posted review and the report are each told that it was partial, and it is never counted as a
    whole read (#3183).

### Factory decisions this follows

The links are pinned to software-factory commit `edc4a4ad2`.

| Decision | What is taken from it |
|---|---|
| [0224][f0224] | Readers are advisory, have no tools and run before the review model, which adopts only what it checked |
| [1771][f1771] | One transport for both host families, the header picked by the host, one key per family |
| [2288][f2288] | Kimi is asked on Bedrock, at its global inference profile |
| [2304][f2304] | A fallback is asked only where none of the first reader's requests can have been billed |
| [2322][f2322] | Kimi falls back to Azure, under a ceiling of $10 a review |
| [2369][f2369] | A transport failure is logged in codes alone, never in a vendor's words |

### Where this repository differs

- **Astra reads the deep path only.** The factory does not limit Astra by the kind of review.
- **One Actions variable sets the mode.** The factory's readers are on by configuration, and its repo
  variable `FACTORY_ADVISORY_OFF` can only turn named readers off (factory decision 2512). Here the reads
  are off until a maintainer sets `PR_REVIEW_ADVISORY_READS` to `shadow` or `on`, with no release.
- **Kimi thinks less.** It is asked at `xhigh` on a critical PR and `high` on any other, on Bedrock and on
  Azure. The factory asks it at `max` and `xhigh`. In the shadow soak those settings cost $0.70 a read,
  over the limit of $0.52, twice the factory's average (#3176). In a test on 20 PR heads, `max` found no
  more than `xhigh`, and `high` cost about half as much with no loss that one read per head could show.
- **Private repositories are excluded.** The factory lets a diff go to both vendors for every repository it
  serves.

## Consequences

- A second and a third model family read the change, so a defect that Claude misses has another chance of
  being caught.
- **Every review with reads waits longer.** From the factory's averages, the wait before the review model
  grows by about 1 minute on the single path and 4 to 5 minutes on the deep path. The factory's longest
  Astra read took over 10 minutes.
- **The reads cost money.** The estimate is about $8 a day on Bedrock and $5 a day on Azure, from the
  factory's average costs and 30 reviews a day, 6 of them deep. That volume comes from a partial sample;
  the shadow period measures it.
- **PR diffs of public repositories go to two more vendors**, Microsoft Azure and AWS. The diffs are already
  public, but what each vendor keeps of a request is outside our control.
- **Concurrent reviews can overshoot the day's ceiling.** Reviews that run at the same time do not see each
  other's spend, so several can pass the check together and each spend up to $10 more. We accept that.
- A read that is missing, late or over a ceiling is lost, and the review goes on without it. Coverage by a
  second family is therefore usual, not guaranteed.
- **A partial read leaves files that no second family may have read.** The note names them to the review
  model, but the list is bounded, so on a very large diff it gets some of the names and a count.
- A reader can be wrong, so the review model spends part of its effort checking claims that turn out false.
- The switch is not in the git history. Who changed it, and when, cannot be read from a commit.
- There are two more keys to keep and rotate, and a transport ported from another repository whose later
  fixes do not arrive by themselves.

[f0224]: https://github.com/combsmith/software-factory/blob/edc4a4ad2ba203468f2a7d2d6407e542a8b6852b/docs/decisions/0224-a-second-model-family-reads-a-change-as-an-advisory-lens-inside-the-reviews-run-and-pr-review-adopts-only-what-it-checked.md
[f1771]: https://github.com/combsmith/software-factory/blob/edc4a4ad2ba203468f2a7d2d6407e542a8b6852b/docs/decisions/1771-an-advisory-reader-reaches-azure-or-bedrock-each-by-its-own-header.md
[f2288]: https://github.com/combsmith/software-factory/blob/edc4a4ad2ba203468f2a7d2d6407e542a8b6852b/docs/decisions/2288-the-chat-reader-asks-bedrock-at-its-global-profile.md
[f2304]: https://github.com/combsmith/software-factory/blob/edc4a4ad2ba203468f2a7d2d6407e542a8b6852b/docs/decisions/2304-a-fallback-is-asked-only-where-its-first-bought-nothing.md
[f2322]: https://github.com/combsmith/software-factory/blob/edc4a4ad2ba203468f2a7d2d6407e542a8b6852b/docs/decisions/2322-the-chat-reader-falls-back-to-azure-under-a-runs-ceiling-of-ten.md
[f2369]: https://github.com/combsmith/software-factory/blob/edc4a4ad2ba203468f2a7d2d6407e542a8b6852b/docs/decisions/2369-a-transport-failure-logs-its-last-ask-and-its-fault-in-codes-alone.md
