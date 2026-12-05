# Bundled incubation templates

These are vendored copies of [`combsmith/incubator`](https://github.com/combsmith/incubator)'s
`ideas/_TEMPLATE/{brief,market-research,ost}.md`, copied from `main` at
`0f3a74d8df1de1122491c8d0de49662f84c0efac` (2026-12-05, #2698).

`gather-context.sh` hands them to Mary only when the target repo has **none** of
its own `ideas/_TEMPLATE/` files, and logs a `::notice::` naming the fallback.
A target that ships its own templates always gets them instead.

`tests/test_decision_brief.bats` checks these files byte-for-byte against
`tests/fixtures/decision-brief/template/` (the untouched incubator template). To
refresh them, copy the incubator's files over **both** copies in the same change.
