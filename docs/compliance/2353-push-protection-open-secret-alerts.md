# Compliance verification — `push-protection` / `open_secret_alerts` (#2353)

**Check:** `open_secret_alerts` (category `push-protection`, severity `error`)
**Issue:** [#2353](https://github.com/combsmith/.github-private/issues/2353)
**Author:** dev-lead / Claude Code
**Date:** 2026-12-06
**Outcome:** False positive, a test placeholder that was never a credential. Nothing to rotate. HEAD
is already clean. **One step remains for a maintainer:** close alert #17 with reason *used in tests*.

---

## 1. The finding

The weekly compliance audit reports one open secret-scanning alert. It asks for the leaked credential to
be rotated before the alert is resolved, following
[standards/push-protection.md#incident-response](https://github.com/combsmith/.github/blob/main/standards/push-protection.md#incident-response).

## 2. The alert (read 2026-12-06)

| Field | Value |
|-------|-------|
| Alert | [#17](https://github.com/combsmith/.github-private/security/secret-scanning/17) |
| Secret type | `google_api_key` (Google API Key) |
| Validity | `unknown` |
| Locations | 1: `tests/dev-lead/unit/test_gemini_tier_view.bats` line 289, commit `145b59ce` |
| Commit's branch | `dev-lead/issue-2041-20261009-1924` (PR #2150, squash-merged 2026-10-10) |
| On `main`? | No. `compare 145b59ce...main` shows the commit has diverged from `main` |

The flagged value is `AIza` followed by the run `0123456789abcdefghijklmnopqrstuvwxy`. It is a
sequential placeholder written for a redaction unit test of `_gq_redact_line` in
`scripts/lib/gemini-quota.sh`. Google never issued it, no account ever held it, and no system ever
used it.

## 3. Why the incident-response procedure does not apply

That procedure starts "when a secret is confirmed leaked". Here no secret leaked:

- **Steps 1–2 (rotate, revoke):** nothing to do. No provider ever issued this value.
- **Step 3 (private advisory), step 4 (access-log audit):** nothing to do. No credential exists, so no
  access is possible.
- **Step 5 (history removal):** not needed. The commit sits only on a merged PR branch, and the value
  is harmless.

Under the standard this is a false positive: a placeholder used in tests.

## 4. State of HEAD

The squash-merged test on `main` builds the fixture at runtime (`"AI""za0123456789$(printf '%025d' 0)"`).
The committed tree therefore holds no string that matches the 39-character Google-key pattern
`AIza[A-Za-z0-9_-]{35}`. The only `AIza…` text left in the tree is the redaction regexes themselves
(`scripts/lib/redact.sh`, `scripts/engine.sh`, `scripts/lib/gemini-quota.sh`) and short test
literals that the scanner does not flag. So no file change is needed, and none is made here.

## 5. Remaining action (maintainer)

Dismissing a security alert is a decision for a maintainer, so the agent left alert #17 unchanged. To
close the finding:

1. Open [alert #17](https://github.com/combsmith/.github-private/security/secret-scanning/17).
2. Choose **Close as → Used in tests**, with a comment such as
   "Sequential placeholder in a redaction unit test; never a real key. See docs/compliance/2353-push-protection-open-secret-alerts.md."

   Or use the API:

   ```bash
   gh api -X PATCH repos/combsmith/.github-private/secret-scanning/alerts/17 \
     -f state=resolved -f resolution=used_in_tests \
     -f resolution_comment="Sequential placeholder in a redaction unit test; never a real key (#2353)."
   ```

3. Close #2353. The next weekly audit will then see zero open alerts.
