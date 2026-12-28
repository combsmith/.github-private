#!/usr/bin/env python3
"""daily_surge.py: the daily surge check over unsettled data (#3042, part of
#2882, epic #2703). Standard library only. Run by scripts/otel-daily-surge.sh.

  detect  Compares one day with the 14 days before it, per persona (runs and
          list-price cost), and checks the day's runner queue time. Prints
          surge.json: the candidates to file, each with its evidence, and a
          Markdown summary of everything checked. Reads from --dir:
            daily-surge.csv    otel/athena/queries/daily-surge.sql
            queue-jobs.jsonl   one Actions job per line: status, runner_id,
                               created_at, started_at
            public-repos.txt   the public repositories, one per line; without
                               it, the list in cost-per-outcome.sql is used
          A missing file means that part was not checked.
  plan    Matches the candidates with the existing `otel-surge` issues (gh
          JSON) and prints the issues to create, the bodies to update, the
          issues a rerun leaves unchanged, and the parent issue new ones go
          under (`parent_issue` in the config).

One issue per key and week. The key is `surge:<Monday>:<persona>`, or
`surge:<Monday>:runner-queue`, kept in an `otel-surge` marker, and the issues
carry the `otel-surge` label. Neither is the weekly report's (`otel-anomaly`), so
that job neither lists, caps, routes nor closes these issues.

A rerun for a day already filed is idempotent: the day's line replaces itself,
and an issue whose body would not change is not written. No issue is reopened.

Every threshold is `daily_surge` in otel/anomaly-thresholds.json, documented in
otel/athena/README.md ("Daily surge check"). Private repositories appear only as
counts, and everything printed is scrubbed of AWS identifiers.

Exit status: 0 on success; 2 on bad input or a bad config.
"""

import argparse
import datetime
import json
import math
import os
import re
import statistics
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import anomaly_issues as ai  # noqa: E402
import anomaly_report as ar  # noqa: E402

BASELINE_DAYS = 14
QUEUE = "runner-queue"
# Rows listed per evidence table before "and N more".
TOP = 10

KEY_RE = re.compile(r"<!-- otel-surge key=(\S+) -->")
EV_START, EV_END = "<!-- otel-surge-evidence:start -->", "<!-- otel-surge-evidence:end -->"
DAYS_START, DAYS_END = "<!-- otel-surge-days:start -->", "<!-- otel-surge-days:end -->"


def die(msg):
    print(f"daily_surge: {msg}", file=sys.stderr)
    sys.exit(2)


def load_config(path):
    cfg = ai.read_json(path, "config")
    s = cfg.get("daily_surge") if isinstance(cfg, dict) else None
    if not isinstance(s, dict) or not isinstance(s.get("queue"), dict):
        die("config: daily_surge or daily_surge.queue is missing")
    q = s["queue"]
    return {
        "surge_ratio": ai._num(s.get("surge_ratio"), "daily_surge.surge_ratio", 1),
        "min_cost_usd": ai._num(s.get("min_cost_usd"), "daily_surge.min_cost_usd"),
        "min_baseline_days": ai._num(s.get("min_baseline_days"), "daily_surge.min_baseline_days", 1, True),
        "max_p90_minutes": ai._num(q.get("max_p90_minutes"), "daily_surge.queue.max_p90_minutes"),
        "min_jobs": ai._num(q.get("min_jobs"), "daily_surge.queue.min_jobs", 1, True),
        "parent_issue": ai._num(cfg.get("parent_issue"), "parent_issue", 1, True),
    }


def monday(day):
    d = ai.to_date(day)
    return (d - datetime.timedelta(days=d.weekday())).isoformat()


# ---------------------------------------------------------------------------
# runs and spend per persona
# ---------------------------------------------------------------------------

def ratio_text(value, median):
    return f"{value / median:.1f}x" if median else "no baseline"


