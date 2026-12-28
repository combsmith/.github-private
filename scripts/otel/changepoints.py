#!/usr/bin/env python3
"""changepoints.py: two-sided CUSUM change-point test on per-persona daily
series (#2885, part of #2882, epic #2703).

Usage:
  changepoints.py [--threshold H] [--drift K] [--baseline-days B]
                  [--include-unsettled] CSV|-

CSV is the result of otel/athena/queries/persona-daily-series.sql, as Athena
writes it (header row, every value quoted, NULL as an empty field); "-" reads
standard input. Standard library only.

Each persona has eight series: p50_cost_usd, p90_cost_usd, p90_model_turns and
cache_write_cost_share, whose day count is `runs`; hold_rate, failure_rate and
fallback_rate, whose day count is `outcome_runs`; and p50_turn1_write_tokens,
whose day count is `cache_sessions` (#3040). A series runs from the persona's first day in the CSV
to its last; a calendar day the persona has no row for counts as a day of 0
runs. A rate series with no value on any day (every persona but dev-lead has no
outcome record) is not a series and is not reported.

A day under 20 runs (a missing calendar day counts as 0) is left out of the
series, which is then tested over its remaining days (#3030): one thin day,
such as the first day of ingest or a holiday, no longer blanks a whole series.
A series is reported as "insufficient data" for the affected days and is not
tested when it has fewer than 14 days, when fewer than 14 days are left, or
when more than a quarter of its days are under 20 runs. Rows with
settled = false (their partitions are inside the 7-day rewrite window) are left
out first, unless --include-unsettled.

The test, per series, in units of the series' noise sigma (the median absolute
day-to-day difference / 0.954, which one step in the level barely moves):

  1. Self-starting baseline: from the segment's day B on, each day's x is
     compared with mu, the mean of every earlier day of the segment:
     z = (x - mu) / (sigma * sqrt(1 + 1/n)), n the number of those days.
  2. S+ = max(0, S+ + z - K) and S- = max(0, S- - z - K). When either passes
     H, a shift is found.
  3. Its date, the first day of the new level, is the split of the segment up
     to the alarm day into two levels that leaves the least squared error.
  4. The next segment starts at that date; repeat from 1 until the end.

The level before and after a change point is the mean of the segment on each
side of it. Output is tab-separated, one line per series or change point:

  result  persona  series  date  before  after  nearby

  change             date is the first day of the shift; nearby lists every
                     service_version or ring change within 2 days of it
  no change          date is the series' first..last day
  insufficient data  date lists the affected days; nearby says why

Exit status: 0 whether or not a change point is found; 2 on a bad flag or bad
input.
"""

import argparse
import csv
import datetime
import math
import statistics
import sys

MIN_DAYS = 14
MIN_RUNS = 20
MAX_THIN_SHARE = 0.25
NEARBY_DAYS = 2

# series name -> (the column holding the day's run count, decimals to print)
SERIES = {
    "p50_cost_usd": ("runs", 2),
    "p90_cost_usd": ("runs", 2),
    "p90_model_turns": ("runs", 1),
    "hold_rate": ("outcome_runs", 3),
    "failure_rate": ("outcome_runs", 3),
    "fallback_rate": ("outcome_runs", 3),
    "cache_write_cost_share": ("runs", 3),
    "p50_turn1_write_tokens": ("cache_sessions", 0),
}
COLUMNS = ["day", "persona", "runs", "outcome_runs", "cache_sessions", *SERIES,
           "service_versions", "rings", "settled"]
CONTEXT = (("service_version", "service_versions"), ("ring", "rings"))


class InputError(Exception):
    pass


def positive(text):
    value = float(text)
    if not value > 0:
        raise argparse.ArgumentTypeError(f"must be greater than 0: {text}")
    return value


def non_negative(text):
    value = float(text)
    if not value >= 0:
        raise argparse.ArgumentTypeError(f"must be 0 or more: {text}")
    return value


def at_least_two(text):
    value = int(text)
    if value < 2:
        raise argparse.ArgumentTypeError(f"must be 2 or more: {text}")
    return value


def parse_args(argv):
    p = argparse.ArgumentParser(
        description="Two-sided CUSUM change points on persona-daily-series.sql output.")
    p.add_argument("csv", help="the query's CSV result, or - for standard input")
    p.add_argument("--threshold", type=positive, default=5.0,
                   help="H: decision threshold, in sigmas (default 5)")
    p.add_argument("--drift", type=non_negative, default=1.0,
                   help="K: slack per day, in sigmas; about half the shift to detect (default 1)")
    p.add_argument("--baseline-days", type=at_least_two, default=7,
                   help="B: days a segment has before its first test day (default 7)")
    p.add_argument("--include-unsettled", action="store_true",
                   help="also use rows with settled = false")
    return p.parse_args(argv)


def cell(row, col):
    """A stripped cell; a short row gives csv.DictReader's None, read as empty."""
    val = row[col]
    return val.strip() if val is not None else ""


def number(row, col, line, cast=float):
    text = cell(row, col)
    if text == "":
        return None
    try:
        value = cast(text)
    except ValueError:
        raise InputError(f"line {line}: {col} is not a number: {text!r}") from None
    if not math.isfinite(value) or value < 0:
        raise InputError(f"line {line}: {col} is not a number of 0 or more: {text!r}")
    return value


