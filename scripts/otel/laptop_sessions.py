#!/usr/bin/env python3
"""laptop_sessions.py: laptop sessions and their subagent fan-out in the weekly
OTel report (#3043, part of #2882). Standard library only; used by
anomaly_report.py and anomaly_issues.py.

Reads laptop-sessions.csv (otel/athena/queries/laptop-sessions.sql), renders the
report's "Laptop sessions" section, and judges the newest settled week against
the 4 weeks before it. The section and the detection share judge(), so while the
detection is off the report shows what it would have filed.

Privacy: the report is a public issue. The query returns a session only as a
short hash and no persona, repository or user field; an agent type is printed
only when it is a plain name (AGENT_NAME).
"""

import json
import re
import statistics

# The report's window and the baseline, as weeks_ago values of the query.
WINDOW_WEEKS = (0, 1)
BASELINE_WEEKS = (1, 2, 3, 4)
MAIN = "main"
OTHER = "(other)"
AGENT_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}")
SESSION = re.compile(r"[A-Za-z0-9]{1,16}")
MAX_AGENTS = 20
MAX_SESSIONS = 10
AGENT, SESSION_KIND = "agent", "session"


def load(rows):
    """The query's rows as dicts, names made safe to publish. A row that is not
    one of the query's (no week, or a session that is not a hash) is dropped."""
    out = []
    for r in rows:
        try:
            week, requests, cost = int(r["weeks_ago"]), int(r["requests"]), float(r["cost_usd"])
        except (KeyError, TypeError, ValueError):
            continue
        session, agent = (r.get("session_hash") or "").strip(), (r.get("agent_type") or "").strip()
        if not SESSION.fullmatch(session):
            continue
        out.append({"week": week, "session": session, "requests": requests, "cost": cost,
                    "agent": agent if AGENT_NAME.fullmatch(agent) else OTHER,
                    "day": (r.get("first_day") or "").strip()[:10]})
    return out


def total(rows, field="cost"):
    return sum(r[field] for r in rows)


def fan_out(rows):
    """(main requests, subagent requests, ratio); the ratio is None with no main request."""
    main = total([r for r in rows if r["agent"] == MAIN], "requests")
    sub = total(rows, "requests") - main
    return main, sub, sub / main if main else None


def groups(rows, field):
    out = {}
    for r in rows:
        out.setdefault(r[field], []).append(r)
    return out


def judge(rows, cfg):
    """(flags, too little baseline): what the newest week holds over the floor and
    over N times its median, costliest first; and why a kind was not judged.

    An agent type's median is over its weekly cost in the baseline weeks that have
    any laptop session, a week without the type counting as $0. A session has no
    history of its own, so its median is over every session's cost in a week."""
    base = [r for r in rows if r["week"] in BASELINE_WEEKS]
    now = [r for r in rows if r["week"] == 0]
    weeks = sorted({r["week"] for r in base})
    past = [total(g) for w in weeks for g in groups([r for r in base if r["week"] == w], "session").values()]
    flags, short = [], {}

    def check(kind, name, mine, median):
        cost = total(mine)
        if cost + 1e-9 >= cfg["min_cost_usd"] and cost + 1e-9 >= cfg["min_ratio_to_median"] * median:
            flags.append({"kind": kind, "name": name, "cost": cost, "median": median, "rows": mine,
                          "ratio": cost / median if median > 0 else None})
    if len(weeks) < cfg["min_baseline_weeks"]:
        short[AGENT] = f"{len(weeks)} of the {len(BASELINE_WEEKS)} baseline weeks have a laptop session, under {cfg['min_baseline_weeks']}"
    else:
        for agent, mine in groups(now, "agent").items():
            check(AGENT, agent, mine, agent_median(base, agent))
    if len(past) < cfg["min_baseline_sessions"]:
        short[SESSION_KIND] = f"{len(past)} baseline sessions, under {cfg['min_baseline_sessions']}"
    else:
        for session, mine in groups(now, "session").items():
            check(SESSION_KIND, session, mine, statistics.median(past))
    flags.sort(key=lambda f: (-f["cost"], f["kind"], f["name"]))
    return flags, short


def agent_median(base, agent):
    """The type's median weekly cost over the baseline weeks with any laptop session."""
    weeks = {r["week"] for r in base}
    if not weeks:
        return None
    return statistics.median(total([r for r in base if r["week"] == w and r["agent"] == agent]) for w in weeks)


