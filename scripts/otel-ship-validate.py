#!/usr/bin/env python3
"""otel-ship-validate.py: validate and re-redact one otel-<run_id>-<attempt>
artifact before the central shipper uploads it (#2728, ADR-0019 decision 9).

Usage:
  otel-ship-validate.py --config otel/collector.yaml --check-config
  otel-ship-validate.py --config otel/collector.yaml [--max-bytes N] --out-dir DIR ARTIFACT.zip

The artifact is untrusted: a fork, a tampered runner or an older collector can
produce one. The zip is read in memory and is never extracted to disk. It is
accepted only when:

  * its entries are otel-logs.jsonl and/or otel-metrics.jsonl at the root and
    nothing else, and their total uncompressed size is at most --max-bytes;
  * every non-blank line parses as JSON and is an OTLP/JSON export request for
    the file's signal (logs or metrics), with no field OTLP does not define;
  * re-redacting it with the collector's own rules changes nothing.

The redaction rules are READ FROM otel/collector.yaml, never copied: the
`redaction` processor's allowed_keys and blocked_values, and every statement of
`transform/sanitize`. A statement shape this script does not recognise is a
config error (exit 2), so a new collector rule cannot be skipped silently: the
shipper refuses everything until this script learns it. Output the collector
wrote is a fixed point of its own rules, so a real artifact passes unchanged. An
artifact the rules WOULD change holds something the collector removes: a key
outside the allowlist, a blocked value, a value outside its key's pattern,
error text, a non-event log body, scope attributes. That artifact is rejected,
not cleaned, because it did not come out of a working collector.

On top of the collector's rules, fail closed: a datapoint with exemplars, metric
metadata, a structured (array/map/bytes) attribute value and a cumulative
monotonic sum are rejected too. The collector drops or converts the first two
and the last, and Claude Code emits no structured attribute values.

transform/extract is not replayed: it only copies names out of tool_parameters,
which the allowlist then drops, so on collector output it does nothing, and an
artifact still carrying tool_parameters is rejected by the allowlist.

Every line is parsed strictly: a repeated object key, NaN/Infinity or a number
too large for a double is a reject. On success each accepted file is written to
--out-dir as the validated objects re-serialized, one per line (blank lines
dropped), so what is uploaded is exactly what was checked. For collector output
that is byte-identical to the input. The final line on stdout is a JSON summary.

Exit codes: 0 accepted; 1 rejected (one "REJECT: <reason>" line on stderr);
2 usage or config error; 3 internal error (never read as a reject).
"""

import argparse
import json
import os
import re
import sys
import zipfile
import zlib

ALLOWED_FILES = {"otel-logs.jsonl": "logs", "otel-metrics.jsonl": "metrics"}
DEFAULT_MAX_BYTES = 16 * 1024 * 1024
MASK = "****"  # what the redaction processor writes for a blocked value


def _safe(_name):
    """Stand-in for a key or file name from the artifact. The name is untrusted
    text and the log and the Actions summary are public, so it is never copied:
    messages carry the location and the kind of problem only."""
    return "<withheld>"


class Reject(Exception):
    """The artifact is not shipped."""


class Transient(Exception):
    """A local failure that says nothing about the artifact: retried later."""


class ConfigError(Exception):
    """The collector config cannot be turned into rules."""


# ---------------------------------------------------------------------------
# rules from otel/collector.yaml
# ---------------------------------------------------------------------------

_LIT = r'"(?:[^"\\]|\\.)*"'
_SCOPES = ("resource", "log", "datapoint")
RE_SET_REDACTED = re.compile(
    r'^set\((resource|log|datapoint)\.attributes\["([^"]+)"\], "redacted"\)'
    r' where \1\.attributes\["\2"\] != nil$')
RE_DELETE_KEY = re.compile(
    r'^delete_key\((resource|log|datapoint)\.attributes, "([^"]+)"\)'
    r' where \1\.attributes\["\2"\] != nil and not \((.*)\)$')
RE_BODY_NONSTRING = re.compile(r'^set\(log\.body, ""\) where not IsString\(log\.body\)$')
RE_BODY_MATCH = re.compile(r'^set\(log\.body, ""\) where not IsMatch\(log\.body, (' + _LIT + r')\)$')
RE_SCOPE_CLEAR = re.compile(r'^delete_matching_keys\(scope\.attributes, "\.\*"\)$')


