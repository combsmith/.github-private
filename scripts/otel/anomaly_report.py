#!/usr/bin/env python3
"""anomaly_report.py: the weekly OTel anomaly report (#2889, part of #2882,
epic #2703). Standard library only.

Renders one Markdown report from the outputs of the five #2882 analyses
and the prompt-cache query, as scripts/otel-anomaly-report.sh collects them in one directory:

  run-features.csv          otel/athena/queries/run-features.sql (#2883)
  run-features-window.csv   the same, cut by the `window` command below
  run-outliers-mad.csv      otel/athena/queries/run-outliers-mad.sql (#2884)
  changepoints.tsv          scripts/otel/changepoints.py over
                            persona-daily-series.sql (#2885)
  tool-loops.csv            otel/athena/queries/tool-loops.sql (#2886)
  cost-per-outcome.csv      otel/athena/queries/cost-per-outcome.sql (#2887)
  iforest.tsv               scripts/otel/run_anomalies.py (#2888)
  cache-efficiency.csv      otel/athena/queries/cache-efficiency.sql (#3040):
                            the Prompt cache section, no flag on a run

An analysis whose file is missing, or that left <name>.error beside it, is
reported as "not run" with the error's first line.

Only settled CI runs (unsettled = false) whose first event falls in the
window, START..END, are analysed; every flag on any other run is dropped.

Privacy (#2882; the report is a public issue). A repository is public only when
it is on the public_repositories list of cost-per-outcome.sql and is not a
*-ghsa-* advisory fork; every other repository, an empty one included, is
private. A private repository's runs appear only as counts: never its name, PR
or run link. Every line of the output is then scrubbed of ARNs, s3:// URIs, the
telemetry bucket's name and any other 12-digit number (an AWS account ID).

The `results` command writes the change-point and Isolation Forest results of
the same directory as CSV rows for otel_agent.anomaly_results
(otel/athena/ddl/60-anomaly_results.sql, #2907): one row per change point dated
in the window, per flagged window run, and per "insufficient data" or "skipped"
entry. The table is in the private telemetry store, so repositories are kept
as they are; it is never published.

Investigation issues (#2910): the `detect` and `plan` commands are in
anomaly_issues.py, which reads the thresholds from otel/anomaly-thresholds.json.

Usage:
  anomaly_report.py window --start S --end E IN.csv OUT.csv
  anomaly_report.py render --dir D --start S --end E --week W
  anomaly_report.py results --dir D --start S --end E
  anomaly_report.py scrub            (standard input to standard output)
  anomaly_report.py detect ...       (anomaly_issues.py detect)
  anomaly_report.py plan ...         (anomaly_issues.py plan)

Exit status: 0 on success; 2 on bad input.
"""

import argparse
import csv
import datetime
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
PUBLIC_SQL = os.path.join(HERE, "..", "..", "otel", "athena", "queries", "cost-per-outcome.sql")

MARKER = "<!-- otel-anomaly-report week-of={week} -->"

# Method keys, in report order, with their display names.
MAD, IFOREST, LOOPS, CPO = "mad", "iforest", "loops", "cpo"
METHODS = [
    (MAD, "MAD baselines", "#2884"),
    (IFOREST, "Isolation Forest", "#2888"),
    (LOOPS, "tool loops", "#2886"),
    (CPO, "cost per outcome", "#2887"),
]
METHOD_NAME = {k: n for k, n, _ in METHODS}

# tool-loops.sql floors (its params CTE, #2886 defaults). A measure trips at or
# above both its floor and the persona p99 the query outputs beside it as
# <measure>_p99 (#2914); an empty p99 (a persona under 20 sessions, or an
# older result without the column) leaves the floor alone.
LOOP_MEASURES = [
    ("longest_same_tool_run", 8, "loop_tool_names"),
    ("longest_failure_streak", 4, "failure_streak_tool_names"),
    ("retries_after_failure", 6, "retry_tool_names"),
]
# run-outliers-mad.sql's params.z_threshold default (#2935). A flagged row
# under it (a saved query registered before the threshold moved from 3.5) is
# not counted, so the report and the query flag the same runs.
MAD_Z_THRESHOLD = 5.0
# A work item with no successful attempt is flagged when at least this many of
# its attempts failed or were held: spend that repeatedly did not turn into a
# result. Personas with no outcome record (all but dev-lead) never reach it.
CPO_MIN_FAILED_OR_HELD = 2
# Churn (#3037): the report lists this many work items, among those with at
# least CHURN_MIN_RUNS runs. The filing threshold is in otel/anomaly-thresholds.json.
CHURN_TOP = 10
CHURN_MIN_RUNS = 2
# A run this short did little more than look (the issue's own cut).
SHORT_RUN_TURNS = 2
# Prompt cache (#3040): persona and model rows listed, largest spend first.
CACHE_TOP = 20
# #2882: no share, rate or percentile for a group smaller than this.
MIN_GROUP_RUNS = 20
# docs/prompt-cache-ttl.md, "Break-even rule": what a token costs, as a multiple
# of the input price, when it is read from cache and when it is written.
CACHE_READ = 0.1
CACHE_WRITE = {"5m": 1.25, "1h": 2.0}
# Isolation Forest rows listed per persona (run_anomalies.py --top).
IFOREST_TOP = 5
# Run links listed per cluster before "and N more".
MAX_LINKS = 10
# GitHub's issue body limit is 65,536 characters; keep a margin.
MAX_BODY = 60000

