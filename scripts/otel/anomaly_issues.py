#!/usr/bin/env python3
"""anomaly_issues.py: investigation issues from the weekly OTel anomaly report
(#2910, part of #2882, epic #2703). Standard library only. Reached through
anomaly_report.py (its `detect` and `plan` commands) or run directly.

Every threshold is read from otel/anomaly-thresholds.json; none is written
here. Each key is documented in otel/athena/README.md ("Investigation
issues").

  detect  (the analyse job, beside the raw query results)
          Evaluates each detection against the config over the same build
          directory `render` reads, and prints candidates.json: one candidate
          per dedup key, with its estimated weekly cost impact and a scrubbed,
          privacy-checked evidence section. Isolation Forest never makes a
          candidate; a run it flagged that belongs to a candidate is listed in
          that candidate's evidence.

  lookups (the analyse job, before detect and render; #3103)
          Prints what the shell asks GitHub about the churning work items, one
          tab-separated line each, public repositories only:
            item  repository  pr|issue  number    its state is needed
            run   repository  run_id  attempt     its trigger is needed
          The answers come back as work-item-states.tsv and run-triggers.tsv
          (repository, run_id, attempt, event, reason) in the same directory.

  plan    (the publish job, with the GitHub state and no raw data)
          Reads the candidates, the `otel-anomaly` issues, the weekly report
          issues and the open PRs (gh JSON), and prints what to do: issues to
          open (capped, ranked by impact), bodies to update, issues to close,
          keys over the cap, and the section the weekly report gains.

Usage:
  anomaly_issues.py detect --dir D --start S --end E --week W [--config C]
  anomaly_issues.py lookups --dir D --start S --end E --week W [--config C]
  anomaly_issues.py precision --issues F --week W [--config C]
  anomaly_issues.py plan --candidates F --issues F --reports F --prs F
                         --week W --today T --repo OWNER/REPO [--config C]

Exit status: 0 on success; 2 on bad input or a bad config.
"""

import argparse
import copy
import csv
import datetime
import json
import os
import re
import sys
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import anomaly_report as ar  # noqa: E402
import laptop_sessions as ls  # noqa: E402
import prompt_cache as pc  # noqa: E402

CONFIG = os.path.join(HERE, "..", "..", "otel", "anomaly-thresholds.json")

LABEL = "otel-anomaly"
OUTCOMES = ["fixed", "wont-fix", "false-positive", "not-seen-again"]
# The label on an issue closed as a duplicate of another open issue for the same key (#3041).
# Not an outcome: it says nothing about the anomaly, so precision() does not count it.
DUPLICATE = "duplicate"
TITLE_PREFIX = "OTel anomaly: "

CHANGEPOINT, MAD, LOOP, CPO, NOSUCCESS = "changepoint", "mad", "loop", "cpo", "nosuccess"
CHURN = "churn"
CACHETTL = "cachettl"
LAPTOP = "laptop"
TERMINATED = "terminated"
DETECTIONS = [
    (CHANGEPOINT, "Change point", "#2885"),
    (MAD, "Median/MAD outlier", "#2884"),
    (LOOP, "Tool loop", "#2886"),
    (CPO, "Cost per outcome", "#2887"),
    (NOSUCCESS, "Work items with no success", "#2887"),
    (CHURN, "Work-item churn", "#3037"),
    (CACHETTL, "Prompt-cache TTL", "#3040"),
    (LAPTOP, "Laptop sessions", "#3043"),
    (TERMINATED, "Terminated runs", "#3151"),
]
DET_NAME = {k: n for k, n, _ in DETECTIONS}
DET_ISSUE = {k: i for k, _, i in DETECTIONS}

# tool-loops.sql measures (anomaly_report.LOOP_MEASURES) by pattern name.
LOOP_PATTERN = {
    "longest_same_tool_run": "same-tool",
    "longest_failure_streak": "failure-streak",
    "retries_after_failure": "retries",
}
# changepoints.py series that are shares, 0 to 1: their impact is the absolute change times the spend.
RATE_SERIES = {"hold_rate", "failure_rate", "fallback_rate", "cache_write_cost_share"}
TURN1_SERIES = "p50_turn1_write_tokens"
# No success: one key per work item, nosuccess:<repository>:<kind>-<number>. It names no
# week, because the items span 30 days: next week's run must find the same issue, and a
# closed one's cooldown must hold back only that item, not every other (#3041). Issues
# from before #3041 carry one roll-up key, nosuccess:<YYYY-Www>; they stand for the work
# items they link to.
OLD_NOSUCCESS_RE = re.compile(r"nosuccess:\d{4}-W\d{2}")
ITEM_LINK_RE = re.compile(r"https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/(pull|issues)/(\d+)")


def nosuccess_key(repo, kind, num):
    return f"{NOSUCCESS}:{key_part(repo)}:{'pr' if kind == 'pr' else 'issue'}-{key_part(num)}"
# cost-per-outcome.sql's window, in days: its figures are 30-day sums.
CPO_WINDOW_DAYS = 30
# The run-features terminations that cut a session short (scripts/lib/dev-lead-outcome.sh).
CUT_SHORT = ("timeout", "killed", "job_timeout")
# Rows listed per evidence table before "and N more".
MAX_ROWS = 10
# Runs whose trigger is looked up (#3103): the newest of one work item's, and of
# all items together. A run takes 3 to 7 API calls, and the job token has 1,000
# an hour.
MAX_TRIGGER_RUNS_PER_ITEM = 25
MAX_TRIGGER_RUNS = 125
# run-outliers-mad.sql's #2882 rule: a group under 20 runs gets no z-score.
MAD_MIN_GROUP_RUNS = 20
MAD_METRICS = ["cost_usd", "model_turns", "tool_calls", "tool_failures", "duration_min", "max_context"]

KEY_RE = re.compile(r"<!-- otel-anomaly key=(\S+) -->")
LAST_RE = re.compile(r"<!-- otel-anomaly-last-flagged (\d{4}-\d{2}-\d{2}) -->")
STREAK_RE = re.compile(r"<!-- otel-anomaly-streaks ([^>]*?) ?-->")
QUIET_RE = re.compile(r"<!-- otel-anomaly-quiet ([^>]*?) ?-->")
EV_START, EV_END = "<!-- otel-anomaly-evidence:start -->", "<!-- otel-anomaly-evidence:end -->"
HI_START, HI_END = "<!-- otel-anomaly-history:start -->", "<!-- otel-anomaly-history:end -->"


def die(msg):
    print(f"anomaly_issues: {msg}", file=sys.stderr)
    sys.exit(2)


# ---------------------------------------------------------------------------
# config
# ---------------------------------------------------------------------------

def _num(v, what, minimum=0, integer=False):
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        die(f"config: {what} must be a number")
    if integer and int(v) != v:
        die(f"config: {what} must be a whole number")
    if v < minimum:
        die(f"config: {what} must be at least {minimum}")
    return int(v) if integer else float(v)


def load_config(path=CONFIG):
    try:
        with open(path, encoding="utf-8") as f:
            cfg = json.load(f)
    except OSError as e:
        die(f"cannot read {path}: {e.strerror}")
    except ValueError as e:
        die(f"{path} is not JSON: {e}")
    if not isinstance(cfg, dict) or not isinstance(cfg.get("detections"), dict):
        die("config: no detections object")
    out = {
        "max_new_issues_per_week": _num(cfg.get("max_new_issues_per_week"), "max_new_issues_per_week", 0, True),
        "auto_close_after_quiet_weeks": _num(cfg.get("auto_close_after_quiet_weeks"), "auto_close_after_quiet_weeks", 1, True),
        "closed_cooldown_days": _num(cfg.get("closed_cooldown_days"), "closed_cooldown_days", 0, True),
        "precision_weeks": _num(cfg.get("precision_weeks"), "precision_weeks", 1, True),
        "parent_issue": _num(cfg.get("parent_issue"), "parent_issue", 1, True),
        "max_flag_share": _num(cfg.get("max_flag_share"), "max_flag_share"),
    }
    if out["max_flag_share"] > 1:
        die("config: max_flag_share must be at most 1")
    det = cfg["detections"]

    def sect(name):
        s = det.get(name)
        if not isinstance(s, dict):
            die(f"config: detections.{name} is missing")
        return s

    cp = sect(CHANGEPOINT)
    series = cp.get("series")
    if not isinstance(series, list) or not series or not all(isinstance(x, str) and x for x in series):
        die("config: detections.changepoint.series must be a list of series names")
    floors = cp.get("min_absolute_increase")
    if floors is None:
        floors = {}
    if not isinstance(floors, dict) or not set(floors) <= set(series):
        die("config: detections.changepoint.min_absolute_increase must be an object keyed by names in series")
    out[CHANGEPOINT] = {
        "series": series,
        "min_absolute_increase": {k: _num(v, f"changepoint.min_absolute_increase.{k}") for k, v in floors.items()},
        "min_relative_increase": _num(cp.get("min_relative_increase"), "changepoint.min_relative_increase"),
        "min_sustained_days": _num(cp.get("min_sustained_days"), "changepoint.min_sustained_days", 1, True),
    }
    m = sect(MAD)
    if not isinstance(m.get("single_run_metric"), str) or not m["single_run_metric"]:
        die("config: detections.mad.single_run_metric must be a metric name")
    out[MAD] = {
        "min_runs": _num(m.get("min_runs"), "mad.min_runs", 1, True),
        "within_days": _num(m.get("within_days"), "mad.within_days", 1, True),
        "single_run_metric": m["single_run_metric"],
        "single_run_min_z": _num(m.get("single_run_min_z"), "mad.single_run_min_z"),
        "min_impact_usd": _num(m.get("min_impact_usd"), "mad.min_impact_usd"),
    }
    lp = sect(LOOP)
    out[LOOP] = {
        "min_sessions": _num(lp.get("min_sessions"), "loop.min_sessions", 1, True),
        "within_days": _num(lp.get("within_days"), "loop.within_days", 1, True),
        "min_cost_usd": _num(lp.get("min_cost_usd"), "loop.min_cost_usd"),
    }
    c = sect(CPO)
    out[CPO] = {
        "min_ratio_to_persona": _num(c.get("min_ratio_to_persona"), "cpo.min_ratio_to_persona"),
        "min_attempts": _num(c.get("min_attempts"), "cpo.min_attempts", 1, True),
        "consecutive_runs": _num(c.get("consecutive_runs"), "cpo.consecutive_runs", 1, True),
    }
    ns = sect(NOSUCCESS)
    out[NOSUCCESS] = {"min_cost_usd": _num(ns.get("min_cost_usd"), "nosuccess.min_cost_usd")}
    ch = sect(CHURN)
    out[CHURN] = {
        "min_runs": _num(ch.get("min_runs"), "churn.min_runs", 1, True),
        "within_days": _num(ch.get("within_days"), "churn.within_days", 1, True),
        "min_cost_usd": _num(ch.get("min_cost_usd"), "churn.min_cost_usd"),
        "trigger_min_no_edit_share": _num(ch.get("trigger_min_no_edit_share"), "churn.trigger_min_no_edit_share"),
    }
    te = sect(TERMINATED)
    out[TERMINATED] = {
        "min_runs": _num(te.get("min_runs"), "terminated.min_runs", 1, True),
        "within_days": _num(te.get("within_days"), "terminated.within_days", 1, True),
    }
    ct = sect(CACHETTL)
    ttls = ct.get("configured_ttl")
    if not isinstance(ttls, dict) or "default" not in ttls or not all(v in pc.TTLS for v in ttls.values()):
        die("config: detections.cachettl.configured_ttl must map default and personas to none, 5m or 1h")
    out[CACHETTL] = {
        "consecutive_runs": _num(ct.get("consecutive_runs"), "cachettl.consecutive_runs", 1, True),
        "min_sessions": _num(ct.get("min_sessions"), "cachettl.min_sessions", 1, True),
        "min_impact_usd": _num(ct.get("min_impact_usd"), "cachettl.min_impact_usd"),
        "configured_ttl": ttls,
    }
    lt = sect(LAPTOP)
    if not isinstance(lt.get("enabled"), bool):
        die("config: detections.laptop.enabled must be true or false")
    out[LAPTOP] = {
        "enabled": lt["enabled"],
        "min_cost_usd": _num(lt.get("min_cost_usd"), "laptop.min_cost_usd"),
        "min_ratio_to_median": _num(lt.get("min_ratio_to_median"), "laptop.min_ratio_to_median"),
        "min_baseline_weeks": _num(lt.get("min_baseline_weeks"), "laptop.min_baseline_weeks", 1, True),
        "min_baseline_sessions": _num(lt.get("min_baseline_sessions"), "laptop.min_baseline_sessions", 1, True),
    }
    if out[LAPTOP]["min_baseline_weeks"] > len(ls.BASELINE_WEEKS):
        die(f"config: detections.laptop.min_baseline_weeks must be at most {len(ls.BASELINE_WEEKS)}")
    iff = sect("iforest")
    if iff.get("files_issues") is not False:
        die("config: detections.iforest.files_issues must be false (Isolation Forest never files on its own)")
    return out


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