def _ottl_string(lit):
    """An OTTL string literal (with its quotes) to its value."""
    try:
        value = json.loads(lit)
    except ValueError as exc:
        raise ConfigError("cannot read string literal %s: %s" % (lit, exc)) from exc
    if not isinstance(value, str):
        raise ConfigError("not a string literal: %s" % lit)
    return value


def _go_regex(pattern):
    r"""Compile a Go RE2 pattern the way Go reads it. Go's \s is [\t\n\f\r ]
    only; Python's also matches \v and Unicode spaces, and re.ASCII still
    matches \v. So \s is rewritten; re.ASCII makes \d, \w, \b ASCII as in Go."""
    out, i, in_class = [], 0, False
    while i < len(pattern):
        c = pattern[i]
        if c == "\\" and i + 1 < len(pattern):
            n = pattern[i + 1]
            if n == "s":
                out.append("\\t\\n\\f\\r " if in_class else "[\\t\\n\\f\\r ]")
            elif n == "S" and not in_class:
                out.append("[^\\t\\n\\f\\r ]")
            else:
                out.append(c + n)
            i += 2
            continue
        if c == "[" and not in_class:
            in_class = True
        elif c == "]" and in_class:
            in_class = False
        out.append(c)
        i += 1
    return re.compile("".join(out), re.ASCII)


def _anchored(pattern, where):
    if not (pattern.startswith("^") and pattern.endswith("$")):
        raise ConfigError("%s: pattern %r is not anchored with ^...$" % (where, pattern))
    try:
        return _go_regex(pattern)
    except re.error as exc:
        raise ConfigError("%s: pattern %r: %s" % (where, pattern, exc)) from exc


def _value_rule(scope, key, cond):
    """The condition inside `not (...)` of a delete_key statement, as a rule:
    the value types it keeps and the pattern a string must match."""
    x = re.escape('%s.attributes["%s"]' % (scope, key))
    rule = {"int": False, "double": False, "bool": False, "string": None}
    rest = cond
    m = re.search(r'\(?IsString\(' + x + r'\) and IsMatch\(' + x + r', (' + _LIT + r')\)\)?', rest)
    if m:
        rule["string"] = _anchored(_ottl_string(m.group(1)), "%s.%s" % (scope, key))
        rest = rest[:m.start()] + rest[m.end():]
    for kind, fn in (("int", "IsInt"), ("double", "IsDouble"), ("bool", "IsBool")):
        pat = fn + r'\(' + x + r'\)'
        if re.search(pat, rest):
            rule[kind] = True
            rest = re.sub(pat, "", rest)
    if rest.replace(" or ", "").replace("(", "").replace(")", "").strip():
        raise ConfigError("unrecognised condition for %s.%s: %s" % (scope, key, cond))
    if not (rule["string"] or rule["int"] or rule["double"] or rule["bool"]):
        raise ConfigError("empty condition for %s.%s" % (scope, key))
    return rule


def _statements(stmts, where):
    """One pipeline's sanitize statements, as an ordered list of actions."""
    actions = []
    for s in stmts or []:
        if not isinstance(s, str):
            raise ConfigError("%s: statement is not a string: %r" % (where, s))
        s = s.strip()
        m = RE_SET_REDACTED.match(s)
        if m:
            actions.append(("redact", m.group(1), m.group(2)))
            continue
        m = RE_DELETE_KEY.match(s)
        if m:
            actions.append(("rule", m.group(1), m.group(2), _value_rule(m.group(1), m.group(2), m.group(3))))
            continue
        if RE_BODY_NONSTRING.match(s):
            actions.append(("body_string",))
            continue
        m = RE_BODY_MATCH.match(s)
        if m:
            actions.append(("body_match", _anchored(_ottl_string(m.group(1)), "log.body")))
            continue
        if RE_SCOPE_CLEAR.match(s):
            actions.append(("scope_clear",))
            continue
        raise ConfigError("%s: unrecognised statement (teach otel-ship-validate.py first): %s" % (where, s))
    return actions


