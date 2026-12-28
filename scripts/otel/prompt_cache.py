#!/usr/bin/env python3
"""prompt_cache.py: the prompt cache in the weekly OTel report (#3040, part of
#2882). Standard library only; used by anomaly_report.py and anomaly_issues.py.

Reads prompt-cache.csv (otel/athena/queries/prompt-cache.sql), recommends a
cache TTL per persona (none, 5m or 1h) with the break-even rule of
docs/prompt-cache-ttl.md, and renders the report's "Prompt cache" section.

The rule compares what the persona's main-thread prompts would have cost under
each policy, in input-token equivalents. A prefix token re-read under 5 minutes
after the last request is a cache hit under both TTLs; after 5 to 60 minutes
only under 1h; every other token is written. With r the read price over the
input price (read_price_ratio: 0.1 on most models, 0.05 on Opus and Sonnet
5.5/5.6):

  none  total
  5m    1.25 x (total - under5) + r x under5
  1h    2 x (total - under5 - under60) + r x (under5 + under60)

So 1h beats 5m when the tokens re-read after 5 to 60 minutes are more than
0.75 / (1.25 - r) of those written under 1h (0.652 at r = 0.1, 0.625 at 0.05),
and 5m beats none when the tokens re-read within 5 minutes are more than
0.25 / (1 - r) of those written under 5m (0.278 at 0.1, 0.263 at 0.05).
"""

import json

# Cache-write prices over the input price. Constants, unlike the read price:
# scripts/lib/model-pricing.tsv holds only the 5-minute write rate, not the 1-hour one.
WRITE = {"5m": 1.25, "1h": 2.0}
# The read price over the input price where the query found no price for it.
DEFAULT_READ = 0.1
# On a tie the earlier in this order wins (it is not a cost order): 5m over 1h or none, then 1h over none.
TTLS = ("5m", "1h", "none")
MAX_ROWS = 15


def num(row, col):
    try:
        return float((row.get(col) or "").strip())
    except ValueError:
        return None


def costs(total, under5, under60, read=DEFAULT_READ):
    """Each policy's cost, in input-token equivalents, with reads at `read` x input."""
    hit = under5 + under60
    return {
        "none": total,
        "5m": WRITE["5m"] * (total - under5) + read * under5,
        "1h": WRITE["1h"] * (total - hit) + read * hit,
    }


def break_even(read):
    """(1h over 5m, 5m over none): the re-read tokens per token written above which
    the longer policy is cheaper."""
    return 0.75 / (WRITE["5m"] - read), 0.25 / (1 - read)


def recommend(row, min_sessions):
    """The recommendation for one `persona` row. ttl is None when it has too few
    sessions or no cacheable token."""
    total = num(row, "cacheable_tokens") or 0
    under5, under60 = num(row, "reread_under_5m_tokens") or 0, num(row, "reread_5_60m_tokens") or 0
    sessions = int(num(row, "sessions") or 0)
    read = num(row, "read_price_ratio")
    assumed = read is None
    read = DEFAULT_READ if assumed else read
    cost = costs(total, under5, under60, read)
    ttl = min(TTLS, key=cost.get) if sessions >= min_sessions and total > 0 else None
    return {"persona": " ".join((row.get("persona") or "").replace("|", "/").split()) or "(no persona)",
            "ttl": ttl, "sessions": sessions, "costs": cost, "total": total,
            "under5": under5, "under60": under60, "read": read, "read_assumed": assumed,
            "gaps": [int(num(row, c) or 0) for c in ("gaps_under_5m", "gaps_5_60m", "gaps_over_60m")],
            "usd_per_mtok": num(row, "input_usd_per_mtok") or 0.0}


def recommendations(rows, min_sessions):
    return [recommend(r, min_sessions) for r in rows if (r.get("grain") or "").strip() == "persona"]


def configured(ttls, persona):
    """The persona's configured TTL. `default` is 1h because a persona that sets no
    CLAUDE_CODE_PROMPT_CACHE_TTL runs in CI on an OAuth (subscription) token, whose
    main conversation defaults to 1h; the collected 5m/1h write split (#3039) will
    confirm it."""
    return ttls.get(persona, ttls["default"])