SIZE_METRICS = {"cost_usd", "model_turns", "tool_calls", "duration_min", "max_context",
                "distinct_tools", "subagent_runs", "compactions", "bash_share"}


def die(msg):
    print(f"anomaly_report: {msg}", file=sys.stderr)
    sys.exit(2)


# ---------------------------------------------------------------------------
# privacy
# ---------------------------------------------------------------------------

RUN_URL = re.compile(r"https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/actions/runs/\d+(?:/attempts/\d+)?")


def scrub(text):
    """Remove ARNs, s3:// URIs, the bucket name and 12-digit numbers. A run
    link keeps its run ID: it is built only for a public repository."""
    text = re.sub(r"arn:aws[a-z-]*:[^\s|)\]]*", "<arn>", text)
    text = re.sub(r"s3://[^\s|)\]]*", "<s3>", text)
    text = re.sub(r"otel-agent-telemetry-[A-Za-z0-9-]*", "<bucket>", text)
    out, last = [], 0
    for m in RUN_URL.finditer(text):
        out.append(re.sub(r"(?<!\d)\d{12}(?!\d)", "<id>", text[last:m.start()]))
        out.append(m.group(0))
        last = m.end()
    out.append(re.sub(r"(?<!\d)\d{12}(?!\d)", "<id>", text[last:]))
    return "".join(out)


def load_public(path=PUBLIC_SQL):
    try:
        with open(path, encoding="utf-8") as f:
            sql = f.read()
    except OSError as e:
        die(f"cannot read the public repository list in {path}: {e.strerror}")
    m = re.search(r"public_repositories AS \(.*?ARRAY\[(.*?)\]\s*AS names", sql, re.S)
    if not m:
        die("no public_repositories list in cost-per-outcome.sql")
    names = set(re.findall(r"'([^']+)'", m.group(1)))
    if not names:
        die("the public_repositories list is empty")
    return names


def is_public(repo, public):
    return bool(repo) and repo in public and "-ghsa-" not in repo


# ---------------------------------------------------------------------------
# input
# ---------------------------------------------------------------------------

def clean(text):
    return " ".join((text or "").replace("|", "/").split())


def read_csv(path):
    with open(path, newline="", encoding="utf-8") as f:
        return list(csv.DictReader(f))


def run_key(row):
    return (clean(row.get("repository")), clean(row.get("run_id")), clean(row.get("run_attempt")))


def in_window(row, start, end):
    if (row.get("unsettled") or "").strip().lower() != "false":
        return False
    day = (row.get("first_event_ts") or "").strip()[:10]
    return start <= day <= end


def error_of(d, name):
    """The analysis' error text, or None. Missing output counts as an error."""
    err = os.path.join(d, name + ".error")
    if os.path.exists(err):
        with open(err, encoding="utf-8", errors="replace") as f:
            first = (f.read().strip().splitlines() or ["failed"])[0]
        return clean(first)[:200] or "failed"
    return None


def parse_tools(text):
    text = (text or "").strip()
    if text.startswith("[") and text.endswith("]"):
        text = text[1:-1]
    return sorted({t.strip() for t in text.split(",") if t.strip()})


# ---------------------------------------------------------------------------
# the analyses
# ---------------------------------------------------------------------------

class Flags:
    """Every flag: (method, run key, metric, tool)."""

    def __init__(self):
        self.items = []
        self.status = {}     # method -> None (ran) or error text
        self.skipped = {}    # method -> [text]

    def add(self, method, key, metric, tool=""):
        # A run flagged on one metric by both MAD baselines is one flag.
        item = (method, key, metric, tool)
        if item not in self.items:
            self.items.append(item)

    def runs(self, method):
        return {k for m, k, _, _ in self.items if m == method}


def load_mad(d, runs, flags):
    name = "run-outliers-mad"
    path = os.path.join(d, name + ".csv")
    err = error_of(d, name) or (None if os.path.exists(path) else "no result")
    flags.status[MAD] = err
    if err:
        return
    skipped = []
    for row in read_csv(path):
        kind = (row.get("row_type") or "").strip()
        if kind == "too_few_runs":
            if (row.get("baseline") or "").strip() == "persona":
                # a group is a persona and run kind (#2935); an older result
                # has no run_kind column
                run_kind = clean(row.get("run_kind"))
                kind_text = f"{run_kind}, " if run_kind else ""
                skipped.append(f"{clean(row.get('persona')) or '(no persona)'} ({kind_text}{clean(row.get('group_runs'))} runs)")
            continue
        if kind != "flagged" or (row.get("unsettled") or "").strip().lower() != "false":
            continue
        try:
            if abs(float(row.get("z_score") or "")) < MAD_Z_THRESHOLD:
                continue
        except ValueError:
            continue
        key = run_key(row)
        if key in runs:
            flags.add(MAD, key, clean(row.get("metric")))
    flags.skipped[MAD] = sorted(set(skipped))