def load_rules(path):
    try:
        import yaml  # PyYAML: requirements/ci/pyyaml.txt
    except ImportError as exc:
        raise ConfigError("PyYAML is required: %s" % exc) from exc
    try:
        with open(path, encoding="utf-8") as fh:
            cfg = yaml.safe_load(fh)
    except (OSError, yaml.YAMLError) as exc:
        raise ConfigError("cannot read %s: %s" % (path, exc)) from exc
    try:
        procs = cfg["processors"]
        red = procs["redaction"]
        san = procs["transform/sanitize"]
    except (KeyError, TypeError) as exc:
        raise ConfigError("missing processor in %s: %s" % (path, exc)) from exc
    unknown_red = set(red) - {"allow_all_keys", "allowed_keys", "blocked_values", "summary"}
    if unknown_red:
        raise ConfigError("redaction: unrecognised settings %s (teach otel-ship-validate.py first)"
                          % sorted(unknown_red))
    if red.get("allow_all_keys") is not False:
        raise ConfigError("redaction.allow_all_keys must be false")
    allowed = red.get("allowed_keys")
    if not isinstance(allowed, list) or not allowed or not all(isinstance(k, str) for k in allowed):
        raise ConfigError("redaction.allowed_keys is empty or not a list of strings")
    blocked = []
    blocked_cfg = red.get("blocked_values") or []
    if not isinstance(blocked_cfg, list):
        raise ConfigError("redaction.blocked_values is not a list")
    for p in blocked_cfg:
        try:
            blocked.append(_go_regex(p))
        except (re.error, TypeError) as exc:
            raise ConfigError("blocked_values %r: %s" % (p, exc)) from exc
    unknown = set(san) - {"error_mode", "log_statements", "metric_statements"}
    if unknown:
        raise ConfigError("transform/sanitize: unrecognised settings %s" % sorted(unknown))
    rules = {
        "allowed": set(allowed),
        "blocked": blocked,
        "logs": _statements(san.get("log_statements"), "log_statements"),
        "metrics": _statements(san.get("metric_statements"), "metric_statements"),
    }
    for action in rules["metrics"]:
        if action[0] in ("body_string", "body_match") or (len(action) > 1 and action[1] == "log"):
            raise ConfigError("metric_statements: a log statement in the metrics pipeline: %r" % (action,))
    for action in rules["logs"]:
        if len(action) > 1 and action[1] == "datapoint":
            raise ConfigError("log_statements: a datapoint statement in the logs pipeline: %r" % (action,))
    return rules


# ---------------------------------------------------------------------------
# OTLP/JSON shape
# ---------------------------------------------------------------------------

def _keys(obj, allowed, where):
    if not isinstance(obj, dict):
        raise Reject("%s is not an object" % where)
    extra = set(obj) - set(allowed)
    if extra:
        raise Reject("%s has fields OTLP does not define here: %s" % (where, ", ".join(sorted(_safe(k) for k in extra))))


def _list(obj, where):
    if obj is None:
        return []
    if not isinstance(obj, list):
        raise Reject("%s is not a list" % where)
    return obj


ANY_VALUE_KINDS = ("stringValue", "intValue", "doubleValue", "boolValue",
                   "arrayValue", "kvlistValue", "bytesValue")


def _check_value(v, where):
    _keys(v, ANY_VALUE_KINDS, where)
    if len(v) > 1:
        raise Reject("%s holds more than one value" % where)
    if "stringValue" in v and not isinstance(v["stringValue"], str):
        raise Reject("%s.stringValue is not a string" % where)
    if "boolValue" in v and not isinstance(v["boolValue"], bool):
        raise Reject("%s.boolValue is not a bool" % where)
    if "intValue" in v:
        _int(v["intValue"], where + ".intValue")
    if "doubleValue" in v:
        _double(v["doubleValue"], where + ".doubleValue")


RE_INT_STR = re.compile(r"-?[0-9]+")
RE_UINT_STR = re.compile(r"[0-9]{1,20}")
RE_IDENT = re.compile(r"[A-Za-z0-9_.:/-]{0,128}")
RE_VERSION = re.compile(r"[A-Za-z0-9_.+-]{0,64}")
RE_SEVERITY = re.compile(r"[A-Za-z0-9_]{0,32}")
RE_URL = re.compile(r"[A-Za-z0-9:/._#-]{0,256}")
RE_TRACE = re.compile(r"([0-9a-fA-F]{32})?")
RE_SPAN = re.compile(r"([0-9a-fA-F]{16})?")
MAX_FREE_TEXT = 256


