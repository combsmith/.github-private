#!/usr/bin/env python3
"""model_mix.py: the "Model mix" section of the weekly OTel report (#3044, part
of #2882). Standard library only; used by anomaly_report.py.

Reads model-mix.csv (otel/athena/queries/model-mix.sql) and lists each model
whose cost per run is more than MAX_RATIO times the median run cost of its
persona on the same kind of work item, with its run count. The query leaves the
ratio empty when the model or the persona has under 20 runs on that kind; those
models are named with their run count, not judged.
"""

from prompt_cache import num

MAX_RATIO = 3.0
MAX_ROWS = 15


def cell(text):
    return " ".join((text or "").replace("|", "/").split())


def usd(x):
    return "n/a" if x is None else f"${x:,.2f}"


def section(rows, error, start, end):
    """The report's section, as lines. Empty when the query returned no row."""
    head = ["", "## Model mix", ""]
    if error:
        return head + [f"Not run: {error}"]
    rows = [r for r in rows if (r.get("grain") or "").strip() == "persona_model"]
    if not rows:
        return []

    def runs(r):
        return int(num(r, "runs") or 0)

    over = [r for r in rows if (num(r, "cost_ratio") or 0) > MAX_RATIO]
    over.sort(key=lambda r: (-(num(r, "cost_usd") or 0), r.get("persona") or "", r.get("model") or ""))
    unjudged = [r for r in rows if num(r, "cost_ratio") is None]
    unjudged.sort(key=lambda r: (-(num(r, "cost_usd") or 0), r.get("persona") or "", r.get("model") or ""))

    rule = (f"more than {MAX_RATIO:g}x the persona's median run cost on the same kind of work item, "
            f"for CI runs that started in {start} .. {end} (#3044)")
    if over:
        out = head + [
            f"Models whose cost per run is {rule}. A candidate for a smaller model, not proof of one: "
            "a tier can get the harder work. Costs are list-price estimates.", "",
            "| Persona | Model | Work item | Runs | Cost per run | Persona median | Ratio | Turns per run "
            "| Output tokens per turn (p95) |", "|---|---|---|---|---|---|---|---|---|"]
        for r in over[:MAX_ROWS]:
            turns, p95 = num(r, "turns_per_run"), num(r, "p95_output_tokens")
            out.append("| " + " | ".join([
                cell(r.get("persona")), cell(r.get("model")), cell(r.get("work_item_kind")), str(runs(r)),
                usd(num(r, "cost_per_run_usd")), usd(num(r, "persona_median_run_cost_usd")),
                f"{num(r, 'cost_ratio'):.1f}x", "n/a" if turns is None else f"{turns:.1f}",
                "n/a" if p95 is None else f"{p95:,.0f}"]) + " |")
        if len(over) > MAX_ROWS:
            out += ["", f"and {len(over) - MAX_ROWS} more, by cost."]
    else:
        out = head + [f"No model cost {rule}. Costs are list-price estimates."]
    if unjudged:
        named = [f"{cell(r.get('model'))} on {cell(r.get('work_item_kind'))} ({cell(r.get('persona'))}, "
                 f"{runs(r)} run{'s' if runs(r) != 1 else ''})" for r in unjudged[:MAX_ROWS]]
        more = len(unjudged) - MAX_ROWS
        out += ["", "Not judged, because the model or the persona has under 20 runs on that kind or the median is $0: "
                + ", ".join(named) + (f", and {more} more" if more > 0 else "") + "."]
    return out