def breakdown(rows, public):
    """The day's top repositories and work items by runs, as Markdown lines."""
    repos, items, private, no_item = {}, {}, 0, 0
    for r in rows:
        if not ar.is_public(r["repository"], public):
            private += r["runs"]
            continue
        repo = repos.setdefault(r["repository"], [0, 0.0])
        repo[0] += r["runs"]
        repo[1] += r["cost"]
        if not r["number"]:
            no_item += r["runs"]
            continue
        item = items.setdefault((r["repository"], r["kind"], r["number"]), [0, 0.0])
        item[0] += r["runs"]
        item[1] += r["cost"]

    def table(title, column, groups, label):
        if not groups:
            return []
        ranked = sorted(groups.items(), key=lambda g: (-g[1][0], -g[1][1], g[0]))
        out = ["", f"**{title}**", "", f"| {column} | Runs | Cost |", "|---|---|---|"]
        out += [f"| {label(k)} | {n} | {ai.usd(cost)} |" for k, (n, cost) in ranked[:TOP]]
        if len(ranked) > TOP:
            out += ["", f"And {len(ranked) - TOP} more."]
        return out

    out = table("Top repositories by runs", "Repository", repos, str)
    out += table("Top work items by runs", "Work item", items, ar.item_link)
    if no_item:
        out += ["", f"{no_item} run{'s' if no_item != 1 else ''} carried no PR or issue number."]
    if private:
        out += ["", f"Plus {ar.private_count(private)}."]
    return out


def check_personas(path, day, cfg, public):
    """(candidates, summary lines, whether the day had data)."""
    first = (ai.to_date(day) - datetime.timedelta(days=BASELINE_DAYS)).isoformat()
    rows = []
    for r in ar.read_csv(path):
        d = (r.get("day") or "").strip()[:10]
        if first <= d <= day:
            rows.append({"day": d, "persona": ai.persona_of(r), "repository": ar.clean(r.get("repository")),
                         "kind": ar.clean(r.get("work_item_kind")), "number": ar.clean(r.get("work_item_number")),
                         "runs": int(ai.fnum(r.get("runs")) or 0), "cost": ai.fnum(r.get("cost_usd")) or 0.0})
    today = [r for r in rows if r["day"] == day]
    if not today:
        return [], [f"- personas: not checked: no rows for {day} (the Parquet conversion has not written it yet, "
                    "or no agent ran)"], False
    # A day on which nobody has a row is a gap in the store, not a day of zero runs.
    history = sorted({r["day"] for r in rows} - {day})
    if len(history) < cfg["min_baseline_days"]:
        return [], [f"- personas: not checked: {len(history)} days of history, under "
                    f"{cfg['min_baseline_days']}"], True
    totals = {}
    for r in rows:
        t = totals.setdefault(r["persona"], {}).setdefault(r["day"], [0, 0.0])
        t[0] += r["runs"]
        t[1] += r["cost"]
    found = []
    lines = ["| Persona | Runs | Median | Cost | Median | Surge |", "|---|---|---|---|---|---|"]
    for persona, days in sorted(totals.items()):
        if day not in days:
            continue
        runs, cost = days[day]
        med_runs, med_cost = (statistics.median(days.get(d, (0, 0.0))[i] for d in history) for i in (0, 1))
        surged = [name for name, value, med in (("runs", runs, med_runs), ("cost", cost, med_cost))
                  if value > 0 and value + 1e-9 >= cfg["surge_ratio"] * med]
        surge = bool(surged) and cost > cfg["min_cost_usd"]
        lines.append(f"| {persona} | {runs} | {med_runs:g} | {ai.usd(cost)} | {ai.usd(med_cost)} | "
                     f"{'yes' if surge else 'no'} |")
        if not surge:
            continue
        evidence = [
            f"On {day} (UTC), {' and '.join(surged)} reached at least {cfg['surge_ratio']:g} times the median of "
            f"the {len(history)} days before it, and the day cost more than {ai.usd(cfg['min_cost_usd'])}.",
            "",
            "| Measure | This day | Median | Ratio |", "|---|---|---|---|",
            f"| Runs | {runs} | {med_runs:g} | {ratio_text(runs, med_runs)} |",
            f"| Cost (list-price estimate) | {ai.usd(cost)} | {ai.usd(med_cost)} | {ratio_text(cost, med_cost)} |",
            "",
            "**This data is unsettled.** Records can arrive for 7 more days, so the day's real figures can be "
            "higher than these.",
        ] + breakdown([r for r in today if r["persona"] == persona], public)
        found.append({
            "key": ai.key_part(persona),
            "title": f"{persona} runs or spend",
            "columns": ["Runs", "Cost"],
            "row": [f"{runs} (median {med_runs:g})", f"{ai.usd(cost)} (median {ai.usd(med_cost)})"],
            "evidence": "\n".join(evidence),
        })
    return found, lines, True