INT64 = (-2 ** 63, 2 ** 63 - 1)
UINT64 = (0, 2 ** 64 - 1)
UINT32 = (0, 2 ** 32 - 1)
INT32 = (-2 ** 31, 2 ** 31 - 1)


def _int(v, where, bounds=INT64):
    """A JSON integer, or a string of digits (OTLP/JSON writes int64 as one),
    inside the range of the field's protobuf type."""
    if isinstance(v, bool):
        raise Reject("%s is not an integer" % where)
    if isinstance(v, str):
        if len(v) > 24 or not RE_INT_STR.fullmatch(v):
            raise Reject("%s is not an integer" % where)
        n = int(v)
    elif isinstance(v, int):
        n = v
    else:
        raise Reject("%s is not an integer" % where)
    if not bounds[0] <= n <= bounds[1]:
        raise Reject("%s is out of range" % where)


def _double(v, where):
    """A JSON number inside the finite double range. A string is refused: it
    would pass for a double in the key's rule and be written verbatim."""
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        raise Reject("%s is not a number" % where)
    try:
        f = float(v)
    except OverflowError as exc:
        raise Reject("%s is not a finite double" % where) from exc
    if f != f or f in (float("inf"), float("-inf")):
        raise Reject("%s is not a finite double" % where)


def _num(obj, key, where):
    if key in obj:
        _double(obj[key], "%s.%s" % (where, key))


def _inum(obj, key, where, bounds=INT64):
    if key in obj:
        _int(obj[key], "%s.%s" % (where, key), bounds)


def _timestamp(obj, key, where):
    if key in obj:
        v = obj[key]
        if isinstance(v, bool) or not ((isinstance(v, int) and v >= 0) or (isinstance(v, str) and RE_UINT_STR.fullmatch(v))):
            raise Reject("%s.%s is not a timestamp" % (where, key))
        if int(v) > UINT64[1]:
            raise Reject("%s.%s is out of range" % (where, key))


def _text(obj, key, where, rules, pattern=None):
    """A free-text field outside attributes: a type, a length cap, the pattern
    for its kind when it has one, and the collector's blocked values."""
    if key not in obj:
        return
    v = obj[key]
    if not isinstance(v, str):
        raise Reject("%s.%s is not a string" % (where, key))
    if len(v) > MAX_FREE_TEXT:
        raise Reject("%s.%s is over %d characters" % (where, key, MAX_FREE_TEXT))
    if pattern is not None and not pattern.fullmatch(v):
        raise Reject("%s.%s is not of the expected form" % (where, key))
    for rx in rules["blocked"]:
        if rx.search(v):
            raise Reject("%s.%s holds a blocked value" % (where, key))


def _check_attrs(attrs, where):
    seen = set()
    for i, kv in enumerate(_list(attrs, where)):
        w = "%s[%d]" % (where, i)
        _keys(kv, ("key", "value"), w)
        if not isinstance(kv.get("key"), str):
            raise Reject("%s.key is not a string" % w)
        if kv["key"] in seen:
            raise Reject("%s: duplicate attribute %s" % (where, _safe(kv["key"])))
        seen.add(kv["key"])
        _check_value(kv.get("value", {}), "%s.value" % w)


RESOURCE = ("attributes", "droppedAttributesCount", "entityRefs")
SCOPE = ("name", "version", "attributes", "droppedAttributesCount")
LOG_RECORD = ("timeUnixNano", "observedTimeUnixNano", "severityNumber", "severityText",
              "body", "attributes", "droppedAttributesCount", "flags", "traceId",
              "spanId", "eventName")
METRIC = ("name", "description", "unit", "gauge", "sum", "histogram",
          "exponentialHistogram", "summary", "metadata")
METRIC_DATA = {
    "gauge": ("dataPoints",),
    "sum": ("dataPoints", "aggregationTemporality", "isMonotonic"),
    "histogram": ("dataPoints", "aggregationTemporality"),
    "exponentialHistogram": ("dataPoints", "aggregationTemporality"),
    "summary": ("dataPoints",),
}
POINT_BASE = ("attributes", "startTimeUnixNano", "timeUnixNano", "flags")
POINT = {
    "gauge": POINT_BASE + ("asDouble", "asInt", "exemplars"),
    "sum": POINT_BASE + ("asDouble", "asInt", "exemplars"),
    "histogram": POINT_BASE + ("count", "sum", "bucketCounts", "explicitBounds",
                               "exemplars", "min", "max"),
    "exponentialHistogram": POINT_BASE + ("count", "sum", "scale", "zeroCount", "positive",
                                          "negative", "exemplars", "min", "max", "zeroThreshold"),
    "summary": POINT_BASE + ("count", "sum", "quantileValues"),
}
CUMULATIVE = 2


