#!/usr/bin/env python3
"""observability_cost.py: the "Observability cost" section of the weekly OTel
report (#3106). Standard library only; used by anomaly_report.py.

Three figures for the report's window, each from its own source:

  AWS      observability-cost.csv (otel/athena/queries/observability-cost.sql):
           billed cost before credits, refunds and tax
  runners  observability-runs.tsv: workflow, runs, minutes of each otel-*.yml
           workflow, from the GitHub API
  agents   observability-items.tsv: repository, kind and number of the telemetry
           issues and the PRs opened for them, from the GitHub API, matched with
           the CI runs the report already holds

A figure whose source is missing is "not read", never 0. The report is public:
the section holds sums only.
"""

import datetime
import os

from prompt_cache import num

TOKENS = ("input_tokens", "output_tokens", "cache_read_tokens")


def usd(x):
    return f"${x:,.2f}"


def plural(n, noun):
    return f"{n:,} {noun}{'' if n == 1 else 's'}"


def read_tsv(path, columns):
    """The file's rows, or None when it is not there."""
    if not os.path.exists(path):
        return None
    with open(path, encoding="utf-8") as f:
        rows = [line.rstrip("\r\n").split("\t") for line in f]
    return [r for r in rows if len(r) == columns]


def aws_line(rows, error, start, end):
    if error:
        return f"- AWS: not run: {error}"
    rows = [r for r in rows if start <= (r.get("day") or "")[:10] <= end]
    if not rows:
        return "- AWS: no cost data for these days (setup: `otel/aws/README.md`, \"Observability cost\")."
    services = {}
    for r in rows:
        name = " ".join((r.get("service") or "").replace("|", "/").split())
        services[name] = services.get(name, 0) + (num(r, "cost_usd") or 0)
    credits = sum(num(r, "credit_usd") or 0 for r in rows)
    parts = ", ".join(f"{name} {usd(cost)}" for name, cost in sorted(services.items(), key=lambda x: (-x[1], x[0])))
    days = (datetime.date.fromisoformat(end) - datetime.date.fromisoformat(start)).days + 1
    have = len({r["day"][:10] for r in rows})
    line = (f"- AWS: {usd(sum(services.values()))} before credits and tax ({parts}). "
            f"{have} of {days} days have cost data.")
    if credits:
        line += f" Credits and refunds against it: {usd(credits)}."
    if not any((r.get("attribution") or "").strip() == "tag" for r in rows):
        line += " No line item carries the cost allocation tag, so only Glue and Managed Grafana are counted."
    return line


def runner_line(workflows):
    if workflows is None:
        return "- Runner time: not read from GitHub."
    runs, minutes = sum(int(w[1]) for w in workflows), sum(float(w[2]) for w in workflows)
    return (f"- Runner time: {round(minutes + 1e-9):,} minutes over {plural(runs, 'run')} of the `otel-*` workflows, "
            "start to end; $0.00, because GitHub's standard runners are free for a public repository.")


def agent_line(items, runs, item_of):
    if items is None:
        return "- Agents acting on telemetry: not read from GitHub."
    items = {tuple(i) for i in items}
    mine = [row for key, row in runs.items() if item_of(key, row) in items]
    cost = sum(num(r, "cost_usd") or 0 for r in mine)
    tokens = sum(int(num(r, c) or 0) for r in mine for c in TOKENS)
    return (f"- Agents acting on telemetry: {usd(cost)} and {tokens:,} tokens over {plural(len(mine), 'run')} on the "
            "anomaly, surge and report issues and the PRs opened for them (a list-price estimate; the token count "
            "leaves out cache writes).")


def section(d, rows, error, start, end, runs, item_of):
    """The report's section, as lines. Empty when no source had anything to say."""
    workflows = read_tsv(os.path.join(d, "observability-runs.tsv"), 3)
    items = read_tsv(os.path.join(d, "observability-items.tsv"), 3)
    if not (rows or error or workflows is not None or items is not None):
        return []
    return ["", "## Observability cost", "",
            f"What the telemetry pipeline itself cost in {start} .. {end} (#3106).", "",
            aws_line(rows, error, start, end), runner_line(workflows), agent_line(items, runs, item_of)]