def load_iforest(d, runs, flags):
    name = "iforest"
    path = os.path.join(d, name + ".tsv")
    err = error_of(d, name) or (None if os.path.exists(path) else "no result")
    flags.status[IFOREST] = err
    if err:
        return
    skipped = []
    header = None
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            m = re.match(r"^## (.+): skipped: (\d+) runs$", line)
            if m:
                skipped.append(f"{clean(m.group(1))} ({m.group(2)} runs)")
                continue
            if line.startswith("## ") or not line.strip():
                header = None
                continue
            cols = line.split("\t")
            if cols[0] == "rank":
                header = cols
                continue
            if header is None or len(cols) != len(header):
                continue
            row = dict(zip(header, cols))
            key = run_key(row)
            if key not in runs:
                continue
            first = (row.get("most_deviant_features") or "").split(";")[0].strip()
            flags.add(IFOREST, key, first.split(" ")[0] if first else "combination")
    flags.skipped[IFOREST] = skipped


def load_loops(d, runs, flags):
    name = "tool-loops"
    path = os.path.join(d, name + ".csv")
    err = error_of(d, name) or (None if os.path.exists(path) else "no result")
    flags.status[LOOPS] = err
    if err:
        return
    for row in read_csv(path):
        if (row.get("raw_source") or "").strip() != "ci":
            continue
        key = run_key(row)
        if key not in runs:
            continue
        for measure, threshold, tools_col in LOOP_MEASURES:
            try:
                value = float((row.get(measure) or "0").strip() or 0)
            except ValueError:
                continue
            try:
                p99 = float((row.get(measure + "_p99") or "").strip() or 0)
            except ValueError:
                p99 = 0
            if value >= max(threshold, p99):
                flags.add(LOOPS, key, measure, ", ".join(parse_tools(row.get(tools_col))))


def load_cpo(d, runs, flags, public):
    name = "cost-per-outcome"
    path = os.path.join(d, name + ".csv")
    err = error_of(d, name) or (None if os.path.exists(path) else "no result")
    flags.status[CPO] = err
    if err:
        return

    def num(row, col):
        try:
            return int(float((row.get(col) or "0").strip() or 0))
        except ValueError:
            return 0

    items = set()
    for row in read_csv(path):
        if (row.get("grain") or "").strip() != "work_item_no_success":
            continue
        # failed and held overlap (an attempt can be both), so the sum is capped
        # at the row's attempts: one attempt never counts twice.
        bad = num(row, "failed_attempts") + num(row, "held_attempts")
        if "attempts" in row:
            bad = min(bad, num(row, "attempts"))
        if bad < CPO_MIN_FAILED_OR_HELD:
            continue
        # The row's counts include any unsettled attempt; only a fully settled
        # row establishes the threshold over settled attempts.
        if (row.get("unsettled") or "").strip().lower() != "false":
            continue
        repo = clean(row.get("repository"))
        # A private row folds every private work item into one aggregate over 30
        # days, unsettled attempts included: neither the per-item threshold nor
        # window membership can be established, so it is not counted. Private
        # runs still appear through the per-run flags, as counts.
        if not is_public(repo, public):
            continue
        items.add((repo, clean(row.get("work_item_kind")), clean(row.get("work_item_number"))))
    for key, row in runs.items():
        pr, issue = clean(row.get("pr_number")), clean(row.get("issue_number"))
        item = (key[0], "pr", pr) if pr else (key[0], "issue", issue) if issue else None
        if item in items:
            flags.add(CPO, key, "no_success")


def load_changepoints(d, start, end):
    """(error or None, change rows, personas with insufficient data)."""
    name = "changepoints"
    path = os.path.join(d, name + ".tsv")
    err = error_of(d, name) or (None if os.path.exists(path) else "no result")
    if err:
        return err, [], []
    changes, short = [], set()
    with open(path, encoding="utf-8") as f:
        for line in f:
            cols = line.rstrip("\n").split("\t")
            if len(cols) < 7 or cols[0] == "result":
                continue
            result, persona, series, date, before, after, nearby = (clean(c) for c in cols[:7])
            if result == "change" and start <= date <= end:
                changes.append((persona, series, date, before, after, nearby))
            elif result == "insufficient data":
                short.add(persona)
    return None, changes, sorted(short)


# ---------------------------------------------------------------------------
# clusters
# ---------------------------------------------------------------------------

def clusters_of(flags, runs):
    """Union runs that share (persona, metric, tool). Returns (clusters,
    singles): a cluster has two or more runs, or one run flagged by two or more
    methods; the rest are single flags."""
    parent = {}

    def find(x):
        while parent.setdefault(x, x) != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    by_group = {}
    for method, key, metric, tool in flags.items:
        find(key)
        persona = clean(runs[key].get("persona")) or "(no persona)"
        by_group.setdefault((persona, metric, tool), []).append(key)
    for keys in by_group.values():
        for k in keys[1:]:
            parent[find(k)] = find(keys[0])
    comps = {}
    for key in parent:
        comps.setdefault(find(key), set()).add(key)
    clusters, singles = [], []
    for members in comps.values():
        items = [f for f in flags.items if f[1] in members]
        methods = {f[0] for f in items}
        multi = any(len({f[0] for f in items if f[1] == k}) > 1 for k in members)
        (clusters if len(members) > 1 or multi else singles).append((sorted(members), items, methods))
    def order(c):
        return (-len(c[0]), -len(c[2]), c[0])
    return sorted(clusters, key=order), sorted(singles, key=order)


