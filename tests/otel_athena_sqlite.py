"""Run an otel/athena/queries file in SQLite, with the Trino features it uses stubbed.

Used by tests/otel_prompt_cache.bats, tests/dev_lead_outcome.bats (run-features.sql), tests/otel_model_mix.bats, tests/otel_laptop_sessions.bats and
tests/otel_parquet.bats (hooks-soak.sql). Every model costs $2 per MTok input, $0.20
cache read (0.1x input) and $10 output, except 'unpriced', which has no price, and
a model whose name starts 'half', whose cache read is $0.10 (0.05x input, as on
Opus 5.5). TODAY is the queries' current_date.
"""
import datetime
import hashlib
import json
import pathlib
import re
import sqlite3
import statistics

ROOT = pathlib.Path(__file__).resolve().parent.parent
TODAY = datetime.date(2026, 12, 21)
COLUMNS = ("persona", "ring", "service_version", "repository", "workflow", "run_id", "run_attempt", "session_id",
           "model", "agent_name", "event_name", "raw_source", "event_date", "event_sequence", "time_unix_nano",
           "cost_usd", "input_tokens", "output_tokens", "cache_read_tokens", "cache_creation_tokens",
           "cache_creation_5m_tokens", "cache_creation_1h_tokens", "pr_number", "issue_number", "attributes",
           "event_ts", "success", "tool_name")
OUTCOMES = ("repository", "workflow", "run_id", "run_attempt", "conclusion", "hold_applied", "fallback",
            "event_date", "raw_source", "time_unix_nano", "persona", "ring", "intent", "cc_blocks", "cc_verdict",
            "rate_limit_source", "termination", "stage_tier", "stage_budget_sec",
            "stage_elapsed_sec")


def aggregate(func):
    class Agg:
        def __init__(self):
            self.v = []

        def step(self, *a):
            if a[0] is not None:
                self.v.append(a[0])

        def finalize(self):
            return func(self.v)
    return Agg


class MaxByAggregate:
    def __init__(self):
        self.pairs = []

    def step(self, value, score):
        # as Trino: a NULL value can win; only a NULL score is ignored
        if score is not None:
            self.pairs.append((value, score))

    def finalize(self):
        if not self.pairs:
            return None
        return max(self.pairs, key=lambda x: x[1])[0]


class ApproxPercentileAggregate:
    def __init__(self):
        self.values = []
        self.percentile = None

    def step(self, value, percentile):
        if value is not None:
            self.values.append(value)
            self.percentile = percentile

    def finalize(self):
        if not self.values:
            return None
        if self.percentile is None:
            return statistics.median_low(self.values)
        sorted_values = sorted(self.values)
        index = int(self.percentile * (len(sorted_values) - 1))
        return sorted_values[min(index, len(sorted_values) - 1)]


def try_bigint(v):
    try:
        return None if v is None else int(v)
    except ValueError:
        return None


def connect():
    db = sqlite3.connect(":memory:")
    db.row_factory = sqlite3.Row
    db.create_aggregate("count_if", 1, aggregate(lambda v: sum(map(bool, v))))
    db.create_aggregate("bool_or", 1, aggregate(lambda v: any(v) if v else None))
    db.create_aggregate("max_by", 2, MaxByAggregate)
    db.create_aggregate("approx_percentile", 2, ApproxPercentileAggregate)
    db.create_function("least", 2, lambda a, b: None if a is None or b is None else min(a, b))
    db.create_function("greatest", 2, lambda a, b: None if a is None or b is None else max(a, b))
    # a map column is stored as JSON text
    db.create_function("element_at", 2, lambda m, k: None if m is None else json.loads(m).get(k))
    db.create_function("try_bigint", 1, try_bigint)
    # date_diff(unit, a, b) on ISO timestamps, for the units the queries use
    units = {"millisecond": 1e-3, "second": 1, "minute": 60}
    db.create_function("date_diff", 3, lambda u, a, b: None if a is None or b is None else int(
        (datetime.datetime.fromisoformat(b) - datetime.datetime.fromisoformat(a)).total_seconds() / units[u]))
    db.create_function("to_utf8", 1, lambda s: None if s is None else s.encode())
    db.create_function("sha256", 1, lambda b: None if b is None else hashlib.sha256(b).digest())
    db.create_function("to_hex", 1, lambda b: None if b is None else b.hex().upper())
    db.execute(f"CREATE TABLE session_events ({', '.join(COLUMNS)})")
    db.execute(f"CREATE TABLE run_outcomes ({', '.join(OUTCOMES)})")
    return db


