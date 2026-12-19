#!/usr/bin/env python3
"""Multivariate outlier runs per persona: an Isolation Forest over run features.

Part of #2882 (OTel anomaly detection), story #2888, epic #2703.

Reads the CSV output of otel/athena/queries/run-features.sql (#2883): one row
per CI agent run attempt. Only settled rows (unsettled = false) are used; the
others can still change. For each persona with at least MIN_RUNS settled runs,
it fits a scikit-learn IsolationForest (fixed random_state) on:

    log1p of cost_usd, model_turns, tool_calls, tool_failures, duration_min
    and max_context; and bash_share, distinct_tools, subagent_runs and
    compactions as they are.

A NULL (empty) value is filled with the persona's median of that feature (0
when the persona has none). It prints the persona's top N runs by anomaly score
(higher is more unusual), each with its three most deviant features: the
largest absolute robust z-scores, (x - median) / (1.4826 * MAD), in the same
feature space the model sees, against that persona's settled runs. A persona
under MIN_RUNS settled runs is listed as "skipped: n runs" and not modelled.

The result is a candidate list for a person to triage, to be read beside the
per-metric MAD baselines: see otel/athena/README.md ("Multivariate outlier
runs").

Usage: run_anomalies.py [--top N] <run-features.csv | ->
Needs: pip install --require-hashes --only-binary ":all:" \
           -r requirements/ci/otel-anomaly.txt
"""

import argparse
import csv
import math
import sys

MIN_RUNS = 200
RANDOM_STATE = 0
TOP_FEATURES = 3

# (output name, CSV column, log-transform)
FEATURES = [
    ("cost_usd", "cost_usd", True),
    ("model_turns", "model_turns", True),
    ("tool_calls", "tool_calls", True),
    ("tool_failures", "tool_failures", True),
    ("duration_min", "duration_min", True),
    ("max_context", "max_context", True),
    ("bash_share", "bash_share", False),
    ("distinct_tools", "distinct_tools", False),
    ("subagent_runs", "subagent_runs", False),
    ("compactions", "compactions", False),
]
ID_COLUMNS = ["persona", "repository", "workflow", "run_id", "run_attempt", "unsettled"]

# 1.4826 * MAD estimates the standard deviation of normal data; with MAD = 0
# (more than half the runs share one value), 1.2533 * mean absolute deviation
# is the usual fallback.
MAD_SCALE = 1.4826
MEANAD_SCALE = 1.2533


def die(msg):
    print(f"run_anomalies: {msg}", file=sys.stderr)
    sys.exit(2)


def parse_args(argv):
    p = argparse.ArgumentParser(
        description="Isolation Forest over run features, per persona (#2888).")
    p.add_argument("--top", type=int, default=10,
                   help="runs to list per persona (default 10)")
    p.add_argument("csv", help="run-features.sql CSV output, or - for stdin")
    a = p.parse_args(argv)
    if a.top < 1:
        p.error("--top must be at least 1")
    return a


def parse_number(text, column, line):
    text = (text or "").strip()
    if text == "":
        return None
    try:
        v = float(text)
    except ValueError:
        die(f"line {line}: {column} is not a number: {text!r}")
    if math.isnan(v) or math.isinf(v):
        die(f"line {line}: {column} is not a finite number: {text!r}")
    return v


def read_runs(stream):
    reader = csv.DictReader(stream)
    header = reader.fieldnames or []
    missing = [c for c in ID_COLUMNS + [col for _, col, _ in FEATURES] if c not in header]
    if missing:
        die("missing column(s) in the CSV: " + ", ".join(missing)
            + " (expected the output of otel/athena/queries/run-features.sql)")
    by_persona = {}
    for row in reader:
        line = reader.line_num
        # Athena writes booleans as true/false; anything but false is unsettled.
        if (row["unsettled"] or "").strip().lower() != "false":
            continue
        values = []
        for _, col, log in FEATURES:
            v = parse_number(row[col], col, line)
            if v is not None and log:
                if v < 0:
                    die(f"line {line}: {col} is negative: {v}")
                v = math.log1p(v)
            values.append(v)
        persona = (row["persona"] or "").strip() or "(no persona)"
        by_persona.setdefault(persona, []).append((row, values))
    return by_persona


def robust_scale(column, median):
    import numpy as np
    dev = np.abs(column - median)
    mad = float(np.median(dev))
    if mad > 0:
        return MAD_SCALE * mad
    meanad = float(np.mean(dev))
    return MEANAD_SCALE * meanad if meanad > 0 else 0.0


def model_persona(runs, top):
    import numpy as np
    from sklearn.ensemble import IsolationForest

    X = np.array([[np.nan if v is None else v for v in values] for _, values in runs],
                 dtype=float)
    medians = []
    for j in range(X.shape[1]):
        present = X[~np.isnan(X[:, j]), j]
        med = float(np.median(present)) if present.size else 0.0
        X[np.isnan(X[:, j]), j] = med
        medians.append(med)
    scales = [robust_scale(X[:, j], medians[j]) for j in range(X.shape[1])]

    forest = IsolationForest(random_state=RANDOM_STATE).fit(X)
    # score_samples is the negated anomaly score of the original paper: negate it
    # back so higher means more unusual (about 0.5 is ordinary, near 1 isolated).
    score = -forest.score_samples(X)
    # Ties broken by input order, so the output is stable.
    order = sorted(range(len(runs)), key=lambda i: (-score[i], i))[:top]

    out = []
    for i in order:
        zs = []
        for j in range(len(FEATURES)):
            # A zero scale means every run has the median value: z is 0.
            z = (X[i, j] - medians[j]) / scales[j] if scales[j] > 0 else 0.0
            zs.append((abs(z), j, z))
        zs.sort(key=lambda t: (-t[0], t[1]))
        why = "; ".join(f"{FEATURES[j][0]} z={z:+.1f}" for _, j, z in zs[:TOP_FEATURES])
        out.append((float(score[i]), runs[i][0], why))
    return out


def fmt_usd(text):
    # Surfaced USD amounts are cents (AGENTS.md "Cost reporting"); missing stays blank.
    text = clean(text)
    try:
        value = float(text)
    except ValueError:
        return text
    return f"{value:.2f}" if math.isfinite(value) else text


def clean(text):
    return " ".join((text or "").replace("\t", " ").split())


def main(argv):
    args = parse_args(argv)
    if args.csv == "-":
        by_persona = read_runs(sys.stdin)
    else:
        try:
            with open(args.csv, newline="", encoding="utf-8") as f:
                by_persona = read_runs(f)
        except OSError as e:
            die(f"cannot read {args.csv}: {e.strerror}")
    if not by_persona:
        print("No settled runs in the input.")
        return 0

    first = True
    for persona in sorted(by_persona):
        runs = by_persona[persona]
        if not first:
            print()
        first = False
        if len(runs) < MIN_RUNS:
            print(f"## {persona}: skipped: {len(runs)} runs")
            continue
        top = min(args.top, len(runs))
        print(f"## {persona} ({len(runs)} settled runs, top {top})")
        print("rank\tanomaly_score\trepository\tworkflow\trun_id\trun_attempt\test_cost_usd\tmost_deviant_features")
        for rank, (score, row, why) in enumerate(model_persona(runs, top), 1):
            print("\t".join([str(rank), f"{score:.3f}", clean(row["repository"]),
                             clean(row["workflow"]), clean(row["run_id"]),
                             clean(row["run_attempt"]), fmt_usd(row["cost_usd"]), why]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