def read_rows(handle, include_unsettled):
    reader = csv.DictReader(handle)
    missing = [c for c in COLUMNS if c not in (reader.fieldnames or [])]
    if missing:
        raise InputError("missing column(s): " + ", ".join(missing))
    personas = {}
    for line, row in enumerate(reader, start=2):
        try:
            day = datetime.date.fromisoformat(cell(row, "day"))
        except ValueError:
            raise InputError(f"line {line}: day is not a date: {row['day']!r}") from None
        settled = cell(row, "settled").lower()
        if settled not in ("true", "false", ""):
            raise InputError(f"line {line}: settled is not true or false: {row['settled']!r}")
        if settled == "false" and not include_unsettled:
            continue
        rec = {"runs": number(row, "runs", line, int) or 0,
               "outcome_runs": number(row, "outcome_runs", line, int) or 0,
               "cache_sessions": number(row, "cache_sessions", line, int) or 0}
        for name in SERIES:
            rec[name] = number(row, name, line)
        for _, col in CONTEXT:
            rec[col] = cell(row, col)
        days = personas.setdefault(cell(row, "persona"), {})
        if day in days:
            raise InputError(f"line {line}: a second row for {row['persona']} on {day}")
        days[day] = rec
    return personas


def robust_sigma(values):
    if len(values) < 2:
        return 0.0
    diffs = [abs(b - a) for a, b in zip(values, values[1:])]
    sigma = statistics.median(diffs) / 0.954
    if sigma == 0:
        # more than half the days repeat the day before: fall back to the mean
        sigma = statistics.fmean(diffs) / 1.128
    return sigma


def best_split(values, start, end):
    """The index m in (start, end] that best splits values[start:end + 1] into
    two levels: the largest n1 * n2 / n * (mean1 - mean2) ** 2."""
    seg = values[start:end + 1]
    n = len(seg)
    best, at = -1.0, 1
    for m in range(1, n):
        a, b = seg[:m], seg[m:]
        score = len(a) * len(b) / n * (statistics.fmean(a) - statistics.fmean(b)) ** 2
        if score > best:
            best, at = score, m
    return start + at


def cusum(values, threshold, drift, baseline):
    """Return the indexes where a shift in level begins."""
    sigma = robust_sigma(values)
    if sigma == 0:
        return []
    points = []
    start = 0
    while start + baseline < len(values):
        hi = lo = 0.0
        found = None
        for t in range(start + baseline, len(values)):
            # self-starting: the baseline is every earlier day of the segment,
            # and z allows for the error in its mean
            seen = t - start
            mu = statistics.fmean(values[start:t])
            z = (values[t] - mu) / (sigma * math.sqrt(1 + 1 / seen))
            hi = max(0.0, hi + z - drift)
            lo = max(0.0, lo - z - drift)
            if hi > threshold or lo > threshold:
                found = best_split(values, start, t)
                break
        if found is None:
            break
        points.append(found)
        start = found
    return points


def nearby(days, at):
    """Every service_version or ring change within NEARBY_DAYS of `at`."""
    out = []
    for label, col in CONTEXT:
        prev = None
        for day in sorted(days):
            value = days[day][col]
            if prev and value and prev != value and abs((day - at).days) <= NEARBY_DAYS:
                out.append(f"{label} {prev} -> {value} on {day}")
            prev = value
    return "; ".join(out)


def span(days):
    return f"{days[0]}..{days[-1]}"


def analyse(personas, args):
    out = [("result", "persona", "series", "date", "before", "after", "nearby")]
    for persona in sorted(personas):
        days = personas[persona]
        first, last = min(days), max(days)
        calendar = [first + datetime.timedelta(days=i) for i in range((last - first).days + 1)]
        for name, (count_col, places) in SERIES.items():
            if count_col == "outcome_runs" and all(days[d][name] is None for d in days):
                continue  # a rate series with no value on any day is not a series
            if len(calendar) < MIN_DAYS:
                out.append(("insufficient data", persona, name, span(calendar), "", "",
                            f"{len(calendar)} days, fewer than {MIN_DAYS}"))
                continue
            thin = [d for d in calendar if d not in days or days[d][count_col] < MIN_RUNS]
            empty = [d for d in calendar
                     if d in days and days[d][count_col] >= MIN_RUNS and days[d][name] is None]
            used = [d for d in calendar if d not in thin]
            too_thin = len(used) < MIN_DAYS or len(thin) > MAX_THIN_SHARE * len(calendar)
            if empty or too_thin:
                why = []
                if too_thin:
                    why.append(f"{len(thin)} of {len(calendar)} days under {MIN_RUNS} runs")
                if empty:
                    why.append("no value on " + ",".join(map(str, empty)))
                affected = sorted(empty + (thin if too_thin else []))
                out.append(("insufficient data", persona, name,
                            ",".join(map(str, affected)), "", "", "; ".join(why)))
                continue
            # a thin day is left out: the series is the days with enough runs
            values = [days[d][name] for d in used]
            points = cusum(values, args.threshold, args.drift, args.baseline_days)
            if not points:
                out.append(("no change", persona, name, span(calendar), "", "", ""))
                continue
            bounds = [0, *points, len(values)]
            for i, at in enumerate(points):
                before = statistics.fmean(values[bounds[i]:at])
                after = statistics.fmean(values[at:bounds[i + 2]])
                out.append(("change", persona, name, str(used[at]),
                            f"{before:.{places}f}", f"{after:.{places}f}",
                            nearby(days, used[at])))
    return out


def main(argv):
    args = parse_args(argv)
    try:
        if args.csv == "-":
            personas = read_rows(sys.stdin, args.include_unsettled)
        else:
            try:
                with open(args.csv, newline="", encoding="utf-8-sig") as handle:
                    personas = read_rows(handle, args.include_unsettled)
            except OSError as exc:
                raise InputError(f"cannot read {args.csv}: {exc.strerror}") from None
    except InputError as exc:
        print(f"changepoints.py: {exc}", file=sys.stderr)
        return 2
    for line in analyse(personas, args):
        print("\t".join(line))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