def hypothesis(items, members, runs):
    methods = {f[0] for f in items}
    metrics = sorted({f[2] for f in items})
    tools = sorted({t for f in items for t in f[3].split(", ") if t})
    loop_metrics = {m for m, _, _ in LOOP_MEASURES}
    if LOOPS in methods:
        what = "repeated or failing" if "longest_failure_streak" in metrics or "retries_after_failure" in metrics else "repeated"
        text = (f"Tool loop: {what} {', '.join(tools) or 'tool'} calls; likely a command or test "
                "that keeps failing or a step the agent cannot get past. Read the run log around the streak.")
    elif "tool_failures" in metrics:
        text = "Tool failures above the persona's normal; look for a broken tool, a permission or an environment change."
    elif CPO in methods and len(methods) == 1:
        text = "Spend without a clean result: repeated failed or held attempts on the same work item."
    elif set(metrics) <= SIZE_METRICS:
        named = ", ".join(m for m in metrics if m not in loop_metrics)
        text = (f"Bigger or longer runs than the persona's normal ({named}); a larger task, "
                "or the agent going in circles.")
    else:
        text = f"Unusual mix of measures ({', '.join(metrics)}); read the runs to name a cause."
    if len(members) > 1:
        versions = {clean(runs[k].get("service_version")) for k in members}
        rings = {clean(runs[k].get("ring")) for k in members}
        same = []
        if len(versions) == 1 and "" not in versions:
            same.append(f"Claude Code {versions.pop()}")
        if len(rings) == 1 and "" not in rings:
            same.append(f"ring {rings.pop()}")
        if same:
            text += f" All on {', '.join(same)}."
    return text


def run_link(key, row, public):
    repo, run_id, attempt = key
    if not is_public(repo, public) or not run_id.isdigit():
        return None
    attempt = attempt if attempt.isdigit() else "1"
    wf = clean(row.get("workflow")) or "run"
    link = f"[{repo} · {wf} · attempt {attempt}](https://github.com/{repo}/actions/runs/{run_id}/attempts/{attempt})"
    pr, issue = clean(row.get("pr_number")), clean(row.get("issue_number"))
    if pr.isdigit():
        link += f" ([PR #{pr}](https://github.com/{repo}/pull/{pr}))"
    elif issue.isdigit():
        link += f" ([issue #{issue}](https://github.com/{repo}/issues/{issue}))"
    return link


def private_count(n):
    return f"{n} run{'s' if n != 1 else ''} in {'a private repository' if n == 1 else 'private repositories'}"


def methods_text(items):
    parts = []
    for m, name, _ in METHODS:
        n = len({f[1] for f in items if f[0] == m})
        if n:
            parts.append(f"{name} ({n} run{'s' if n != 1 else ''})")
    return ", ".join(parts)


def run_lines(members, runs, public):
    links, private = [], 0
    for k in members:
        link = run_link(k, runs[k], public)
        if link:
            links.append(link)
        else:
            private += 1
    out = [f"  - {l}" for l in links[:MAX_LINKS]]
    if len(links) > MAX_LINKS:
        out.append(f"  - and {len(links) - MAX_LINKS} more")
    if private:
        out.append(f"  - {private_count(private)}")
    return out


# ---------------------------------------------------------------------------
# churn (#3037)
# ---------------------------------------------------------------------------

def work_item(key, row):
    """The (repository, kind, number) a run worked on: its PR, else its issue.
    None when it carries neither."""
    pr, issue = clean(row.get("pr_number")), clean(row.get("issue_number"))
    return (key[0], "pr", pr) if pr else (key[0], "issue", issue) if issue else None


def runs_by_item(runs):
    items = {}
    for key, row in runs.items():
        item = work_item(key, row)
        if item:
            items.setdefault(item, []).append(key)
    return items


def item_label(item):
    repo, kind, num = item
    return f"{repo} {'PR' if kind == 'pr' else 'issue'} #{num}"


def item_link(item):
    """Only for a public repository's work item."""
    repo, kind, num = item
    if not num.isdigit():
        return item_label(item)
    return f"[{item_label(item)}](https://github.com/{repo}/{'pull' if kind == 'pr' else 'issues'}/{num})"


def number(row, col):
    try:
        return float((row.get(col) or "").strip())
    except ValueError:
        return None


def churn_stats(keys, runs):
    """(cost, no-edit share, short-run share) of a work item's runs, the shares
    as text. A share is over the runs that carry the measure: n/a when none does
    (run features from before the edit_calls column)."""
    def share(col, limit):
        values = [v for v in (number(runs[k], col) for k in keys) if v is not None]
        return f"{sum(v <= limit for v in values) / len(values) * 100:.0f}%" if values else "n/a"
    cost = sum(number(runs[k], "cost_usd") or 0 for k in keys)
    return cost, share("edit_calls", 0), share("model_turns", SHORT_RUN_TURNS)