def _check_resource(res, where):
    _keys(res, RESOURCE, where)
    if res.get("entityRefs"):
        raise Reject("%s.entityRefs is not expected" % where)
    _inum(res, "droppedAttributesCount", where, UINT32)
    _check_attrs(res.get("attributes"), where + ".attributes")


def _check_scope(scope, where, rules):
    _keys(scope, SCOPE, where)
    _text(scope, "name", where, rules, RE_IDENT)
    _text(scope, "version", where, rules, RE_VERSION)
    _inum(scope, "droppedAttributesCount", where, UINT32)
    _check_attrs(scope.get("attributes"), where + ".attributes")


def check_logs(doc, rules):
    _keys(doc, ("resourceLogs",), "request")
    if "resourceLogs" not in doc:
        raise Reject("not an OTLP logs request (no resourceLogs)")
    for i, rl in enumerate(_list(doc["resourceLogs"], "resourceLogs")):
        w = "resourceLogs[%d]" % i
        _keys(rl, ("resource", "scopeLogs", "schemaUrl"), w)
        _text(rl, "schemaUrl", w, rules, RE_URL)
        _check_resource(rl.get("resource", {}), w + ".resource")
        for j, sl in enumerate(_list(rl.get("scopeLogs"), w + ".scopeLogs")):
            ws = "%s.scopeLogs[%d]" % (w, j)
            _keys(sl, ("scope", "logRecords", "schemaUrl"), ws)
            _text(sl, "schemaUrl", ws, rules, RE_URL)
            _check_scope(sl.get("scope", {}), ws + ".scope", rules)
            for k, rec in enumerate(_list(sl.get("logRecords"), ws + ".logRecords")):
                wr = "%s.logRecords[%d]" % (ws, k)
                _keys(rec, LOG_RECORD, wr)
                _timestamp(rec, "timeUnixNano", wr)
                _timestamp(rec, "observedTimeUnixNano", wr)
                _inum(rec, "severityNumber", wr, INT32)
                _inum(rec, "droppedAttributesCount", wr, UINT32)
                _inum(rec, "flags", wr, UINT32)
                _text(rec, "severityText", wr, rules, RE_SEVERITY)
                _text(rec, "traceId", wr, rules, RE_TRACE)
                _text(rec, "spanId", wr, rules, RE_SPAN)
                _text(rec, "eventName", wr, rules, RE_IDENT)
                if "body" in rec:
                    _check_value(rec["body"], wr + ".body")
                _check_attrs(rec.get("attributes"), wr + ".attributes")