def fnum(text):
    try:
        return float((text or "").strip())
    except ValueError:
        return None


def usd(x):
    return f"${x:,.2f}"


def day_of(row):
    return (row.get("first_event_ts") or "").strip()[:10]


def to_date(s):
    return datetime.date.fromisoformat(s[:10])


def key_part(text):
    """A dedup-key component: scrubbed, then only safe characters."""
    text = ar.scrub(ar.clean(text)) or "none"
    text = re.sub(r"[^A-Za-z0-9_./-]", "_", text)
    return re.sub(r"-{2,}", "-", text)


def persona_of(row):
    """A row's persona as every key and table names it."""
    return ar.clean(row.get("persona")) or "(no persona)"


def densest(items, within_days, ok):
    """items: [(day, payload)]. The window of `within_days` calendar days that
    passes ok(payloads) and holds the most items (then the most recent). None
    when no window passes."""
    items = sorted(items, key=lambda x: x[0])
    best = None
    for d0, _ in items:
        start = to_date(d0)
        inside = [p for d, p in items if 0 <= (to_date(d) - start).days < within_days]
        if ok(inside) and (best is None or len(inside) >= len(best)):
            best = inside
    return best


class Ctx:
    """The windowed runs and what every detection shares."""

    def __init__(self, d, start, end, week, public, today=None):
        self.d, self.start, self.end, self.week, self.public = d, start, end, week, public
        # The build date. week is the Monday of its ISO week, the report's identifier;
        # a manual build later in the week anchors "the last 7 days" here (#3103).
        self.today = today or week
        path = os.path.join(d, "run-features-window.csv")
        if not os.path.exists(path):
            die(f"{path}: no windowed run features (run the window command first)")
        self.runs = {}
        rows = ar.read_csv(path)
        # The header, kept apart from the rows: window filtering may leave none.
        with open(path, newline="", encoding="utf-8") as f:
            self.columns = set(next(csv.reader(f), []))
        for row in rows:
            if ar.in_window(row, start, end):
                self.runs[ar.run_key(row)] = row
        # detection -> run keys it flagged on a key worth at least the detection's impact floor,
        # before any other threshold: what the flag-rate guard counts
        self.flagged = {}
        self.iforest = self._iforest()
        self.insufficient = set()
        self.insufficient_prefixes = set()
        self.evaluated = set()
        self.cp_err, self.changes = self._changes()

    def with_current_week(self):
        """This context over run-features-churn.csv: the window's runs and every
        run since, unsettled ones included (#3103). For churn only, which counts
        runs: every other measure waits until it has settled. Without the file,
        the window's runs alone."""
        out = copy.copy(self)
        path = os.path.join(self.d, "run-features-churn.csv")
        if os.path.exists(path):
            out.runs = {ar.run_key(r): r for r in ar.read_csv(path) if day_of(r) >= self.start}
        return out

    def persona(self, key):
        return persona_of(self.runs[key])

    def ok(self, name):
        path = os.path.join(self.d, name)
        stem = os.path.splitext(name)[0]
        return ar.error_of(self.d, stem) is None and os.path.exists(path)

    def _iforest(self):
        out = {}
        if not self.ok("iforest.tsv"):
            return out
        header = None
        with open(os.path.join(self.d, "iforest.tsv"), encoding="utf-8") as f:
            for line in f:
                line = line.rstrip("\n")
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
                key = ar.run_key(row)
                if key in self.runs:
                    out[key] = (ar.clean(row.get("anomaly_score")), ar.clean(row.get("most_deviant_features")))
        return out

    def _changes(self):
        """(error, every change row in the file: (persona, series, date, before, after, nearby))."""
        if not self.ok("changepoints.tsv"):
            return (ar.error_of(self.d, "changepoints") or "no result"), []
        rows = []
        with open(os.path.join(self.d, "changepoints.tsv"), encoding="utf-8") as f:
            for line in f:
                cols = line.rstrip("\n").split("\t")
                if len(cols) >= 7 and cols[0] == "change":
                    self.evaluated.add(f"{CHANGEPOINT}:{key_part(cols[1])}:{key_part(cols[2])}")
                    rows.append(tuple(ar.clean(c) for c in cols[1:7]))
                elif len(cols) >= 3 and cols[0] == "no change":
                    self.evaluated.add(f"{CHANGEPOINT}:{key_part(cols[1])}:{key_part(cols[2])}")
                elif len(cols) >= 3 and cols[0] == "insufficient data":
                    self.insufficient.add(f"{CHANGEPOINT}:{key_part(cols[1])}:{key_part(cols[2])}")
        return None, rows

    def weekly_spend(self, persona):
        days = (to_date(self.end) - to_date(self.start)).days + 1
        total = sum(fnum(r.get("cost_usd")) or 0 for k, r in self.runs.items() if self.persona(k) == persona)
        return total * 7 / days

    def weekly(self, x):
        """A figure over the window, per week."""
        return x * 7 / ((to_date(self.end) - to_date(self.start)).days + 1)

    def cache_rows(self):
        return ar.read_csv(os.path.join(self.d, "prompt-cache.csv")) if self.ok("prompt-cache.csv") else []

    # --- shared evidence blocks ---------------------------------------------

    def run_rows(self, keys):
        """A table of the public runs (newest first), private ones as a count."""
        pub = [k for k in keys if ar.is_public(k[0], self.public)]
        priv = len(keys) - len(pub)
        pub.sort(key=lambda k: (day_of(self.runs[k]), k), reverse=True)
        out = []
        if pub:
            out += ["| Run | First event | Claude Code | Ring | Cost (list-price estimate) |",
                    "|---|---|---|---|---|"]
            for k in pub[:MAX_ROWS]:
                r = self.runs[k]
                cells = [ar.run_link(k, r, self.public), day_of(r), ar.clean(r.get("service_version")) or "?",
                         ar.clean(r.get("ring")) or "?", usd(fnum(r.get("cost_usd")) or 0)]
                out.append("| " + " | ".join(cells) + " |")
            if len(pub) > MAX_ROWS:
                out.append(f"\nand {len(pub) - MAX_ROWS} more public runs.")
        if priv:
            out += ["", f"Plus {ar.private_count(priv)} (not named)."]
        if not keys:
            out.append("No individual run is attributable to this detection.")
        return out

    def corroboration(self, keys):
        hits = [k for k in keys if k in self.iforest]
        if not hits:
            return ["None: Isolation Forest (#2888) flagged none of these runs."]
        out = []
        priv = 0
        for k in hits:
            link = ar.run_link(k, self.runs[k], self.public)
            if not link:
                priv += 1
                continue
            score, feats = self.iforest[k]
            out.append(f"- {link}: anomaly score {score}; most deviant: {feats}")
        if priv:
            out.append(f"- {ar.private_count(priv)} also flagged")
        return out

    def versions(self, keys, persona):
        out = []
        if keys:
            for col, name in (("service_version", "Claude Code version"), ("ring", "ring")):
                counts = {}
                for k in keys:
                    v = ar.clean(self.runs[k].get(col)) or "unknown"
                    counts[v] = counts.get(v, 0) + 1
                out.append(f"- {name} of these runs: " + ", ".join(
                    f"{v} ({n} run{'s' if n != 1 else ''})" for v, n in sorted(counts.items())))
        near = [c for c in self.changes if c[0] == persona and self.start <= c[2] <= self.end and c[5]]
        for p, series, date, _, _, nearby in sorted(near, key=lambda c: (c[2], c[1])):
            out.append(f"- change point in {series} for {p} on {date}, beside: {nearby}")
        if not near:
            out.append(f"- no Claude Code version or ring change lines up with a change point for {persona} in the window")
        return out


def candidate(ctx, det, key, title, impact, threshold, numbers, keys, persona, hypothesis, streak=1,
              window=None):
    window = window or f"settled CI runs whose first event is in {ctx.start} .. {ctx.end} (UTC)"
    ev = [f"**Detection:** {DET_NAME[det]} ({DET_ISSUE[det]}). **Threshold crossed:** {threshold}", "",
          f"Window: {window}. "
          f"Estimated weekly cost impact: {usd(impact)} (list-price estimate, not a billed amount).", "",
          "### Numbers", ""] + numbers + [
          "", "### Runs, PRs and sessions", ""] + ctx.run_rows(keys) + [
          "", "### Isolation Forest corroboration", ""] + ctx.corroboration(keys) + [
          "", "### Claude Code version or ring", ""] + ctx.versions(keys, persona) + [
          "", "### Hypothesis", "", hypothesis]
    return {
        "key": key,
        "detection": det,
        "title": ar.scrub(TITLE_PREFIX + title),
        "impact_usd": round(impact, 2),
        "streak_required": streak,
        "evidence": ar.scrub("\n".join(ev)),
    }


