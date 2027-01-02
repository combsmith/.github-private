<!-- coderabbit-ai-generated:v1 -->

<!-- This is an auto-generated comment: summarize by coderabbit.ai -->
<!-- review_stack_entry_start -->

<a href="https://app.coderabbit.ai/change-stack/combsmith/prettypleaseprint-next/pull/6?scope=REDACTED&amp;cs_source=review_comment"><picture><source media="(prefers-color-scheme: dark)" srcset="https://storage.googleapis.com/coderabbit_public_assets/review-stack-buttons-v1/explain-change-dark.svg"><source media="(prefers-color-scheme: light)" srcset="https://storage.googleapis.com/coderabbit_public_assets/review-stack-buttons-v1/explain-change.svg"><img src="https://storage.googleapis.com/coderabbit_public_assets/review-stack-buttons-v1/explain-change.svg" alt="Explain Change →" height="32"></picture></a>

<!-- review_stack_entry_end -->
<picture><source media="(prefers-color-scheme: dark)" srcset="https://storage.googleapis.com/coderabbit_public_assets/review-finding-badges-v1/risk-v2/1-dark.svg"><img src="https://storage.googleapis.com/coderabbit_public_assets/review-finding-badges-v1/risk-v2/1.svg" width="300" alt="Minimal merge risk · Level 1 of 5"></picture>

<!-- final_review_risk_start -->
<!-- final_review_risk_label
**Merge Risk:** **Minimal** · up to `cbe13ea8fbaa1447e95ba720721f34bc98786c06`
-->
<!-- final_review_risk_coverage:{"sourceCommitId":"cbe13ea8fbaa1447e95ba720721f34bc98786c06","coveredCommitId":"cbe13ea8fbaa1447e95ba720721f34bc98786c06","kind":"reviewed","pathFiltersExcludedFiles":true} -->

Path filters excluded changed files. This rating applies only to the assessed changes.

