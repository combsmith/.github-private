#!/usr/bin/env python3
"""otel-ship-validate-result.py: validate one software-factory `result` artifact
and reduce it to one normalized line before the central shipper uploads it
(#2755, epic #2703).

Usage:
  otel-ship-validate-result.py --repository OWNER/REPO --run-id N --artifact-id N
                               [--max-bytes N] --out-dir DIR ARTIFACT.zip

The contract is `result/1` as combsmith/software-factory publishes it in record
1708 (docs/decisions/1708-...md), pinned there by
tests/test_tools.py::Examples.test_the_fields_the_org_reads_of_a_result_stand_as_published.
Nothing computed here flows back to the factory.

The artifact is untrusted. The zip is read in memory and never extracted. Only
two members are read: result.json and result.sha256, at the root of the zip (the
Run's jobs upload the folder result/ as the artifact `result`, so its files sit
at the root). Every other member, bundle.patch included, is never opened. The
artifact is accepted only when:

  * result.sha256 is `sha256:<64 hex>` (as harness/run.py writes it) and names
    the digest of result.json exactly;
  * result.json is strict JSON (no repeated key, no NaN or Infinity) and an
    object with `schema` == "result/1";
  * every field kept below has the type, nullability and required-ness the
    contract pins. A change to any of them is result/2 and rejects.

Kept: schema, run, release, status, reason, the usage fields except session, and
the lengths of findings, dispositions, coverage and shown. Codes (status, reason,
usage.engine, usage.effort) must match CODE but are not enumerated: the
contract lets a code set gain members. usage.session is checked (it is pinned)
but never written, and no Finding, Effect, Disposition, coverage or shown
content is written either: only counts.

Messages never echo a value from the artifact: the log and the Actions summary
are public. On success, DIR/result.jsonl holds one JSON line and the last line on
stdout is a JSON summary.

Exit codes: 0 accepted; 1 rejected (one "REJECT: <reason>" line on stderr);
2 usage error; 3 internal error (never read as a reject).
"""

import argparse
import hashlib
import json
import math
import os
import re
import sys
import zipfile
import zlib

DEFAULT_MAX_BYTES = 16 * 1024 * 1024
RESULT_MEMBER = "result.json"
DIGEST_MEMBER = "result.sha256"
SCHEMA = "result/1"
MAX_INT = 2 ** 63 - 1  # Athena bigint