def churn_section(runs, start, end, public):
    """The report's Churn section: the work items with the most runs. Empty when
    no work item had CHURN_MIN_RUNS runs."""
    ranked = [(item, keys) + churn_stats(keys, runs) for item, keys in runs_by_item(runs).items()
              if len(keys) >= CHURN_MIN_RUNS]
    if not ranked:
        return []
    ranked.sort(key=lambda x: (-len(x[1]), -x[2], x[0]))
    pub = [x for x in ranked if is_public(x[0][0], public)]
    priv = [x for x in ranked if not is_public(x[0][0], public)]
    out = ["", "## Churn", "",
           f"Work items with the most runs in {start} .. {end}, whatever each run concluded (#3037). "
           "No edit: runs with no Edit or Write tool result; a run can still edit through Bash, which is not "
           "visible here. Costs are list-price estimates."]
    if pub:
        out += ["", f"| Work item | Runs | Cost | No edit | {SHORT_RUN_TURNS} turns or fewer |", "|---|---|---|---|---|"]
        for item, keys, cost, no_edit, short in pub[:CHURN_TOP]:
            out.append(f"| {item_link(item)} | {len(keys)} | ${cost:,.2f} | {no_edit} | {short} |")
    rest = len(pub) - CHURN_TOP
    if rest > 0:
        out += ["", f"and {rest} more work item{'s' if rest != 1 else ''} with {CHURN_MIN_RUNS} or more runs."]
    if priv:
        n = sum(len(x[1]) for x in priv)
        out += ["", f"Plus {len(priv)} work item{'s' if len(priv) != 1 else ''} in private repositories "
                f"({n} runs), not named."]
    return out


# ---------------------------------------------------------------------------
# prompt cache (#3040)
# ---------------------------------------------------------------------------

def recommend_ttl(under_5m, from_5_to_60m, fresh):
    """(TTL, {TTL: cost}) for a main conversation's cached prompt tokens, by the
    pause since their prefix was last used: under 5 minutes, 5 to 60 minutes, or
    fresh (new, or idle for longer). The cheapest of `5m`, `1h` and `none` (no
    caching), so the break-even rule of docs/prompt-cache-ttl.md: 1h beats 5m only
    when the tokens re-read after 5 to 60 minutes exceed 0.65 x those it writes.
    (None, costs) when there are no such tokens."""
    costs = {
        "5m": CACHE_READ * under_5m + CACHE_WRITE["5m"] * (from_5_to_60m + fresh),
        "1h": CACHE_READ * (under_5m + from_5_to_60m) + CACHE_WRITE["1h"] * fresh,
        "none": under_5m + from_5_to_60m + fresh,
    }
    return (min(costs, key=costs.get) if costs["none"] > 0 else None), costs


def configured_ttl(persona, ttl_cfg):
    return ttl_cfg["configured"].get(persona, ttl_cfg["default"])


def ttl_of(row):
    """recommend_ttl for a `persona` row; no recommendation under MIN_GROUP_RUNS runs."""
    if (number(row, "runs") or 0) < MIN_GROUP_RUNS:
        return None, {}
    return recommend_ttl(*(number(row, c) or 0 for c in ("reuse_under_5m_usd", "reuse_5_60m_usd", "fresh_usd")))