# ---------------------------------------------------------------------------
# runner queue time
# ---------------------------------------------------------------------------

def parse_ts(text):
    try:
        return datetime.datetime.fromisoformat((text or "").replace("Z", "+00:00"))
    except ValueError:
        return None


def queue_minutes(jobs, now):
    """Minutes each job waited, from its creation to its start. A job that
    finished with no runner (skipped, or cancelled while queued) says nothing
    about the queue, nor does one still pending or waiting (on a concurrency
    group or an Environment); one still queued has waited at least until now.
    A job that did start counts its whole wait, which can include time held by a
    concurrency group or an Environment approval: the jobs API does not say."""
    out = []
    for j in jobs:
        created = parse_ts(j.get("created_at"))
        if j.get("status") in ("pending", "waiting"):
            continue
        if j.get("status") == "queued":
            end = now
        elif j.get("runner_id"):
            end = parse_ts(j.get("started_at"))
        else:
            continue
        if created and end:
            out.append(max(0.0, (end - created).total_seconds() / 60))
    return sorted(out)


def check_queue(path, day, cfg, now):
    try:
        with open(path, encoding="utf-8") as f:
            jobs = [json.loads(line) for line in f if line.strip()]
    except ValueError as e:
        die(f"{path} is not JSON lines: {e}")
    waits = queue_minutes(jobs, now)
    if len(waits) < cfg["min_jobs"]:
        return [], [f"- runner queue: not checked: {len(waits)} jobs sampled, under {cfg['min_jobs']}"]
    median = statistics.median(waits)
    p90 = waits[math.ceil(0.9 * len(waits)) - 1]  # nearest rank
    over = p90 > cfg["max_p90_minutes"]
    line = (f"- runner queue: median {median:.1f} min, p90 {p90:.1f} min over {len(waits)} jobs "
            f"(threshold: p90 over {cfg['max_p90_minutes']:g} min){': over' if over else ''}")
    if not over:
        return [], [line]
    evidence = [
        f"On {day} (UTC), the 90th percentile of the time jobs waited for a runner was over "
        f"{cfg['max_p90_minutes']:g} minutes.",
        "",
        "| Jobs sampled | Median (min) | p90 (min) | p90 threshold (min) |", "|---|---|---|---|",
        f"| {len(waits)} | {median:.1f} | {p90:.1f} | {cfg['max_p90_minutes']:g} |",
        "",
        "The sample is taken from this repository's runs, across the hours of the day. GitHub-hosted runners are "
        "limited per organization, so a queue here delays every repository. **This data is unsettled:** a job "
        "still queued when it was read counts at its wait so far.",
        "",
        "**Limitation:** the wait is from the job's creation to its start. That also counts time a job was held "
        "by a `concurrency` group or waited for an Environment approval, which the jobs API does not tell apart "
        "from waiting for a runner. Runs and jobs still pending or waiting are left out, but a job that waited "
        "on either and then started is counted, so the figures can be higher than the runner queue alone.",
    ]
    return [{
        "key": QUEUE,
        "title": "runner queue time",
        "columns": ["Median", "p90"],
        "row": [f"{median:.1f} min", f"{p90:.1f} min"],
        "evidence": "\n".join(evidence),
    }], [line]


def detect(d, day, cfg, now):
    public_file = os.path.join(d, "public-repos.txt")
    if os.path.exists(public_file):
        with open(public_file, encoding="utf-8") as f:
            public = {line.strip() for line in f if line.strip()}
    else:
        public = ar.load_public()
    found, summary, has_day = [], [], True
    jobs = os.path.join(d, "queue-jobs.jsonl")
    if os.path.exists(jobs):
        found, summary = check_queue(jobs, day, cfg, now)
    rows = os.path.join(d, "daily-surge.csv")
    if os.path.exists(rows):
        personas, lines, has_day = check_personas(rows, day, cfg, public)
        found = personas + found
        summary += [""] + lines
    week = monday(day)
    for c in found:
        c["key"] = f"surge:{week}:{c['key']}"
        c["title"] = f"OTel surge: {c['title']}, week of {week}"
    return {"day": day, "candidates": found, "summary": "\n".join(summary), "day_missing": not has_day}