# ---------------------------------------------------------------------------
# the detections
# ---------------------------------------------------------------------------

def turn1_impact(ctx, cfg, persona, more_tokens):
    """What `more_tokens` written on each session's first request cost a week, or
    None without the persona's prompt-cache row (#3040)."""
    for row in ctx.cache_rows():
        if (row.get("grain") or "").strip() == "persona" and persona_of(row) == persona:
            price = pc.WRITE.get(pc.configured(cfg[CACHETTL]["configured_ttl"], persona), 1.0)
            return ctx.weekly(more_tokens * (fnum(row.get("turn1_sessions")) or 0)
                              * price * (fnum(row.get("input_usd_per_mtok")) or 0) / 1e6)
    return None


def det_changepoint(ctx, cfg):
    c = cfg[CHANGEPOINT]
    out = []
    best = {}
    for persona, series, date, before, after, nearby in ctx.changes:
        if series not in c["series"] or not (ctx.start <= date <= ctx.end):
            continue
        b, a = fnum(before), fnum(after)
        if b is None or a is None or a <= b:
            continue  # a downward shift never files
        rel = (a - b) / b if b > 0 else float("inf")
        if rel + 1e-9 < c["min_relative_increase"]:
            continue
        if a - b + 1e-9 < c["min_absolute_increase"].get(series, 0):
            continue
        later = sorted(d for p, s, d, *_ in ctx.changes if p == persona and s == series and date < d <= ctx.end)
        # changepoints.analyse() reads a persona only through its own last observed day, so the
        # level cannot be called sustained past it, however long the window runs on.
        seen = [day_of(r) for k, r in ctx.runs.items() if ctx.persona(k) == persona]
        last = min(max(seen), ctx.end) if seen else date
        stop = to_date(later[0]) if later else to_date(last) + datetime.timedelta(days=1)
        sustained = (stop - to_date(date)).days
        if sustained < c["min_sustained_days"]:
            continue
        k = (persona, series)
        if k not in best or date > best[k][1]:
            best[k] = (rel, date, b, a, nearby, sustained)
    for (persona, series), (rel, date, b, a, nearby, sustained) in sorted(best.items()):
        keys = [k for k, r in ctx.runs.items() if ctx.persona(k) == persona and day_of(r) >= date]
        keys.sort(key=lambda k: fnum(ctx.runs[k].get("cost_usd")) or 0, reverse=True)
        pct = "new" if rel == float("inf") else f"{rel * 100:.0f}%"
        if series in RATE_SERIES:
            # A relative change overstates a rate: 1% to 3%, or any rise from 0, is not
            # several times the persona's spend (#3041).
            impact = (a - b) * ctx.weekly_spend(persona)
            pct = f"{(a - b) * 100:g} points ({'from 0' if b == 0 else pct})"
        else:
            impact = min(rel, 10) * ctx.weekly_spend(persona)
            if series == TURN1_SERIES:
                priced = turn1_impact(ctx, cfg, persona, a - b)
                impact = impact if priced is None else priced
        numbers = [
            "| Persona | Series | First day of the new level | Level before | Level after | Change | Days sustained |",
            "|---|---|---|---|---|---|---|",
            f"| {persona} | {series} | {date} | {b:g} | {a:g} | +{pct} | {sustained} |",
            "",
            f"Lines up with: {nearby or 'no version or ring change within 2 days'}.",
            f"The persona's spend over the window: {usd(ctx.weekly_spend(persona))} a week (list-price estimate).",
        ]
        what = {"p90_cost_usd": "the costliest tenth of runs got costlier",
                "hold_rate": "more runs end held for a human",
                "failure_rate": "more runs fail",
                "fallback_rate": "more runs pass over an engine",
                "cache_write_cost_share": "prompt-cache writes took a larger share of the spend",
                TURN1_SERIES: "sessions wrote more to the prompt cache on their first request"}.get(series, f"{series} rose")
        hyp = (f"From {date}, {what} for {persona} and stayed there for {sustained} days. "
               + (f"It lines up with {nearby}: compare a run from each side of that change. " if nearby else
                  "No Claude Code version or ring change lines up with it, so look for a change to this "
                  "repository's prompts, scripts or workflows merged in the days before. ")
               + "The runs listed are the costliest since the change.")
        out.append(candidate(
            ctx, CHANGEPOINT, f"changepoint:{key_part(persona)}:{key_part(series)}",
            f"{persona} {series} up {pct} from {date}", impact,
            f"upward shift of at least {c['min_relative_increase'] * 100:g}% in {series}, "
            + (f"and of at least {c['min_absolute_increase'][series] * 100:g} points, "
               if series in RATE_SERIES and series in c["min_absolute_increase"] else "") +
            f"sustained at least {c['min_sustained_days']} days (here +{pct} over {sustained} days)",
            numbers, keys[:MAX_ROWS * 2], persona, hyp))
    return out


def det_mad(ctx, cfg):
    c = cfg[MAD]
    path = os.path.join(ctx.d, "run-outliers-mad.csv")
    groups = {}
    too_few = set()
    for row in ar.read_csv(path):
        kind = (row.get("row_type") or "").strip()
        if kind == "too_few_runs" and (row.get("baseline") or "").strip() == "persona":
            too_few.add(persona_of(row))  # blocks only a persona with under 20 settled runs, below
            continue
        if kind != "flagged":
            continue
        key = ar.run_key(row)
        if key not in ctx.runs:
            continue
        persona = ctx.persona(key)
        metric = ar.clean(row.get("metric"))
        z = fnum(row.get("z_score"))
        if z is None or abs(z) < ar.MAD_Z_THRESHOLD:
            continue  # the weekly report counts a flag only at or above the threshold
        g = groups.setdefault((persona, metric), {})
        if key not in g or z > g[key]["z"]:
            g[key] = {"z": z, "value": fnum(row.get("value")), "median": fnum(row.get("median")),
                      "mad": fnum(row.get("mad")), "baseline": ar.clean(row.get("baseline"))}
    # Evaluation is judged on the settled runs, grouped like the query's persona baseline
    # (persona, run kind, metric): the query scores a group only with at least 20 non-NULL
    # values. A (persona, metric) key is evaluated when any run-kind group reaches that; a
    # persona under 20 settled runs has no such group at all. A flagged row is only an
    # outlier, so it says nothing about how many runs were scored.
    kind_counts = {}
    persona_counts = {}
    for k, r in ctx.runs.items():
        persona = ctx.persona(k)
        persona_counts[persona] = persona_counts.get(persona, 0) + 1
        kind = "pr" if ar.clean(r.get("pr_number")) else "issue" if ar.clean(r.get("issue_number")) else "none"
        for metric in MAD_METRICS:
            if fnum(r.get(metric)) is not None:
                n = kind_counts.setdefault((persona, metric), {})
                n[kind] = n.get(kind, 0) + 1
    for persona in too_few:
        if persona_counts.get(persona, 0) < MAD_MIN_GROUP_RUNS:
            ctx.insufficient_prefixes.add(f"{MAD}:{key_part(persona)}:")
    for persona, n in persona_counts.items():
        if n < MAD_MIN_GROUP_RUNS:
            ctx.insufficient_prefixes.add(f"{MAD}:{key_part(persona)}:")
        for metric in MAD_METRICS:
            full_key = f"{MAD}:{key_part(persona)}:{key_part(metric)}"
            if max(kind_counts.get((persona, metric), {}).values(), default=0) >= MAD_MIN_GROUP_RUNS:
                ctx.evaluated.add(full_key)
            else:
                ctx.insufficient.add(full_key)

    def weekly_impact(g, metric, keys):
        if metric == "cost_usd":
            total = sum(max(0.0, (g[k]["value"] or 0) - (g[k]["median"] or 0)) for k in keys)
        else:
            total = sum(fnum(ctx.runs[k].get("cost_usd")) or 0 for k in keys)
        # the runs span the whole window: report a weekly figure, like the other detections
        return total * 7 / ((to_date(ctx.end) - to_date(ctx.start)).days + 1)

    # All of a key's flags are weighed here, a superset of the runs it would file on, so a key
    # that files is always counted.
    ctx.flagged[MAD] = {k for (_, metric), g in groups.items()
                        if weekly_impact(g, metric, g) + 1e-9 >= c["min_impact_usd"] for k in g}
    out = []
    for (persona, metric), g in sorted(groups.items()):
        span = densest([(day_of(ctx.runs[k]), k) for k in g], c["within_days"],
                       lambda ks: len(ks) >= c["min_runs"]) or []
        big = [k for k in g if metric == c["single_run_metric"] and g[k]["z"] >= c["single_run_min_z"]]
        if not span and not big:
            continue
        keys = sorted(set(span) | set(big), key=lambda k: g[k]["z"], reverse=True)
        impact = weekly_impact(g, metric, keys)
        # Outliers that cost little are not worth an investigation (#3026): a
        # dev-lead run that waits 10 minutes for CI at $0.24 is a duration
        # outlier, not a problem.
        if impact + 1e-9 < c["min_impact_usd"]:
            continue
        crossed = []
        if span:
            crossed.append(f"{len(span)} runs of {persona} flagged on {metric} within {c['within_days']} days "
                           f"(at least {c['min_runs']})")
        if big:
            crossed.append(f"{len(big)} run{'s' if len(big) != 1 else ''} with z at or above "
                           f"{c['single_run_min_z']:g} on {c['single_run_metric']}")
        pub = [k for k in keys if ar.is_public(k[0], ctx.public)]
        numbers = []
        if pub:
            numbers = ["| Run | First event | Value | Median | MAD | z | Baseline |", "|---|---|---|---|---|---|---|"]

        def fmt(x):
            return "" if x is None else f"{x:g}"
        for k in pub[:MAX_ROWS]:
            v = g[k]
            numbers.append(f"| {ar.run_link(k, ctx.runs[k], ctx.public)} | {day_of(ctx.runs[k])} | {fmt(v['value'])} | "
                           f"{fmt(v['median'])} | {fmt(v['mad'])} | {v['z']:.2f} | {v['baseline']} |")
        priv = [k for k in keys if k not in pub]
        if priv:
            zs = sorted(g[k]["z"] for k in priv)
            zr = f"{zs[0]:.2f}" if zs[0] == zs[-1] else f"from {zs[0]:.2f} to {zs[-1]:.2f}"
            numbers += ["", f"Plus {ar.private_count(len(priv))}, z {zr}."]
        items = [(ar.MAD, k, metric, "") for k in keys]
        if len(keys) > 1 or not big:
            title = f"{persona} {metric} outliers on {len(keys)} runs"
        else:
            title = f"{persona} run with {metric} z={g[keys[0]]['z']:.1f}"
        out.append(candidate(ctx, MAD, f"mad:{key_part(persona)}:{key_part(metric)}", title, impact,
                             "; ".join(crossed), numbers, keys, persona, ar.hypothesis(items, keys, ctx.runs)))
    return out


