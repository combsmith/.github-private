#!/usr/bin/env python3
"""Validate config/advisory-readers.json (#3086, part of epic #3083).

  validate-advisory-readers.py [--config PATH] [--schema PATH]

Defaults are resolved relative to this script: config/advisory-readers.json and
config/advisory-readers.schema.json.

The file is checked against the schema (JSON Schema draft 2020-12), then against
the rules the schema cannot express. It fails when:

  - a reader's host is one the transport's family() (scripts/advisory/transport.py)
    does not know;
  - a Bedrock reader's api is not `chat`, the only one the transport sends there;
  - a fallback is on the same host family as the reader it stands in for, so one
    outage would take both, or names a reader that is not in the file;
  - a fallback stands in for a reader that is itself a fallback, so two readers
    could stand in for each other and neither be asked;
  - a fallback is not asked on every path of the reader it stands in for;
  - the readers' worst cases add up to more than ceiling_usd_per_review. A worst
    case is prompt_characters x input price + output_tokens x output price: a
    prompt is counted as one token a character. Every reader counts, a fallback
    too.

Every failure is printed as a ::error:: line. Exit 0 when the file is valid,
1 otherwise.
"""
import argparse
import json
import math
import sys
from decimal import Decimal
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.dont_write_bytecode = True  # leave no __pycache__ beside the transport
sys.path.insert(0, str(REPO_ROOT / "scripts" / "advisory"))
from transport import family  # noqa: E402

MILLION = 1_000_000
_MISSING = object()


def error(msg: str) -> None:
    print(f"::error::advisory-readers: {msg}", file=sys.stderr)


def finite(text: str) -> Decimal:
    """A JSON number as an exact Decimal, never rounded through a float; NaN and Infinity are refused."""
    value = Decimal(text)
    if not value.is_finite() or not math.isfinite(float(text)):  # 1e999 overflows a float: still refused
        raise ValueError(f"{text} is not a finite number")
    return value


def load_json(path: Path, what: str):
    try:
        text = path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        error(f"could not read {what} {path}: {exc}")
        return _MISSING
    try:
        return json.loads(text, parse_float=finite, parse_constant=finite)
    except ValueError as exc:
        error(f"{what} {path} is not valid JSON: {exc}")
        return _MISSING


def schema_errors(config, schema) -> list:
    try:
        import jsonschema
    except ImportError:
        return ["jsonschema not installed (pip install --require-hashes -r requirements/ci/jsonschema.txt)"]
    try:
        jsonschema.Draft202012Validator.check_schema(schema)
    except jsonschema.exceptions.SchemaError as exc:
        return [f"the schema itself is invalid: {exc.message}"]
    validator = jsonschema.Draft202012Validator(schema)
    out = []
    for err in sorted(validator.iter_errors(config), key=lambda e: [str(p) for p in e.absolute_path]):
        where = ".".join(str(p) for p in err.absolute_path) or "(root)"
        out.append(f"schema: {where}: {err.message}")
    return out


def worst_case(reader) -> Decimal:
    """The most one ask of `reader` can cost, in USD; exact, so a sum equal to the ceiling fits it."""
    price = reader["usd_per_million"]
    return (
        Decimal(str(reader["prompt_characters"])) * Decimal(str(price["input"]))
        + Decimal(str(reader["output_tokens"])) * Decimal(str(price["output"]))
    ) / MILLION


def rule_errors(config) -> list:
    readers = config["readers"]
    families = {name: family(reader["host"]) for name, reader in readers.items()}
    out = []
    for name, reader in readers.items():
        where = f"readers.{name}"
        if not families[name]:
            out.append(f"{where}.host: {reader['host']} is not a host the transport knows")
        if families[name] == "bedrock" and reader["api"] != "chat":
            out.append(f"{where}.api: a Bedrock reader takes chat only, not {reader['api']}")
        target = reader.get("fallback_of")
        if target is None:
            continue
        if target not in readers:
            out.append(f"{where}.fallback_of: {target} is not a reader")
        elif families[name] and families[name] == families[target]:
            out.append(f"{where}.fallback_of: {name} and {target} are both on {families[name]}")
        elif readers[target].get("fallback_of") not in (None, target):  # its own fallback: said above, of itself
            out.append(f"{where}.fallback_of: {target} is itself a fallback, of {readers[target]['fallback_of']}")
        missed = [path for path in readers.get(target, reader)["paths"] if path not in reader["paths"]]
        if missed:
            out.append(f"{where}.paths: {target} is also asked on {', '.join(missed)}, where {name} is not")

    total = sum(worst_case(reader) for reader in readers.values())
    ceiling = Decimal(str(config["ceiling_usd_per_review"]))
    if total > ceiling:
        out.append(
            f"readers: worst cases add up to ${total:.2f} ({total.normalize():f}), "
            f"over ceiling_usd_per_review {ceiling}"
        )
    return out


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", type=Path, default=REPO_ROOT / "config" / "advisory-readers.json")
    ap.add_argument("--schema", type=Path, default=REPO_ROOT / "config" / "advisory-readers.schema.json")
    args = ap.parse_args(argv)

    config = load_json(args.config, "config")
    schema = load_json(args.schema, "schema")
    if config is _MISSING or schema is _MISSING:
        return 1

    # The rules index the file by its schema shape, so they run only once it holds.
    errors = schema_errors(config, schema) or rule_errors(config)
    for msg in errors:
        error(msg)
    if errors:
        print(f"advisory-readers: {len(errors)} error(s) in {args.config}", file=sys.stderr)
        return 1

    total = sum(worst_case(reader) for reader in config["readers"].values())
    print(
        f"advisory-readers OK: {len(config['readers'])} reader(s), worst case ${total:.2f} "
        f"of ${config['ceiling_usd_per_review']:.2f} a review in {args.config}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