# ---------------------------------------------------------------------------
# issues
# ---------------------------------------------------------------------------

def body_of(c, day, days):
    """The whole body: rebuilt on every update, but for the days already listed."""
    return ar.scrub("\n".join([
        f"<!-- otel-surge key={c['key']} -->",
        "",
        "Opened by the daily OTel surge check (#3042). It reads **unsettled** data so that a surge shows up the "
        "next day, not a week later. Costs are list-price estimates, not billed amounts.",
        "",
        "A surge is not always a problem: a new repository or a large piece of work also looks like this. If the "
        "growth is expected, close this issue. The check then only adds later days to it, and opens a new issue "
        "next week if the surge goes on.",
        "",
        EV_START,
        f"## Evidence for {day}",
        "",
        c["evidence"],
        EV_END,
        "",
        "## Days over the threshold this week",
        "",
        # above the header: a comment inside a table ends it
        DAYS_START,
        "",
        "| Day | " + " | ".join(c["columns"]) + " |",
        "|---|" + "---|" * len(c["columns"]),
        *[days[d] for d in sorted(days)],
        "",
        DAYS_END,
        "",
        "Thresholds: `daily_surge` in `otel/anomaly-thresholds.json`.",
    ])) + "\n"


def days_in(body):
    if DAYS_START not in body or DAYS_END not in body:
        return {}
    text = body.split(DAYS_START, 1)[1].split(DAYS_END, 1)[0]
    return {m.group(1): m.group(0).rstrip() for m in re.finditer(r"^\| (\d{4}-\d{2}-\d{2}) \|.*$", text, re.M)}


def same_body(a, b):
    """Equal but for line ends and trailing white space (the web editor saves CRLF)."""
    def norm(t):
        return "\n".join(line.rstrip() for line in (t or "").replace("\r\n", "\n").split("\n")).strip()
    return norm(a) == norm(b)


def plan(doc, issues, parent):
    by_key = {}
    for i in sorted(issues, key=lambda i: i["number"]):
        m = KEY_RE.search(i.get("body") or "")
        if m:
            by_key.setdefault(m.group(1), i)
    out = {"parent_issue": parent, "create": [], "update": [], "unchanged": []}
    day = doc["day"]
    for c in doc["candidates"]:
        issue = by_key.get(c["key"])
        days = days_in(issue.get("body") or "") if issue else {}
        days[day] = f"| {day} | " + " | ".join(c["row"]) + " |"
        entry = {"key": c["key"], "title": c["title"], "body": body_of(c, day, days)}
        if issue and same_body(issue.get("body"), entry["body"]):
            out["unchanged"].append({"number": issue["number"], "key": c["key"]})
        elif issue:
            out["update"].append({"number": issue["number"], **entry})
        else:
            out["create"].append(entry)
    return out


def main(argv):
    p = argparse.ArgumentParser(description="Daily OTel surge check (#3042).")
    sub = p.add_subparsers(dest="cmd", required=True)
    d = sub.add_parser("detect")
    d.add_argument("--dir", required=True)
    d.add_argument("--day", type=ar.valid_date, required=True)
    d.add_argument("--config", default=ai.CONFIG)
    pl = sub.add_parser("plan")
    pl.add_argument("--surge", required=True)
    pl.add_argument("--issues", required=True)
    pl.add_argument("--config", default=ai.CONFIG)
    a = p.parse_args(argv)
    if a.cmd == "detect":
        doc = detect(a.dir, a.day, load_config(a.config), datetime.datetime.now(datetime.timezone.utc))
        sys.stdout.write(ar.scrub(json.dumps(doc, indent=1)) + "\n")
        return 0
    issues = ai.read_json(a.issues, "issues")
    if not isinstance(issues, list):
        die("gh JSON must be a list")
    parent = load_config(a.config)["parent_issue"]
    sys.stdout.write(json.dumps(plan(ai.read_json(a.surge, "surge"), issues, parent), indent=1) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