def det_loop(ctx, cfg):
    c = cfg[LOOP]
    path = os.path.join(ctx.d, "tool-loops.csv")
    groups = {}
    for row in ar.read_csv(path):
        if (row.get("raw_source") or "").strip() != "ci":
            continue
        key = ar.run_key(row)
        if key not in ctx.runs:
            continue
        session = ar.clean(row.get("session_id")) or f"{key[1]}-{key[2]}"
        cost = fnum(row.get("cost_usd")) or 0.0
        for measure, threshold, tools_col in ar.LOOP_MEASURES:
            value = fnum(row.get(measure))
            p99 = fnum(row.get(measure + "_p99")) or 0
            if value is None or value < max(threshold, p99):
                continue
            for tool in ar.parse_tools(row.get(tools_col)):
                g = groups.setdefault((ctx.persona(key), tool, LOOP_PATTERN[measure]), {})
                if session not in g or value > g[session]["value"]:
                    g[session] = {"key": key, "value": value, "threshold": threshold, "measure": measure,
                                  "cost": cost, "day": day_of(ctx.runs[key])}
    ctx.flagged[LOOP] = {v["key"] for g in groups.values()
                         if sum(x["cost"] for x in g.values()) + 1e-9 >= c["min_cost_usd"] for v in g.values()}
    out = []
    for (persona, tool, pattern), g in sorted(groups.items()):
        def ok(sessions):
            return len(sessions) >= c["min_sessions"] and sum(g[s]["cost"] for s in sessions) + 1e-9 >= c["min_cost_usd"]
        span = densest([(v["day"], s) for s, v in g.items()], c["within_days"], ok)
        if not span:
            continue
        cost = sum(g[s]["cost"] for s in span)
        keys = sorted({g[s]["key"] for s in span})
        measure = g[span[0]]["measure"]
        numbers = ["| Run | Session | First event | " + measure + " | Session cost (list-price estimate) |",
                   "|---|---|---|---|---|"]
        priv = shown = 0
        for s in sorted(span, key=lambda s: g[s]["day"], reverse=True):
            v = g[s]
            link = ar.run_link(v["key"], ctx.runs[v["key"]], ctx.public)
            if not link:
                priv += 1
                continue
            shown += 1
            if shown > MAX_ROWS * 2:
                continue
            numbers.append(f"| {link} | `{ar.clean(s)}` | {v['day']} | {v['value']:g} (threshold {v['threshold']}) | {usd(v['cost'])} |")
        if shown > MAX_ROWS * 2:
            numbers.append(f"\nand {shown - MAX_ROWS * 2} more public sessions.")
        if priv:
            numbers += ["", f"Plus {priv} session{'s' if priv != 1 else ''} in private repositories (not named)."]
        numbers += ["", f"Together: {len(span)} sessions, {usd(cost)} (list-price estimate)."]
        items = [(ar.LOOPS, k, measure, tool) for k in keys]
        out.append(candidate(
            ctx, LOOP, f"loop:{key_part(persona)}:{key_part(tool)}:{pattern}",
            f"{persona} {tool} {pattern} loops in {len(span)} sessions", cost,
            f"{len(span)} sessions over a loop threshold with {tool} within {c['within_days']} days "
            f"(at least {c['min_sessions']}), together {usd(cost)} (at least {usd(c['min_cost_usd'])})",
            numbers, keys, persona, ar.hypothesis(items, keys, ctx.runs)))
    return out


def _cpo_rows(ctx):
    path = os.path.join(ctx.d, "cost-per-outcome.csv")
    return ar.read_csv(path)


def det_cpo(ctx, cfg, rows):
    c = cfg[CPO]
    org = {}
    for row in rows:
        if (row.get("grain") or "").strip() == "persona":
            v = fnum(row.get("cost_per_success_usd"))
            if v is not None and v > 0:
                org[ar.clean(row.get("persona"))] = v
    out = []
    for row in rows:
        if (row.get("grain") or "").strip() != "persona_repository":
            continue
        persona = ar.clean(row.get("persona"))
        cps = fnum(row.get("cost_per_success_usd"))
        attempts = int(fnum(row.get("attempts")) or 0)
        base = org.get(persona)
        repo = ar.clean(row.get("repository"))
        public = ar.is_public(repo, ctx.public)
        key = f"cpo:{key_part(persona)}:{key_part(repo if public else 'private')}"
        if cps is None or base is None or attempts < c["min_attempts"]:
            # no ratio could be judged (too few attempts, or no success): not a quiet week
            ctx.insufficient.add(key)
            continue
        ratio = cps / base
        ctx.evaluated.add(key)  # a ratio was judged for this key: silence below is a quiet week
        if ratio + 1e-9 < c["min_ratio_to_persona"]:
            continue
        shown = repo if public else "private repositories (one aggregate)"
        succ = int(fnum(row.get("successful_attempts")) or 0)
        impact = max(0.0, cps - base) * succ * 7 / CPO_WINDOW_DAYS
        keys = [k for k, r in ctx.runs.items() if ctx.persona(k) == persona
                and (k[0] == repo if public else not ar.is_public(k[0], ctx.public))]
        numbers = [
            "| Persona | Repository | Attempts | Successful | Held | Failed | Cost | Cost per success | Persona org-wide | Ratio |",
            "|---|---|---|---|---|---|---|---|---|---|",
            f"| {persona} | {shown} | {attempts} | {succ} | {ar.clean(row.get('held_attempts')) or 0} | "
            f"{ar.clean(row.get('failed_attempts')) or 0} | {usd(fnum(row.get('cost_usd')) or 0)} | {usd(cps)} | "
            f"{usd(base)} | {ratio:.2f}x |",
            "",
            f"Figures are cost-per-outcome.sql's {CPO_WINDOW_DAYS}-day sums (list-price estimates). This repository "
            f"crossed in {c['consecutive_runs']} consecutive weekly runs.",
        ]
        hyp = (f"{persona} spends {ratio:.1f} times its org-wide cost per success in {shown}: more failed or held "
               "attempts before a success, or larger tasks there. Compare the attempts on a few of the listed "
               "work items with the persona's typical run, and check the prompts or scripts specific to "
               "this repository's workflows.")
        out.append(candidate(
            ctx, CPO, key,
            f"{persona} cost per success {ratio:.1f}x in {shown}", impact,
            f"cost per success at least {c['min_ratio_to_persona']:g}x the persona's org-wide figure over at "
            f"least {c['min_attempts']} attempts, in {c['consecutive_runs']} consecutive weekly runs "
            f"(here {ratio:.2f}x over {attempts} attempts)",
            numbers, keys, persona, hyp, streak=c["consecutive_runs"]))
    return out


def det_nosuccess(ctx, cfg, rows):
    c = cfg[NOSUCCESS]
    items = []
    for row in rows:
        if (row.get("grain") or "").strip() != "work_item_no_success":
            continue
        if (row.get("unsettled") or "").strip().lower() != "false":
            continue
        repo = ar.clean(row.get("repository"))
        if not ar.is_public(repo, ctx.public):
            continue  # one 30-day aggregate per grain: no per-item spend to test
        cost = fnum(row.get("cost_usd")) or 0.0
        if cost + 1e-9 < c["min_cost_usd"]:
            continue
        # Personas without outcome telemetry show zero failed and zero held: not evidence of no
        # success. A work item with held attempts and no success files (#2910 AC13).
        bad = (fnum(row.get("failed_attempts")) or 0) + (fnum(row.get("held_attempts")) or 0)
        if "attempts" in row:
            bad = min(bad, fnum(row.get("attempts")) or 0)
        if bad <= 0:
            continue
        items.append((cost, repo, ar.clean(row.get("work_item_kind")), ar.clean(row.get("work_item_number")), row))
    if not items:
        return []
    items.sort(key=lambda x: (-x[0], x[1], x[2], x[3]))
    hyp = ("Spend that never turned into a successful attempt: the item was attempted, failed or was held, "
           "and was not completed. Look for the cause (an issue too large for one run, a check that cannot "
           "pass, a hold that is never cleared) and whether other items share it.")
    out = []
    for cost, repo, kind, num, row in items:
        path = "pull" if kind == "pr" else "issues"
        label = f"{'PR' if kind == 'pr' else 'issue'} #{num}"
        link = f"[{repo} {label}](https://github.com/{repo}/{path}/{num})" if num.isdigit() else f"{repo} {label}"
        numbers = ["| Work item | Attempts | Failed | Held | Spend (list-price estimate) |", "|---|---|---|---|---|",
                   f"| {link} | {ar.clean(row.get('attempts'))} | {ar.clean(row.get('failed_attempts'))} | "
                   f"{ar.clean(row.get('held_attempts'))} | {usd(cost)} |",
                   "", f"Spend over cost-per-outcome.sql's {CPO_WINDOW_DAYS} days (list-price estimate)."]
        want = (repo, "pr" if kind == "pr" else "issue", num)
        keys = []
        for k, r in ctx.runs.items():
            pr, issue = ar.clean(r.get("pr_number")), ar.clean(r.get("issue_number"))
            item = (k[0], "pr", pr) if pr else (k[0], "issue", issue) if issue else None
            if item == want:
                keys.append(k)
        personas = sorted({ctx.persona(k) for k in keys}) or ["(no run in the window)"]
        out.append(candidate(ctx, NOSUCCESS, nosuccess_key(repo, kind, num),
                             f"{repo} {label}: no successful attempt", cost * 7 / CPO_WINDOW_DAYS,
                             f"work item spend at least {usd(c['min_cost_usd'])} with no successful attempt",
                             numbers, keys, personas[0], hyp))
    return out


def churn_spans(ctx, cfg):
    """[(item, all its run keys, the run keys of its churning days)] of the public
    work items over the churn thresholds."""
    c = cfg[CHURN]
    out = []
    for item, keys in sorted(ar.runs_by_item(ctx.runs).items()):
        if not ar.is_public(item[0], ctx.public):
            continue  # a key per work item would name it; the report counts them

        def ok(ks):
            return len(ks) >= c["min_runs"] and ar.churn_stats(ks, ctx.runs)[0] + 1e-9 >= c["min_cost_usd"]
        span = densest([(day_of(ctx.runs[k]), k) for k in keys], c["within_days"], ok)
        if span:
            out.append((item, keys, span))
    return out