def request(db, sid, ts, rd=0, wr=0, **kw):
    """One API request `ts` seconds into day kw['day']; priced at the 5-minute
    write rate unless cost_usd or ttl='1h' says otherwise."""
    day, ttl = kw.pop("day", "2026-12-05"), kw.pop("ttl", "5m")
    inp, out = kw.pop("inp", 0), kw.pop("out", 0)
    read = 0.1 if str(kw.get("model", "m")).startswith("half") else 0.2
    start = datetime.datetime.fromisoformat(day + "T00:00:00+00:00").timestamp()
    row = dict(persona="dev-lead", service_version="2.1.358", ring="next", repository="r", workflow="w", run_id=sid,
               run_attempt=1, session_id=sid, model="m", event_name="claude_code.api_request", raw_source="ci",
               event_date=day, event_sequence=ts, time_unix_nano=int((start + ts) * 10**9), input_tokens=inp,
               output_tokens=out, cache_read_tokens=rd, cache_creation_tokens=wr,
               event_ts=datetime.datetime.fromtimestamp(start + ts, datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S.%f")[:-3],
               cost_usd=(2 * inp + read * rd + 10 * out + wr * (4 if ttl == "1h" else 2.5)) / 1e6)
    row.update(kw)
    db.execute(f"INSERT INTO session_events VALUES ({','.join('?' * len(COLUMNS))})", [row.get(c) for c in COLUMNS])


def outcome(db, run_id, day, **kw):
    """One dev-lead run outcome record (#2709); a field not given is NULL."""
    row = dict(persona="dev-lead", ring="stable", repository="r", workflow="w", run_id=run_id, run_attempt=1,
               raw_source="ci", event_date=day)
    row.update(kw)
    assert set(row) <= set(OUTCOMES), row
    db.execute(f"INSERT INTO run_outcomes VALUES ({','.join('?' * len(OUTCOMES))})", [row.get(c) for c in OUTCOMES])


def translate(name):
    sql = (ROOT / "otel/athena/queries" / name).read_text()
    sql = "\n".join(line for line in sql.splitlines() if not line.lstrip().startswith("--"))
    priced = "${claude_prices}" in sql
    sql, n = re.subn(r"CAST\(\$\{claude_prices\} AS array\(row\(.*?\)\)\) AS prices", "1 AS prices", sql, flags=re.S)
    assert n == priced, "no price list"
    sql, n = re.subn(r"element_at\(filter\(p\.prices, x -> .*?\), 1\) AS price", "1 AS price", sql, flags=re.S)
    assert n == priced, "no price lookup"
    for col, rate in (("p_in", "2.0"), ("p_read", "(CASE WHEN model LIKE 'half%' THEN 0.1 ELSE 0.2 END)"), ("p_out", "10.0")):
        sql = sql.replace(f"price.{col}", f"(CASE WHEN model <> 'unpriced' THEN {rate} END)")
    sql = re.sub(r"CAST\(current_date - INTERVAL '(\d+)' DAY AS varchar\)",
                 lambda m: f"'{TODAY - datetime.timedelta(days=int(m[1]))}'", sql)
    sql = re.sub(r"CAST\(CAST\((\S+) AS date\) \+ INTERVAL '1' DAY AS varchar\)", r"date(\1, '+1 day')", sql)
    sql = re.sub(r"array_join\(array_sort\(array_distinct\(filter\(array_agg\((\S+)\), v -> v IS NOT NULL\)\)\), ';'\)",
                 r"group_concat(\1, ';')", sql)
    sql = re.sub(r"try_cast\((.+?) AS bigint\)", r"try_bigint(\1)", sql)
    return sql.replace("otel_agent.", "")


def run(db, name):
    return [dict(r) for r in db.execute(translate(name))]
