<!-- VARIABLES: ISSUE_NUMBER, CHECKPOINT_BRANCH, CHECKPOINT_SHA -->

---

## You are resuming earlier work — read this before Phase 1

An earlier pass on issue #${ISSUE_NUMBER} ran out of time. The work it had produced is **already in this workspace** as staged, uncommitted changes, taken from `${CHECKPOINT_BRANCH}` (commit `${CHECKPOINT_SHA}`) and merged with the current target branch.

**That work is partial and unreviewed. Nothing about it counts as done.** No test result, checklist or claim from the earlier pass carries over.

Do this in place of starting from nothing:

1. Run `git diff --cached` and read every change before you write any code.
2. Go through the issue's acceptance criteria one at a time. For each, decide from the code whether it is met, partly met or missing. The issue's comments may be newer than the saved work; where they differ, the comments win.
3. In the Phase 1 plan, say that this pass resumes `${CHECKPOINT_BRANCH}`, and list only what is missing or wrong.
4. Keep what is correct, fix what is not, and finish what is missing. Remove anything the issue did not ask for. Do not rewrite correct work.
5. In Phase 2, write failing tests only for behaviour that is still missing. For behaviour that is already present, check that a test covers it.
6. Phases 4 and 5 apply in full to **all** the changes, the earlier ones included.

If every criterion is already met, verify that as in Phases 4 and 5 and finish. You do not need to change anything: the automation commits the staged work. Post the Phase 1 plan all the same, saying that you checked each criterion; without a note from you the PR will not close the issue. Do not run `git reset`, `git stash` or `git checkout -- <path>` across the workspace: that discards the saved work.
