#!/usr/bin/env bats
# Unit tests for the decision-brief stage tooling (scripts/decision-brief/):
# the slug derivation, the discussion→dispatch bridge, the provenance +
# structure validator, the PR opener and the Ripe-from-queue sweep. gh is
# mocked everywhere — no network. Fixtures: tests/fixtures/decision-brief/.
#
# Run with: bats tests/test_decision_brief.bats

bats_require_minimum_version 1.5.0

ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
DB_DIR="$ROOT/scripts/decision-brief"
FIX="$ROOT/tests/fixtures/decision-brief"

setup() {
  TMP="$(mktemp -d)"
  MOCK_BIN="$TMP/bin"
  mkdir -p "$MOCK_BIN"
  GH_LOG="$TMP/gh.log"
  export GH_LOG
  export PATH="$MOCK_BIN:$PATH"
  export GH_TOKEN="pat"
  unset DRY_RUN DRY_RUN_LOG TARGET_REPO WORKFLOW_FILE GITHUB_REF
}

teardown() { rm -rf "$TMP"; }

# mock_gh <script-body> — install a gh stub that logs every invocation.
mock_gh() {
  { printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$GH_LOG"\n'; printf '%s\n' "$1"; } >"$MOCK_BIN/gh"
  chmod +x "$MOCK_BIN/gh"
}

copy_good() { cp -R "$FIX/good" "$TMP/pkg"; echo "$TMP/pkg"; }

validate() { run bash "$DB_DIR/validate-package.sh" "$@"; }

# ── slug ──────────────────────────────────────────────────────────────────────

@test "slug: ideation title with emoji and em-dash pitch → the Name, CamelCase split" {
  source "$DB_DIR/lib/slug.sh"
  [ "$(db_slug_from_title '💡 DemandRadar — multi-source demand-discovery engine')" = "demand-radar" ]
  [ "$(db_slug_from_title 'ContentTwin')" = "content-twin" ]
  [ "$(db_slug_from_title '💡 A2AProbe — conformance suite')" = "a2a-probe" ]
  [ "$(db_slug_from_title '💡 MCPServerCard — metadata generator')" = "mcp-server-card" ]
}

@test "slug: plain titles are kebab-cased, squeezed and capped at 48 chars on a word boundary" {
  source "$DB_DIR/lib/slug.sh"
  [ "$(db_slug_from_title 'Wire the decision-brief agent stage (Mary → brief.md at Ripe)')" = "wire-the-decision-brief-agent-stage-mary-brief" ]
  [ "$(db_slug_from_title '  Foo__bar!!  baz ')" = "foo-bar-baz" ]
  s="$(db_slug_from_title 'aaaaaaaaaa bbbbbbbbbb cccccccccc dddddddddd eeeeeeeeee ffffffffff')"
  [ "${#s}" -le 48 ]
  db_slug_is_valid "$s"
}

@test "slug: a short label prefix ('Idea: X', 'RFC: X') is dropped so ideas do not collapse to one slug" {
  source "$DB_DIR/lib/slug.sh"
  [ "$(db_slug_from_title 'Idea: WidgetLint')" = "widget-lint" ]
  [ "$(db_slug_from_title 'Idea: DemandRadar')" = "demand-radar" ]
  [ "$(db_slug_from_title 'RFC: Agent passports for CI')" = "agent-passports-for-ci" ]
  # A long clause before the colon is a title, not a label: the subtitle rule applies.
  [ "$(db_slug_from_title 'Widget manifests keep breaking production: a lint')" = "widget-manifests-keep-breaking-production" ]
}

@test "slug: the same title always yields the same slug (stable folder, stable branch)" {
  source "$DB_DIR/lib/slug.sh"
  [ "$(db_slug_from_title '💡 WidgetLint — a lint')" = "$(db_slug_from_title '💡 WidgetLint — a different pitch')" ]
}

@test "slug: validity rejects empty, uppercase, the _TEMPLATE folder and stray hyphens" {
  source "$DB_DIR/lib/slug.sh"
  db_slug_is_valid "widget-lint"
  run ! db_slug_is_valid ""
  run ! db_slug_is_valid "Widget-Lint"
  run ! db_slug_is_valid "_TEMPLATE"
  run ! db_slug_is_valid "-leading"
  run ! db_slug_is_valid "double--hyphen"
}

# ── redispatch bridge ─────────────────────────────────────────────────────────

@test "redispatch: re-dispatches decision-brief.yml with discussion, target_repo and dry_run=false" {
  mock_gh 'exit 0'
  REPO="combsmith/.github-private" DISCUSSION_NUMBER=572 run bash "$DB_DIR/redispatch.sh"
  [ "$status" -eq 0 ]
  grep -qF "workflow run decision-brief.yml" "$GH_LOG"
  grep -qF -- "--repo combsmith/.github-private" "$GH_LOG"
  grep -qF -- "-f discussion=572" "$GH_LOG"
  grep -qF -- "-f target_repo=combsmith/.github-private" "$GH_LOG"
  grep -qF -- "-f dry_run=false" "$GH_LOG"
  # Only inputs decision-brief.yml declares: gh rejects an undeclared input.
  ! grep -qE -- "-f (force_replan|reconcile)=" "$GH_LOG" || false
}

@test "redispatch: honors TARGET_REPO (fleet host) and DRY_RUN" {
  mock_gh 'exit 0'
  REPO="combsmith/.github-private" TARGET_REPO="acme/widgets" DISCUSSION_NUMBER=7 DRY_RUN=true \
    run bash "$DB_DIR/redispatch.sh"
  [ "$status" -eq 0 ]
  grep -qF -- "-f target_repo=acme/widgets" "$GH_LOG"
  grep -qF -- "-f dry_run=true" "$GH_LOG"
}

@test "redispatch: rejects a non-numeric discussion and a malformed target repo without dispatching" {
  mock_gh 'exit 0'
  REPO="combsmith/.github-private" DISCUSSION_NUMBER="572; rm -rf /" run bash "$DB_DIR/redispatch.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"positive integer"* ]]
  [ ! -s "$GH_LOG" ]
  REPO="combsmith/.github-private" TARGET_REPO="acme/widgets;x" DISCUSSION_NUMBER=5 run bash "$DB_DIR/redispatch.sh"
  [ "$status" -ne 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "redispatch: passes --ref for a branch GITHUB_REF, not for a PR merge ref" {
  mock_gh 'exit 0'
  REPO=r/r DISCUSSION_NUMBER=1 GITHUB_REF=refs/heads/feature run bash "$DB_DIR/redispatch.sh"
  grep -qF -- "--ref refs/heads/feature" "$GH_LOG"
  : >"$GH_LOG"
  REPO=r/r DISCUSSION_NUMBER=1 GITHUB_REF=refs/pull/9/merge run bash "$DB_DIR/redispatch.sh"
  ! grep -qF -- "--ref" "$GH_LOG" || false
}

# ── validate-package: structure ───────────────────────────────────────────────

@test "validate: the good package passes every check" {
  pkg="$(copy_good)"
  validate "$pkg" --slug widget-lint --discussion 413
  [ "$status" -eq 0 ]
  ! grep -q '^FAIL' <<<"$output" || false
}

@test "validate: the untouched incubator _TEMPLATE fails (draft status, placeholders, empty rows)" {
  validate "$FIX/template"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|brief.md|frontmatter|status=.draft' <<<"$output"
  grep -q 'FAIL|brief.md|placeholders' <<<"$output"
  grep -q 'FAIL|market-research.md|placeholders' <<<"$output"
}

@test "validate: a missing file and a missing required section are reported" {
  pkg="$(copy_good)"; rm "$pkg/ost.md"
  sed -i.bak 's/^## 6\. Riskiest assumptions.*/## 6. Things/' "$pkg/brief.md"
  validate "$pkg"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|ost.md|present|missing' <<<"$output"
  grep -q 'FAIL|brief.md|sections|missing section(s): Riskiest assumption' <<<"$output"
}

@test "validate: honours extra required_sections from a package-spec.json" {
  pkg="$(copy_good)"
  printf '{"required_artifacts":[{"file":"brief.md","required_sections":["Problem","Budget envelope"]}]}' >"$TMP/spec.json"
  validate "$pkg" --spec "$TMP/spec.json"
  [ "$status" -ne 0 ]
  grep -q 'missing section(s): Budget envelope' <<<"$output"
}

@test "validate: the score must be a RICE/ICE line with its arithmetic AND a stated Confidence" {
  pkg="$(copy_good)"
  sed -i.bak 's/ICE = 3 × 2 × 4 = 24 \/ 125/we think it is worth doing/' "$pkg/brief.md"
  validate "$pkg"
  grep -q 'FAIL|brief.md|score|no RICE/ICE score line' <<<"$output"
  pkg2="$TMP/pkg2"; cp -R "$FIX/good" "$pkg2"
  sed -i.bak 's/Confidence = 2\/5 (thread evidence, no measured rate)/Conf. 2/' "$pkg2/brief.md"
  validate "$pkg2"
  grep -q 'FAIL|brief.md|score|.*Confidence' <<<"$output"
  # A bare result with no factor arithmetic is not auditable.
  pkg3="$TMP/pkg3"; cp -R "$FIX/good" "$pkg3"
  sed -i.bak 's/ICE = 3 × 2 × 4 = 24 \/ 125/ICE = 24 (Confidence: low)/' "$pkg3/brief.md"
  validate "$pkg3"
  grep -q 'FAIL|brief.md|score|.*factor arithmetic' <<<"$output"
  # ASCII operators and RICE with a divisor pass.
  pkg4="$TMP/pkg4"; cp -R "$FIX/good" "$pkg4"
  sed -i.bak 's#ICE = 3 × 2 × 4 = 24 / 125#RICE = (200 * 3 * 2) / 4 = 300#' "$pkg4/brief.md"
  validate "$pkg4"
  [ "$status" -eq 0 ]
}

@test "validate: the riskiest-assumptions table needs a Cheapest-test column and one full row" {
  pkg="$(copy_good)"
  sed -i.bak 's/^| 1 | The three incidents.*$/| 1 | | | | |/' "$pkg/brief.md"
  validate "$pkg"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|brief.md|assumptions|.*no fully-filled row' <<<"$output"
  # Four filled cells with an EMPTY Cheapest-test cell is not a full row.
  pkg3="$TMP/pkg3"; cp -R "$FIX/good" "$pkg3"
  sed -i.bak 's/^| 1 | The three incidents.*$/| 1 | The incidents were shape errors | the lint prevents nothing | | — |/' "$pkg3/brief.md"
  validate "$pkg3"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|brief.md|assumptions|.*Cheapest test' <<<"$output"
  pkg2="$TMP/pkg2"; cp -R "$FIX/good" "$pkg2"
  sed -i.bak 's/Cheapest test/Next step/' "$pkg2/brief.md"
  validate "$pkg2"
  grep -q "FAIL|brief.md|assumptions|.*no 'Cheapest test' column" <<<"$output"
}

@test "validate: the recommendation must state exactly one BOLD position and name the idea:approved gate" {
  pkg="$(copy_good)"
  # "go" / "park" in plain prose is not a position.
  sed -i.bak 's/\*\*Recommendation: go\*\*/We could go ahead or park this/; s/say no if/say maybe if/' "$pkg/brief.md"
  validate "$pkg"
  grep -q 'FAIL|brief.md|decision|.*exactly one bold position' <<<"$output"
  # Two bold positions is not a decision either.
  pkg4="$TMP/pkg4"; cp -R "$FIX/good" "$pkg4"
  sed -i.bak 's/\*\*Recommendation: go\*\*/**go** now, or **park** —/' "$pkg4/brief.md"
  validate "$pkg4"
  grep -q 'FAIL|brief.md|decision|.*exactly one bold position' <<<"$output"
  # The bare bold form passes.
  pkg5="$TMP/pkg5"; cp -R "$FIX/good" "$pkg5"
  sed -i.bak 's/\*\*Recommendation: go\*\*/**park**/' "$pkg5/brief.md"
  validate "$pkg5"
  [ "$status" -eq 0 ]
  # A position or the gate hidden in an HTML comment does not count.
  pkg6="$TMP/pkg6"; cp -R "$FIX/good" "$pkg6"
  sed -i.bak 's/\*\*Recommendation: go\*\*/<!-- **go** idea:approved --> We will see/; s/`idea:approved`/the label/' "$pkg6/brief.md"
  validate "$pkg6"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|brief.md|decision' <<<"$output"
  pkg2="$TMP/pkg2"; cp -R "$FIX/good" "$pkg2"
  sed -i.bak 's/`idea:approved`/the label/' "$pkg2/brief.md"
  validate "$pkg2"
  grep -q 'FAIL|brief.md|decision|.*idea:approved' <<<"$output"
}

@test "validate: identity — slug line, source-discussion link and the links to the other artifacts" {
  pkg="$(copy_good)"
  validate "$pkg" --slug other-slug --discussion 999
  [ "$status" -ne 0 ]
  grep -q 'FAIL|brief.md|identity|does not carry' <<<"$output"
  grep -q 'FAIL|brief.md|identity|Source Discussion link to /discussions/999 missing' <<<"$output"
  pkg2="$TMP/pkg2"; cp -R "$FIX/good" "$pkg2"
  sed -i.bak 's/See `ost.md`\./See the tree./' "$pkg2/brief.md"
  validate "$pkg2"
  grep -q 'FAIL|brief.md|links' <<<"$output"
}

@test "validate: ost.md must carry a mermaid block; brief.md must be status final" {
  pkg="$(copy_good)"
  sed -i.bak 's/^```mermaid$/```text/' "$pkg/ost.md"
  sed -i.bak 's/^status: final$/status: draft/' "$pkg/brief.md"
  validate "$pkg"
  grep -q 'FAIL|ost.md|mermaid' <<<"$output"
  grep -q "FAIL|brief.md|frontmatter|status='draft'" <<<"$output"
}

# ── validate-package: provenance guard (#1160) ────────────────────────────────

@test "provenance: an unsourced market figure in market-research.md fails the package" {
  pkg="$(copy_good)"
  printf '\nThe addressable market is $2.4B and growing 30%% a year.\n' >>"$pkg/market-research.md"
  # Appended after Sources — move it into Market signal instead.
  sed -i.bak '/^## Market signal$/a\
The addressable market is $2.4B and growing 30% a year.
' "$pkg/market-research.md"
  validate "$pkg"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|market-research.md|provenance|.*2.4B' <<<"$output"
}

@test "provenance: the scan follows nested sub-headings inside a section" {
  pkg="$(copy_good)"
  sed -i.bak '/^## Market signal$/a\
### Market size\
The segment is worth $2.4B a year.
' "$pkg/market-research.md"
  validate "$pkg"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|market-research.md|provenance|.*2.4B' <<<"$output"
  pkg2="$TMP/pkg2"; cp -R "$FIX/good" "$pkg2"
  sed -i.bak '/^## 3\. Market & competitive context$/a\
### Sizing\
Roughly 10,000 companies publish manifests.
' "$pkg2/brief.md"
  validate "$pkg2"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|brief.md|provenance|.*10,000 companies' <<<"$output"
}

@test "provenance: a dangling [^n] footnote is not a source; compact units (2.4bn, 300k) are claims" {
  pkg="$(copy_good)"
  sed -i.bak '/^## Market signal$/a\
The category did 2.4bn in revenue last year [^9].
' "$pkg/market-research.md"
  validate "$pkg"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|market-research.md|provenance|.*2.4bn' <<<"$output"
  # Define the footnote with a URL and it passes.
  printf '[^9]: https://example.com/category-report\n' >>"$pkg/market-research.md"
  validate "$pkg"
  [ "$status" -eq 0 ]
  # A footnote defined WITHOUT a URL still does not count.
  pkg2="$TMP/pkg2"; cp -R "$FIX/good" "$pkg2"
  sed -i.bak '/^## Market signal$/a\
About 300k teams use a scheduler [^8].
' "$pkg2/market-research.md"
  printf '[^8]: internal estimate\n' >>"$pkg2/market-research.md"
  validate "$pkg2"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|market-research.md|provenance|.*300k' <<<"$output"
}

@test "provenance: §4–§8 of the brief and the OST node labels are scanned too" {
  pkg="$(copy_good)"
  sed -i.bak 's/^  - Impact = 3\/5, Confidence/  - Reach = 5,000 developers per quarter\
  - Impact = 3\/5, Confidence/' "$pkg/brief.md"
  validate "$pkg"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|brief.md|provenance|.*5,000 developers' <<<"$output"
  pkg2="$TMP/pkg2"; cp -R "$FIX/good" "$pkg2"
  sed -i.bak 's/Outcome: manifest incidents per quarter → 0/Outcome: 40% of the $1.2B market/' "$pkg2/ost.md"
  validate "$pkg2"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|ost.md|provenance' <<<"$output"
}

@test "provenance: the whole brief body is scanned, whatever the target template names its sections" {
  pkg="$(copy_good)"
  sed -i.bak '/^## 8\. Open questions$/i\
## Proposed solution\
Ship it to the 5,000 developers in the org.\

' "$pkg/brief.md"
  validate "$pkg"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|brief.md|provenance|.*5,000 developers' <<<"$output"
}

@test "provenance: an unsourced figure in brief.md Problem / Market sections fails; §5 arithmetic does not" {
  pkg="$(copy_good)"
  sed -i.bak '/^## 1\. Problem$/a\
About 40% of maintainers hit this every month.
' "$pkg/brief.md"
  validate "$pkg"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|brief.md|provenance|.*40%' <<<"$output"
  # The ICE arithmetic in §5 (3 × 2 × 4 = 24 / 125) is not a market claim.
  ! grep -q 'FAIL|brief.md|provenance|.*24 / 125' <<<"$output" || false
}

@test "provenance: a figure with a URL, a [^n] footnote, [ASSUMPTION] or 'unknown — needs discovery' passes" {
  pkg="$(copy_good)"
  sed -i.bak '/^## Market signal$/a\
Buffer lists 140k customers (https://buffer.com/about).\
Hootsuite claims 18 million users [^2].\
[ASSUMPTION] roughly 500 small orgs in the first segment — not confirmed in the thread.\
Willingness to pay per seat: unknown — needs discovery.
' "$pkg/market-research.md"
  printf '[^2]: https://www.hootsuite.com/about\n' >>"$pkg/market-research.md"
  validate "$pkg"
  [ "$status" -eq 0 ]
}

@test "provenance: market-research.md needs a Sources section with a URL or the no-sources sentence" {
  pkg="$(copy_good)"
  sed -i.bak 's/^## Sources$/## Appendix/' "$pkg/market-research.md"
  validate "$pkg"
  grep -q 'FAIL|market-research.md|sources|no' <<<"$output"
  pkg2="$TMP/pkg2"; cp -R "$FIX/good" "$pkg2"
  sed -i.bak 's#^\[\^1\]: https://www.npmjs.com/package/ajv$#none#; s/ \[\^1\]\./ (unknown — needs discovery)./' "$pkg2/market-research.md"
  validate "$pkg2"
  grep -q 'FAIL|market-research.md|sources|Sources lists no URL' <<<"$output"
  pkg3="$TMP/pkg3"; cp -R "$FIX/good" "$pkg3"
  sed -i.bak 's#^\[\^1\]: https://www.npmjs.com/package/ajv$#No external sources were consulted — every market claim above is marked unknown — needs discovery.#; s/ \[\^1\]\./ (unknown — needs discovery)./' "$pkg3/market-research.md"
  validate "$pkg3"
  [ "$status" -eq 0 ]
}

@test "provenance: only the EXACT '## Sources' heading is the source list; 'Sources of demand' is scanned" {
  pkg="$(copy_good)"
  sed -i.bak 's/^## Sources$/## Sources of demand\
Roughly 40% of SMBs want this.\
\
## Sources/' "$pkg/market-research.md"
  validate "$pkg"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|market-research.md|provenance|.*40%' <<<"$output"
  # Only "Sources of demand", no real Sources section → the sources check fails too.
  pkg2="$TMP/pkg2"; cp -R "$FIX/good" "$pkg2"
  sed -i.bak 's/^## Sources$/## Sources of demand/; s/^Roughly.*//' "$pkg2/market-research.md"
  validate "$pkg2"
  grep -q "FAIL|market-research.md|sources|no '## Sources' section" <<<"$output"
}

@test "provenance: a quantified claim written in a heading is scanned too" {
  pkg="$(copy_good)"
  sed -i.bak 's/^## The gap \/ wedge$/## The gap: a $20B market opportunity/' "$pkg/market-research.md"
  validate "$pkg"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|market-research.md|provenance|.*20B' <<<"$output"
  pkg2="$TMP/pkg2"; cp -R "$FIX/good" "$pkg2"
  sed -i.bak 's/^## 1\. Problem$/## 1. Problem — 10,000 companies affected/' "$pkg2/brief.md"
  validate "$pkg2"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|brief.md|provenance|.*10,000 companies' <<<"$output"
}

@test "provenance: a URL or footnote definition hidden in an HTML comment is not a source" {
  pkg="$(copy_good)"
  sed -i.bak '/^## Market signal$/a\
TAM is $20B <!-- https://example.com/report -->.\
About 300k teams use one [^7]. <!-- [^7]: https://example.com/x -->
' "$pkg/market-research.md"
  validate "$pkg"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|market-research.md|provenance|.*20B' <<<"$output"
  # and a claim that is itself commented out is not reported
  pkg2="$TMP/pkg2"; cp -R "$FIX/good" "$pkg2"
  sed -i.bak '/^## Market signal$/a\
<!-- draft: the market is $9B -->
' "$pkg2/market-research.md"
  validate "$pkg2"
  [ "$status" -eq 0 ]
}

@test "validate: an unclosed frontmatter block is not frontmatter — its values are rejected and its text is scanned" {
  pkg="$(copy_good)"
  # Remove the closing delimiter and bury an unsourced figure right after it.
  python3 - "$pkg/brief.md" <<'PY2'
import sys, pathlib
p = pathlib.Path(sys.argv[1]); t = p.read_text().split("\n")
assert t[0] == "---" and t[3] == "---"
t[3] = "The market is $20B."
p.write_text("\n".join(t))
PY2
  validate "$pkg"
  [ "$status" -ne 0 ]
  grep -q "FAIL|brief.md|frontmatter|artifact='none'" <<<"$output"
  grep -q 'FAIL|brief.md|provenance|.*20B' <<<"$output"
}

@test "validate: an empty mermaid block is a missing OST" {
  pkg="$(copy_good)"
  python3 - "$pkg/ost.md" <<'PY2'
import sys, pathlib, re
p = pathlib.Path(sys.argv[1]); t = p.read_text()
p.write_text(re.sub(r"```mermaid\n.*?```", "```mermaid\n```", t, flags=re.S))
PY2
  validate "$pkg"
  [ "$status" -ne 0 ]
  grep -q 'FAIL|ost.md|mermaid|.*edge' <<<"$output"
}

@test "provenance: lines inside the Sources section and fenced code are not scanned" {
  pkg="$(copy_good)"
  printf '%s\n' '[^3]: https://example.com/report — "$5B market, 20% CAGR"' >>"$pkg/market-research.md"
  sed -i.bak '/^## Risks & unknowns$/a\
```\
$9B figure inside a code fence is not a claim\
```
' "$pkg/market-research.md"
  validate "$pkg"
  [ "$status" -eq 0 ]
}

# ── open-pr ───────────────────────────────────────────────────────────────────

@test "open-pr (DRY_RUN): logs the intended PR with the files under ideas/<slug>/ and the back-link, touches nothing" {
  pkg="$(copy_good)"
  mock_gh 'echo "gh must not be called in dry-run" >&2; exit 99'
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" \
    DISCUSSION_NUMBER=413 DISCUSSION_NODE_ID="D_x" IDEA_TITLE="WidgetLint" GIT_USER_NAME=tester \
    run bash "$DB_DIR/open-pr.sh"
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
  [ "$(jq -r 'select(.op=="open_pr") | .branch' "$TMP/dry.jsonl")" = "incubate/widget-lint" ]
  [ "$(jq -r 'select(.op=="open_pr") | .files | join(",")' "$TMP/dry.jsonl")" = "ideas/widget-lint/brief.md,ideas/widget-lint/market-research.md,ideas/widget-lint/ost.md" ]
  [ "$(jq -r 'select(.op=="open_pr") | .author' "$TMP/dry.jsonl")" = "tester" ]
  grep -q '"op":"discussion_comment"' "$TMP/dry.jsonl"
}

@test "open-pr (#2830): a secret in the model-written status summary is redacted in the PR body" {
  # The fake token is the shape redact_secrets matches; it is not a credential.
  pkg="$(copy_good)"
  jq -n '{recommendation:"go (key sk-ant-FAKEFAKEFAKEFAKEFAKEFAKE-0000)", score:7, status:"ready",
          assumptions:["the log showed ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE1234"], open_questions:[], sources:[]}' >"$TMP/status.json"
  mock_gh 'echo "gh must not be called in dry-run" >&2; exit 99'
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" \
    DISCUSSION_NUMBER=413 IDEA_TITLE="WidgetLint" GIT_USER_NAME=tester STATUS_PATH="$TMP/status.json" \
    run bash "$DB_DIR/open-pr.sh"
  [ "$status" -eq 0 ]
  body="$(jq -r 'select(.op=="open_pr") | .body' "$TMP/dry.jsonl")"
  [[ "$body" == *"**Recommendation:** go (key ***REDACTED-API-KEY***)"* ]]
  [[ "$body" == *"- the log showed ***REDACTED-GH-TOKEN***"* ]]
  run grep -cE 'sk-ant-FAKE|ghp_FAKE' "$TMP/dry.jsonl"
  [ "$output" = "0" ]
}

@test "open-pr: rejects a bad slug and a package without brief.md before any call" {
  mock_gh 'exit 0'
  pkg="$(copy_good)"
  REPO=a/b SLUG="Bad_Slug" PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=1 run bash "$DB_DIR/open-pr.sh"
  [ "$status" -ne 0 ]; [ ! -s "$GH_LOG" ]
  rm "$pkg/brief.md"
  REPO=a/b SLUG="ok" PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=1 run bash "$DB_DIR/open-pr.sh"
  [ "$status" -ne 0 ]; [[ "$output" == *"no brief.md"* ]]; [ ! -s "$GH_LOG" ]
}

# A gh stub for the live path: Git Data API + pr list/create + graphql, keyed on
# the call shape. BRANCH_EXISTS / PR_EXISTS switch the idempotent branches.
mock_gh_live() {
  mock_gh '
case "$*" in
  "api repos/acme/widgets --jq .default_branch") echo main ;;
  "api repos/acme/widgets/git/ref/heads/main --jq .object.sha") echo ba5e000000000000000000000000000000000000 ;;
  "api repos/acme/widgets/git/ref/heads/incubate/widget-lint --jq .object.sha")
     # Real gh prints the error BODY to stdout and the HTTP line to stderr.
     if [ "${BRANCH_EXISTS:-0}" = 1 ]; then echo 4ead111111111111111111111111111111111111;
     elif [ "${BRANCH_REF_MODE:-absent}" = outage ]; then echo "{\"message\":\"Server Error\"}"; echo "gh: HTTP 503" >&2; exit 1;
     elif [ "${BRANCH_REF_MODE:-absent}" = notfound503 ]; then echo "{\"message\":\"Not Found\"}"; echo "gh: Not Found (HTTP 503)" >&2; exit 1;
     else echo "{\"message\":\"Not Found\",\"status\":\"404\"}"; echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi ;;
  *"contents/ideas/widget-lint/brief.md?ref=incubate/widget-lint"*)
     case "${BRANCH_BRIEF_MODE:-ok}" in
       ok) printf "%s" "${BRANCH_BRIEF:-# brief for https://github.com/acme/widgets/discussions/413}" | base64 | tr -d "\n" ;;
       absent) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
       outage) echo "gh: HTTP 503" >&2; exit 1 ;;
     esac ;;
  api\ repos/acme/widgets/git/commits/*) echo tree222 ;;
  "api repos/acme/widgets/git/blobs -X POST --input - --jq .sha") cat >>"$GH_LOG.blobs"; echo blob333 ;;
  "api repos/acme/widgets/git/trees -X POST --input - --jq .sha") cat >>"$GH_LOG.tree"; echo tree444 ;;
  "api repos/acme/widgets/git/commits -X POST --input - --jq .sha") cat >>"$GH_LOG.commit"; echo commit555 ;;
  *"pr list --repo acme/widgets --head incubate/widget-lint"*) if [ "${PR_EXISTS:-0}" = 1 ]; then echo "https://github.com/acme/widgets/pull/9"; fi ;;
  *"pr create"*) for a in "$@"; do [ -n "$prev_body" ] && cp "$a" "$GH_LOG.body" && break; [ "$a" = "--body-file" ] && prev_body=1; done; echo "https://github.com/acme/widgets/pull/10" ;;
  *) : ;;
esac
exit 0'
}

@test "open-pr (live, new branch): blobs → tree → commit (persona author) → new ref → PR with label → discussion back-link" {
  pkg="$(copy_good)"
  mock_gh_live
  REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=413 \
    DISCUSSION_NODE_ID="D_x" IDEA_TITLE="WidgetLint" GIT_USER_NAME="don-petry" GITHUB_OUTPUT="$TMP/out" \
    run bash "$DB_DIR/open-pr.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'git/blobs -X POST' "$GH_LOG")" -eq 3 ]
  grep -q '"base_tree":"tree222"' "$GH_LOG.tree"
  grep -q '"path":"ideas/widget-lint/brief.md"' "$GH_LOG.tree"
  grep -q '"parents":\["ba5e000000000000000000000000000000000000"\]' "$GH_LOG.commit"
  grep -q '"author":{"name":"don-petry","email":"don-petry@users.noreply.github.com"}' "$GH_LOG.commit"
  grep -qF 'api repos/acme/widgets/git/refs -X POST -f ref=refs/heads/incubate/widget-lint -f sha=commit555' "$GH_LOG"
  grep -q 'pr create --repo acme/widgets --base main --head incubate/widget-lint' "$GH_LOG"
  # The PR body lists every file under its full path, one per line.
  [ "$(grep -c '^- `ideas/widget-lint/' "$GH_LOG.body")" -eq 3 ]
  grep -qx -- '- `ideas/widget-lint/market-research.md`' "$GH_LOG.body"
  grep -qx -- '- `ideas/widget-lint/ost.md`' "$GH_LOG.body"
  grep -q -- '--label decision-brief' "$GH_LOG"
  grep -q 'addDiscussionComment' "$GH_LOG"
  grep -q 'pr_url=https://github.com/acme/widgets/pull/10' "$TMP/out"
  ! grep -qF '.github-private' "$GH_LOG" || false
}

@test "open-pr (#2830, #2953 review): a secret in a package file is redacted before the file is committed" {
  # The fake token is the shape redact_secrets matches; it is not a credential.
  # The PEM block is assembled from pieces so no literal key header is committed.
  pkg="$(copy_good)"
  local dashes="-----"
  printf '\nThe scraper log printed ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE1234 once.\n' >>"$pkg/brief.md"
  printf '\n%sBEGIN RSA PRIVATE KEY%s\nFAKEKEYBODYLINE01\n%sEND RSA PRIVATE KEY%s\nafter the key\n' \
    "$dashes" "$dashes" "$dashes" "$dashes" >>"$pkg/market-research.md"
  mock_gh_live
  REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=413 \
    IDEA_TITLE="WidgetLint" GIT_USER_NAME="don-petry" run bash "$DB_DIR/open-pr.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'git/blobs -X POST' "$GH_LOG")" -eq 3 ]
  jq -se 'map(.content) | join("\n") | contains("The scraper log printed ***REDACTED-GH-TOKEN*** once.")' "$GH_LOG.blobs" >/dev/null
  jq -se 'map(.content) | join("\n") | contains("***REDACTED-PRIVATE-KEY***\nafter the key")' "$GH_LOG.blobs" >/dev/null
  ! grep -qF 'ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE1234' "$GH_LOG.blobs" || false
  ! grep -qF 'FAKEKEYBODYLINE01' "$GH_LOG.blobs" || false
  ! grep -qF 'PRIVATE KEY-----' "$GH_LOG.blobs" || false
  # The package itself is left as it was.
  grep -qF 'ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE1234' "$pkg/brief.md"
}

@test "open-pr (#2953 review): a footerless key header that would cut a file short stops the landing before any write" {
  # Redaction drops everything after a key header with no footer (fail closed).
  # Committing that would land a truncated brief, so open-pr.sh refuses instead,
  # in a dry run too. Assembled from pieces so no literal key header is committed.
  pkg="$(copy_good)"
  local dashes="-----" body
  body="$(cat "$pkg/brief.md")"
  { printf '%sBEGIN RSA PRIVATE KEY%s\n' "$dashes" "$dashes"; printf '%s\n' "$body"; } >"$pkg/brief.md"
  mock_gh_live
  REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=413 \
    IDEA_TITLE="WidgetLint" GIT_USER_NAME="don-petry" run bash "$DB_DIR/open-pr.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"brief.md"*"private-key header with no footer"* ]]
  ! grep -qE 'git/blobs|git/refs|pr create' "$GH_LOG" || false
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" \
    DISCUSSION_NUMBER=413 IDEA_TITLE="WidgetLint" GIT_USER_NAME=tester run bash "$DB_DIR/open-pr.sh"
  [ "$status" -ne 0 ]
  [ ! -s "$TMP/dry.jsonl" ]
}

@test "open-pr (live, branch + PR exist): appends to the branch, comments on the PR, opens no second PR" {
  pkg="$(copy_good)"
  mock_gh_live
  BRANCH_EXISTS=1 PR_EXISTS=1 REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=413 \
    GIT_USER_NAME=t run bash "$DB_DIR/open-pr.sh"
  [ "$status" -eq 0 ]
  grep -q '"parents":\["4ead111111111111111111111111111111111111"\]' "$GH_LOG.commit"
  grep -qF 'api repos/acme/widgets/git/refs/heads/incubate/widget-lint -X PATCH -f sha=commit555' "$GH_LOG"
  ! grep -q 'pr create' "$GH_LOG" || false
  grep -q 'pr edit https://github.com/acme/widgets/pull/9 --repo acme/widgets --title brief(widget-lint)' "$GH_LOG"
  grep -q 'pr comment https://github.com/acme/widgets/pull/9' "$GH_LOG"
  [[ "$output" == *"refreshed existing PR"* ]]
}

@test "open-pr (live): refuses to append to a branch whose brief belongs to another Discussion" {
  pkg="$(copy_good)"
  mock_gh_live
  BRANCH_EXISTS=1 BRANCH_BRIEF="# brief for https://github.com/acme/widgets/discussions/99" \
    REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=413 GIT_USER_NAME=t \
    run bash "$DB_DIR/open-pr.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"slug collision"* ]]
  ! grep -q 'git/blobs' "$GH_LOG" || false
  ! grep -q 'git/refs' "$GH_LOG" || false
}

@test "open-pr (live): a 404 BODY on the branch-ref lookup is a fresh branch, never a parent SHA" {
  # The first run for a slug: the branch does not exist. gh prints the 404 body
  # to stdout, so the old `$(gh api … || true)` captured it as the SHA and the
  # next call became git/commits/{"message"…} (the first live BlockVault run).
  pkg="$(copy_good)"
  mock_gh_live
  REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=413 GIT_USER_NAME=t \
    run bash "$DB_DIR/open-pr.sh"
  [ "$status" -eq 0 ]
  ! grep -q 'git/commits/{' "$GH_LOG" || false
  grep -qF 'api repos/acme/widgets/git/commits/ba5e000000000000000000000000000000000000 --jq .tree.sha' "$GH_LOG"
  grep -q '"parents":\["ba5e000000000000000000000000000000000000"\]' "$GH_LOG.commit"
  grep -qF 'git/refs -X POST -f ref=refs/heads/incubate/widget-lint' "$GH_LOG"
}

@test "open-pr (live): a non-404 failure resolving the branch ref fails closed before any write" {
  pkg="$(copy_good)"
  mock_gh_live
  BRANCH_REF_MODE=outage REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=413 \
    GIT_USER_NAME=t run bash "$DB_DIR/open-pr.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not resolve incubate/widget-lint"* ]]
  ! grep -q 'git/blobs' "$GH_LOG" || false
  ! grep -q 'git/refs' "$GH_LOG" || false
  ! grep -q 'pr create' "$GH_LOG" || false
}

@test "open-pr (live): a 'Not Found' message on a non-404 status is not read as an absent branch" {
  pkg="$(copy_good)"
  mock_gh_live
  BRANCH_REF_MODE=notfound503 REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=413 \
    GIT_USER_NAME=t run bash "$DB_DIR/open-pr.sh"
  [ "$status" -ne 0 ]
  ! grep -q 'git/blobs' "$GH_LOG" || false
  ! grep -q 'git/refs' "$GH_LOG" || false
}

@test "open-pr (live): a 404 on the branch brief means no collision; any other read failure fails closed" {
  pkg="$(copy_good)"
  mock_gh_live
  BRANCH_EXISTS=1 BRANCH_BRIEF_MODE=absent REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=413 GIT_USER_NAME=t \
    run bash "$DB_DIR/open-pr.sh"
  [ "$status" -eq 0 ]
  grep -qF 'git/refs/heads/incubate/widget-lint -X PATCH' "$GH_LOG"
  : >"$GH_LOG"
  BRANCH_EXISTS=1 BRANCH_BRIEF_MODE=outage REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=413 GIT_USER_NAME=t \
    run bash "$DB_DIR/open-pr.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not appending"* ]]
  ! grep -q 'git/blobs' "$GH_LOG" || false
}

@test "open-pr: the commit author defaults to the business-analyst persona's runtime account" {
  pkg="$(copy_good)"
  mock_gh_live
  REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=413 \
    run bash "$DB_DIR/open-pr.sh"
  [ "$status" -eq 0 ]
  expected="$(bash "$ROOT/scripts/lib/resolve-persona-identity.sh" business-analyst "$ROOT/personas" account)"
  grep -q "\"author\":{\"name\":\"${expected}\"" "$GH_LOG.commit"
}

# ── post-discussion (#2698: the brief lands ON the Discussion) ────────────────

# mock_gh_disc — a stateful GraphQL stub for the source Discussion. The
# Discussion's comments live in $DISC_STATE (a JSON array of
# {id, body, viewerCanUpdate}); addDiscussionComment appends, and
# updateDiscussionComment rewrites in place, so a second run sees what the
# first one posted. The list query is served two comments per page to
# exercise pagination. Every request body (JSON on stdin) is appended to
# $GH_LOG.req.
mock_gh_disc() {
  export DISC_STATE="$TMP/comments.json"
  [ -f "$DISC_STATE" ] || echo '[]' >"$DISC_STATE"
  cat >"$MOCK_BIN/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
if [ "$1 $2" != "api graphql" ]; then exit 0; fi
req="$(cat)"
printf '%s\n' "$req" >>"$GH_LOG.req"
q="$(jq -r '.query' <<<"$req")"
case "$q" in
  *addDiscussionComment*)
    [ "${ADD_FAILS:-0}" = 1 ] && { echo "gh: HTTP 502" >&2; exit 1; }
    [ -n "${ADD_FAIL_AT_LEN:-}" ] && [ "$(jq length "$DISC_STATE")" -ge "$ADD_FAIL_AT_LEN" ] && { echo "gh: HTTP 502" >&2; exit 1; }
    id="DC_$(( $(jq length "$DISC_STATE") + 1 ))"
    jq --arg id "$id" --argjson r "$req" '. + [{id:$id, body:$r.variables.body, viewerCanUpdate:true, viewerDidAuthor:true}]' \
      "$DISC_STATE" >"$DISC_STATE.tmp" && mv "$DISC_STATE.tmp" "$DISC_STATE"
    jq -nc --arg id "$id" '{data:{addDiscussionComment:{comment:{id:$id, url:("https://github.com/acme/widgets/discussions/413#" + $id)}}}}' ;;
  *updateDiscussionComment*)
    if [ -n "${UPDATE_FAILS_ON:-}" ] && jq -e --arg m "$UPDATE_FAILS_ON" '.variables.body | contains($m)' <<<"$req" >/dev/null; then echo "gh: HTTP 502" >&2; exit 1; fi
    jq --argjson r "$req" 'map(if .id == $r.variables.id then .body = $r.variables.body else . end)' \
      "$DISC_STATE" >"$DISC_STATE.tmp" && mv "$DISC_STATE.tmp" "$DISC_STATE"
    jq -nc --argjson r "$req" '{data:{updateDiscussionComment:{comment:{id:$r.variables.id, url:("https://github.com/acme/widgets/discussions/413#" + $r.variables.id)}}}}' ;;
  *comments*)
    [ "${LIST_FAILS:-0}" = 1 ] && { echo "gh: HTTP 503" >&2; exit 1; }
    off="$(jq -r '.variables.after // "0"' <<<"$req")"
    jq -c --argjson off "$off" '
      {data:{node:{comments:{
        nodes: .[$off:$off+2],
        pageInfo:{hasNextPage: (length > $off+2), endCursor: (if length > $off+2 then ($off+2|tostring) else null end)}}}}}' "$DISC_STATE" ;;
  *) echo '{}' ;;
esac
exit 0
EOF
  chmod +x "$MOCK_BIN/gh"
}

post_disc() {
  REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$1" DISCUSSION_NUMBER=413 \
    DISCUSSION_NODE_ID="D_x" IDEA_TITLE="WidgetLint" run bash "$DB_DIR/post-discussion.sh"
}

@test "post-discussion (first run): one marker comment per file, brief first, and no branch / commit / PR call" {
  pkg="$(copy_good)"
  # A human comment and a foreign comment quoting a marker are left alone.
  printf '%s' '[{"id":"DC_h","body":"great idea","viewerCanUpdate":false},{"id":"DC_q","body":"<!-- decision-brief:widget-lint:brief.md -->\nquoted","viewerCanUpdate":false}]' >"$TMP/comments.json"
  mock_gh_disc
  GITHUB_OUTPUT="$TMP/out" post_disc "$pkg"
  [ "$status" -eq 0 ]
  [ "$(grep -c addDiscussionComment "$GH_LOG.req")" -eq 3 ]
  ! grep -q updateDiscussionComment "$GH_LOG.req" || false
  # Posted on THIS Discussion, in order, each headed by its marker.
  [ "$(jq -r 'select(.query|test("addDiscussionComment")) | .variables.id' "$GH_LOG.req" | sort -u)" = "D_x" ]
  [ "$(jq -r '.[2:][] | .body | split("\n")[0]' "$TMP/comments.json" | paste -sd'|' -)" = \
    "<!-- decision-brief:widget-lint:brief.md -->|<!-- decision-brief:widget-lint:market-research.md -->|<!-- decision-brief:widget-lint:ost.md -->" ]
  # The file content is carried verbatim (the mermaid OST renders on the Discussion).
  jq -e '.[4].body | contains("```mermaid")' "$TMP/comments.json" >/dev/null
  jq -e '.[2].body | contains("idea:approved")' "$TMP/comments.json" >/dev/null
  # YAML frontmatter is shown as a yaml fence, not left to render as a setext heading.
  jq -e '.[2].body | contains("\n```yaml\nartifact: brief\nstatus: final\n```\n")' "$TMP/comments.json" >/dev/null
  [ "$(jq -r '.[0].body' "$TMP/comments.json")" = "great idea" ]
  grep -q '^brief_comment_url=https://github.com/acme/widgets/discussions/413#DC_3$' "$TMP/out"
  # The land path never touches git refs, commits, branches or PRs.
  ! grep -qE 'git/(refs|ref/|blobs|trees|commits)|pr (create|edit|comment|list)|incubate/' "$GH_LOG" || false
}

@test "post-discussion (re-run): edits the existing marker comments instead of adding duplicates" {
  pkg="$(copy_good)"
  printf '%s' '[{"id":"DC_h","body":"great idea","viewerCanUpdate":false}]' >"$TMP/comments.json"
  mock_gh_disc
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  [ "$(jq length "$TMP/comments.json")" -eq 4 ]
  printf '\nRevised after review.\n' >>"$pkg/brief.md"
  : >"$GH_LOG.req"
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  [ "$(jq length "$TMP/comments.json")" -eq 4 ]
  ! grep -q addDiscussionComment "$GH_LOG.req" || false
  [ "$(grep -c updateDiscussionComment "$GH_LOG.req")" -eq 4 ]  # 3 refreshes + 1 withdrawing the old completion marker first
  # The edit carries the new content, on the comment that held the brief.
  [ "$(jq -r '.[] | select(.body | contains("Revised after review.")) | .id' "$TMP/comments.json")" = "DC_2" ]
}

@test "post-discussion: a file over the comment limit is split into numbered parts; a re-run that needs fewer parts supersedes the extras" {
  pkg="$(copy_good)"
  mock_gh_disc
  MAX_COMMENT_CHARS=1200 post_disc "$pkg"
  [ "$status" -eq 0 ]
  # brief.md (2.3 kB) no longer fits in one comment.
  parts="$(jq -r '[.[] | select(.body | startswith("<!-- decision-brief:widget-lint:brief.md"))] | length' "$TMP/comments.json")"
  [ "$parts" -ge 2 ]
  jq -e '[.[] | select(.body | startswith("<!-- decision-brief:widget-lint:brief.md:part-2 -->\n"))] | length == 1' "$TMP/comments.json" >/dev/null
  jq -e '[.[] | select(.body | startswith("<!-- decision-brief:widget-lint:brief.md -->\n"))] | first | .body | test("part 1 of [0-9]+")' "$TMP/comments.json" >/dev/null
  # Every comment respects the limit; no line of the file is lost.
  jq -e 'all(.[]; (.body | utf8bytelength) <= 1200)' "$TMP/comments.json" >/dev/null
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    jq -e --arg l "$line" '[.[] | .body] | join("\n") | contains($l)' "$TMP/comments.json" >/dev/null || { echo "lost: $line"; return 1; }
  done <"$pkg/brief.md"
  total="$(jq length "$TMP/comments.json")"
  # Now it fits again: part 1 is edited back to the whole file, the rest are superseded, nothing is added.
  : >"$GH_LOG.req"
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  [ "$(jq length "$TMP/comments.json")" -eq "$total" ]
  ! grep -q addDiscussionComment "$GH_LOG.req" || false
  jq -e '.[] | select(.body | startswith("<!-- decision-brief:widget-lint:brief.md:part-2 -->\n")) | .body | test("superseded")' "$TMP/comments.json" >/dev/null
}

# ── #2830: Mary's package is model-written; it is redacted before it is posted ──
# The fake token is the shape redact_secrets matches; it is not a credential. The
# PEM block is assembled from pieces so no literal key header is committed.
@test "post-discussion (#2830): a secret in a package file or the status summary is redacted in the posted comments" {
  pkg="$(copy_good)"
  printf '\nThe scraper log printed ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE1234 once.\n' >>"$pkg/brief.md"
  jq -n '{recommendation:"go (key sk-ant-FAKEFAKEFAKEFAKEFAKEFAKE-0000)", score:7, sources:[]}' >"$TMP/status.json"
  mock_gh_disc
  STATUS_PATH="$TMP/status.json" post_disc "$pkg"
  [ "$status" -eq 0 ]
  jq -e '[.[] | .body] | join("\n") | contains("The scraper log printed ***REDACTED-GH-TOKEN*** once.")' "$TMP/comments.json" >/dev/null
  jq -e '[.[] | .body] | join("\n") | contains("**Recommendation:** go (key ***REDACTED-API-KEY***)")' "$TMP/comments.json" >/dev/null
  ! grep -qF 'ghp_FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE1234' "$TMP/comments.json" "$GH_LOG.req" || false
  ! grep -qF 'sk-ant-FAKEFAKEFAKEFAKEFAKEFAKE-0000' "$TMP/comments.json" "$GH_LOG.req" || false
}

@test "post-discussion (#2830): a PEM block longer than a part is redacted whole, before the file is split" {
  pkg="$(copy_good)"
  local dashes="-----" i
  {
    printf '\n%sBEGIN RSA PRIVATE KEY%s\n' "$dashes" "$dashes"
    for i in $(seq 1 30); do printf 'FAKEKEYBODYLINE%02dAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\n' "$i"; done
    printf '%sEND RSA PRIVATE KEY%s\n' "$dashes" "$dashes"
  } >>"$pkg/market-research.md"
  mock_gh_disc
  MAX_COMMENT_CHARS=1200 post_disc "$pkg"
  [ "$status" -eq 0 ]
  grep -qF '***REDACTED-PRIVATE-KEY***' "$TMP/comments.json"
  ! grep -qF 'FAKEKEYBODYLINE' "$TMP/comments.json" "$GH_LOG.req" || false
  ! grep -qF 'PRIVATE KEY-----' "$TMP/comments.json" || false
}

@test "post-discussion (#2953 review): a footerless key header that would cut a file short stops the post before any write" {
  # Redaction drops everything after a key header with no footer (fail closed).
  # Posting that would land a truncated brief on the Discussion, so
  # post-discussion.sh refuses before it posts or edits anything (the brief.md
  # comment included, and the earlier completion marker is not withdrawn), in a
  # dry run too. Assembled from pieces so no literal key header is committed.
  pkg="$(copy_good)"
  local dashes="-----"
  printf '\n%sBEGIN OPENSSH PRIVATE KEY%s\nFAKEKEYBODYAAAA\nThe rest of the research.\n' "$dashes" "$dashes" >>"$pkg/market-research.md"
  printf '%s' '[{"id":"DC_old","body":"<!-- decision-brief:widget-lint:brief.md -->\nold\n<!-- decision-brief:widget-lint:complete -->\n","viewerCanUpdate":true,"viewerDidAuthor":true}]' >"$TMP/comments.json"
  cp "$TMP/comments.json" "$TMP/comments.before"
  mock_gh_disc
  post_disc "$pkg"
  [ "$status" -ne 0 ]
  [[ "$output" == *"market-research.md"*"private-key header with no footer"* ]]
  ! grep -qE 'addDiscussionComment|updateDiscussionComment' "$GH_LOG.req" || false
  cmp -s "$TMP/comments.json" "$TMP/comments.before"
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" post_disc "$pkg"
  [ "$status" -ne 0 ]
  [[ "$output" == *"market-research.md"*"private-key header with no footer"* ]]
  [ ! -s "$TMP/dry.jsonl" ]
  # The first and the last file (which carries the completion marker) too.
  local f
  for f in brief.md ost.md; do
    pkg="$TMP/pkg-$f"; cp -R "$FIX/good" "$pkg"
    printf '\n%sBEGIN RSA PRIVATE KEY%s\nFAKEKEYBODYAAAA\n' "$dashes" "$dashes" >>"$pkg/$f"
    : >"$GH_LOG.req"
    post_disc "$pkg"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$f"*"private-key header with no footer"* ]]
    ! grep -qE 'addDiscussionComment|updateDiscussionComment' "$GH_LOG.req" || false
  done
  cmp -s "$TMP/comments.json" "$TMP/comments.before"
}

# heads — the marker line of every comment on the stub Discussion, in thread order.
heads() { jq -r '.[] | .body | split("\n")[0]' "$TMP/comments.json" | paste -sd'|' -; }

@test "post-discussion (#2702): a file that grows from 1 to 2 parts is re-posted in order below; the old comment is superseded" {
  pkg="$(copy_good)"
  mock_gh_disc
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  printf '%s' "$(jq -c '. + [{id:"DC_h", body:"a human reply", viewerCanUpdate:false, viewerDidAuthor:false}]' "$TMP/comments.json")" >"$TMP/comments.json"
  # The brief grows past one comment (~65 kB against the 60000-byte default).
  for i in $(seq 1 700); do printf 'Growth line %03d keeps the brief long enough to need a second comment part on re-run.\n' "$i"; done >>"$pkg/brief.md"
  : >"$GH_LOG.req"
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  p='<!-- decision-brief:widget-lint'
  # Old brief → superseded note in place; then, below the human reply, the brief
  # parts 1 and 2 in order, and the later files re-posted after them.
  [ "$(heads)" = "${p}:brief.md:superseded -->|${p}:market-research.md:superseded -->|${p}:ost.md:superseded -->|a human reply|${p}:brief.md -->|${p}:brief.md:part-2 -->|${p}:market-research.md -->|${p}:ost.md -->" ]
  jq -e '.[0].body | test("superseded") and (contains("Growth line") | not) and (contains("idea:approved") | not)' "$TMP/comments.json" >/dev/null
  jq -e '.[4].body | test("part 1 of 2")' "$TMP/comments.json" >/dev/null
  jq -e '.[5].body | test("part 2 of 2") and contains("Growth line 700")' "$TMP/comments.json" >/dev/null
  # New comments are posted before the old ones are superseded (a failed add leaves the old brief readable).
  [ "$(jq -r '.query | if test("addDiscussionComment") then "add" elif test("updateDiscussionComment") then "update" else empty end' "$GH_LOG.req" | paste -sd, -)" = "update,add,add,add,add,update,update,update" ]
  # The completion marker is on the final comment only.
  [ "$(jq '[.[] | select(.body | contains("<!-- decision-brief:widget-lint:complete -->"))] | length' "$TMP/comments.json")" -eq 1 ]
  jq -e '.[-1].body | contains("<!-- decision-brief:widget-lint:complete -->")' "$TMP/comments.json" >/dev/null
  # A further same-count run edits the re-posted comments in place; the superseded ones are never matched again.
  printf '\nRevised once more.\n' >>"$pkg/brief.md"
  : >"$GH_LOG.req"
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  ! grep -q addDiscussionComment "$GH_LOG.req" || false
  [ "$(jq -r '.[] | select(.body | contains("Revised once more.")) | .id' "$TMP/comments.json")" = "DC_6" ]
  jq -e '.[0:3] | all(.body | split("\n")[0] | endswith(":superseded -->"))' "$TMP/comments.json" >/dev/null
  jq -e '.[-1].body | contains("<!-- decision-brief:widget-lint:complete -->")' "$TMP/comments.json" >/dev/null
}

@test "post-discussion (#2702): a re-post interrupted after the grown brief was added is recovered, not edited in place" {
  pkg="$(copy_good)"
  mock_gh_disc
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  for i in $(seq 1 700); do printf 'Growth line %03d keeps the brief long enough to need a second comment part on re-run.\n' "$i"; done >>"$pkg/brief.md"
  # The brief's two new parts land (3 -> 5 comments); the market-research add then fails.
  ADD_FAIL_AT_LEN=5 post_disc "$pkg"
  [ "$status" -ne 0 ]
  # The retry sees two active generations of brief.md and re-posts cleanly.
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  p='<!-- decision-brief:widget-lint'
  active="$(jq -r '.[] | .body | split("\n")[0] | select(endswith(":superseded -->") | not)' "$TMP/comments.json" | paste -sd'|' -)"
  [ "$active" = "${p}:brief.md -->|${p}:brief.md:part-2 -->|${p}:market-research.md -->|${p}:ost.md -->" ]
  jq -e '.[-1].body | contains("<!-- decision-brief:widget-lint:complete -->")' "$TMP/comments.json" >/dev/null
}

@test "post-discussion (#2702): a same-count re-run of a split file edits every part in place; the completion marker stays last" {
  pkg="$(copy_good)"
  mock_gh_disc
  MAX_COMMENT_CHARS=1200 post_disc "$pkg"
  [ "$status" -eq 0 ]
  before="$(heads)"
  total="$(jq length "$TMP/comments.json")"
  sed -i.bak 's/^# /# Revised: /' "$pkg/brief.md" && rm -f "$pkg/brief.md.bak"
  : >"$GH_LOG.req"
  MAX_COMMENT_CHARS=1200 post_disc "$pkg"
  [ "$status" -eq 0 ]
  ! grep -q addDiscussionComment "$GH_LOG.req" || false
  [ "$(grep -c updateDiscussionComment "$GH_LOG.req")" -eq "$((total + 1))" ]
  [ "$(heads)" = "$before" ]
  ! jq -e 'any(.[]; .body | test("superseded"))' "$TMP/comments.json" >/dev/null || false
  [ "$(jq '[.[] | select(.body | contains(":complete -->"))] | length' "$TMP/comments.json")" -eq 1 ]
  jq -e '.[-1].body | contains("<!-- decision-brief:widget-lint:complete -->")' "$TMP/comments.json" >/dev/null
}

@test "post-discussion: an open code fence is closed at a part boundary and reopened in the next part" {
  pkg="$(copy_good)"
  { printf -- '---\nartifact: ost\n---\n# OST\n\n```mermaid\nflowchart TD\n'
    for i in $(seq 1 80); do printf '  N%s["node number %s of the tree"]\n' "$i" "$i"; done
    printf '```\n'; } >"$pkg/ost.md"
  mock_gh_disc
  MAX_COMMENT_CHARS=1500 post_disc "$pkg"
  [ "$status" -eq 0 ]
  n="$(jq '[.[] | select(.body | startswith("<!-- decision-brief:widget-lint:ost.md"))] | length' "$TMP/comments.json")"
  [ "$n" -ge 2 ]
  # Every ost part holds an even number of fence lines and part 2 reopens it as plain text (a mermaid continuation is not a diagram).
  jq -e '[.[] | select(.body | startswith("<!-- decision-brief:widget-lint:ost.md")) | [.body | split("\n")[] | select(test("^```"))] | length % 2 == 0] | all' "$TMP/comments.json" >/dev/null
  jq -e '.[] | select(.body | startswith("<!-- decision-brief:widget-lint:ost.md:part-2 -->")) | .body | (contains("```text") and (contains("```mermaid") | not))' "$TMP/comments.json" >/dev/null
}

@test "post-discussion: footnote definitions follow the citations into every split part" {
  pkg="$(copy_good)"
  { printf '# Research\n\n'
    for i in $(seq 1 60); do printf 'Claim number %s is well established by the survey data. [^1]\n\n' "$i"; done
    printf '## Sources\n\n[^1]: https://example.com/source\n'; } >"$pkg/market-research.md"
  mock_gh_disc
  MAX_COMMENT_CHARS=1500 post_disc "$pkg"
  [ "$status" -eq 0 ]
  jq -e '[.[] | select(.body | startswith("<!-- decision-brief:widget-lint:market-research.md")) | .body | contains("[^1]: https://example.com/source")] | length >= 2 and all' "$TMP/comments.json" >/dev/null
}

@test "post-discussion: only the last comment posted carries the completion marker" {
  mock_gh_disc
  post_disc "$(copy_good)"
  [ "$status" -eq 0 ]
  [ "$(jq '[.[] | select(.body | contains("<!-- decision-brief:widget-lint:complete -->"))] | length' "$TMP/comments.json")" -eq 1 ]
  jq -e '.[] | select(.body | contains(":complete -->")) | .body | startswith("<!-- decision-brief:widget-lint:ost.md -->")' "$TMP/comments.json" >/dev/null
}

@test "post-discussion (DRY_RUN): logs the intended comment mutations as JSONL and writes nothing" {
  pkg="$(copy_good)"
  printf '%s' '[{"id":"DC_old","body":"<!-- decision-brief:widget-lint:brief.md -->\nold","viewerCanUpdate":true,"viewerDidAuthor":true}]' >"$TMP/comments.json"
  mock_gh_disc
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" post_disc "$pkg"
  [ "$status" -eq 0 ]
  ! grep -qE 'addDiscussionComment|updateDiscussionComment' "$GH_LOG.req" || false
  [ "$(jq -r '.[0].body' "$TMP/comments.json")" = $'<!-- decision-brief:widget-lint:brief.md -->\nold' ]
  [ "$(jq -sr 'map(.op) | join(",")' "$TMP/dry.jsonl")" = "update_discussion_comment,add_discussion_comment,add_discussion_comment" ]
  [ "$(jq -sr 'map(.marker) | join(",")' "$TMP/dry.jsonl")" = "decision-brief:widget-lint:brief.md,decision-brief:widget-lint:market-research.md,decision-brief:widget-lint:ost.md" ]
  [ "$(jq -sr '.[0].comment_id' "$TMP/dry.jsonl")" = "DC_old" ]
  jq -se 'all(.[]; .repo == "acme/widgets" and .discussion == 413 and .body_len > 0)' "$TMP/dry.jsonl" >/dev/null
}

@test "post-discussion: input guards fire before any call; a failed read or post fails the step" {
  pkg="$(copy_good)"
  mock_gh_disc
  REPO=acme/widgets SLUG="Bad_Slug" PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=413 DISCUSSION_NODE_ID=D_x run bash "$DB_DIR/post-discussion.sh"
  [ "$status" -ne 0 ]; [ ! -s "$GH_LOG" ]
  REPO=acme/widgets SLUG=widget-lint PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=413 DISCUSSION_NODE_ID= run bash "$DB_DIR/post-discussion.sh"
  [ "$status" -ne 0 ]; [[ "$output" == *"DISCUSSION_NODE_ID"* ]]; [ ! -s "$GH_LOG" ]
  rm "$pkg/brief.md"
  post_disc "$pkg"
  [ "$status" -ne 0 ]; [[ "$output" == *"no brief.md"* ]]; [ ! -s "$GH_LOG" ]
  pkg="$(cp -R "$FIX/good" "$TMP/pkg2" && echo "$TMP/pkg2")"
  LIST_FAILS=1 post_disc "$pkg"
  [ "$status" -ne 0 ]; ! grep -q addDiscussionComment "$GH_LOG.req" || false
  ADD_FAILS=1 post_disc "$pkg"
  [ "$status" -ne 0 ]
}

# ── ripe-from-queue ───────────────────────────────────────────────────────────

@test "ripe-from-queue helpers: only the Ripe section's Idea column is read; numbers are distinct and in order" {
  # #999 (Why now) and #777 (promotion note) are issues in other cells, not ideas.
  run bash -c "source '$DB_DIR/ripe-from-queue.sh'; dbq_ripe_section < '$FIX/queue-body.md' | dbq_discussion_numbers | paste -sd, -"
  [ "$output" = "413,44" ]
  # Prose (no table) is read whole.
  run bash -c "source '$DB_DIR/ripe-from-queue.sh'; printf -- '- #12 and #15 are ripe\n' | dbq_discussion_numbers | paste -sd, -"
  [ "$output" = "12,15" ]
  # A GFM table WITHOUT leading pipes is still a table: only the Idea column counts.
  run bash -c "source '$DB_DIR/ripe-from-queue.sh'; printf 'Idea | Why now | Note\n--- | --- | ---\n#413 Widget | blocked by #999 | see #777\n#44 Radar | demand | x\n' | dbq_discussion_numbers | paste -sd, -"
  [ "$output" = "413,44" ]
}

@test "ripe-from-queue: dispatches the per-idea runs at its own branch/tag ref, or CENTRAL_REF" {
  export QUEUE_FILE="$FIX/queue-body.md"
  mock_gh_sweep
  GITHUB_REF=refs/tags/decision-brief/v1-stable REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  [ "$status" -eq 0 ]
  grep -qF -- "--ref refs/tags/decision-brief/v1-stable -f discussion=413" "$GH_LOG"
  : >"$GH_LOG"
  CENTRAL_REF=decision-brief/v1-next GITHUB_REF=refs/pull/9/merge REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  grep -qF -- "--ref decision-brief/v1-next -f discussion=413" "$GH_LOG"
  : >"$GH_LOG"
  GITHUB_REF=refs/pull/9/merge REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  ! grep -q -- '--ref' "$GH_LOG" || false
}

@test "ripe-from-queue: a GraphQL NOT_FOUND (an issue number in the Ripe table) is skipped, not fatal" {
  export QUEUE_FILE="$FIX/queue-body.md"
  mock_gh '
case "$*" in
  *"issue list --repo acme/widgets --label idea-triage"*) jq -Rs "{title:\"🧭 Idea Promotion Queue\", body:.}" < "$QUEUE_FILE" | jq -r ".body" ;;
  *graphql*)
     case "$*" in
       *"num=413"*) echo "{\"data\":{\"repository\":{\"discussion\":null}},\"errors\":[{\"type\":\"NOT_FOUND\",\"path\":[\"repository\",\"discussion\"],\"message\":\"Could not resolve to a Discussion\"}]}"; exit 1 ;;
       *) echo "{\"data\":{\"repository\":{\"discussion\":{\"title\":\"DemandRadar\",\"category\":{\"name\":\"Ideas\"},\"labels\":{\"nodes\":[]}}}}}" ;;
     esac ;;
  *"contents/"*) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  *) : ;;
esac
exit 0'
  REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"skip #413: not a Discussion"* ]]
  grep -qF -- "-f discussion=44" "$GH_LOG"
  ! grep -qF -- "-f discussion=413" "$GH_LOG" || false
}

@test "ripe-from-queue: an API failure reading a Discussion fails the sweep loudly instead of skipping the idea" {
  export QUEUE_FILE="$FIX/queue-body.md"
  mock_gh '
case "$*" in
  *"issue list --repo acme/widgets --label idea-triage"*) jq -Rs "{title:\"🧭 Idea Promotion Queue\", body:.}" < "$QUEUE_FILE" | jq -r ".body" ;;
  *graphql*) echo "gh: HTTP 502" >&2; exit 1 ;;
  *) : ;;
esac
exit 0'
  REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"API error, not a missing idea"* ]]
  ! grep -q 'workflow run' "$GH_LOG" || false
}

# gh stub for the sweep: queue issue, per-discussion GraphQL, contents/PR probes.
mock_gh_sweep() {
  mock_gh '
case "$*" in
  *"issue list --repo acme/widgets --label idea-triage"*) jq -Rs "{title:\"🧭 Idea Promotion Queue\", body:.}" < "$QUEUE_FILE" | jq -r ".body" ;;
  *graphql*)
     case "$*" in
       *"after=c1"*) if [ "${PAGE_OUTAGE:-0}" = 1 ]; then echo "gh: HTTP 503" >&2; exit 1; fi
                     echo "{\"data\":{\"repository\":{\"discussion\":{\"comments\":{\"nodes\":[{\"body\":\"<!-- decision-brief:pr -->\"}],\"pageInfo\":{\"hasNextPage\":false,\"endCursor\":null}}}}}}" ;;
       *"num=413"*) echo "{\"data\":{\"repository\":{\"discussion\":{\"title\":\"💡 WidgetLint — a lint\",\"category\":{\"name\":\"Ideas\"},\"labels\":{\"nodes\":[${LABELS_413:-}]},\"comments\":{\"nodes\":[${COMMENTS_413:-}],\"pageInfo\":{\"hasNextPage\":${MORE_413:-false},\"endCursor\":\"c1\"}}}}}}" ;;
       *"num=44"*)  echo "{\"data\":{\"repository\":{\"discussion\":{\"title\":\"DemandRadar\",\"category\":{\"name\":\"Ideas\"},\"labels\":{\"nodes\":[]}}}}}" ;;
       *) echo "{}" ;;
     esac ;;
  *"contents/ideas/widget-lint/brief.md"*) if [ "${BRIEF_EXISTS:-0}" = 1 ]; then echo sha; elif [ "${PROBE_OUTAGE:-0}" = 1 ]; then echo "gh: HTTP 503" >&2; exit 1; else echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi ;;
  *"contents/"*) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  *"pr list"*) if [ "${PRLIST_OUTAGE:-0}" = 1 ]; then echo "gh: HTTP 503" >&2; exit 1; fi ;;
  *) : ;;
esac
exit 0'
}

@test "ripe-from-queue: dispatches one central brief run per Ripe idea with target_repo and dry_run=false" {
  export QUEUE_FILE="$FIX/queue-body.md"
  mock_gh_sweep
  REPO="acme/widgets" CENTRAL_REPO="combsmith/.github-private" run bash "$DB_DIR/ripe-from-queue.sh"
  [ "$status" -eq 0 ]
  grep -qF -- "workflow run decision-brief.yml --repo combsmith/.github-private -f discussion=413 -f target_repo=acme/widgets -f dry_run=false" "$GH_LOG"
  grep -qF -- "-f discussion=44 -f target_repo=acme/widgets" "$GH_LOG"
  ! grep -qF -- "-f discussion=500" "$GH_LOG" || false
  [[ "$output" == *"dispatched=2 skipped=0"* ]]
}

@test "ripe-from-queue: skips an idea that already has a brief, one already idea:approved, and honours the cap" {
  export QUEUE_FILE="$FIX/queue-body.md"
  mock_gh_sweep
  BRIEF_EXISTS=1 REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  [ "$status" -eq 0 ]
  ! grep -qF -- "-f discussion=413" "$GH_LOG" || false
  grep -qF -- "-f discussion=44" "$GH_LOG"
  : >"$GH_LOG"
  LABELS_413='{"name":"idea:approved"}' REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  [[ "$output" == *"skip #413: already idea:approved"* ]]
  ! grep -qF -- "-f discussion=413" "$GH_LOG" || false
  : >"$GH_LOG"
  MAX_BRIEFS=1 REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  [ "$(grep -c 'workflow run' "$GH_LOG")" -eq 1 ]
  [[ "$output" == *"cap reached"* ]]
}

@test "ripe-from-queue: a Discussion that already carries a decision-brief marker comment is briefed — skipped" {
  export QUEUE_FILE="$FIX/queue-body.md"
  mock_gh_sweep
  COMMENTS_413='{"body":"nice"},{"body":"<!-- decision-brief:widget-lint:complete -->"}' \
    REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"skip #413: the Discussion already carries a decision brief"* ]]
  ! grep -qF -- "-f discussion=413" "$GH_LOG" || false
  grep -qF -- "-f discussion=44" "$GH_LOG"
  # A partial package (no completion marker) stays retriable.
  : >"$GH_LOG"
  COMMENTS_413='{"body":"<!-- decision-brief:widget-lint:brief.md -->\n### brief"}' REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  grep -qF -- "-f discussion=413" "$GH_LOG"
  # An ordinary comment is not a brief.
  : >"$GH_LOG"
  COMMENTS_413='{"body":"see the decision-brief stage"}' REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  grep -qF -- "-f discussion=413" "$GH_LOG"
}

@test "ripe-from-queue: the marker search pages past the first 100 comments; a failed page aborts" {
  export QUEUE_FILE="$FIX/queue-body.md"
  mock_gh_sweep
  # The first page has no marker but says there is more; the next page
  # (after: c1) has one — the old open-pr.sh back-link, a brief landed the old way.
  MORE_413=true REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"skip #413: the Discussion already carries a decision brief"* ]]
  grep -qF -- "after=c1" "$GH_LOG"
  : >"$GH_LOG"
  PAGE_OUTAGE=1 MORE_413=true REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not read the comments of discussion #413"* ]]
  ! grep -q 'workflow run' "$GH_LOG" || false
}

@test "ripe-from-queue: an API error on the idempotency probes aborts instead of dispatching" {
  export QUEUE_FILE="$FIX/queue-body.md"
  mock_gh_sweep
  PROBE_OUTAGE=1 REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not probe"* ]]
  ! grep -q 'workflow run' "$GH_LOG" || false
  : >"$GH_LOG"
  PRLIST_OUTAGE=1 REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not list open PRs"* ]]
  ! grep -q 'workflow run' "$GH_LOG" || false
}

@test "ripe-from-queue: DRY_RUN logs the intended dispatches; no queue issue is a clean no-op" {
  export QUEUE_FILE="$FIX/queue-body.md"
  mock_gh_sweep
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  [ "$status" -eq 0 ]
  ! grep -q 'workflow run' "$GH_LOG" || false
  [ "$(jq -r 'select(.discussion==413) | .slug' "$TMP/dry.jsonl")" = "widget-lint" ]
  mock_gh 'exit 0'
  REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no open Idea Promotion Queue"* ]]
}

# ── gather-context ────────────────────────────────────────────────────────────

mock_gh_gather() {
  mock_gh '
case "$*" in
  *graphql*) echo "{\"data\":{\"repository\":{\"discussion\":{\"id\":\"D_target\",\"title\":\"💡 WidgetLint — a lint for manifests\",\"body\":\"see #12\",\"url\":\"https://github.com/acme/widgets/discussions/413\",\"createdAt\":\"t\",\"updatedAt\":\"t\",\"author\":{\"login\":\"don\"},\"category\":{\"name\":\"Ideas\",\"slug\":\"ideas\"},\"labels\":{\"nodes\":[{\"name\":\"needs-brief\"}]},\"comments\":{\"totalCount\":1,\"nodes\":[{\"author\":{\"login\":\"bot\"},\"body\":\"<!-- feature-ideation:enhanced -->\\n## Enhancement\",\"createdAt\":\"t\",\"url\":\"u\"}]}}}}}" ;;
  *"issue list --repo acme/widgets --label idea-triage"*) if [ "${QUEUE_OUTAGE:-0}" = 1 ]; then echo "gh: HTTP 503" >&2; exit 1; fi; echo "${QUEUE_JSON:-}" ;;
  *"contents/ideas/_TEMPLATE/"*) if [ "${NO_TEMPLATES:-0}" = 1 ]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi; case "$*" in
  *"contents/ideas/_TEMPLATE/brief.md"*) if [ "${NO_TEMPLATE:-0}" = 1 ]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi; base64 < "'"$FIX"'/template/brief.md" | tr -d "\n" ;;
  *"contents/ideas/_TEMPLATE/market-research.md"*) base64 < "'"$FIX"'/template/market-research.md" | tr -d "\n" ;;
  *"contents/ideas/_TEMPLATE/ost.md"*) if [ "${NO_OST:-0}" = 1 ]; then echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi; base64 < "'"$FIX"'/template/ost.md" | tr -d "\n" ;;
  esac ;;
  *"contents/ideas/package-spec.json"*)
     case "${SPEC_MODE:-ok}" in
       ok) printf "{\"required_artifacts\":[]}" | base64 | tr -d "\n" ;;
       invalid) printf "{not json" | base64 | tr -d "\n" ;;
       absent) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
       outage) echo "gh: HTTP 502 Bad Gateway" >&2; exit 1 ;;
     esac ;;
  *"git/ref/heads/incubate/widget-lint"*) if [ "${BRANCH_EXISTS:-0}" = 1 ]; then echo headsha; elif [ "${REF_OUTAGE:-0}" = 1 ]; then echo "gh: HTTP 503" >&2; exit 1; else echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi ;;
  *"contents/ideas/widget-lint/brief.md?ref=incubate/widget-lint"*) printf "%s" "${BRANCH_BRIEF:-}" | base64 | tr -d "\n" ;;
  *"contents/ideas/widget-lint?ref=incubate/widget-lint"*) echo "[\"brief.md\"]" ;;
  *"contents/ideas/widget-lint/brief.md"*) printf "%s" "${DEFAULT_BRIEF:-}" | base64 | tr -d "\n" ;;
  *"contents/ideas/widget-lint"*) if [ -n "${DEFAULT_BRIEF:-}" ]; then echo "[\"brief.md\"]"; else echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi ;;
  "api repos/acme/widgets/issues/12 --jq "*) if [ "${ISSUE_OUTAGE:-0}" = 1 ]; then echo "gh: HTTP 503" >&2; exit 1; fi; echo "{\"number\":12,\"title\":\"prereq\",\"state\":\"open\",\"url\":\"u\"}" ;;
  "api repos/acme/widgets/issues/"*) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  *) echo "{}" ;;
esac
exit 0'
}

@test "gather-context: reads the TARGET repo only, derives the slug, finds the enhancement comment and the template" {
  mock_gh_gather
  CTX="$TMP/ctx.json"
  GITHUB_ENV="$TMP/env" GITHUB_OUTPUT="$TMP/out" REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$CTX" \
    run bash "$DB_DIR/gather-context.sh"
  [ "$status" -eq 0 ]
  grep -qF -- "owner=acme" "$GH_LOG"
  grep -qF -- "name=widgets" "$GH_LOG"
  ! grep -qF -- ".github-private" "$GH_LOG" || false
  [ "$(jq -r '.repo' "$CTX")" = "acme/widgets" ]
  [ "$(jq -r '.slug' "$CTX")" = "widget-lint" ]
  [ "$(jq -r '.package_dir' "$CTX")" = "ideas/widget-lint" ]
  [ "$(jq -r '.discussion.number' "$CTX")" = "413" ]
  [ "$(jq -r '.enhancement.author' "$CTX")" = "bot" ]
  jq -e '.template["brief.md"] | contains("Decision Brief")' "$CTX" >/dev/null
  jq -e '.package_spec.required_artifacts' "$CTX" >/dev/null
  [ "$(jq -r '.referenced_issues[0].number' "$CTX")" = "12" ]
  grep -q '^DISCUSSION_NODE_ID=D_target$' "$TMP/env"
  grep -q '^SLUG=widget-lint$' "$TMP/env"
  # Also exported as step outputs for the isolated land job.
  grep -q '^slug=widget-lint$' "$TMP/out"
  grep -q '^discussion_node_id=D_target$' "$TMP/out"
  grep -q 'WidgetLint' "$TMP/out"
}

@test "gather-context: writes the target package-spec to SPEC_PATH for the validator" {
  mock_gh_gather
  SPEC_PATH="$TMP/spec.json" REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx.json" \
    run bash "$DB_DIR/gather-context.sh"
  [ "$status" -eq 0 ]
  jq -e '.required_artifacts' "$TMP/spec.json" >/dev/null
}

@test "gather-context: the queue excerpt matches the discussion number exactly (#4 is not #44 or #413)" {
  export QUEUE_JSON='{"number":1,"title":"🧭 Idea Promotion Queue","body":"| #4 Foo | ripe |\n| #44 Bar | ripe |\n| #413 Baz | ripe |\n| see /discussions/4 | note |\n| /discussions/413 | x |"}'
  mock_gh_gather
  mock="$MOCK_BIN/gh"; sed -i.bak 's#"\${QUEUE_JSON:-}"#"$QUEUE_JSON"#' "$mock"
  REPO="acme/widgets" DISCUSSION_NUMBER=4 CONTEXT_PATH="$TMP/ctx.json" SLUG=foo run bash "$DB_DIR/gather-context.sh"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.queue_excerpt.lines | length' "$TMP/ctx.json")" = "2" ]
  jq -e '.queue_excerpt.lines | all(test("#4 |/discussions/4 "))' "$TMP/ctx.json" >/dev/null
}

@test "gather-context: an in-flight incubate/<slug> branch is read instead of the default branch" {
  export BRANCH_EXISTS=1 BRANCH_BRIEF="# brief for https://github.com/acme/widgets/discussions/413 (edited in flight)"
  mock_gh_gather
  REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx.json" run bash "$DB_DIR/gather-context.sh"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.existing_package.ref' "$TMP/ctx.json")" = "incubate/widget-lint" ]
  jq -e '.existing_package["brief.md"] | contains("edited in flight")' "$TMP/ctx.json" >/dev/null
}

@test "gather-context: a package under the same slug for ANOTHER discussion is a collision, not an update" {
  export DEFAULT_BRIEF="# brief for https://github.com/acme/widgets/discussions/99"
  mock_gh_gather
  REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx.json" run bash "$DB_DIR/gather-context.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"slug collision"* ]]
  # The same package linking THIS discussion is an update.
  export DEFAULT_BRIEF="# brief for https://github.com/acme/widgets/discussions/413"
  REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx2.json" run bash "$DB_DIR/gather-context.sh"
  [ "$status" -eq 0 ]
  jq -e '.existing_package["brief.md"] | contains("discussions/413")' "$TMP/ctx2.json" >/dev/null
}

@test "gather-context: API failures on the queue, the branch probe or a referenced issue fail loud; 404s do not" {
  mock_gh_gather
  QUEUE_OUTAGE=1 REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx.json" run bash "$DB_DIR/gather-context.sh"
  [ "$status" -ne 0 ]; [[ "$output" == *"could not list the Idea Promotion Queue"* ]]
  REF_OUTAGE=1 REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx.json" run bash "$DB_DIR/gather-context.sh"
  [ "$status" -ne 0 ]; [[ "$output" == *"could not read acme/widgets repos/acme/widgets/git/ref/heads/incubate/widget-lint"* ]]
  ISSUE_OUTAGE=1 REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx.json" run bash "$DB_DIR/gather-context.sh"
  [ "$status" -ne 0 ]; [[ "$output" == *"referenced issue could not be read"* ]]
  # The happy path (404 on the branch ref, a 404-able issue list) still succeeds.
  REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx.json" run bash "$DB_DIR/gather-context.sh"
  [ "$status" -eq 0 ]
  grep -q 'labels(first:100)' "$GH_LOG"
}

@test "gather-context: a target with NONE of the templates falls back to the bundled set, with a notice" {
  mock_gh_gather
  export NO_TEMPLATES=1
  REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx.json" run bash "$DB_DIR/gather-context.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice::"*"acme/widgets has no ideas/_TEMPLATE/"*"scripts/decision-brief/templates/"* ]]
  [ "$(jq -r '.template_source' "$TMP/ctx.json")" = "bundled" ]
  for f in brief.md market-research.md ost.md; do
    [ "$(jq -r --arg f "$f" '.template[$f]' "$TMP/ctx.json")" = "$(cat "$DB_DIR/templates/$f")" ]
  done
}

@test "gather-context: the bundled templates are copies of combsmith/incubator's ideas/_TEMPLATE/" {
  # The fixture is the untouched incubator template; the vendored copies must match it.
  for f in brief.md market-research.md ost.md; do
    cmp "$DB_DIR/templates/$f" "$FIX/template/$f"
  done
}

@test "gather-context: a target with its own templates keeps using them" {
  mock_gh_gather
  REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx.json" run bash "$DB_DIR/gather-context.sh"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.template_source' "$TMP/ctx.json")" = "target" ]
  [[ "$output" != *"bundled"* ]]
}

@test "gather-context: fails loud when the target carries only PART of the template set" {
  mock_gh_gather
  export NO_TEMPLATE=1
  REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx.json" run bash "$DB_DIR/gather-context.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"missing ideas/_TEMPLATE/{brief.md}"* ]]
  unset NO_TEMPLATE; export NO_OST=1
  REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx.json" run bash "$DB_DIR/gather-context.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"missing ideas/_TEMPLATE/{ost.md}"* ]]
}

@test "gather-context: an absent package-spec is fine; an invalid one or a fetch outage fails loud" {
  mock_gh_gather
  export SPEC_MODE=absent
  REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx.json" SPEC_PATH="$TMP/spec.json" run bash "$DB_DIR/gather-context.sh"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.package_spec' "$TMP/ctx.json")" = "null" ]
  [ ! -e "$TMP/spec.json" ]
  export SPEC_MODE=invalid
  REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx2.json" run bash "$DB_DIR/gather-context.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not valid JSON"* ]]
  export SPEC_MODE=outage
  REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx3.json" run bash "$DB_DIR/gather-context.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not read acme/widgets:ideas/package-spec.json"* ]]
}

@test "gather-context: keeps the NEWEST comments page and flags truncation" {
  mock_gh_gather
  REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx.json" run bash "$DB_DIR/gather-context.sh"
  [ "$status" -eq 0 ]
  grep -q 'comments(last:50)' "$GH_LOG"
  [ "$(jq -r '.discussion.comments_total' "$TMP/ctx.json")" = "1" ]
  [ "$(jq -r '.discussion.comments_truncated' "$TMP/ctx.json")" = "false" ]
}

@test "gather-context: an explicit SLUG override wins; an invalid one is rejected" {
  mock_gh_gather
  SLUG="custom-name" REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx.json" \
    run bash "$DB_DIR/gather-context.sh"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.slug' "$TMP/ctx.json")" = "custom-name" ]
  SLUG="Not Valid" REPO="acme/widgets" DISCUSSION_NUMBER=413 CONTEXT_PATH="$TMP/ctx2.json" \
    run bash "$DB_DIR/gather-context.sh"
  [ "$status" -ne 0 ]
}

@test "post-discussion: a marker comment another user wrote is never edited, even when the token may edit it" {
  pkg="$(copy_good)"
  printf '%s' '[{"id":"DC_o","body":"<!-- decision-brief:widget-lint:brief.md -->\nquoted","viewerCanUpdate":true,"viewerDidAuthor":false}]' >"$TMP/comments.json"
  mock_gh_disc
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  ! grep -q updateDiscussionComment "$GH_LOG.req" || false
  [ "$(jq -r '.[0].body' "$TMP/comments.json")" = $'<!-- decision-brief:widget-lint:brief.md -->\nquoted' ]
}

@test "post-discussion: a fence opener that leaves no room for content fails instead of looping" {
  pkg="$(copy_good)"
  { printf '```%s\n' "$(head -c 1500 /dev/zero | tr '\0' x)"; seq 1 400; echo '```'; } >"$pkg/market-research.md"
  MAX_COMMENT_CHARS=1500 REPO=acme/widgets SLUG=widget-lint PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=413 \
    DISCUSSION_NODE_ID=D_x IDEA_TITLE=W mock_gh_disc
  MAX_COMMENT_CHARS=1500 run timeout 20 bash -c "REPO=acme/widgets SLUG=widget-lint PACKAGE_DIR='$pkg' DISCUSSION_NUMBER=413 DISCUSSION_NODE_ID=D_x bash '$DB_DIR/post-discussion.sh'"
  [ "$status" -ne 0 ]
  [ "$status" -ne 124 ]
}

@test "ripe-from-queue: a completion marker quoted inline in a human comment is not a brief" {
  export QUEUE_FILE="$FIX/queue-body.md"
  mock_gh_sweep
  COMMENTS_413='{"body":"Example: <!-- decision-brief:other-idea:complete --> is how it ends"}' REPO="acme/widgets" run bash "$DB_DIR/ripe-from-queue.sh"
  grep -qF -- "-f discussion=413" "$GH_LOG"
}

# ── land-approved (#2699: after idea:approved, the Discussion brief → PR) ─────

# A package whose market research and OST each split across comments at
# MAX_COMMENT_CHARS=1000: the OST mermaid fence crosses a part boundary and the
# market research cites a footnote defined only in its last part. It still
# passes the gate, so the round trip ends in a PR.
big_pkg() {
  local pkg; pkg="$(copy_good)"
  { printf -- '---\nartifact: ost\nstatus: final\n---\n\n# Opportunity-solution tree — WidgetLint\n\n'
    printf -- '- **Slug:** `widget-lint`\n\n```mermaid\nflowchart TD\n  O["Outcome: fewer broken configs"]\n'
    for i in $(seq 1 40); do printf '  O --> N%s["a leaf of the tree"]\n' "$i"; done
    printf '```\n'; } >"$pkg/ost.md"
  awk '/^## Market signal$/ { print; for (i = 0; i < 30; i++) print "This claim is backed by the package registry. [^1]"; next } { print }' \
    "$FIX/good/market-research.md" >"$pkg/market-research.md"
  echo "$pkg"
}

# mock_gh_land — the Discussion read (GraphQL repository.discussion, served
# from $DISC_STATE two comments a page, as mock_gh_disc posts them) plus the
# open-pr.sh live calls. PR_EXISTS / BRANCH_EXISTS switch the refresh path.
mock_gh_land() {
  export DISC_STATE="$TMP/comments.json"
  export LAND_ALLOWED_OWNER=acme
  [ -f "$DISC_STATE" ] || echo '[]' >"$DISC_STATE"
  cat >"$MOCK_BIN/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
case "$*" in
  "api graphql --input -")
    req="$(cat)"; printf '%s\n' "$req" >>"$GH_LOG.req"
    [ "${LIST_FAILS:-0}" = 1 ] && { echo "gh: HTTP 503" >&2; exit 1; }
    off="$(jq -r '.variables.after // "0"' <<<"$req")"
    if [ -n "${SWAP_AFTER_PAGE1:-}" ] && [ "$off" != 0 ] && [ ! -e "$DISC_STATE.swapped" ]; then cp "$SWAP_AFTER_PAGE1" "$DISC_STATE"; : >"$DISC_STATE.swapped"; fi
    jq -c --argjson off "$off" --arg title "${DISC_TITLE:-WidgetLint}" '
      {data:{repository:{discussion:{id:"D_x", title:$title, url:"https://github.com/acme/widgets/discussions/413",
        labels:{nodes: (if env.NOT_APPROVED == "1" then [] else [{name:"idea:approved"}] end)},
        comments:{nodes: .[$off:$off+2],
          pageInfo:{hasNextPage: (length > $off+2), endCursor: (if length > $off+2 then ($off+2|tostring) else null end)}}}}}}' "$DISC_STATE" ;;
  "api repos/acme/widgets/contents/ideas/package-spec.json --jq .content") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  "api repos/acme/widgets --jq .default_branch") echo main ;;
  "api repos/acme/widgets/git/ref/heads/main --jq .object.sha") echo ba5e000000000000000000000000000000000000 ;;
  "api repos/acme/widgets/git/ref/heads/incubate/widget-lint --jq .object.sha")
     if [ "${BRANCH_EXISTS:-0}" = 1 ]; then echo 4ead111111111111111111111111111111111111;
     else echo "{\"message\":\"Not Found\"}"; echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi ;;
  *"contents/ideas/widget-lint/brief.md?ref=incubate/widget-lint"*)
     printf "%s" "# brief for https://github.com/acme/widgets/discussions/413" | base64 | tr -d "\n" ;;
  "api repos/acme/widgets/contents/ideas/widget-lint/brief.md --jq .content")
     if [ -n "${DEFAULT_BRIEF:-}" ]; then printf "%s" "$DEFAULT_BRIEF" | base64 | tr -d "\n";
     else echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi ;;
  api\ repos/acme/widgets/git/commits/*) echo tree222 ;;
  "api repos/acme/widgets/git/blobs -X POST --input - --jq .sha") cat >>"$GH_LOG.blobs"; echo blob333 ;;
  "api repos/acme/widgets/git/trees -X POST --input - --jq .sha") cat >>"$GH_LOG.tree"; echo tree444 ;;
  "api repos/acme/widgets/git/commits -X POST --input - --jq .sha") cat >>"$GH_LOG.commit"; echo commit555 ;;
  *"pr list --repo acme/widgets --head incubate/widget-lint"*) if [ "${PR_EXISTS:-0}" = 1 ]; then echo "https://github.com/acme/widgets/pull/9"; fi ;;
  *"pr create"*|*"pr edit"*) for a in "$@"; do [ -n "$prev_body" ] && cp "$a" "$GH_LOG.body" && break; [ "$a" = "--body-file" ] && prev_body=1; done
     case "$*" in *"pr create"*) echo "https://github.com/acme/widgets/pull/10" ;; esac ;;
  *) : ;;
esac
exit 0
EOF
  chmod +x "$MOCK_BIN/gh"
}

land() {
  REPO="acme/widgets" DISCUSSION_NUMBER=413 GIT_USER_NAME=t run bash "$DB_DIR/land-approved.sh"
}

@test "land-approved: rebuilds the posted package byte for byte from the marker comments, split parts included" {
  pkg="$(big_pkg)"
  # The package is gate-clean before it is posted.
  validate "$pkg" --slug widget-lint --discussion 413
  [ "$status" -eq 0 ]
  mock_gh_disc
  MAX_COMMENT_CHARS=1000 post_disc "$pkg"
  [ "$status" -eq 0 ]
  # Both the OST and the market research were split, so the join is exercised.
  jq -e '[.[] | select(.body | startswith("<!-- decision-brief:widget-lint:ost.md:part-2 -->\n"))] | length == 1' "$TMP/comments.json" >/dev/null
  jq -e '[.[] | select(.body | startswith("<!-- decision-brief:widget-lint:market-research.md:part-2 -->\n"))] | length == 1' "$TMP/comments.json" >/dev/null
  # ... and the split repaired a fence and repeated a footnote, which the rebuild must undo.
  jq -e 'any(.[]; .body | contains("```\n<!-- decision-brief:fence-split -->\n"))' "$TMP/comments.json" >/dev/null
  jq -e 'any(.[]; .body | contains("<!-- decision-brief:footnotes -->\n[^1]: https://www.npmjs.com/package/ajv"))' "$TMP/comments.json" >/dev/null
  # A human comment after the brief is ignored.
  jq '. + [{id:"DC_h", body:"looks good, approving", viewerCanUpdate:false, viewerDidAuthor:false}]' "$TMP/comments.json" >"$TMP/c" && mv "$TMP/c" "$TMP/comments.json"
  mock_gh_land
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" PACKAGE_OUT="$TMP/rebuilt" land
  [ "$status" -eq 0 ]
  for f in brief.md market-research.md ost.md; do
    diff -u "$pkg/$f" "$TMP/rebuilt/$f" || { echo "rebuild of $f differs"; return 1; }
  done
  [ "$(jq -r 'select(.op=="open_pr") | .branch' "$TMP/dry.jsonl")" = "incubate/widget-lint" ]
  # Dry run: only reads.
  ! grep -qE 'git/(refs|blobs|trees)|pr (create|edit|comment)' "$GH_LOG" || false
}

@test "land-approved (live): opens the incubate/<slug> PR whose body links the Discussion and says the brief was approved there" {
  mock_gh_disc
  post_disc "$(copy_good)"
  [ "$status" -eq 0 ]
  mock_gh_land
  : >"$GH_LOG"
  GITHUB_OUTPUT="$TMP/out" RUN_URL="https://example.test/run/1" land
  [ "$status" -eq 0 ]
  [ "$(grep -c 'git/blobs -X POST' "$GH_LOG")" -eq 3 ]
  grep -q 'pr create --repo acme/widgets --base main --head incubate/widget-lint' "$GH_LOG"
  grep -qF 'approved on https://github.com/acme/widgets/discussions/413' "$GH_LOG.body"
  grep -q 'idea:approved' "$GH_LOG.body"
  grep -q 'pr_url=https://github.com/acme/widgets/pull/10' "$TMP/out"
  # The rebuilt brief (not the comment wrapping) is what was committed.
  jq -se 'map(.content) | any(startswith("---\nartifact: brief\n"))' "$GH_LOG.blobs" >/dev/null
  ! jq -se 'map(.content) | any(test("decision-brief:widget-lint|Decide here"))' "$GH_LOG.blobs" >/dev/null || false
  # The job never applies or removes a label on the Discussion.
  ! grep -qE 'Labelable|discussions/413/labels|discussion edit' "$GH_LOG" || false
}

@test "land-approved (live, re-approval): refreshes the existing PR instead of opening a second one" {
  mock_gh_disc
  post_disc "$(copy_good)"
  [ "$status" -eq 0 ]
  mock_gh_land
  : >"$GH_LOG"
  BRANCH_EXISTS=1 PR_EXISTS=1 land
  [ "$status" -eq 0 ]
  ! grep -q 'pr create' "$GH_LOG" || false
  grep -q 'pr edit https://github.com/acme/widgets/pull/9' "$GH_LOG"
  grep -q 'pr comment https://github.com/acme/widgets/pull/9' "$GH_LOG"
  grep -qF 'git/refs/heads/incubate/widget-lint -X PATCH' "$GH_LOG"
  grep -qF 'approved on https://github.com/acme/widgets/discussions/413' "$GH_LOG.body"
  # No second back-link comment on the Discussion for a refresh.
  ! grep -q 'addDiscussionComment' "$GH_LOG" || false
}

@test "land-approved: a rebuilt package that fails the provenance gate opens no PR" {
  pkg="$(copy_good)"
  awk '{ print } /^## Market signal$/ { print "The addressable market is $2.4B and growing 30% a year." }' \
    "$FIX/good/market-research.md" >"$pkg/market-research.md"
  mock_gh_disc
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  mock_gh_land
  : >"$GH_LOG"
  land
  [ "$status" -ne 0 ]
  [[ "$output" == *"2.4B"* ]]
  [[ "$output" == *"no PR"* ]]
  ! grep -qE 'git/(refs|blobs|trees)|pr (create|edit|comment|list)' "$GH_LOG" || false
}

@test "land-approved: a Discussion with no brief comment is a notice only — exit 0, no write" {
  printf '%s' '[{"id":"DC_h","body":"great idea","viewerCanUpdate":false,"viewerDidAuthor":false}]' >"$TMP/comments.json"
  mock_gh_land
  land
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice"*"no decision brief"* ]]
  ! grep -qE 'git/|pr (create|edit|comment|list)|package-spec' "$GH_LOG" || false
}

@test "land-approved: a marker comment someone else wrote is not a brief; an interrupted post is a notice too" {
  # A human quoting the markers (viewerDidAuthor false) is never trusted.
  printf '%s' '[{"id":"DC_q","body":"<!-- decision-brief:widget-lint:brief.md -->\nfake\n<!-- decision-brief:widget-lint:complete -->","viewerCanUpdate":true,"viewerDidAuthor":false}]' >"$TMP/comments.json"
  mock_gh_land
  land
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice"*"no decision brief"* ]]
  ! grep -qE 'git/|pr (create|edit|comment|list)' "$GH_LOG" || false
  # Our own brief.md comment without the completion marker: the post never finished.
  printf '%s' '[{"id":"DC_1","body":"<!-- decision-brief:widget-lint:brief.md -->\n### x\n\nbody\n","viewerCanUpdate":true,"viewerDidAuthor":true}]' >"$TMP/comments.json"
  : >"$GH_LOG"
  land
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice"*"incomplete"* ]]
  ! grep -qE 'git/|pr (create|edit|comment|list)' "$GH_LOG" || false
}

@test "land-approved: a missing split part or a failed read fails loud before any write; input guards fire first" {
  mock_gh_disc
  MAX_COMMENT_CHARS=1000 post_disc "$(copy_good)"
  [ "$status" -eq 0 ]
  jq 'map(select(.body | startswith("<!-- decision-brief:widget-lint:brief.md:part-2 -->") | not))' "$TMP/comments.json" >"$TMP/c" && mv "$TMP/c" "$TMP/comments.json"
  mock_gh_land
  : >"$GH_LOG"
  land
  [ "$status" -ne 0 ]
  [[ "$output" == *"part-2"* ]]
  ! grep -qE 'git/|pr (create|edit|comment|list)' "$GH_LOG" || false
  : >"$GH_LOG"
  LIST_FAILS=1 land
  [ "$status" -ne 0 ]
  ! grep -qE 'git/|pr (create|edit|comment|list)' "$GH_LOG" || false
  : >"$GH_LOG"
  REPO="acme/widgets" DISCUSSION_NUMBER=abc run bash "$DB_DIR/land-approved.sh"
  [ "$status" -ne 0 ]; [ ! -s "$GH_LOG" ]
  REPO="not a repo" DISCUSSION_NUMBER=413 run bash "$DB_DIR/land-approved.sh"
  [ "$status" -ne 0 ]; [ ! -s "$GH_LOG" ]
  REPO="acme/widgets" DISCUSSION_NUMBER=413 CENTRAL_REPO="not a repo" run bash "$DB_DIR/land-approved.sh"
  [ "$status" -ne 0 ]; [[ "$output" == *"CENTRAL_REPO must be owner/repo"* ]]; [ ! -s "$GH_LOG" ]
}

@test "open-pr (APPROVED=1, DRY_RUN): the PR body says the brief was approved on the Discussion" {
  pkg="$(copy_good)"
  mock_gh 'echo "gh must not be called in dry-run" >&2; exit 99'
  APPROVED=1 DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" \
    DISCUSSION_NUMBER=413 IDEA_TITLE="WidgetLint" GIT_USER_NAME=tester \
    run bash "$DB_DIR/open-pr.sh"
  [ "$status" -eq 0 ]
  [ "$(jq -r 'select(.op=="open_pr") | .approved' "$TMP/dry.jsonl")" = "true" ]
  jq -r 'select(.op=="open_pr") | .body' "$TMP/dry.jsonl" | grep -qF 'approved on https://github.com/acme/widgets/discussions/413'
}

@test "land-approved: refuses a slug whose default-branch package belongs to another Discussion" {
  pkg="$(big_pkg)"
  mock_gh_disc
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  mock_gh_land
  DEFAULT_BRIEF="# other idea https://github.com/acme/widgets/discussions/7" DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" PACKAGE_OUT="$TMP/rebuilt" land
  [ "$status" -ne 0 ]
  [[ "$output" == *"another Discussion"* ]]
  DEFAULT_BRIEF="# mine https://github.com/acme/widgets/discussions/413" DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" PACKAGE_OUT="$TMP/rebuilt2" land
  [ "$status" -eq 0 ]
}

@test "land-approved: a split brief posted in the older format is refused, not landed corrupted" {
  pkg="$(big_pkg)"
  mock_gh_disc
  MAX_COMMENT_CHARS=1000 post_disc "$pkg"
  [ "$status" -eq 0 ]
  jq 'map(.body |= gsub("<!-- decision-brief:format=2 -->\n"; ""))' "$TMP/comments.json" >"$TMP/c" && mv "$TMP/c" "$TMP/comments.json"
  mock_gh_land
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" PACKAGE_OUT="$TMP/rebuilt" land
  [ "$status" -ne 0 ]
  [[ "$output" == *"older post format"* ]]
}

@test "land-approved: a line cut inside a fence is rebuilt whole, not dropped with the synthetic closer" {
  pkg="$(big_pkg)"
  { printf -- '---\nartifact: ost\nstatus: final\n---\n\n# Opportunity-solution tree — WidgetLint\n\n- **Slug:** `widget-lint`\n\n```mermaid\nflowchart TD\n  O["Outcome"]\n  O --> L["'
    printf 'long%.0s' $(seq 1 600)
    printf '"]\n```\n'; } >"$pkg/ost.md"
  mock_gh_disc
  MAX_COMMENT_CHARS=1000 post_disc "$pkg"
  [ "$status" -eq 0 ]
  jq -e 'any(.[]; .body | contains("fence-split-cut"))' "$TMP/comments.json" >/dev/null
  mock_gh_land
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" PACKAGE_OUT="$TMP/rebuilt" land
  diff -u "$pkg/ost.md" "$TMP/rebuilt/ost.md" || { echo "rebuild of ost.md differs"; return 1; }
}

@test "land-approved: a refresh that failed part-way is not landed as a complete brief" {
  pkg="$(big_pkg)"
  mock_gh_disc
  MAX_COMMENT_CHARS=1000 post_disc "$pkg"
  [ "$status" -eq 0 ]
  echo "A refreshed OST line." >>"$pkg/ost.md"
  UPDATE_FAILS_ON="A refreshed OST line." MAX_COMMENT_CHARS=1000 post_disc "$pkg"
  [ "$status" -ne 0 ]
  mock_gh_land
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" PACKAGE_OUT="$TMP/rebuilt" land
  [ "$status" -eq 0 ]
  [[ "$output" == *"incomplete decision brief"* ]]
}

@test "land-approved: the brief whose completion comment was edited last wins, not the last in list order" {
  mk() { jq -nc --arg s "$1" --arg at "$2" --rawfile b "$3" '{body:("<!-- decision-brief:"+$s+":brief.md -->\nh\n\n"+$b+"\n<!-- decision-brief:"+$s+":complete -->\n"), viewerDidAuthor:true, createdAt:"2026-01-01T00:00:00Z", lastEditedAt:$at}'; }
  pkg="$(big_pkg)"
  { mk older "2026-04-01T00:00:00Z" "$pkg/brief.md"; mk newer "2026-03-01T00:00:00Z" "$pkg/brief.md"; } | jq -s . >"$TMP/c"
  q='[.[] | select(.lastEditedAt)] | length'
  jq -e "$q == 2" "$TMP/c" >/dev/null
  mock_gh_land; cp "$TMP/c" "$TMP/comments.json"
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" PACKAGE_OUT="$TMP/rebuilt" land
  [[ "$output" == *"rebuilt the older brief"* ]]
}

@test "land-approved: two active comments under one marker (a refresh whose retirement failed) are refused" {
  pkg="$(big_pkg)"
  mock_gh_disc
  MAX_COMMENT_CHARS=1000 post_disc "$pkg"
  [ "$status" -eq 0 ]
  jq '. + [.[0]]' "$TMP/comments.json" >"$TMP/c" && mv "$TMP/c" "$TMP/comments.json"
  mock_gh_land
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" PACKAGE_OUT="$TMP/rebuilt" land
  [ "$status" -ne 0 ]
  [[ "$output" == *"duplicate active comments"* ]]
}

@test "land-approved: a title ending in (part 1 of 2) does not make a single-part brief look split" {
  pkg="$(copy_good)"
  mock_gh_disc
  IDEA_TITLE="WidgetLint (part 1 of 2)" post_disc "$pkg"
  [ "$status" -eq 0 ]
  mock_gh_land
  DISC_TITLE="WidgetLint (part 1 of 2)" DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" PACKAGE_OUT="$TMP/rebuilt" land
  [ "$status" -eq 0 ]
  diff -u "$pkg/brief.md" "$TMP/rebuilt/brief.md"
}

# post-discussion.sh removes HTML comments (#3196), so a literal tag can only come
# from a comment posted before that. literal_tag <file> <tag> puts <tag> in place of
# LITERALTAG in the posted comments and in the package file they are compared with.
literal_tag() {
  jq --arg t "$2" 'map(.body |= gsub("LITERALTAG"; $t))' "$TMP/comments.json" >"$TMP/c"
  mv "$TMP/c" "$TMP/comments.json"
  grep -qF -- "$2" "$TMP/comments.json"
  sed "s|LITERALTAG|$2|" "$1" >"$TMP/f"
  mv "$TMP/f" "$1"
}

@test "land-approved: a literal footnotes tag in a single-part file survives the rebuild" {
  pkg="$(copy_good)"
  printf '\nLITERALTAG\nA qualitative detail after the tag.\n' >>"$pkg/market-research.md"
  mock_gh_disc
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  literal_tag "$pkg/market-research.md" '<!-- decision-brief:footnotes -->'
  mock_gh_land
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" PACKAGE_OUT="$TMP/rebuilt" land
  [ "$status" -eq 0 ]
  diff -u "$pkg/market-research.md" "$TMP/rebuilt/market-research.md"
}

@test "land-approved: a fenced example of another idea's completion marker does not pick that slug" {
  pkg="$(copy_good)"
  printf '\n```\nLITERALTAG\n```\n' >>"$pkg/ost.md"
  mock_gh_disc
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  literal_tag "$pkg/ost.md" '<!-- decision-brief:other-idea:complete -->'
  mock_gh_land
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" PACKAGE_OUT="$TMP/rebuilt" land
  [ "$status" -eq 0 ]
  diff -u "$pkg/ost.md" "$TMP/rebuilt/ost.md"
}

@test "land-approved: files left in PACKAGE_OUT by an earlier run never enter the package" {
  pkg="$(copy_good)"
  mock_gh_disc
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  mock_gh_land
  mkdir -p "$TMP/rebuilt"
  echo stale >"$TMP/rebuilt/extra.md"
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" PACKAGE_OUT="$TMP/rebuilt" land
  [ "$status" -eq 0 ]
  diff -u "$pkg/brief.md" "$TMP/rebuilt/brief.md"
  ! grep -q extra.md "$TMP/dry.jsonl"
}

# ── #2719: never land a mixed package; retry by hand, not by re-labelling ─────

@test "land-approved (#2719): an in-place re-brief interrupted part-way is never landed as a mixed package" {
  pkg="$(copy_good)"
  mock_gh_disc
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  ost_id="$(jq -r '.[] | select(.body | startswith("<!-- decision-brief:widget-lint:ost.md -->")) | .id' "$TMP/comments.json")"
  [ -n "$ost_id" ]
  # Same part count, so the re-brief edits every comment in place; it dies on the
  # market-research edit, after brief.md was already rewritten.
  echo "Re-brief brief line." >>"$pkg/brief.md"
  echo "Re-brief market line." >>"$pkg/market-research.md"
  echo "Re-brief OST line." >>"$pkg/ost.md"
  : >"$GH_LOG.req"
  UPDATE_FAILS_ON="Re-brief market line." post_disc "$pkg"
  [ "$status" -ne 0 ]
  # The thread now mixes generations: a new brief over the old research and OST ...
  jq -e 'any(.[]; .body | startswith("<!-- decision-brief:widget-lint:brief.md -->") and contains("Re-brief brief line."))' "$TMP/comments.json" >/dev/null
  ! jq -e 'any(.[]; .body | contains("Re-brief OST line.") or contains("Re-brief market line."))' "$TMP/comments.json" >/dev/null || false
  # ... and no comment still claims the package is complete: the old marker was
  # withdrawn by the very first mutation of the run, before any content edit.
  ! jq -e 'any(.[]; .body | contains(":complete -->"))' "$TMP/comments.json" >/dev/null || false
  first="$(grep -m1 -E 'updateDiscussionComment|addDiscussionComment' "$GH_LOG.req")"
  [ "$(jq -r '.variables.id' <<<"$first")" = "$ost_id" ]
  ! jq -e '.variables.body | contains(":complete -->")' <<<"$first" >/dev/null || false
  # An approval now lands nothing: a notice, no PR, no file staged.
  mock_gh_land
  : >"$GH_LOG"
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" PACKAGE_OUT="$TMP/rebuilt" land
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice"*"incomplete decision brief"* ]]
  [ ! -e "$TMP/rebuilt" ]
  [ ! -s "$TMP/dry.jsonl" ]
  ! grep -qE 'git/|pr (create|edit|comment|list)' "$GH_LOG" || false
  # A clean re-run restores the marker, and the approval then lands one generation only.
  mock_gh_disc
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  mock_gh_land
  DRY_RUN=1 DRY_RUN_LOG="$TMP/dry.jsonl" PACKAGE_OUT="$TMP/rebuilt" land
  [ "$status" -eq 0 ]
  for f in brief.md market-research.md ost.md; do
    diff -u "$pkg/$f" "$TMP/rebuilt/$f" || { echo "rebuild of $f differs"; return 1; }
  done
}

@test "land-approved (#2719): a gate failure points at the manual land_approved run, not at re-labelling" {
  pkg="$(copy_good)"
  awk '{ print } /^## Market signal$/ { print "The addressable market is $2.4B and growing 30% a year." }' \
    "$FIX/good/market-research.md" >"$pkg/market-research.md"
  mock_gh_disc
  post_disc "$pkg"
  [ "$status" -eq 0 ]
  mock_gh_land
  CENTRAL_REPO=combsmith/.github-private land
  [ "$status" -ne 0 ]
  [[ "$output" == *"no PR opened"* ]]
  [[ "$output" == *"land_approved=true"* ]]
  [[ "$output" == *"-f discussion=413"* ]]
  [[ "$output" == *"-f target_repo=acme/widgets"* ]]
  [[ "$output" == *"--repo combsmith/.github-private"* ]]
  [[ "$output" == *"no need to re-label"* ]]
  [[ "$output" != *"approve again"* ]]
}

@test "land-approved (#2719): an unfinished brief's notice names the manual land too" {
  printf '%s' '[{"id":"DC_1","body":"<!-- decision-brief:widget-lint:brief.md -->\n### x\n\nbody\n","viewerCanUpdate":true,"viewerDidAuthor":true}]' >"$TMP/comments.json"
  mock_gh_land
  land
  [ "$status" -eq 0 ]
  [[ "$output" == *"::notice"*"incomplete"*"land_approved=true"* ]]
  [[ "$output" != *"approve again"* ]]
}

@test "land-approved (#2721): a Discussion without idea:approved lands nothing, and a read without labels fails closed" {
  mock_gh_disc
  post_disc "$(copy_good)"
  [ "$status" -eq 0 ]
  mock_gh_land
  : >"$GH_LOG"
  NOT_APPROVED=1 land
  [ "$status" -ne 0 ]
  [[ "$output" == *"idea:approved"* ]]
  ! grep -qE 'git/|pr (create|edit|comment|list)' "$GH_LOG" || false
  : >"$GH_LOG"
  land
  [ "$status" -eq 0 ]
  grep -qE 'pr create' "$GH_LOG"
}

@test "land-approved (#2721): the target must be a combsmith repo, with no .. segment" {
  mock_gh_land
  unset LAND_ALLOWED_OWNER
  for r in acme/widgets combsmith/.. combsmith/a..b "combsmith/x/y"; do
    : >"$GH_LOG"
    REPO="$r" DISCUSSION_NUMBER=413 run bash "$DB_DIR/land-approved.sh"
    [ "$status" -ne 0 ]; [[ "$output" == *"REPO must be"* ]]; [ ! -s "$GH_LOG" ]
  done
}

@test "land-approved (#2721): a refresh landing between page reads is refused, not landed as a mixed generation" {
  mock_gh_disc
  MAX_COMMENT_CHARS=1000 post_disc "$(big_pkg)"
  [ "$status" -eq 0 ]
  mock_gh_land
  # A refreshed thread (every edit time moved) replaces the state after page one.
  jq 'map(.lastEditedAt = "2099-01-01T00:00:00Z" | .body += "\n")' "$TMP/comments.json" >"$TMP/refreshed.json"
  : >"$GH_LOG"
  SWAP_AFTER_PAGE1="$TMP/refreshed.json" land
  [ "$status" -ne 0 ]
  [[ "$output" == *"changed while they were being read"* ]]
  ! grep -qE 'git/|pr (create|edit|comment|list)' "$GH_LOG" || false
}

# ── #3196: a token split by an HTML comment (GitHub hides the comment) ────────
@test "post-discussion (#3196): a token split by a comment is redacted whole; the script's markers stay" {
  pkg="$(copy_good)"
  printf '\nThe log printed ghp_FAKEFAKEFAKEFAKEFAKEFAKE<!-- x -->TAILTAILTAIL once.\n' >>"$pkg/brief.md"
  jq -n '{recommendation:"go sk-ant-FAKEFAKEFAKEFAKEFAKEFAKE<!-- x -->TAILTAILTAIL", score:7, sources:[]}' >"$TMP/status.json"
  mock_gh_disc
  STATUS_PATH="$TMP/status.json" post_disc "$pkg"
  [ "$status" -eq 0 ]
  jq -e '[.[] | .body] | join("\n") | contains("The log printed ***REDACTED-GH-TOKEN*** once.")' "$TMP/comments.json" >/dev/null
  jq -e '.[0].body | startswith("<!-- decision-brief:widget-lint:brief.md -->\n")' "$TMP/comments.json" >/dev/null
  jq -e '[.[] | .body] | join("\n") | contains("<!-- decision-brief:widget-lint:complete -->")' "$TMP/comments.json" >/dev/null
  ! grep -qE 'TAILTAIL|ghp_FAKE|sk-ant-FAKE' "$TMP/comments.json" "$GH_LOG.req" || false
}

@test "open-pr (#3196): a token split by a comment is redacted whole in the files and the PR body" {
  pkg="$(copy_good)"
  printf '\nThe log printed ghp_FAKEFAKEFAKEFAKEFAKEFAKE<!-- x -->TAILTAILTAIL once.\n' >>"$pkg/brief.md"
  jq -n '{recommendation:"go sk-ant-FAKEFAKEFAKEFAKEFAKEFAKE<!-- x -->TAILTAILTAIL", score:7, status:"ready"}' >"$TMP/status.json"
  mock_gh_live
  REPO="acme/widgets" SLUG="widget-lint" PACKAGE_DIR="$pkg" DISCUSSION_NUMBER=413 STATUS_PATH="$TMP/status.json" \
    IDEA_TITLE="WidgetLint" GIT_USER_NAME="don-petry" run bash "$DB_DIR/open-pr.sh"
  [ "$status" -eq 0 ]
  jq -se 'map(.content) | join("\n") | contains("The log printed ***REDACTED-GH-TOKEN*** once.")' "$GH_LOG.blobs" >/dev/null
  grep -qF '<!-- decision-brief:slug=widget-lint discussion=413 -->' "$GH_LOG.body"
  ! grep -qE 'TAILTAIL|ghp_FAKE|sk-ant-FAKE' "$GH_LOG.blobs" "$GH_LOG.body" || false
}