def wants_triggers(ctx, cfg, span):
    share = ar.no_edit_share(span, ctx.runs)
    return share is not None and share + 1e-9 >= cfg[CHURN]["trigger_min_no_edit_share"]


def lookups(d, start, end, week, cfg, public):
    """The lines of the `lookups` command."""
    settled = Ctx(d, start, end, week, public)
    ctx = settled.with_current_week()
    spans = churn_spans(ctx, cfg)
    table = [x[0] for x in ar.churn_ranked(settled.runs) if ar.is_public(x[0][0], public)][:ar.CHURN_TOP]
    items = [x[0] for x in spans]
    items += [i for i in table if i not in items]
    out = [("item",) + i for i in items if i[2].isdigit()]
    runs = []
    # the items with the most runs first, so that the overall cap drops the least
    for _, _, span in sorted(spans, key=lambda x: -len(x[2])):
        if wants_triggers(ctx, cfg, span):
            newest = sorted(span, key=lambda k: (ctx.runs[k].get("first_event_ts") or "", k), reverse=True)
            runs += [k for k in newest if k[1].isdigit() and k[2].isdigit()][:MAX_TRIGGER_RUNS_PER_ITEM]
    return ["\t".join(x) for x in out + [("run",) + k for k in runs[:MAX_TRIGGER_RUNS]]]


def load_triggers(d):
    """{run key: (event, reason)} from run-triggers.tsv. A reason can carry a
    label's name, so only plain characters of it reach the issue."""
    path = os.path.join(d, "run-triggers.tsv")
    out = {}
    if os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            for line in f:
                cols = line.rstrip("\n").split("\t")
                if len(cols) == 5 and re.fullmatch(r"[a-z_]+", cols[3]):
                    reason = " ".join(re.sub(r"[^A-Za-z0-9 _.:-]", " ", cols[4]).split())[:80]
                    out[tuple(cols[:3])] = (cols[3], reason)
    return out


def trigger_block(ctx, span):
    """The Triggers part of a churn issue whose runs mostly change nothing."""
    triggers = load_triggers(ctx.d)
    groups = {}
    for k in span:
        if k in triggers:
            groups.setdefault(triggers[k], []).append(k)
    out = ["", "### Triggers", ""]
    if not groups:
        return out + ["Most of these runs changed nothing, but what triggered them could not be read from GitHub. "
                      "Open the runs below to see it."]
    out += [f"Most of these runs changed nothing, so start from what fired. Read from GitHub for "
            f"{sum(len(ks) for ks in groups.values())} of the {len(span)} runs. Event: the workflow run's event. "
            "Reason: the one dev-lead logged when it classified the event; other personas log none.", "",
            "| Event | Reason | Runs | Of them, no edit |", "|---|---|---|---|"]
    for (event, reason), ks in sorted(groups.items(), key=lambda x: (-len(x[1]), x[0])):
        no_edit = sum(ar.number(ctx.runs[k], "edit_calls") == 0 for k in ks)
        out.append(f"| `{event}` | {reason or 'not recorded'} | {len(ks)} | {no_edit} |")
    return out


def det_churn(settled, cfg):
    """Work items that took many runs, however each run concluded (#3037). It
    reads run features alone: the window's and, because a run counts from its
    first event on, the current unsettled week's (#3103). ctx.flagged is not
    set: the runs of churning items are a large share of all runs by nature, so
    max_flag_share, which is for detections that call a single run unusual,
    would always suppress it; min_runs, min_cost_usd and the weekly cap bound it
    instead."""
    c = cfg[CHURN]
    ctx = settled.with_current_week()
    states = ar.load_states(ctx.d)
    out = []
    for item, item_keys, span in churn_spans(ctx, cfg):
        repo, kind, num = item
        cost, no_edit, short = ar.churn_stats(span, ctx.runs)
        days = sorted(day_of(ctx.runs[k]) for k in span)
        personas = {}
        for k in span:
            personas[ctx.persona(k)] = personas.get(ctx.persona(k), 0) + 1
        ranked = sorted(personas.items(), key=lambda x: (-x[1], x[0]))
        # The last 7 days are the 7 dates ending on the build date (ctx.today), inclusive.
        recent_from = (to_date(ctx.today) - datetime.timedelta(days=6)).isoformat()
        recent = sum(day_of(ctx.runs[k]) >= recent_from for k in item_keys)
        recent_text = f"{recent or 'no'} run{'s' if recent != 1 else ''} in the last 7 days"
        state = states.get(item, ar.UNKNOWN)
        impact = cost * 7 / c["within_days"]
        if state == ar.UNKNOWN:
            status = f"The work item's state could not be read, so its impact is counted in full; it had {recent_text}."
        elif state == "open":
            status = f"The work item is **open**, with {recent_text}."
        elif recent:
            status = f"The work item is **{state}**, but it had {recent_text}, so its impact is counted in full."
        else:
            status = (f"The work item is **{state}** and had {recent_text}: the spend has stopped, so its impact is "
                      f"counted as {usd(0)}. The cause can still hit the next one.")
            impact = 0.0
        numbers = [
            f"| Work item | First run | Last run | Runs | Cost | No edit | {ar.SHORT_RUN_TURNS} turns or fewer | State |",
            "|---|---|---|---|---|---|---|---|",
            f"| {ar.item_link(item)} | {days[0]} | {days[-1]} | {len(span)} | {usd(cost)} | {no_edit} | {short} | {state} |",
            "",
            status,
            "",
        ]
        unsettled = sum(ar.is_unsettled(ctx.runs[k]) for k in span)
        if unsettled:
            numbers += [f"**The current week is not settled**: {unsettled} of these runs "
                        f"{'is' if unsettled == 1 else 'are'} inside the 7-day rewrite window. The run count does not "
                        "go down later; the cost and the shares can still change.", ""]
        numbers.append(
            "Runs by persona: " + ", ".join(f"{p} ({n})" for p, n in ranked) + ". Cost is a list-price estimate. "
            "No edit: runs with no Edit or Write tool result; a run can still edit through Bash, which the "
            "telemetry cannot see.")
        if wants_triggers(ctx, cfg, span):
            numbers += trigger_block(ctx, span)
        hyp = (f"{ar.item_label(item)} was picked up {len(span)} times in {c['within_days']} days, so each run left "
               "something that started the next. Read the runs in order and name what triggered each one: a check "
               "that keeps failing, a review thread that is answered but not resolved, two agents reacting to each "
               "other, or a trigger that fires with nothing to do. A high no-edit or short-run share points to the "
               "last two: the trigger should not have started an agent.")
        cand = candidate(
            ctx, CHURN, f"{CHURN}:{key_part(repo)}:{kind}-{key_part(num)}",
            f"{len(span)} runs on {ar.item_label(item)} in {c['within_days']} days", impact,
            f"{len(span)} runs on one work item within {c['within_days']} days (at least {c['min_runs']}), "
            f"together {usd(cost)} (at least {usd(c['min_cost_usd'])})",
            numbers, span, ranked[0][0], hyp,
            window=f"CI runs whose first event is on or after {ctx.start} (UTC), the current unsettled week included")
        # plan() counts the runs since the key's last issue closed
        cand["run_days"] = sorted(day_of(ctx.runs[k]) for k in item_keys)
        out.append(cand)
    return out


def det_terminated(ctx, cfg):
    """Runs whose last engine stage was cut short, per persona and tier (#3151). Read
    from the outcome record's termination, never from the conclusion: a stage timeout
    that was escalated concludes success. ctx.flagged is not set, as for churn: a wave
    of these is the thing to report, not a sign of a noisy detection."""
    c = cfg[TERMINATED]
    groups = {}
    for k, r in ctx.runs.items():
        if ar.clean(r.get("termination")) in CUT_SHORT:
            groups.setdefault((ctx.persona(k), ar.clean(r.get("stage_tier")) or "unknown"), []).append(k)
    out = []
    for (persona, tier), ks in sorted(groups.items()):
        span = densest([(day_of(ctx.runs[k]), k) for k in ks], c["within_days"], lambda x: len(x) >= c["min_runs"])
        if not span:
            continue

        def cost_of(keys):
            return sum(fnum(ctx.runs[k].get("cost_usd")) or 0 for k in keys)
        numbers = ["| How it ended | Runs | Cost | Stage budgets (s) | Longest stage (s) |", "|---|---|---|---|---|"]
        for how in CUT_SHORT:
            mine = [k for k in span if ar.clean(ctx.runs[k].get("termination")) == how]
            if not mine:
                continue
            budgets = sorted({b for b in (fnum(ctx.runs[k].get("stage_budget_sec")) for k in mine) if b is not None})
            longest = max((fnum(ctx.runs[k].get("stage_elapsed_sec")) or 0 for k in mine), default=0)
            numbers.append(f"| {how} | {len(mine)} | {usd(cost_of(mine))} | "
                           f"{', '.join(f'{b:.0f}' for b in budgets) or 'unknown'} | {longest:.0f} |")
        success = sum(ar.clean(ctx.runs[k].get("conclusion")) == "success" for k in span)
        numbers += ["", f"{success} of the {len(span)} runs concluded `success`: a stage timeout is escalated "
                    "gracefully, so the job status does not show it. `timeout`: the stage ran out of its budget. "
                    "`killed`: it was ended by a signal, a cancelled run included. `job_timeout`: the job reached "
                    "its `timeout-minutes` first."]
        hyp = (f"{persona}'s {tier} stage is being cut short before it finishes, so its spend buys little. For "
               "timeouts, read what the runs were doing at the end: a task too large for one run, a slow or hanging "
               "command, or a loop. For killed runs, look for cancellations or an out-of-memory runner. Raise the "
               "budget only if the runs were still making progress.")
        out.append(candidate(
            ctx, TERMINATED, f"{TERMINATED}:{key_part(persona)}:{key_part(tier)}",
            f"{persona} {tier} stage cut short in {len(span)} runs", cost_of(span) * 7 / c["within_days"],
            f"{len(span)} runs ended by a timeout or a signal within {c['within_days']} days "
            f"(at least {c['min_runs']})", numbers, span, persona, hyp))
    return out