def cache_section(d, start, end, days, ttl_cfg):
    """The report's Prompt cache section: a table per persona and model, then one
    TTL recommendation line per persona. Empty when CI made no API request."""
    head = ["", "## Prompt cache", ""]
    path = os.path.join(d, "cache-efficiency.csv")
    err = error_of(d, "cache-efficiency") or (None if os.path.exists(path) else "no result")
    if err:
        return head + [f"Not run: {err}"]
    rows = read_csv(path)
    if not rows:
        return []

    def count(row, col):
        return int(number(row, col) or 0)

    def pct(value):
        return "n/a" if value is None else f"{value * 100:.1f}%"

    def by_cost(grain):
        return sorted((r for r in rows if r.get("grain") == grain),
                      key=lambda r: (-(number(r, "cost_usd") or 0), clean(r.get("persona")), clean(r.get("model"))))

    out = head + [
        f"CI API requests dated {start} .. {end} (#3040). Cache writes: their share of the list-price estimate. "
        "Turn 1: the median over sessions of what the main conversation's first request wrote. Rebuilds: main "
        "conversation requests that wrote more than they read after a pause longer than the cache lifetime. "
        f"A group under {MIN_GROUP_RUNS} runs shows its counts only.", "",
        "| Persona | Model | Runs | Hit ratio | Cache writes, share of cost | Turn-1 write tokens | "
        "Rebuilds after a pause over the TTL | Write tokens 5m / 1h |",
        "|---|---|---|---|---|---|---|---|"]
    groups = by_cost("persona_model")
    for r in groups[:CACHE_TOP]:
        if count(r, "runs") < MIN_GROUP_RUNS:
            cells = ["-", "-", "-", str(count(r, "rebuilds_over_ttl")), "-"]
        else:
            turn1 = number(r, "turn1_write_tokens_p50")
            w5m, w1h = count(r, "write_5m_tokens"), count(r, "write_1h_tokens")
            # the split is missing until the collector keeps it (#3039)
            split = f"{100 * w5m / (w5m + w1h):.0f}% / {100 * w1h / (w5m + w1h):.0f}%" if w5m + w1h else "n/a"
            cells = [pct(number(r, "hit_ratio")), pct(number(r, "cache_write_usd_share")),
                     "n/a" if turn1 is None else f"{turn1:,.0f}", str(count(r, "rebuilds_over_ttl")), split]
        out.append(f"| {clean(r.get('persona'))} | {clean(r.get('model'))} | {count(r, 'runs')} | " + " | ".join(cells) + " |")
    if len(groups) > CACHE_TOP:
        out += ["", f"and {len(groups) - CACHE_TOP} more."]
    out += ["", "**Recommended cache TTL** for the main conversation, by the break-even rule in "
            "`docs/prompt-cache-ttl.md`. Costs are the cached prompt's list-price estimate per week under each choice.", ""]
    for r in by_cost("persona"):
        persona = clean(r.get("persona"))
        ttl, costs = ttl_of(r)
        if ttl is None:
            runs = count(r, "runs")
            why = f"{runs} runs, under {MIN_GROUP_RUNS}" if runs < MIN_GROUP_RUNS else "no cached prompt tokens with a known price"
            out.append(f"- {persona}: no recommendation ({why}).")
            continue
        conf = configured_ttl(persona, ttl_cfg)
        week = ", ".join(f"{k} ${costs[k] * 7 / days:,.2f}" for k in ("none", "5m", "1h"))
        out.append(f"- {persona}: **{ttl}**, {'as configured' if ttl == conf else f'configured {conf}'}. "
                   f"Requests by pause: {count(r, 'gaps_under_5m'):,} up to 5 minutes, {count(r, 'gaps_5_60m'):,} "
                   f"of 5 to 60, {count(r, 'gaps_over_60m'):,} over 60. A week: {week}.")
    return out


# ---------------------------------------------------------------------------
# render
# ---------------------------------------------------------------------------