def check_metrics(doc, rules):
    _keys(doc, ("resourceMetrics",), "request")
    if "resourceMetrics" not in doc:
        raise Reject("not an OTLP metrics request (no resourceMetrics)")
    for i, rm in enumerate(_list(doc["resourceMetrics"], "resourceMetrics")):
        w = "resourceMetrics[%d]" % i
        _keys(rm, ("resource", "scopeMetrics", "schemaUrl"), w)
        _text(rm, "schemaUrl", w, rules, RE_URL)
        _check_resource(rm.get("resource", {}), w + ".resource")
        for j, sm in enumerate(_list(rm.get("scopeMetrics"), w + ".scopeMetrics")):
            ws = "%s.scopeMetrics[%d]" % (w, j)
            _keys(sm, ("scope", "metrics", "schemaUrl"), ws)
            _text(sm, "schemaUrl", ws, rules, RE_URL)
            _check_scope(sm.get("scope", {}), ws + ".scope", rules)
            for k, m in enumerate(_list(sm.get("metrics"), ws + ".metrics")):
                wm = "%s.metrics[%d]" % (ws, k)
                _keys(m, METRIC, wm)
                _text(m, "name", wm, rules, RE_IDENT)
                _text(m, "unit", wm, rules, RE_IDENT)
                _text(m, "description", wm, rules)
                if m.get("metadata"):
                    raise Reject("%s.metadata: metric metadata bypasses the allowlist" % wm)
                kinds = [t for t in METRIC_DATA if t in m]
                if len(kinds) != 1:
                    raise Reject("%s must hold exactly one data kind" % wm)
                kind = kinds[0]
                data = m[kind]
                wd = "%s.%s" % (wm, kind)
                _keys(data, METRIC_DATA[kind], wd)
                if "aggregationTemporality" in data:
                    at = data["aggregationTemporality"]
                    if isinstance(at, bool) or not isinstance(at, int) or not 0 <= at <= 2:
                        raise Reject("%s.aggregationTemporality is not a known enum number" % wd)
                if "isMonotonic" in data and not isinstance(data["isMonotonic"], bool):
                    raise Reject("%s.isMonotonic is not a bool" % wd)
                if kind == "sum" and data.get("aggregationTemporality") == CUMULATIVE and data.get("isMonotonic"):
                    raise Reject("%s: cumulative monotonic sum (the collector converts these to delta)" % wd)
                for n, p in enumerate(_list(data.get("dataPoints"), wd + ".dataPoints")):
                    wp = "%s.dataPoints[%d]" % (wd, n)
                    _keys(p, POINT[kind], wp)
                    if p.get("exemplars"):
                        raise Reject("%s carries exemplars (the collector drops these datapoints)" % wp)
                    _timestamp(p, "startTimeUnixNano", wp)
                    _timestamp(p, "timeUnixNano", wp)
                    _inum(p, "flags", wp, UINT32)
                    _inum(p, "asInt", wp)
                    _inum(p, "scale", wp, INT32)
                    for f in ("count", "zeroCount"):
                        _inum(p, f, wp, UINT64)
                    for f in ("asDouble", "sum", "min", "max", "zeroThreshold"):
                        _num(p, f, wp)
                    for f in ("bucketCounts",):
                        for x in _list(p.get(f), wp + "." + f):
                            _int(x, "%s.%s item" % (wp, f), UINT64)
                    for x in _list(p.get("explicitBounds"), wp + ".explicitBounds"):
                        _double(x, wp + ".explicitBounds item")
                    for f in ("positive", "negative"):
                        if f in p:
                            _keys(p[f], ("offset", "bucketCounts"), wp + "." + f)
                            _inum(p[f], "offset", wp + "." + f, INT32)
                            for x in _list(p[f].get("bucketCounts"), wp + "." + f + ".bucketCounts"):
                                _int(x, "%s.%s.bucketCounts item" % (wp, f), UINT64)
                    for q in _list(p.get("quantileValues"), wp + ".quantileValues"):
                        _keys(q, ("quantile", "value"), wp + ".quantileValues")
                        _num(q, "quantile", wp + ".quantileValues")
                        _num(q, "value", wp + ".quantileValues")
                    _check_attrs(p.get("attributes"), wp + ".attributes")


# ---------------------------------------------------------------------------
# re-redaction (the collector's rules, replayed)
# ---------------------------------------------------------------------------

def _is(v, kind):
    return isinstance(v, dict) and kind in v


def _keeps(rule, v):
    if rule["int"] and _is(v, "intValue"):
        return True
    if rule["double"] and _is(v, "doubleValue"):
        return True
    if rule["bool"] and _is(v, "boolValue"):
        return True
    if rule["string"] is not None and _is(v, "stringValue"):
        return rule["string"].fullmatch(v["stringValue"]) is not None
    return False


def _redact_attrs(attrs, rules):
    """The redaction processor: drop keys off the allowlist, mask blocked values
    in what is kept. Structured values are dropped (fail closed, see header)."""
    out = []
    for kv in attrs or []:
        if kv["key"] not in rules["allowed"]:
            continue
        v = kv.get("value", {})
        if any(_is(v, k) for k in ("arrayValue", "kvlistValue", "bytesValue")):
            continue
        if _is(v, "stringValue"):
            s = v["stringValue"]
            for rx in rules["blocked"]:
                if rx.search(s):
                    s = rx.sub(MASK, s)
            v = {"stringValue": s}
        out.append({"key": kv["key"], "value": v})
    return out