def det_cachettl(ctx, cfg):
    """A persona whose recommended prompt-cache TTL is not the configured one (#3040).
    The key, cachettl:<persona>:<recommended TTL>, names the recommendation, so a streak
    counts only weeks that recommend the same TTL: none then 1h is not one."""
    c = cfg[CACHETTL]
    out = []
    for rec in pc.recommendations(ctx.cache_rows(), c["min_sessions"]):
        persona, ttl = rec["persona"], rec["ttl"]
        keys = {t: f"{CACHETTL}:{key_part(persona)}:{t}" for t in pc.TTLS}
        if ttl is None:
            ctx.insufficient.update(keys.values())
            continue
        # every TTL was judged for the persona: an issue for another one is quiet this week
        ctx.evaluated.update(keys.values())
        now = pc.configured(c["configured_ttl"], persona)
        if ttl == now:
            continue
        impact = ctx.weekly((rec["costs"][now] - rec["costs"][ttl]) * rec["usd_per_mtok"] / 1e6)
        # a persona near break-even saves little by switching: not worth an investigation
        if impact + 1e-9 < c["min_impact_usd"]:
            continue
        key = keys[ttl]
        numbers = [
            "| Persona | Configured | Recommended | Sessions | Cacheable tokens | Re-read within 5 min | Re-read after 5 to 60 min |",
            "|---|---|---|---|---|---|---|",
            f"| {persona} | {now} | {ttl} | {rec['sessions']} | {rec['total']:,.0f} | {rec['under5']:,.0f} | {rec['under60']:,.0f} |",
            "",
            "Estimated cost of these prompts, in million input-token equivalents: "
            + ", ".join(f"{t} {rec['costs'][t] / 1e6:,.1f}" for t in ("none", "5m", "1h")) + ".",
            "",
            f"{pc.gap_text(rec)}. {pc.read_text(rec)} Main thread only. A session's first request is measured from "
            "the persona's previous request in the same repository, and credited the median turn-1 cache read, at "
            "most what it read itself.",
        ]
        switch = ("set `DISABLE_PROMPT_CACHING=1` where the persona runs Claude Code" if ttl == "none" else
                  f"set `CLAUDE_CODE_PROMPT_CACHE_TTL={ttl}` where the persona runs Claude Code")
        hyp = (f"By the break-even rule in `docs/prompt-cache-ttl.md`, {persona}'s request gaps favour {ttl} over the "
               f"configured {now}. If nothing unusual explains the gaps, {switch}, and update the policy table in that "
               "page and `configured_ttl` in `otel/anomaly-thresholds.json` in the same pull request.")
        out.append(candidate(
            ctx, CACHETTL, key, f"{persona} prompt-cache TTL: {ttl} recommended, {now} configured", impact,
            f"the same TTL, not the configured one, is recommended in {c['consecutive_runs']} consecutive weekly runs "
            f"(at least {c['min_sessions']} sessions, {usd(c['min_impact_usd'])} a week)", numbers, [], persona, hyp, streak=c["consecutive_runs"]))
    return out


def det_laptop(ctx, cfg):
    """A laptop session or agent type whose newest settled week cost at least the
    floor and N times its 4-week median (#3043). It names no run, so it builds its
    own evidence instead of candidate()'s, which is about CI runs."""
    c = cfg[LAPTOP]
    rows = ls.load(ar.read_csv(os.path.join(ctx.d, "laptop-sessions.csv")))
    flags, short = ls.judge(rows, c)
    ctx.insufficient_prefixes.update(f"{LAPTOP}:{kind}:" for kind in short)
    first = (to_date(ctx.end) - datetime.timedelta(days=6)).isoformat()
    out = []
    for f in flags:
        agent = f["kind"] == ls.AGENT
        what = f"{'agent type' if agent else 'session'} {f['name']}"
        base = ("the type's median weekly cost over the 4 weeks before" if agent else
                "the median cost of one laptop session in one week, over the 4 weeks before")
        main, sub, ratio = ls.fan_out(f["rows"])
        numbers = [f"| {'Agent type' if agent else 'Session'} | Cost | 4-week median | Ratio | Requests |", "|---|---|---|---|---|",
                   f"| `{f['name']}` | {usd(f['cost'])} | {usd(f['median'])} | {ls.times(f)} | {main + sub:,} |", ""]
        if agent:
            sessions = {r["session"] for r in f["rows"]}
            numbers += ["The sessions that used it, with everything they ran that week:", ""] + ls.session_table(
                [r for r in rows if r["week"] == 0 and r["session"] in sessions])
        else:
            numbers += [f"{main:,} main and {sub:,} subagent requests (fan-out {ls.ratio_text(ratio)}). By agent type:", "",
                        "| Agent type | Requests | Cost |", "|---|---|---|"]
            by_agent = sorted(ls.groups(f["rows"], "agent").items(), key=lambda x: (-ls.total(x[1]), x[0]))
            numbers += [f"| {a} | {ls.total(g, 'requests'):,} | {usd(ls.total(g))} |" for a, g in by_agent[:ls.MAX_AGENTS]]
        impact = f["cost"] - f["median"]
        ev = [f"**Detection:** {DET_NAME[LAPTOP]} ({DET_ISSUE[LAPTOP]}). **Threshold crossed:** at least "
              f"{usd(c['min_cost_usd'])} in a week and at least {c['min_ratio_to_median']:g}x {base}", "",
              f"Window: laptop sessions' API requests in {first} .. {ctx.end} (UTC), the newest settled week. "
              f"Estimated weekly cost impact: {usd(impact)} over the median (list-price estimate, not a billed amount).", "",
              "### Numbers", ""] + numbers + [
              "", "A session is a short hash of its ID: `substr(lower(to_hex(sha256(to_utf8(session_id)))), 1, 10)` in "
              "`otel_agent.session_events` finds it. No machine, person or repository is named here, and none may be added.",
              "", "### Hypothesis", "",
              "Subagents were started in far larger numbers, or ran far longer, than usual: look at how the skill or "
              "agent definition that starts them bounds its fan-out, its turns and its model. A session with a low "
              "fan-out is instead one long main conversation. If the definition is not in this repository, or the work "
              "was a planned one-off, write that down and close the issue."]
        # Percent-encoded, not key_part(): that maps `pkg:worker` and `pkg_worker` to one key.
        name_key = urllib.parse.quote(ar.scrub(f["name"]), safe="")
        out.append({"key": f"{LAPTOP}:{f['kind']}:{name_key}", "detection": LAPTOP,
                    "title": ar.scrub(f"{TITLE_PREFIX}laptop {what} cost {usd(f['cost'])} in a week ({ls.times(f)})"),
                    "impact_usd": round(impact, 2), "streak_required": 1, "evidence": ar.scrub("\n".join(ev))})
    return out


def detect(d, start, end, week, cfg, public, today=None):
    ctx = Ctx(d, start, end, week, public, today)
    cands, ran = [], {}
    ran[CHANGEPOINT] = ctx.cp_err is None
    if ran[CHANGEPOINT]:
        cands += det_changepoint(ctx, cfg)
    ran[MAD] = ctx.ok("run-outliers-mad.csv")
    if ran[MAD]:
        cands += det_mad(ctx, cfg)
    ran[LOOP] = ctx.ok("tool-loops.csv")
    if ran[LOOP]:
        cands += det_loop(ctx, cfg)
    ran[CPO] = ran[NOSUCCESS] = ctx.ok("cost-per-outcome.csv")
    if ran[CPO]:
        rows = _cpo_rows(ctx)
        cands += det_cpo(ctx, cfg, rows)
        cands += det_nosuccess(ctx, cfg, rows)
    ran[CHURN] = True  # needs only the run features, which Ctx requires
    cands += det_churn(ctx, cfg)
    # Without the column (an older result file) nothing was judged.
    ran[TERMINATED] = "termination" in ctx.columns
    if ran[TERMINATED]:
        cands += det_terminated(ctx, cfg)
    ran[CACHETTL] = ctx.ok("prompt-cache.csv")
    if ran[CACHETTL]:
        cands += det_cachettl(ctx, cfg)
    # Off, it judges nothing: like an analysis that did not run, its open issues do not go quiet.
    off = [] if cfg[LAPTOP]["enabled"] else [LAPTOP]
    ran[LAPTOP] = not off and ctx.ok("laptop-sessions.csv")
    if ran[LAPTOP]:
        cands += det_laptop(ctx, cfg)
    # Flag-rate guard (#2910 AC12): a detection that flags more than
    # max_flag_share of the window's settled runs is noise, so it files nothing. Flags
    # under the impact floor would not file anyway, so they do not count (#3041).
    tuning = []
    for det, flagged in sorted(ctx.flagged.items()):
        share = len(flagged) / len(ctx.runs) if ctx.runs else 0.0
        if share > cfg["max_flag_share"]:
            tuning.append({"detection": det, "share": share, "flagged": len(flagged), "runs": len(ctx.runs)})
    over = {t["detection"] for t in tuning}
    cands = [c for c in cands if c.get("detection") not in over]
    cands.sort(key=lambda c: (-c["impact_usd"], c["key"]))
    return {"week": week, "start": start, "end": end, "ran": ran, "off": off, "candidates": cands, "needs_tuning": tuning,
            "unevaluated_keys": sorted(ctx.insufficient),
            "unevaluated_prefixes": sorted(ctx.insufficient_prefixes), "evaluated_keys": sorted(ctx.evaluated)}


# ---------------------------------------------------------------------------
# plan
# ---------------------------------------------------------------------------

def key_of(body):
    m = KEY_RE.search(body or "")
    if not m:
        return None
    return m.group(1)


def keys_for(body):
    """The candidate keys an issue stands for: its own key, or for a pre-#3041 weekly
    no-success roll-up, the per-item key of every work item it links to."""
    k = key_of(body)
    if not k or not OLD_NOSUCCESS_RE.fullmatch(k):
        return [k] if k else []
    out = []
    for repo, path, num in ITEM_LINK_RE.findall(body or ""):
        nk = nosuccess_key(repo, "pr" if path == "pull" else "issue", num)
        if nk not in out:
            out.append(nk)
    return out


def labels_of(issue):
    return {(lab.get("name") if isinstance(lab, dict) else str(lab)) for lab in issue.get("labels") or []}


def history_line(week, text):
    return f"- {week}: {text}"