CODE = re.compile(r"^[a-z0-9_.:-]{1,64}$")
IDENT = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:+-]{0,127}$")
RELEASE = re.compile(r"^factory/v[0-9]+\.[0-9]+\.[0-9]+$")
RUN = re.compile(r"^r_[A-Z0-9]+$")
DIGEST = re.compile(r"^sha256:([0-9a-f]{64})\n?$")
REPOSITORY = re.compile(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")
GH_ID = re.compile(r"^[1-9][0-9]{0,18}$")

# (field, kind, nullable). Every one is required. Kinds: code, ident, release,
# run, int, number, string (checked, never written), array, object.
TOP = (
    ("schema", "schema", False),
    ("run", "run", False),
    ("release", "release", False),
    ("status", "code", False),
    ("reason", "code", True),
    ("findings", "array", False),
    ("dispositions", "array", False),
    ("coverage", "array", False),
    ("usage", "object", False),
)
USAGE = (
    ("engine", "code", False),
    ("engine_version", "ident", False),
    ("model", "ident", False),
    ("answering_model", "ident", True),
    ("effort", "code", False),
    ("session", "string", False),
    ("input_tokens", "int", True),
    ("cache_creation_input_tokens", "int", True),
    ("cache_read_input_tokens", "int", True),
    ("output_tokens", "int", True),
    ("turns", "int", True),
    ("cost_usd", "number", True),
    ("seconds", "number", False),
)

# The normalized line, in order. otel/athena/ddl/50-factory_runs.sql lists the
# same columns in the same order (tests/otel_factory_results.bats holds them).
OUTPUT_FIELDS = (
    "schema", "run", "release", "status", "reason",
    "engine", "engine_version", "model", "answering_model", "effort",
    "input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens",
    "output_tokens", "turns", "cost_usd", "seconds",
    "findings_count", "dispositions_count", "coverage_count", "shown_count",
    "repository", "gh_run_id", "gh_artifact_id",
)


class Reject(Exception):
    """The artifact is not shipped."""


class Usage(Exception):
    """The caller passed a bad argument."""


def _pairs(pairs):
    seen = {}
    for key, value in pairs:
        if key in seen:
            raise Reject("result.json repeats an object key")
        seen[key] = value
    return seen


def _constant(_name):
    raise Reject("result.json holds NaN or Infinity")


def _check(where, value, kind, nullable):
    """Raise Reject unless value is of kind (or null when nullable)."""
    if value is None:
        if nullable:
            return
        raise Reject("%s is null" % where)
    if kind == "schema":
        if value != SCHEMA:
            raise Reject("schema is not %s" % SCHEMA)
        return
    ok = False
    if kind in ("code", "ident", "release", "run", "string"):
        pattern = {"code": CODE, "ident": IDENT, "release": RELEASE, "run": RUN}.get(kind)
        if isinstance(value, str) and pattern is not None and not pattern.fullmatch(value):
            raise Reject("%s does not match its pattern" % where)
        ok = isinstance(value, str)
    elif kind == "int":
        ok = isinstance(value, int) and not isinstance(value, bool) and 0 <= value <= MAX_INT
    elif kind == "number":
        ok = (isinstance(value, (int, float)) and not isinstance(value, bool)
              and math.isfinite(value) and value >= 0)
    elif kind == "array":
        ok = isinstance(value, list)
    elif kind == "object":
        ok = isinstance(value, dict)
    if not ok:
        raise Reject("%s is not a %s%s" % (where, kind, " or null" if nullable else ""))


def _fields(where, obj, spec):
    for name, kind, nullable in spec:
        if name not in obj:
            raise Reject("%s%s is missing" % (where, name))
        _check(where + name, obj[name], kind, nullable)


def _read_member(z, info, max_bytes, what):
    if info.flag_bits & 0x1:
        raise Reject("%s is encrypted" % what)
    if info.file_size > max_bytes:
        raise Reject("%s is over the size cap" % what)
    with z.open(info) as f:
        data = f.read(max_bytes + 1)
    if len(data) > max_bytes:
        raise Reject("%s is over the size cap" % what)
    return data


def normalize(data, digest_text, repository, run_id, artifact_id):
    """The one output object for a result.json body and its digest file."""
    m = DIGEST.match(digest_text)
    if not m:
        raise Reject("result.sha256 is not sha256:<64 hex>")
    if hashlib.sha256(data).hexdigest() != m.group(1):
        raise Reject("result.sha256 does not match result.json")
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise Reject("result.json is not UTF-8") from exc
    try:
        doc = json.loads(text, object_pairs_hook=_pairs, parse_constant=_constant)
    except ValueError as exc:
        raise Reject("result.json is not JSON") from exc
    if not isinstance(doc, dict):
        raise Reject("result.json is not an object")
    if "schema" not in doc:
        raise Reject("schema is missing")
    _check("schema", doc["schema"], "schema", False)
    _fields("", doc, TOP)
    usage = doc["usage"]
    _fields("usage.", usage, USAGE)
    shown = doc.get("shown")
    if "shown" in doc:
        _check("shown", shown, "array", False)

    out = {
        "schema": doc["schema"],
        "run": doc["run"],
        "release": doc["release"],
        "status": doc["status"],
        "reason": doc["reason"],
    }
    for name in ("engine", "engine_version", "model", "answering_model", "effort",
                 "input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens",
                 "output_tokens", "turns", "cost_usd", "seconds"):
        out[name] = usage[name]
    out["findings_count"] = len(doc["findings"])
    out["dispositions_count"] = len(doc["dispositions"])
    out["coverage_count"] = len(doc["coverage"])
    out["shown_count"] = None if shown is None else len(shown)
    out["repository"] = repository
    out["gh_run_id"] = run_id
    out["gh_artifact_id"] = artifact_id
    assert tuple(out) == OUTPUT_FIELDS
    return out


def validate(path, max_bytes, repository, run_id, artifact_id):
    try:
        z = zipfile.ZipFile(path)
    except (zipfile.BadZipFile, OSError, ValueError) as exc:
        raise Reject("not a readable zip") from exc
    with z:
        found = {}
        for info in z.infolist():
            if info.filename in (RESULT_MEMBER, DIGEST_MEMBER):
                if info.filename in found:
                    raise Reject("%s appears twice" % info.filename)
                found[info.filename] = info
        if RESULT_MEMBER not in found:
            raise Reject("result.json is missing")
        if DIGEST_MEMBER not in found:
            raise Reject("result.sha256 is missing")
        try:
            data = _read_member(z, found[RESULT_MEMBER], max_bytes, "result.json")
            digest = _read_member(z, found[DIGEST_MEMBER], 128, "result.sha256")
        except (zipfile.BadZipFile, zlib.error, OSError, EOFError, NotImplementedError) as exc:
            raise Reject("a member cannot be read") from exc
    try:
        digest_text = digest.decode("ascii")
    except UnicodeDecodeError as exc:
        raise Reject("result.sha256 is not sha256:<64 hex>") from exc
    return normalize(data, digest_text, repository, run_id, artifact_id)


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    p.add_argument("--repository", required=True)
    p.add_argument("--run-id", required=True)
    p.add_argument("--artifact-id", required=True)
    p.add_argument("--max-bytes", type=int, default=DEFAULT_MAX_BYTES)
    p.add_argument("--out-dir", required=True)
    p.add_argument("artifact")
    args = p.parse_args(argv)
    if not REPOSITORY.match(args.repository):
        print("usage: --repository must be owner/repo", file=sys.stderr)
        return 2
    if not GH_ID.match(args.run_id) or not GH_ID.match(args.artifact_id):
        print("usage: --run-id and --artifact-id must be positive integers", file=sys.stderr)
        return 2
    if args.max_bytes <= 0:
        print("usage: --max-bytes must be positive", file=sys.stderr)
        return 2
    try:
        out = validate(args.artifact, args.max_bytes, args.repository,
                       int(args.run_id), int(args.artifact_id))
    except Reject as exc:
        print("REJECT: %s" % exc, file=sys.stderr)
        return 1
    try:
        os.makedirs(args.out_dir, exist_ok=True)
        with open(os.path.join(args.out_dir, "result.jsonl"), "w", encoding="utf-8") as f:
            f.write(json.dumps(out, separators=(",", ":"), allow_nan=False) + "\n")
    except OSError as exc:
        print("ERROR: cannot write the output: %s" % exc, file=sys.stderr)
        return 3
    print(json.dumps({"accepted": True, "lines": 1}))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except SystemExit:
        raise
    except Exception as exc:  # pylint: disable=broad-except
        print("ERROR: internal: %s" % type(exc).__name__, file=sys.stderr)
        sys.exit(3)