[View Merge Risk details in Change Stack](https://app.coderabbit.ai/change-stack/combsmith/prettypleaseprint-next/pull/6/overview?scope=REDACTED)
<!-- final_review_risk_end -->
<!-- recent_review_status_start -->

No actionable comments were generated in the recent review.

<!-- recent_review_status_end -->
<!-- walkthrough_start -->

<details>
<summary><strong>Summary</strong></summary>
<dl>
<dd>
<br>

<!-- This is an auto-generated comment: release notes by coderabbit.ai -->

## Summary by CodeRabbit

* **Bug Fixes**
  * Updated web, email, and localization packages to address reported security advisories.
  * Six email-related advisories remain open and require a future major email-package update; this update does not resolve them.
  * No configuration changes or migration steps are required.

<!-- end of auto-generated comment: release notes by coderabbit.ai -->
The change updates `next` to 15.5.31, `next-intl` to 4.17.5, and `nodemailer` to 10.6.11. The changelog records the updates, associated advisories, and six nodemailer advisories not addressed until version 11.

**Changes: Dependency security updates**

|Layer / File(s)|Summary|
|:---|:---|
|**Update dependency versions** <br> `package.json`, `CHANGELOG.md`|`next`, `next-intl`, and `nodemailer` move to newer patch versions. The changelog lists associated advisories, notes six advisories that require nodemailer 11, and states that no configuration or migration is required.|

<!-- change_assessment_start -->


**Estimated code review effort:** 2 (Simple) | ~10 minutes

<!-- change_assessment_commit:"cbe13ea8fbaa1447e95ba720721f34bc98786c06" -->
<!-- change_assessment_priority:{"version":1,"urgency":"p2","manual":false} -->
**Change:** Other
<!-- change_assessment_end -->

</dd>
</dl>
</details>

<!-- walkthrough_end -->
<!-- pre_merge_checks_walkthrough_start -->

<details>
<summary><strong>Pre-merge checks: <sup><picture><img src="https://storage.googleapis.com/coderabbit_public_assets/pre-merge-checks-counter-passed-14-v2.svg" width="14" height="14" align="middle" alt="Passed" title="Passed"></picture></sup> 4</strong></summary>
<dl>
<dd>
<br>

| Check | Explanation |
| :- | :- |
| ![Passed](https://storage.googleapis.com/coderabbit_public_assets/pre-merge-checks-passed.svg)&nbsp;Title check | The title names the three packages being patched and the December advisories, which matches the changeset (next, nodemailer and next-intl bumps in package.json, lockfile and CHANGELOG.md). It is a sin… |
| ![Passed](https://storage.googleapis.com/coderabbit_public_assets/pre-merge-checks-passed.svg)&nbsp;Linked Issues check | Details from the previous assessment are unavailable. |
| ![Passed](https://storage.googleapis.com/coderabbit_public_assets/pre-merge-checks-passed.svg)&nbsp;Out of Scope Changes check | Details from the previous assessment are unavailable. |
| ![Passed](https://storage.googleapis.com/coderabbit_public_assets/pre-merge-checks-passed.svg)&nbsp;Description check | The description follows the repository template closely. It has the 'What changes, and why' section with the reasoning, a table of each bump, and the risk and rollback notes. The 'How it was verified'… |

<details>
<summary><strong>Full details: Title check</strong></summary>
<dl>
<dd>
<br>

**Explanation**

The title names the three packages being patched and the December advisories, which matches the changeset (next, nodemailer and next-intl bumps in package.json, lockfile and CHANGELOG.md). It is a single, specific sentence. It does not mention that six nodemailer advisories remain open until version 11, but that is a secondary detail.

</dd>
</dl>
</details>

<details>
<summary><strong>Full details: Description check</strong></summary>
<dl>
<dd>
<br>

**Explanation**

The description follows the repository template closely. It has the 'What changes, and why' section with the reasoning, a table of each bump, and the risk and rollback notes. The 'How it was verified' section lists the suites run and the checkbox items. It also has the reviewer push-back section. Checkboxes marked unchecked (five wizard test files on macOS, Docker image builds, real-provider mail, manual browser checks) are stated openly with reasons, so the gaps are known. The template asks for the verification suites; the author ran the 13 named suites and the typecheck. The description is mostly complete, so this check passes.

</dd>
</dl>
</details>

</dd>
</dl>
</details>

<!-- pre_merge_checks_walkthrough_end -->

<!-- autopilot:start -->
- [ ] <!-- {"checkboxId":"2708ad07-9f24-4260-9c11-7dc76a49f2e3"} --> <strong title="Keep fixing CodeRabbit findings and required CI, and resolving merge conflicts">Autofix</strong> · Keep fixing CodeRabbit findings and required CI, and resolving merge conflicts
<!-- autopilot:end -->
<!-- tips_start -->



<sub>[CodeRabbit](https://coderabbit.ai?utm_source=oss&utm_medium=github&utm_campaign=combsmith/prettypleaseprint-next&utm_content=6) reviews open-source projects for free.</sub>

<!-- tips_end -->
<!-- recent_review_start -->

<h6>
<details>
<summary><strong><picture><img src="https://storage.googleapis.com/coderabbit_public_assets/review-comment-icons-v1/info.svg" width="12" height="12" align="absmiddle" alt=""></picture> Recent review info</strong></summary>
<dl>
<dd>
<br>

<!-- review_info_content -->
<details>
<summary><strong><picture><source media="(prefers-color-scheme: dark)" srcset="https://storage.googleapis.com/coderabbit_public_assets/review-comment-icons-v1/cog-dark.svg"><img src="https://storage.googleapis.com/coderabbit_public_assets/review-comment-icons-v1/cog.svg" width="16" height="16" align="absmiddle" alt=""></picture> Run configuration</strong></summary>
<dl>
<dd>
<br>

- **Source mode**: Auto
- **Repository**: Unavailable
- **Branch**: Unavailable
- **File**: No configuration file from this repository applied
- **Commit**: Unavailable
- **Layers**: Organization UI
- **Review profile**: ASSERTIVE
- **Plan**: Advanced
- **Run ID**: `6e963eeb-120c-46ee-8ecc-83787cb138c8`

</dd>
</dl>
</details>

<details>
<summary><strong><picture><source media="(prefers-color-scheme: dark)" srcset="https://storage.googleapis.com/coderabbit_public_assets/review-comment-icons-v1/git-commit-horizontal-dark.svg"><img src="https://storage.googleapis.com/coderabbit_public_assets/review-comment-icons-v1/git-commit-horizontal.svg" width="16" height="16" align="absmiddle" alt=""></picture> Commits</strong></summary>
<dl>
<dd>
<br>

Reviewing files that changed from the base of the PR and between 25b739282ebdb9d99190725e38d175d1ed9d399a and cbe13ea8fbaa1447e95ba720721f34bc98786c06.

</dd>
</dl>
</details>

<details>
<summary><strong><picture><source media="(prefers-color-scheme: dark)" srcset="https://storage.googleapis.com/coderabbit_public_assets/review-comment-icons-v1/file-minus-corner-dark.svg"><img src="https://storage.googleapis.com/coderabbit_public_assets/review-comment-icons-v1/file-minus-corner.svg" width="16" height="16" align="absmiddle" alt=""></picture> Files ignored due to path filters: 1</strong></summary>
<dl>
<dd>
<br>

* `package-lock.json` is excluded by `!**/package-lock.json`

</dd>
</dl>
</details>

**Limit details:** You’ve used the included review currently available.

</dd>
</dl>
</details>
</h6>

<!-- recent_review_end -->