def new_body(c, week, previous, repo):
    first = history_line(week, f"first flagged (estimated weekly impact {usd(c['impact_usd'])}, list-price estimate)")
    parts = [
        f"<!-- otel-anomaly key={c['key']} -->",
        f"<!-- otel-anomaly-last-flagged {week} -->",
        "",
        f"Opened by the weekly OTel anomaly report (#2889) because a detection crossed its threshold in "
        f"`otel/anomaly-thresholds.json` (#2910). Key: `{c['key']}`. Costs are list-price estimates, "
        "not billed amounts. Private repositories appear only as counts.",
        "",
        "## For dev-lead",
        "",
        "Everything the job knows about this anomaly is in this body: there is no Athena access from a dev-lead "
        "run. Eligible human comments may also be read, but do not rely on one for evidence. When the detection "
        "fires again, the job rewrites the evidence below and adds a line to the history; it posts no comment "
        "of its own, apart from the one it leaves when it closes the issue.",
        "",
        "Expected outcome: find the cause in this repository's prompts (`prompts/`), scripts (`scripts/`) "
        "or workflows (`.github/workflows/`), and either",
        "",
        "- open a fix PR that closes this issue (label it `otel-anomaly:fixed` when it merges), or",
        "- if no code change is warranted, write your findings into the PR or this issue's body and close "
        "the issue with one outcome label: `otel-anomaly:wont-fix` (real, not worth changing) or "
        "`otel-anomaly:false-positive` (not a real anomaly).",
        "",
        "If the detection stays quiet, the job closes this issue as `otel-anomaly:not-seen-again`.",
        "",
        EV_START,
        f"## Evidence (week of {week})",
        "",
        c["evidence"],
        EV_END,
        "",
        "## Flag history",
        "",
        HI_START,
        first,
        HI_END,
        "",
    ]
    if previous:
        parts += [f"An earlier issue for this key, #{previous['number']}, was closed on "
                  f"{(previous.get('closedAt') or '')[:10]}.", ""]
    parts.append(dashboard_line(repo))
    return ar.scrub("\n".join(parts)) + "\n"


def dashboard_line(repo):
    # The workspace URL carries its ID, kept as a secret: link the dashboard by
    # its uid and the page that says how to open it.
    return (f"Dashboard: Anomalies (`otel-anomalies`, path `/d/otel-anomalies` in the OTel Grafana "
            f"workspace); see [otel/grafana/README.md](https://github.com/{repo}/blob/main/otel/grafana/README.md).")


def updated_body(body, c, week, repo):
    if EV_START not in body or EV_END not in body or HI_START not in body or HI_END not in body:
        # hand-edited past recognition: rebuild, keeping the key
        return new_body(c, week, None, repo)
    old = KEY_RE.search(body)
    if old and OLD_NOSUCCESS_RE.fullmatch(old.group(1)):
        body = body.replace(old.group(0), f"<!-- otel-anomaly key={c['key']} -->", 1)
    head, rest = body.split(EV_START, 1)
    _, tail = rest.split(EV_END, 1)
    body = head + EV_START + f"\n## Evidence (week of {week})\n\n" + c["evidence"] + "\n" + EV_END + tail
    if LAST_RE.search(body):
        body = LAST_RE.sub(f"<!-- otel-anomaly-last-flagged {week} -->", body, count=1)
    else:
        body = body.replace(f"key={c['key']} -->", f"key={c['key']} -->\n<!-- otel-anomaly-last-flagged {week} -->", 1)
    pre, rest = body.split(HI_START, 1)
    hist, post = rest.split(HI_END, 1)
    lines = [ln for ln in hist.strip("\n").split("\n") if ln.strip()]
    if not any(ln.startswith(f"- {week}:") for ln in lines):
        lines.append(history_line(week, f"re-flagged (estimated weekly impact {usd(c['impact_usd'])}, list-price estimate)"))
    return ar.scrub(pre + HI_START + "\n" + "\n".join(lines) + "\n" + HI_END + post)


def linked_open_pr(number, prs, repo):
    """Open PRs whose title or body references issue `number` of `repo`: a bare
    `#N`, `owner/repo#N` or a github.com URL for this repository. A reference
    qualified with another repository is not a link."""
    r = re.escape(repo)
    pat = re.compile(
        rf"(?<![A-Za-z0-9./-])#{number}(?!\d)"
        rf"|(?<![A-Za-z0-9.-]){r}#{number}(?!\d)"
        rf"|(?<![A-Za-z0-9.-])github\.com/{r}/(?:issues|pull)/{number}(?!\d)", re.IGNORECASE)
    return [p.get("number") for p in prs if pat.search((p.get("body") or "") + " " + (p.get("title") or ""))]


def _prev_marker(reports, week, regex):
    """(found, {key: n}) from last week's report. found is False when there is
    no such report or it carries no such marker (a report from before it)."""
    title = f"OTel anomaly report {(to_date(week) - datetime.timedelta(days=7)).isoformat()}"
    for r in reports:
        if r.get("title") == title:
            m = regex.search(r.get("body") or "")
            out = {}
            for part in (m.group(1).split() if m else []):
                k, _, n = part.rpartition("=")
                if k and n.isdigit():
                    out[k] = int(n)
            return m is not None, out
    return False, {}


def reported_weeks(reports):
    """The weeks (Mondays) that have a weekly report issue."""
    out = set()
    for r in reports:
        m = re.fullmatch(r"OTel anomaly report (\d{4}-\d{2}-\d{2})", r.get("title") or "")
        if m:
            try:
                out.add(to_date(m.group(1)))
            except ValueError:
                pass
    return out


def prev_streaks(reports, week):
    return _prev_marker(reports, week, STREAK_RE)[1]


def plan(doc, issues, reports, prs, week, today, cfg, repo, max_chars=None):
    by_key = {}
    for i in issues:
        if LABEL in labels_of(i):
            for k in keys_for(i.get("body")):
                by_key.setdefault(k, []).append(i)
    prev = prev_streaks(reports, week)
    today_d = to_date(today)
    creates, updates, rows, streaks, closes = [], [], [], {}, []
    flagged = set()
    for c in doc.get("candidates", []):
        k = c["key"]
        flagged.add(k)
        need = int(c.get("streak_required") or 1)
        n = prev.get(k, 0) + 1 if need > 1 else 1
        if need > 1:
            streaks[k] = n
        mine = by_key.get(k, [])
        # A pre-#3041 roll-up that links several flagged items is taken over by the first of them:
        # its body is rewritten to that item's key and evidence. The others no longer have it as
        # their issue and are filed on their own below, like any item with no open issue.
        taken = {u["number"] for u in updates}
        open_ = sorted((i for i in mine if (i.get("state") or "").upper() == "OPEN"
                        and i["number"] not in taken), key=lambda i: i["number"])
        if open_:
            target = open_[0]
            updates.append({"number": target["number"], "key": k,
                            "body": updated_body(target.get("body") or "", c, week, repo)})
            rows.append((k, f"evidence updated in #{target['number']}", c["impact_usd"]))
            # Another open issue for the same work item (pre-#3041 weekly roll-ups that linked only
            # this item) is a duplicate: keep the oldest, close the rest. A roll-up that also links
            # other items stays open for them.
            for extra in open_[1:]:
                if keys_for(extra.get("body")) == [k] and not any(x["number"] == extra["number"] for x in closes):
                    # not an outcome of the investigation: kept out of precision()
                    closes.append({"number": extra["number"], "key": k, "outcome": DUPLICATE,
                                   "reason": f"Closed by the weekly OTel anomaly report: duplicate of "
                                             f"#{target['number']}, the open issue for `{k}`."})
                    rows.append((k, f"closed duplicate #{extra['number']} (kept #{target['number']})", None))
            continue
        if n < need:
            rows.append((k, f"waiting: crossed in {n} of {need} consecutive weekly runs", c["impact_usd"]))
            continue
        closed = sorted((i for i in mine if i.get("closedAt")), key=lambda i: i["closedAt"])
        last = closed[-1] if closed else None
        if last and (today_d - to_date(last["closedAt"])).days < cfg["closed_cooldown_days"]:
            rows.append((k, f"none: #{last['number']} closed on {last['closedAt'][:10]}, under "
                            f"{cfg['closed_cooldown_days']} days ago", c["impact_usd"]))
            continue
        # Churn sees a run from the day it starts until it leaves the window three weeks later
        # (#3103), longer than the cooldown: the runs an issue was closed on must not file the next.
        if last and "run_days" in c:
            since = sum(d > last["closedAt"][:10] for d in c["run_days"])
            if since < cfg[CHURN]["min_runs"]:
                rows.append((k, f"none: {since} run{'s' if since != 1 else ''} since #{last['number']} closed on "
                                f"{last['closedAt'][:10]}, under {cfg[CHURN]['min_runs']}", c["impact_usd"]))
                continue
        creates.append({"key": k, "title": c["title"], "impact_usd": c["impact_usd"],
                        "previous": last["number"] if last else None,
                        "body": new_body(c, week, last, repo)})
    creates.sort(key=lambda x: (-x["impact_usd"], x["key"]))
    # The cap covers the reporting week, not one run: issues already opened since the
    # week's Monday (closed or not) use up slots, so a rerun or a manual dispatch cannot exceed it.
    week_d = to_date(week)
    already = sum(1 for i in issues if key_of(i.get("body")) and LABEL in labels_of(i)
                  and i.get("createdAt") and to_date(i["createdAt"]) >= week_d)
    cap = max(0, cfg["max_new_issues_per_week"] - already)
    filed, over = creates[:cap], creates[cap:]
    for x in filed:
        rows.append((x["key"], "new issue" + (f" (earlier: #{x['previous']})" if x["previous"] else ""), x["impact_usd"]))

    quiet_counts = {}
    quiet_known, prev_quiet = _prev_marker(reports, week, QUIET_RE)
    reported = reported_weeks(reports)
    ran = dict(doc.get("ran", {}))
    # A detection the flag-rate guard suppressed was evaluated, but its candidates were dropped, so
    # silence says nothing about its open keys: treat it like one that did not run.
    for t in doc.get("needs_tuning") or []:
        ran[t.get("detection")] = False
    unevaluated = set(doc.get("unevaluated_keys") or [])
    unevaluated_prefixes = tuple(doc.get("unevaluated_prefixes") or [])
    evaluated = set(doc["evaluated_keys"]) if "evaluated_keys" in doc else None
    quiet_n = cfg["auto_close_after_quiet_weeks"]
    updated = {u["number"] for u in updates}
    # issue number -> (issue, {key: quiet weeks}) for the keys that would close it
    votes = {}
    for k, mine in sorted(by_key.items()):
        if k in flagged:
            continue
        det = k.split(":", 1)[0]
        if not any((i.get("state") or "").upper() == "OPEN" for i in mine):
            continue
        # a change point series with no row at all (every value null) was not evaluated either
        missing = evaluated is not None and det == CHANGEPOINT and k not in evaluated
        # a MAD key (persona, metric) is evaluated only when the detector says so
        if evaluated is not None and det == MAD and k not in evaluated:
            missing = True
        # a CPO key with no persona_repository row had no attempts in the window: nothing was judged;
        # nor was a TTL key whose persona made no request
        if evaluated is not None and det in (CPO, CACHETTL) and k not in evaluated:
            missing = True
        if (not ran.get(det, False) or k in unevaluated or missing
                or (unevaluated_prefixes and k.startswith(unevaluated_prefixes))):
            # its analysis did not run this week: no evidence either way; keep the count
            if k in prev_quiet:
                quiet_counts[k] = prev_quiet[k]
            continue
        for i in mine:
            if (i.get("state") or "").upper() != "OPEN":
                continue
            m = LAST_RE.search(i.get("body") or "")
            last = to_date(m.group(1)) if m else to_date(i.get("createdAt") or week)
            calendar = (to_date(week) - last).days // 7
            # Count weeks actually observed quiet (an analysis that failed or a
            # missed run is not one). Without last week's marker, count this run
            # and the weeks since the last flag that have a report: a week with
            # no report was not observed.
            if quiet_known:
                quiet = min(calendar, prev_quiet.get(k, 0) + 1)
            else:
                seen = sum(1 for d in reported if last < d < to_date(week))
                quiet = min(calendar, seen + 1)
            quiet_counts[k] = quiet
            if quiet < quiet_n:
                continue
            if linked_open_pr(i["number"], prs, repo):
                rows.append((k, f"quiet {quiet} weeks; #{i['number']} kept open: an open PR references it", None))
                continue
            if i["number"] in updated:
                # a roll-up another of its items took over this run: it is that item's issue now
                continue
            votes.setdefault(i["number"], (i, {}))[1][k] = quiet
    # An issue closes only when every key it stands for is quiet: a pre-#3041 roll-up stays open
    # while any item it links is still flagged, unevaluated or not yet quiet long enough.
    for num, (i, quiet_keys) in sorted(votes.items()):
        if any(x["number"] == num for x in closes):
            continue
        rest = [x for x in keys_for(i.get("body")) if x not in quiet_keys]
        k = sorted(quiet_keys)[0]
        if rest:
            rows.append((k, f"quiet {quiet_keys[k]} weeks; #{num} kept open: it also stands for `{rest[0]}`", None))
            continue
        closes.append({"number": num, "key": k, "outcome": "not-seen-again",
                       "reason": f"Closed by the weekly OTel anomaly report: `{k}` was not flagged again "
                                 f"for {quiet_keys[k]} weekly runs (threshold {quiet_n}) and no open PR references it."
                                 if len(quiet_keys) == 1 else
                                 f"Closed by the weekly OTel anomaly report: none of the {len(quiet_keys)} work items "
                                 f"it links was flagged again for {quiet_n} weekly runs, and no open PR references it."})
        rows.append((k, f"closed #{num} (otel-anomaly:not-seen-again)", None))

    section = report_section(doc, rows, over, streaks, issues, week, cfg, max_chars, quiet_counts)
    return {"parent_issue": cfg["parent_issue"], "create": filed, "update": updates, "close": closes,
            "over_cap": [{"key": x["key"], "title": x["title"], "impact_usd": x["impact_usd"]} for x in over],
            "report_section": section}