def _sanitize_attrs(attrs, scope, actions):
    out = attrs
    for a in actions:
        if a[0] == "redact" and a[1] == scope:
            out = [{"key": kv["key"], "value": {"stringValue": "redacted"}} if kv["key"] == a[2] else kv
                   for kv in out]
        elif a[0] == "rule" and a[1] == scope:
            out = [kv for kv in out if kv["key"] != a[2] or _keeps(a[3], kv.get("value", {}))]
    return out


def _attrs(obj, scope, rules, actions):
    if "attributes" in obj:
        obj["attributes"] = _sanitize_attrs(_redact_attrs(obj["attributes"], rules), scope, actions)


def _clear_scope(container, actions):
    if any(a[0] == "scope_clear" for a in actions):
        scope = container.get("scope")
        if isinstance(scope, dict) and scope.get("attributes"):
            scope["attributes"] = []


def redact_logs(doc, rules):
    actions = rules["logs"]
    for rl in doc.get("resourceLogs") or []:
        _attrs(rl.get("resource", {}), "resource", rules, actions)
        for sl in rl.get("scopeLogs") or []:
            _clear_scope(sl, actions)
            for rec in sl.get("logRecords") or []:
                _attrs(rec, "log", rules, actions)
                for a in actions:
                    if a[0] == "body_string" and not _is(rec.get("body"), "stringValue"):
                        rec["body"] = {"stringValue": ""}
                    elif a[0] == "body_match":
                        body = rec.get("body")
                        if _is(body, "stringValue") and not a[1].fullmatch(body["stringValue"]):
                            rec["body"] = {"stringValue": ""}
    return doc


def redact_metrics(doc, rules):
    actions = rules["metrics"]
    for rm in doc.get("resourceMetrics") or []:
        _attrs(rm.get("resource", {}), "resource", rules, actions)
        for sm in rm.get("scopeMetrics") or []:
            _clear_scope(sm, actions)
            for m in sm.get("metrics") or []:
                for kind in METRIC_DATA:
                    for p in (m.get(kind) or {}).get("dataPoints") or []:
                        _attrs(p, "datapoint", rules, actions)
    return doc


# ---------------------------------------------------------------------------
# artifact
# ---------------------------------------------------------------------------

def read_artifact(path, max_bytes):
    try:
        zf = zipfile.ZipFile(path)
    except zipfile.BadZipFile as exc:
        raise Reject("not a readable zip") from exc
    except OSError as exc:
        raise Transient("cannot open the artifact: %s" % type(exc).__name__) from exc
    with zf:
        infos = zf.infolist()
        if not infos:
            raise Reject("the artifact is empty")
        names = [i.filename for i in infos]
        bad = [n for n in names if n not in ALLOWED_FILES]
        if bad:
            raise Reject("unexpected file(s) in the artifact: %s" % ", ".join(sorted(_safe(n) for n in bad)))
        if len(set(names)) != len(names):
            raise Reject("duplicate entries in the artifact")
        if sum(i.file_size for i in infos) > max_bytes:
            raise Reject("uncompressed size over the cap of %d bytes" % max_bytes)
        files, total = {}, 0
        for info in infos:
            if info.flag_bits & 0x1:
                raise Reject("%s is encrypted" % info.filename)
            try:
                with zf.open(info) as fh:
                    data = fh.read(max_bytes - total + 1)
            except (zipfile.BadZipFile, zlib.error, EOFError, NotImplementedError) as exc:
                raise Reject("an entry is corrupt or uses an unsupported method") from exc
            except OSError as exc:
                raise Transient("cannot read the artifact: %s" % type(exc).__name__) from exc
            total += len(data)
            if total > max_bytes:
                raise Reject("uncompressed size over the cap of %d bytes" % max_bytes)
            files[info.filename] = data
        return files


def _no_duplicates(pairs):
    keys = [k for k, _ in pairs]
    if len(set(keys)) != len(keys):
        raise Reject("an object repeats a key (parsers would disagree on its value)")
    return dict(pairs)


def _finite(text):
    value = float(text)
    if value != value or value in (float("inf"), float("-inf")):
        raise Reject("a number is not finite")
    return value


def _no_constant(text):
    raise Reject("%s is not JSON" % text)


def parse_line(line):
    return json.loads(line, object_pairs_hook=_no_duplicates, parse_float=_finite,
                      parse_constant=_no_constant)