def config_of(raw):
    """The detection's config for the report, which must not fail on a bad one:
    None then. anomaly_issues.py validates the same keys."""
    try:
        with open(raw, encoding="utf-8") as f:
            c = json.load(f)["detections"]["laptop"]
        keys = ("min_cost_usd", "min_ratio_to_median", "min_baseline_weeks", "min_baseline_sessions")
        if isinstance(c["enabled"], bool) and all(isinstance(c[k], (int, float)) and not isinstance(c[k], bool) for k in keys):
            return c
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


def usd(x):
    return "n/a" if x is None else f"${x:,.2f}"


def times(flag):
    return "new" if flag["ratio"] is None else f"{flag['ratio']:.1f}x"


def ratio_text(ratio):
    return "n/a" if ratio is None else f"{ratio:.1f}"


def session_table(rows, limit=MAX_SESSIONS):
    """The costliest sessions of `rows`, one line each, with their fan-out."""
    ranked = sorted(groups(rows, "session").items(), key=lambda x: (-total(x[1]), x[0]))
    out = ["| Session | First day | Cost | Main requests | Subagent requests | Fan-out | Costliest subagent |",
           "|---|---|---|---|---|---|---|"]
    for session, mine in ranked[:limit]:
        main, sub, ratio = fan_out(mine)
        agents = sorted(((total(g), a) for a, g in groups(mine, "agent").items() if a != MAIN), key=lambda x: (-x[0], x[1]))
        top = f"{agents[0][1]} ({usd(agents[0][0])})" if agents else "none"
        out.append(f"| `{session}` | {min(r['day'] for r in mine)} | {usd(total(mine))} | {main:,} | {sub:,} | "
                   f"{ratio_text(ratio)} | {top} |")
    if len(ranked) > limit:
        out += ["", f"and {len(ranked) - limit} more, by cost."]
    return out


def section(raw, error, start, end, config_path):
    """The report's section, as lines. Empty when no laptop session was recorded."""
    head = ["", "## Laptop sessions", ""]
    if error:
        return head + [f"Not run: {error}"]
    rows = load(raw)
    window = [r for r in rows if r["week"] in WINDOW_WEEKS]
    if not window:
        return []
    base = [r for r in rows if r["week"] in BASELINE_WEEKS]
    main, sub, ratio = fan_out(window)
    out = head + [
        f"Claude Code sessions on maintainer laptops in {start} .. {end} (#3043), not counted anywhere above. "
        "Costs are list-price estimates. A session is shown as a short hash of its ID, never by machine, person or "
        "repository. Fan-out: subagent requests over main-thread requests.", "",
        f"{len(groups(window, 'session'))} sessions, {usd(total(window))}, {main:,} main and {sub:,} subagent requests "
        f"(fan-out {ratio_text(ratio)}).", "",
        "| Agent type | Sessions | Requests | Cost | Newest week | 4-week median |", "|---|---|---|---|---|---|"]
    agents = sorted(groups(window, "agent").items(), key=lambda x: (-total(x[1]), x[0]))
    for agent, mine in agents[:MAX_AGENTS]:
        out.append(f"| {agent} | {len(groups(mine, 'session'))} | {total(mine, 'requests'):,} | {usd(total(mine))} | "
                   f"{usd(total([r for r in mine if r['week'] == 0]))} | {usd(agent_median(base, agent))} |")
    if len(agents) > MAX_AGENTS:
        out += ["", f"and {len(agents) - MAX_AGENTS} more, by cost."]
    out += ["", "**Top sessions by cost**", ""] + session_table(window)
    cfg = config_of(config_path)
    if cfg is None:
        return out + ["", "The detection's thresholds could not be read."]
    flags, short = judge(rows, cfg)
    names = {AGENT: "agent types", SESSION_KIND: "sessions"}
    if not cfg["enabled"]:
        out += ["", f"The detection is off (`detections.laptop.enabled`). At {usd(cfg['min_cost_usd'])} and "
                f"{cfg['min_ratio_to_median']:g}x the 4-week median it would have filed"
                + (":" if flags else " nothing.")]
        if flags:
            out += [""] + [f"- {'agent type' if f['kind'] == AGENT else 'session'} `{f['name']}`: {usd(f['cost'])} in the "
                           f"newest week, {times(f)} (median {usd(f['median'])})" for f in flags[:MAX_SESSIONS]]
            if len(flags) > MAX_SESSIONS:
                out.append(f"- and {len(flags) - MAX_SESSIONS} more")
    out += [x for k, why in short.items() for x in ("", f"Not judged: {names[k]} ({why}).")]
    return out