def precision(issues, week, cfg):
    since = to_date(week) - datetime.timedelta(days=7 * cfg["precision_weeks"])
    table = {d: {"filed": 0, "open": 0, **{o: 0 for o in OUTCOMES}} for d, _, _ in DETECTIONS}
    for i in issues:
        k = key_of(i.get("body"))
        if not k or LABEL not in labels_of(i):
            continue
        det = k.split(":", 1)[0]
        if det not in table or not i.get("createdAt") or to_date(i["createdAt"]) < since:
            continue
        t = table[det]
        t["filed"] += 1
        if (i.get("state") or "").upper() == "OPEN":
            t["open"] += 1
        labels = labels_of(i)
        for o in OUTCOMES:
            # an open issue is not decided: a stale outcome label (a failed close) does not count
            if o == "not-seen-again" and (i.get("state") or "").upper() == "OPEN":
                continue
            if f"{LABEL}:{o}" in labels:
                t[o] += 1
    out = ["| Detection | Filed | Open | " + " | ".join(f"`{LABEL}:{o}`" for o in OUTCOMES) + " | Precision |",
           "|---|---|---|" + "---|" * len(OUTCOMES) + "---|"]
    for d, name, _ in DETECTIONS:
        t = table[d]
        decided = sum(t[o] for o in OUTCOMES)
        prec = f"{(t['fixed'] + t['wont-fix']) / decided * 100:.0f}%" if decided else "n/a"
        out.append(f"| {name} | {t['filed']} | {t['open']} | " + " | ".join(str(t[o]) for o in OUTCOMES) + f" | {prec} |")
    return out


def report_section(doc, rows, over, streaks, issues, week, cfg, max_chars=None, quiet_counts=None):
    """The weekly report's section. With max_chars, the action table and the
    over-the-cap list are shortened until it fits (the streak marker, which
    next week's run reads, never is)."""
    for limit in (None, 40, 20, 10, 5, 0):
        text = _section(doc, rows, over, streaks, issues, week, cfg, limit, quiet_counts or {})
        if max_chars is None or len(text) <= max_chars:
            break
    return text


def _section(doc, rows, over, streaks, issues, week, cfg, limit, quiet_counts=None):
    def cut(items):
        return items if limit is None else items[:limit]
    marker = "<!-- otel-anomaly-streaks " + " ".join(f"{k}={n}" for k, n in sorted(streaks.items())) + " -->"
    qmarker = "<!-- otel-anomaly-quiet " + " ".join(f"{k}={n}" for k, n in sorted((quiet_counts or {}).items())) + " -->"
    out = ["", "## Investigation issues (#2910)", "", marker, qmarker, "",
           "A detection over its threshold in `otel/anomaly-thresholds.json` opens one `OTel anomaly:` issue "
           "per key, routed to dev-lead. Estimated weekly impacts are list-price estimates."]
    off = doc.get("off") or []
    not_run = [DET_NAME[d] for d, _, _ in DETECTIONS if d not in off and not doc.get("ran", {}).get(d, False)]
    if not_run:
        out += ["", f"Not evaluated this week (analysis not run): {', '.join(not_run)}."]
    if off:
        out += ["", f"Off in the config, so it files nothing: {', '.join(DET_NAME[d] for d in off)}."]
    out.append("")
    if rows:
        out += ["| Key | Action | Estimated weekly impact |", "|---|---|---|"]
        for k, action, impact in cut(rows):
            out.append(f"| `{k}` | {action} | {usd(impact) if impact is not None else ''} |")
        if len(cut(rows)) < len(rows):
            out += ["", f"{len(rows) - len(cut(rows))} more keys left out for length."]
    else:
        out.append("No detection crossed its threshold, and no open issue was due to close.")
    out += ["", "### Needs tuning", ""]
    tuning = doc.get("needs_tuning") or []
    if tuning:
        out.append(f"These detections flagged more than {cfg['max_flag_share']:.1%} of the window's settled runs "
                   "(`max_flag_share`), counting only flags that reach the detection's impact floor, so they "
                   "filed no issues this week:")
        out.append("")
        for t in tuning:
            out.append(f"- {DET_NAME[t['detection']]}: {t['share']:.1%} ({t['flagged']} of {t['runs']} runs)")
    else:
        out.append("None.")
    out += ["", "### Over the cap", ""]
    if over:
        out.append(f"At most {cfg['max_new_issues_per_week']} new issues are opened per reporting week "
                   "(issues already opened this week use up slots), largest estimated "
                   "weekly impact first. Not opened this week:")
        out.append("")
        shown = cut(over[:30])
        for x in shown:
            out.append(f"- `{x['key']}` ({usd(x['impact_usd'])} a week)")
        if len(over) > len(shown):
            out.append(f"- and {len(over) - len(shown)} more")
    else:
        out.append("None.")
    out += [""] + precision_block(issues, week, cfg)
    return ar.scrub("\n".join(out)) + "\n"


def precision_block(issues, week, cfg):
    return [f"### Precision, last {cfg['precision_weeks']} weeks", "",
            "Issues filed per detection and their outcome labels. Precision is fixed plus won't-fix over every "
            "issue with an outcome label. Use it to tune `otel/anomaly-thresholds.json`.", ""] + \
        precision(issues, week, cfg)


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def read_json(path, what):
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except OSError as e:
        die(f"cannot read {what} {path}: {e.strerror}")
    except ValueError as e:
        die(f"{what} {path} is not JSON: {e}")
    return data


def main(argv):
    p = argparse.ArgumentParser(description="OTel anomaly investigation issues (#2910).")
    sub = p.add_subparsers(dest="cmd", required=True)
    for name in ("detect", "lookups"):
        d = sub.add_parser(name)
        d.add_argument("--dir", required=True)
        d.add_argument("--start", type=ar.valid_date, required=True)
        d.add_argument("--end", type=ar.valid_date, required=True)
        d.add_argument("--week", type=ar.valid_date, required=True)
        d.add_argument("--today", type=ar.valid_date, default=None,
                       help="the build date; defaults to --week (#3103)")
        d.add_argument("--config", default=CONFIG)
    pl = sub.add_parser("plan")
    pl.add_argument("--candidates", required=True)
    pl.add_argument("--issues", required=True)
    pl.add_argument("--reports", required=True)
    pl.add_argument("--prs", required=True)
    pl.add_argument("--week", type=ar.valid_date, required=True)
    pl.add_argument("--today", type=ar.valid_date, required=True)
    pl.add_argument("--repo", required=True)
    pl.add_argument("--max-section-chars", type=int, default=None,
                    help="shorten the report section to fit (the report issue's remaining room)")
    pl.add_argument("--config", default=CONFIG)
    pr = sub.add_parser("precision")
    pr.add_argument("--issues", required=True)
    pr.add_argument("--week", type=ar.valid_date, required=True)
    pr.add_argument("--config", default=CONFIG)
    a = p.parse_args(argv)
    cfg = load_config(a.config)
    if a.cmd == "precision":
        issues = read_json(a.issues, "issues")
        if not isinstance(issues, list):
            die("gh JSON must be a list")
        sys.stdout.write(ar.scrub("\n".join(precision_block(issues, a.week, cfg))) + "\n")
        return 0
    if a.cmd == "lookups":
        sys.stdout.write("".join(f"{x}\n" for x in lookups(a.dir, a.start, a.end, a.week, cfg, ar.load_public())))
        return 0
    if a.cmd == "detect":
        doc = detect(a.dir, a.start, a.end, a.week, cfg, ar.load_public(), a.today)
        sys.stdout.write(ar.scrub(json.dumps(doc, indent=1, sort_keys=True)) + "\n")
        return 0
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", a.repo):
        die("--repo must be owner/repo")
    doc = read_json(a.candidates, "candidates")
    lists = [read_json(x, w) for x, w in ((a.issues, "issues"), (a.reports, "reports"), (a.prs, "prs"))]
    for x in lists:
        if not isinstance(x, list):
            die("gh JSON must be a list")
    out = plan(doc, *lists, a.week, a.today, cfg, a.repo, a.max_section_chars)
    sys.stdout.write(json.dumps(out, indent=1) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