def validate_file(name, data, rules):
    signal = ALLOWED_FILES[name]
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise Reject("%s is not UTF-8" % name) from exc
    kept = []
    # split on \n only: splitlines() also splits inside a JSON string at U+2028
    for n, line in enumerate(text.split("\n"), 1):
        line = line.rstrip("\r")
        if not line.strip():
            continue
        where = "%s line %d" % (name, n)
        try:
            doc = parse_line(line)
        except Reject as exc:
            raise Reject("%s: %s" % (where, exc)) from exc
        except RecursionError as exc:
            raise Reject("%s is nested too deeply" % where) from exc
        except ValueError as exc:
            raise Reject("%s is not JSON" % where) from exc
        try:
            if signal == "logs":
                check_logs(doc, rules)
            else:
                check_metrics(doc, rules)
        except Reject as exc:
            raise Reject("%s: %s" % (where, exc)) from exc
        before = json.dumps(doc, sort_keys=True)
        after_doc = json.loads(before)
        if signal == "logs":
            redact_logs(after_doc, rules)
        else:
            redact_metrics(after_doc, rules)
        if json.dumps(after_doc, sort_keys=True) != before:
            raise Reject("%s: re-redaction changes it (%s)" % (where, _first_change(doc, after_doc)))
        # Upload exactly the object that was validated, re-serialized, never the
        # raw bytes: a parser downstream then cannot read something else.
        kept.append(json.dumps(doc, separators=(",", ":"), ensure_ascii=False, allow_nan=False))
    return kept


def _first_change(before, after, path="$"):
    """A short pointer to what the re-redaction removed, for the log. Names a
    key, never a value: the value may be the secret."""
    if isinstance(before, dict) and isinstance(after, dict):
        if "key" in before and "value" in before and before.get("key") == after.get("key"):
            if before != after:
                return "value of %s" % _safe(before["key"])
        for k in before:
            if k not in after:
                return "%s.%s removed" % (path, _safe(k))
            if before[k] != after[k]:
                return _first_change(before[k], after[k], "%s.%s" % (path, _safe(k)))
        return path
    if isinstance(before, list) and isinstance(after, list):
        akeys = [x.get("key") for x in after if isinstance(x, dict)]
        for x in before:
            if isinstance(x, dict) and "key" in x and x["key"] not in akeys:
                return "attribute %s removed" % _safe(x["key"])
        for i, (b, a) in enumerate(zip(before, after)):
            if b != a:
                return _first_change(b, a, "%s[%d]" % (path, i))
        return "%s length" % path
    return path


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("--config", required=True)
    ap.add_argument("--check-config", action="store_true")
    ap.add_argument("--max-bytes", type=int, default=DEFAULT_MAX_BYTES)
    ap.add_argument("--out-dir")
    ap.add_argument("artifact", nargs="?")
    args = ap.parse_args(argv)

    try:
        rules = load_rules(args.config)
    except ConfigError as exc:
        print("CONFIG: %s" % exc, file=sys.stderr)
        return 2
    if args.check_config:
        print("ok allowed_keys=%d blocked_values=%d log_statements=%d metric_statements=%d"
              % (len(rules["allowed"]), len(rules["blocked"]), len(rules["logs"]), len(rules["metrics"])))
        return 0
    if not args.artifact or not args.out_dir:
        print("usage: --out-dir DIR ARTIFACT.zip (or --check-config)", file=sys.stderr)
        return 2

    try:
        files = read_artifact(args.artifact, args.max_bytes)
        out = {name: validate_file(name, data, rules) for name, data in files.items()}
        if not any(out.values()):
            raise Reject("the artifact holds no records")
    except Reject as exc:
        print("REJECT: %s" % exc, file=sys.stderr)
        return 1
    except Transient as exc:
        print("ERROR: %s" % exc, file=sys.stderr)
        return 3

    os.makedirs(args.out_dir, exist_ok=True)
    summary = {}
    for name, lines in out.items():
        if not lines:
            continue
        body = ("\n".join(lines) + "\n").encode("utf-8")
        with open(os.path.join(args.out_dir, name), "wb") as fh:
            fh.write(body)
        summary[name] = {"records": len(lines), "bytes": len(body)}
    print(json.dumps({"files": summary}, sort_keys=True))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Exception as exc:  # pylint: disable=broad-except
        # A bug here must not be read as a reject (which the shipper marks).
        print("ERROR: internal error: %s" % type(exc).__name__, file=sys.stderr)
        sys.exit(3)