def render(d, start, end, week, public, ttl_cfg):
    rf_path = os.path.join(d, "run-features-window.csv")
    if not os.path.exists(rf_path):
        die(f"{rf_path}: no windowed run features (run the window command first)")
    runs = {}
    for row in read_csv(rf_path):
        if in_window(row, start, end):
            runs[run_key(row)] = row

    flags = Flags()
    load_mad(d, runs, flags)
    load_iforest(d, runs, flags)
    load_loops(d, runs, flags)
    load_cpo(d, runs, flags, public)
    cp_err, changes, cp_short = load_changepoints(d, start, end)

    head = [MARKER.format(week=week), ""]
    days = (datetime.date.fromisoformat(end) - datetime.date.fromisoformat(start)).days + 1
    usage = churn_section(runs, start, end, public) + cache_section(d, start, end, days, ttl_cfg)
    errors = [e for e in flags.status.values() if e] + ([cp_err] if cp_err else [])
    if not flags.items and not changes and not errors:
        n = len(runs)
        return head + [f"No flags for {start} .. {end}: {n} settled run{'s' if n != 1 else ''} analysed; "
                       "none of the five analyses flagged a run or found a change point."] + usage

    flagged = {f[1] for f in flags.items}
    private_flagged = sum(1 for k in flagged if not is_public(k[0], public))
    out = head + [
        f"Weekly report of the #2882 anomaly analyses over settled CI runs whose first event is in "
        f"**{start} .. {end}** (UTC). Costs are list-price estimates, not billed amounts. "
        "Private repositories appear only as counts.",
        "",
        "## Summary",
        "",
        "| Measure | Value |",
        "|---|---|",
        f"| Runs analysed (settled CI runs in the window) | {len(runs)} |",
    ]
    for m, name, issue in METHODS:
        err = flags.status.get(m)
        extra = {
            IFOREST: f", top {IFOREST_TOP} per persona",
            CPO: f", work items with no success and {CPO_MIN_FAILED_OR_HELD}+ failed or held attempts",
        }.get(m, "")
        value = f"not run: {err}" if err else str(len(flags.runs(m)))
        out.append(f"| Runs flagged: {name} ({issue}{extra}) | {value} |")
    out.append(f"| Change points (#2885) | {f'not run: {cp_err}' if cp_err else len(changes)} |")
    out.append(f"| Flagged runs in private repositories (counted above, never named) | {private_flagged} |")
    for m, label in ((MAD, "MAD baselines (persona under 20 runs)"),
                     (IFOREST, "Isolation Forest (persona under 200 settled runs)")):
        if not flags.status.get(m):
            out.append(f"| Personas skipped: {label} | {', '.join(flags.skipped.get(m, [])) or 'none'} |")
    if not cp_err:
        out.append(f"| Personas skipped: change points (insufficient data) | {', '.join(cp_short) or 'none'} |")

    clusters, singles = clusters_of(flags, runs)
    out += ["", "## Clusters", ""]
    if not clusters:
        out.append("No cluster: no run was flagged by more than one method, and no two runs share a persona, metric and tool.")
    cluster_blocks = []
    for i, (members, items, methods) in enumerate(clusters, 1):
        blk = []
        persona = clean(runs[members[0]].get("persona")) or "(no persona)"
        metrics = ", ".join(sorted({f[2] for f in items}))
        tools = ", ".join(sorted({t for f in items for t in f[3].split(", ") if t}))
        title = f"### Cluster {i}: {persona} · {metrics}" + (f" · {tools}" if tools else "")
        blk += [title, "",
                f"- Runs: {len(members)}; flagged by {methods_text(items)}",
                f"- Hypothesis: {hypothesis(items, members, runs)}",
                "- Links:"]
        blk += run_lines(members, runs, public)
        blk.append("")
        cluster_blocks.append(blk)

    cp_head = ["## Change points", ""]
    cp_rows = []
    if cp_err:
        cp_head.append(f"Not run: {cp_err}")
    elif not changes:
        cp_head.append("No change point in the window.")
    else:
        cp_head += ["| Persona | Series | First day of the new level | Before | After | Lines up with |",
                    "|---|---|---|---|---|---|"]
        for persona, series, date, before, after, nearby in sorted(changes, key=lambda c: (c[2], c[0], c[1])):
            cp_rows.append(f"| {persona} | {series} | {date} | {before} | {after} | "
                           f"{nearby or 'no version or ring change within 2 days'} |")

    single_block = []
    if singles:
        single_block = ["", "<details><summary>Single flags: one run, one method, nothing shared "
                        f"({len(singles)})</summary>", "",
                        "| Persona | Method | Metric | Tool | Run |", "|---|---|---|---|---|"]
        private = 0
        for members, items, _ in singles:
            k = members[0]
            link = run_link(k, runs[k], public)
            if not link:
                private += 1
                continue
            for m, _, metric, tool in items:
                single_block.append(f"| {clean(runs[k].get('persona'))} | {METHOD_NAME[m]} | {metric} | {tool} | {link} |")
        if private:
            single_block += ["", f"Plus {private_count(private)}."]
        single_block += ["", "</details>"]

    checklist = [
        "", "## Triage checklist", "",
        "Detections over their thresholds are candidates for their own investigation issues for dev-lead, "
        "subject to the weekly cap, the dev-lead token and dry-run (see \"Investigation issues\" below). "
        "For the person triaging the rest:", "",
        "- [ ] For each cluster, read two or three of its runs and name the cause, or mark it noise in a comment here.",
        "- [ ] For each change point, compare runs from the days either side in `run-features.sql`; a version or ring change beside it is a candidate cause, not a proof.",
        "- [ ] Glance at the single flags; promote any with a cause you can name.",
        "- [ ] File one issue per real cause, linking this report, and list them in a comment here.",
        "- [ ] Close this report when every cluster and change point has a cause or is marked noise.",
    ]
    def assemble(n_blocks, n_rows, with_singles):
        notes = []
        if n_blocks < len(cluster_blocks):
            notes.append(f"{len(cluster_blocks) - n_blocks} of {len(cluster_blocks)} clusters left out for length.")
        if n_rows < len(cp_rows):
            notes.append(f"{len(cp_rows) - n_rows} of {len(cp_rows)} change points left out for length.")
        if singles and not with_singles:
            notes.append(f"Single flags left out for length ({len(singles)}).")
        body = list(out)
        for blk in cluster_blocks[:n_blocks]:
            body += blk
        body += cp_head + cp_rows[:n_rows] + usage
        if with_singles:
            body += single_block
        if notes:
            body += [""] + notes
        return body + checklist

    def size(body):
        return len("\n".join(body))

    nb, nr = len(cluster_blocks), len(cp_rows)
    body = assemble(nb, nr, True)
    if size(body) > MAX_BODY:
        body = assemble(nb, nr, False)
    # still over: drop trailing clusters, then trailing change points
    while size(body) > MAX_BODY and (nb or nr):
        if nb:
            nb -= 1
        else:
            nr -= 1
        body = assemble(nb, nr, False)
    return body