def load_ttl_config(path):
    """(configured TTLs, minimum sessions) for the report, which must not fail on a
    bad config: (None, 20) then. anomaly_issues.py validates the same keys."""
    try:
        with open(path, encoding="utf-8") as f:
            c = json.load(f)["detections"]["cachettl"]
        if isinstance(c["configured_ttl"]["default"], str) and isinstance(c["min_sessions"], int):
            return c["configured_ttl"], c["min_sessions"]
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None, 20


def gap_text(rec):
    n = sum(rec["gaps"]) or 1
    under, mid, over = (f"{g / n * 100:.1f}%" for g in rec["gaps"])
    return f"{under} of main-thread requests came within 5 minutes of the one before, {mid} after 5 to 60, {over} after longer"


def ttl_line(rec, ttls, min_sessions):
    if rec["ttl"] is None:
        why = f"{rec['sessions']} sessions, under {min_sessions}" if rec["sessions"] < min_sessions else "no cached tokens"
        return f"- {rec['persona']}: no recommendation ({why})."
    if ttls is None:
        versus = " (the configured TTL could not be read)"
    else:
        now = configured(ttls, rec["persona"])
        versus = ", as configured" if now == rec["ttl"] else f", but `{now}` is configured"
    return f"- {rec['persona']}: **{rec['ttl']}**{versus}. {gap_text(rec)}. {read_text(rec)}"


def read_text(rec):
    one_hour, five = break_even(rec["read"])
    price = (f"Read price unknown, so {rec['read']:g}x input is assumed" if rec["read_assumed"]
             else f"Reads cost {rec['read']:g}x input")
    return f"{price}: 1h pays above {one_hour:.3f} re-read per token written, 5m above {five:.3f}."


def section(rows, error, start, end, config_path):
    """The report's section, as lines. Empty when the query returned no row."""
    head = ["", "## Prompt cache", ""]
    if error:
        return head + [f"Not run: {error}"]
    if not rows:
        return []
    ttls, min_sessions = load_ttl_config(config_path)
    out = head + [
        f"CI requests in {start} .. {end} (#3040). Costs are list-price estimates. Turn-1 write: the median tokens a "
        "session's first main-thread request wrote (n/a under 20 sessions). Rebuilds: main-thread requests after a "
        "pause longer than the cache lifetime that had to write cached tokens again."]
    groups = [r for r in rows if (r.get("grain") or "").strip() == "persona_model"]
    groups.sort(key=lambda r: (-(num(r, "cost_usd") or 0), r.get("persona") or "", r.get("model") or ""))

    def share(x):
        return "n/a" if x is None else f"{x * 100:.1f}%"

    def cell(text):
        return " ".join((text or "").replace("|", "/").split())
    if groups:
        out += ["", "| Persona | Model | Hit ratio | Cache writes | Share of spend | Turn-1 write (tokens) | Rebuilds "
                "| 5m / 1h writes |", "|---|---|---|---|---|---|---|---|"]
    for r in groups[:MAX_ROWS]:
        turn1, usd = num(r, "p50_turn1_write_tokens"), num(r, "write_cost_usd")
        w5, w1 = num(r, "write_5m_tokens") or 0, num(r, "write_1h_tokens") or 0
        split = f"{w5 / (w5 + w1) * 100:.0f}% / {w1 / (w5 + w1) * 100:.0f}%" if w5 + w1 else "not reported"
        out.append("| " + " | ".join([
            cell(r.get("persona")), cell(r.get("model")), share(num(r, "hit_ratio")),
            "n/a" if usd is None else f"${usd:,.2f}", share(num(r, "write_cost_share")),
            "n/a" if turn1 is None else f"{turn1:,.0f}", f"{num(r, 'rebuilds_over_ttl') or 0:.0f}", split]) + " |")
    if len(groups) > MAX_ROWS:
        out += ["", f"and {len(groups) - MAX_ROWS} more, by spend."]
    recs = recommendations(rows, min_sessions)
    if recs:
        out += ["", "**Recommended TTL** for the main conversation, by the break-even rule in `docs/prompt-cache-ttl.md`. "
                "With reads at r x input, 1h beats 5m when the tokens re-read after 5 to 60 minutes exceed "
                "0.75 / (1.25 - r) of those written under 1h (0.652 at 0.1x, 0.625 at 0.05x), and 5m beats none "
                "when the tokens re-read within 5 minutes exceed 0.25 / (1 - r) of those written under 5m "
                "(0.278 at 0.1x, 0.263 at 0.05x):", ""]
        out += [ttl_line(r, ttls, min_sessions) for r in recs]
    return out