def cmd_window(a):
    try:
        with open(a.input, newline="", encoding="utf-8") as f:
            reader = csv.DictReader(f)
            header = reader.fieldnames or []
            for col in ("unsettled", "first_event_ts", "repository", "run_id", "run_attempt", "persona"):
                if col not in header:
                    die(f"{a.input}: missing column {col} (expected run-features.sql output)")
            rows = [r for r in reader if in_window(r, a.start, a.end)]
    except OSError as e:
        die(f"cannot read {a.input}: {e.strerror}")
    with open(a.output, "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=header, quoting=csv.QUOTE_ALL, lineterminator="\n")
        w.writeheader()
        w.writerows(rows)
    return 0


# ---------------------------------------------------------------------------
# results table (#2907)
# ---------------------------------------------------------------------------

# The CSV columns, in the order of otel/athena/ddl/60-anomaly_results.sql. The
# partition column, run_date, is in the object's key, not the file.
RESULT_COLUMNS = [
    "method", "result", "persona", "metric", "change_date", "level_before",
    "level_after", "nearby_change", "repository", "workflow", "run_id",
    "run_attempt", "rank", "score", "est_cost_usd", "top_features", "note",
    "window_start", "window_end",
]


def csv_field(value):
    """One field for the table's delimited format (comma, backslash escape, an
    empty field is NULL): one line, the escape and the comma escaped."""
    text = " ".join((value or "").split())
    return text.replace("\\", "\\\\").replace(",", "\\,")


def results_rows(d, start, end):
    """The table's rows (dicts over RESULT_COLUMNS) from changepoints.tsv and
    iforest.tsv in d. A missing file adds no row: the shell does not store a
    week whose analyses did not both run."""
    rows = []
    base = {"window_start": start, "window_end": end}

    path = os.path.join(d, "changepoints.tsv")
    if not error_of(d, "changepoints") and os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            for line in f:
                cols = line.rstrip("\n").split("\t")
                if len(cols) < 7 or cols[0] == "result":
                    continue
                result, persona, series, date, before, after, nearby = (c.strip() for c in cols[:7])
                if result == "change" and start <= date <= end:
                    rows.append(dict(base, method="changepoint", result=result, persona=persona,
                                     metric=series, change_date=date, level_before=before,
                                     level_after=after, nearby_change=nearby))
                elif result == "insufficient data":
                    rows.append(dict(base, method="changepoint", result=result, persona=persona,
                                     metric=series, note=f"{date}: {nearby}" if nearby else date))

    path = os.path.join(d, "iforest.tsv")
    rf_path = os.path.join(d, "run-features-window.csv")
    if not error_of(d, "iforest") and os.path.exists(path):
        runs = set()
        if os.path.exists(rf_path):
            runs = {run_key(r) for r in read_csv(rf_path) if in_window(r, start, end)}
        header, persona = None, ""
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.rstrip("\n")
                m = re.match(r"^## (.+): skipped: (\d+) runs$", line)
                if m:
                    rows.append(dict(base, method="isolation_forest", result="skipped",
                                     persona=m.group(1).strip(), note=f"{m.group(2)} runs"))
                    header = None
                    continue
                m = re.match(r"^## (.+?) \(", line)
                if m:
                    persona, header = m.group(1).strip(), None
                    continue
                if not line.strip():
                    header = None
                    continue
                cols = line.split("\t")
                if cols[0] == "rank":
                    header = cols
                    continue
                if header is None or len(cols) != len(header):
                    continue
                row = dict(zip(header, cols))
                if run_key(row) not in runs:
                    continue
                rows.append(dict(base, method="isolation_forest", result="flagged", persona=persona,
                                 repository=row.get("repository"), workflow=row.get("workflow"),
                                 run_id=row.get("run_id"), run_attempt=row.get("run_attempt"),
                                 rank=row.get("rank"), score=row.get("anomaly_score"),
                                 est_cost_usd=row.get("est_cost_usd"),
                                 top_features=row.get("most_deviant_features")))
    return rows


def cmd_results(a):
    out = [",".join(RESULT_COLUMNS)]
    for row in results_rows(a.dir, a.start, a.end):
        out.append(",".join(csv_field(row.get(c)) for c in RESULT_COLUMNS))
    sys.stdout.write("\n".join(out) + "\n")
    return 0


def valid_date(s):
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", s or ""):
        raise argparse.ArgumentTypeError(f"not a YYYY-MM-DD date: {s!r}")
    return s


def main(argv):
    if argv[:1] in (["detect"], ["plan"], ["precision"]):
        import anomaly_issues
        return anomaly_issues.main(argv)
    p = argparse.ArgumentParser(description="Weekly OTel anomaly report (#2889).")
    sub = p.add_subparsers(dest="cmd", required=True)
    w = sub.add_parser("window", help="keep settled run-features rows in the window")
    w.add_argument("--start", type=valid_date, required=True)
    w.add_argument("--end", type=valid_date, required=True)
    w.add_argument("input")
    w.add_argument("output")
    r = sub.add_parser("render", help="render the report as Markdown")
    r.add_argument("--dir", required=True)
    r.add_argument("--start", type=valid_date, required=True)
    r.add_argument("--end", type=valid_date, required=True)
    r.add_argument("--week", type=valid_date, required=True)
    s = sub.add_parser("results", help="the results table's CSV rows (#2907)")
    s.add_argument("--dir", required=True)
    s.add_argument("--start", type=valid_date, required=True)
    s.add_argument("--end", type=valid_date, required=True)
    sub.add_parser("scrub", help="scrub standard input")
    a = p.parse_args(argv)
    if a.cmd == "window":
        return cmd_window(a)
    if a.cmd == "results":
        return cmd_results(a)
    if a.cmd == "scrub":
        sys.stdout.write(scrub(sys.stdin.read()))
        return 0
    import anomaly_issues
    ttl_cfg = anomaly_issues.load_config()[anomaly_issues.TTL]
    lines = render(a.dir, a.start, a.end, a.week, load_public(), ttl_cfg)
    sys.stdout.write(scrub("\n".join(lines)) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
