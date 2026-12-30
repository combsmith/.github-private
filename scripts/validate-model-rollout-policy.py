#!/usr/bin/env python3
"""Validate config/model-rollout-policy.yml (#2116, epic #2113; ADR-0022).

  validate-model-rollout-policy.py [--policy PATH]

The default path is resolved relative to this script. The file is checked
against SCHEMA below. It fails when the file:

  - cannot be read, is not valid YAML, or is not a mapping;
  - lacks a key SCHEMA requires, or has a key SCHEMA does not know;
  - holds a value of the wrong type, out of range, or outside its allowed set;
  - has a failed-call limit so low that one failure in shadow.min_prs calls breaks it;
  - holds `TBD` anywhere, in any case, at any depth. Every value in the policy
    is a maintainer decision (discussion #2095), so an open value is an error.

The checks are pure: `check(policy)` takes the parsed file and returns the list
of problems; `main()` does the reading and printing (ADR-0004). Every failure is
printed as a ::error:: line. Exit 0 when the file is valid, 1 otherwise.
"""
import argparse
import math
import re
import sys
from pathlib import Path

import yaml

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_POLICY = REPO_ROOT / "config" / "model-rollout-policy.yml"

# The chain tiers of config/ai-engines.json that a rollout can change.
CHAIN_TIERS = ("triage", "deep", "audit", "action", "single")
# Every task a rollout is judged on: the tiers, and duck, which has no cap of its own.
GATED_TASKS = CHAIN_TIERS + ("duck",)
PAUSE_TRIGGERS = (
    "holdout_regression",
    "shadow_regression",
    "shadow_inconclusive_after_windows",
    "compatibility_mismatch",
    "liveness_or_probe_failure",
    "refusal_or_error_rate_spike",
    "cost_beyond_tolerance",
    "latency_beyond_tolerance",
    "spike_cap_breach",
    "budget_exhausted",
    "infra_failure_after_retries",
    "price_change_invalidates_cost_evidence",
    "price_missing_from_source",
    "data_retention_not_acceptable",
    "no_fallback_qualifies",
    "retirement_without_successor",
    "retirement_deadline_too_close",
    "retirement_several_incumbents",
    "provider_cannot_be_evaluated",
)
TBD = re.compile(r"\bTBD\b", re.IGNORECASE)


# Leaf specs. Each is a dict: {"type": ..., plus constraints}.
def integer(minimum=None, maximum=None):
    return {"type": "int", "min": minimum, "max": maximum}


def number(minimum=None, maximum=None):
    return {"type": "number", "min": minimum, "max": maximum}


def string(one_of=None, pattern=None):
    return {"type": "str", "one_of": one_of, "pattern": pattern}


def boolean():
    return {"type": "bool"}


def listof(item, unique=False):
    return {"type": "list", "item": item, "unique": unique}


def mapof(item, optional=False):
    """A mapping with free string keys (model ids) and one leaf spec for the values."""
    return {"type": "map", "item": item, "optional": optional}


PCT = number(0, 100)
NONEMPTY = string(pattern=r"\S")
HTTPS = string(pattern=r"^https://\S+\Z")

SCHEMA = {
    "version": integer(),  # one_of checked below
    # Copilot is the one provider that is off (#2131). Each place needs its reason.
    "detection": {"disabled": {"copilot": NONEMPTY}},
    "default": {
        "chain_source": NONEMPTY,
        "fallback_order": string(one_of=("previous_current_then_existing_fallback_then_other_task",)),
        "rate_limit_source": {"claude": HTTPS, "gemini": HTTPS},
    },
    "quality_gate": {
        "comparator": NONEMPTY,
        "pass_exit_code": integer(0, 255),
        "routing_tiers": listof(string(one_of=CHAIN_TIERS), unique=True),
        "routing_max_false_approves": string(one_of=("incumbent",)),
        "holdout_cases_per_set": integer(1),
        "sets_by_task": {
            task: listof(string(pattern=r"^[a-z0-9]+(-[a-z0-9]+)*\Z"), unique=True)
            for task in GATED_TASKS
        },
        "max_infra_retries": integer(0),
    },
    "cost": {
        "unit": string(one_of=("usd_per_invocation",)),
        "max_increase_pct": number(0),
        "evidence_method": string(one_of=("reprice_incumbent_records",)),
        "price_source": {"claude": HTTPS, "gemini": HTTPS},
    },
    "latency": {
        "p50_max_increase_pct": number(0),
        "p95_max_increase_pct": number(0),
    },
    "spend_cap_usd": {tier: number(0) for tier in CHAIN_TIERS},
    "shadow": {
        "window_cap_days": integer(1),
        "min_prs": integer(1),
        "min_escalate_agreement_pct": PCT,
        "max_failed_calls_pct": PCT,
        "max_insufficient_windows": integer(1),
    },
    "rings": {
        "spike_cap_multiplier": number(1),
        "traffic_by_task": {
            task: listof(string(pattern=r"^[a-z0-9-]+/[a-z0-9-]+\Z"), unique=True) for task in GATED_TASKS
        },
        "min_calls": integer(1),
        "max_sweeps_to_next": integer(1),
        "dwell_and_sample_from": listof(NONEMPTY, unique=True),
    },
    "post_promotion_watch": {
        "interval_hours": integer(4),  # model-detection.yml runs the watch every 4 hours
        "days_after_stable": integer(1),
    },
    "refusal": {
        "at_triage": string(one_of=("escalate_to_deep",)),
        "pause_above_incumbent_multiplier": number(1),
        "pause_above_absolute_pct": PCT,
    },
    "large_prompts": {
        "report_over_tokens": integer(1),
        "gate": boolean(),
    },
    "eval_judge": {
        "min_days_as_stable_default": integer(0),
        "min_calibration_agreement_pct": PCT,
        "require_no_borderline_bias": boolean(),
    },
    "data_retention": {
        "max_required_days": integer(0),
        "required_days_by_model": mapof(integer(0), optional=True),
    },
    "retirement": {
        "min_lead_days": integer(0),
        "source": {"gemini": HTTPS},
        "not_watched": {"copilot": NONEMPTY},
    },
    "kill_switch": {
        "repository_variable": string(pattern=r"^[A-Z][A-Z0-9_]*\Z"),
    },
    "concurrency": {
        "max_rollouts_in_flight_per_family_tier": integer(1),
    },
    "pause_triggers": listof(string(one_of=PAUSE_TRIGGERS), unique=True),
    "insufficient_data": string(one_of=("wait",)),
}
SUPPORTED_VERSIONS = (1,)


class _UniqueKeyLoader(yaml.SafeLoader):
    """SafeLoader that rejects duplicate mapping keys instead of last-wins."""

    def construct_mapping(self, node, deep=False):
        # PyYAML flattens merges in place (merged keys are prepended to node.value),
        # so a re-visited anchored mapping would look like it has duplicates.
        checked = self.__dict__.setdefault("_checked_nodes", set())
        if id(node) in checked:
            return super().construct_mapping(node, deep)
        checked.add(id(node))
        seen = set()
        merge_keys = 0
        for key_node, _ in node.value:
            if key_node.tag == "tag:yaml.org,2002:merge":
                # expanded by flatten_mapping; its mappings are checked below. One
                # merge key is fine, but a second would silently override the first.
                merge_keys += 1
                if merge_keys > 1:
                    raise yaml.constructor.ConstructorError(
                        None, None, "duplicate key '<<'", key_node.start_mark
                    )
                continue
            key = self.construct_object(key_node, deep=True)
            if isinstance(key, (str, int, float, bool)) or key is None:
                if key in seen:
                    raise yaml.constructor.ConstructorError(
                        None, None, f"duplicate key {key!r}", key_node.start_mark
                    )
                seen.add(key)
        for key_node, value_node in node.value:
            if key_node.tag == "tag:yaml.org,2002:merge":
                merged = value_node.value if isinstance(value_node, yaml.SequenceNode) else [value_node]
                for sub in merged:
                    if isinstance(sub, yaml.MappingNode):
                        self.construct_mapping(sub, deep)  # raises on a duplicate inside it
        return super().construct_mapping(node, deep)


def _find_tbd(node, path, problems, ancestors=frozenset()):
    """Report every string containing TBD, at any depth."""
    if isinstance(node, (dict, list)):
        if id(node) in ancestors:
            problems.append(f"{path or 'the file'}: recursive YAML alias is not allowed")
            return
        inner = ancestors | {id(node)}
        if isinstance(node, dict):
            for key, value in node.items():
                _find_tbd(value, _join(path, key), problems, inner)
        else:
            for i, value in enumerate(node):
                _find_tbd(value, f"{path}[{i}]", problems, inner)
    elif isinstance(node, str) and TBD.search(node):
        problems.append(f"{path}: TBD is not a decided value")


def _join(path, key):
    return f"{path}.{key}" if path else str(key)


def _is_tbd(value):
    return isinstance(value, str) and TBD.search(value) is not None


def _check_leaf(value, spec, path, problems):
    if _is_tbd(value):
        return  # reported once by _find_tbd
    kind = spec["type"]
    if kind == "bool":
        if not isinstance(value, bool):
            problems.append(f"{path}: must be a boolean")
        return
    if kind in ("int", "number"):
        # bool is an int subclass in Python; a YAML true is not a number here.
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            problems.append(f"{path}: must be a number")
            return
        if isinstance(value, float) and not math.isfinite(value):
            problems.append(f"{path}: must be a finite number")
            return
        if kind == "int" and not isinstance(value, int):
            problems.append(f"{path}: must be an integer")
            return
        if spec["min"] is not None and value < spec["min"]:
            problems.append(f"{path}: must be >= {spec['min']}")
        if spec["max"] is not None and value > spec["max"]:
            problems.append(f"{path}: must be <= {spec['max']}")
        return
    if kind == "str":
        if not isinstance(value, str):
            problems.append(f"{path}: must be a string")
            return
        if spec["one_of"] is not None and value not in spec["one_of"]:
            problems.append(f"{path}: must be one of {', '.join(spec['one_of'])} (got {value!r})")
        if spec["pattern"] is not None and not re.search(spec["pattern"], value):
            problems.append(f"{path}: must match {spec['pattern']} (got {value!r})")
        return
    if kind == "list":
        if not isinstance(value, list):
            problems.append(f"{path}: must be a list")
            return
        if not value:
            problems.append(f"{path}: must not be empty")
            return
        for i, item in enumerate(value):
            child = f"{path}[{i}]"
            if isinstance(spec["item"], dict) and "type" not in spec["item"]:
                _check_node(item, spec["item"], child, problems)
            else:
                _check_leaf(item, spec["item"], child, problems)
        if spec["unique"]:
            seen = set()
            for item in value:
                if not isinstance(item, (str, int, float)):
                    continue  # already reported as the wrong type
                if item in seen:
                    problems.append(f"{path}: duplicate entry {item!r}")
                seen.add(item)
        return
    if kind == "map":
        if not isinstance(value, dict):
            problems.append(f"{path}: must be a mapping")
            return
        for key, item in value.items():
            if not isinstance(key, str) or not key.strip():
                problems.append(f"{path}: key {key!r} must be a non-empty string")
            child = _join(path, key)
            if isinstance(spec["item"], dict) and "type" not in spec["item"]:
                _check_node(item, spec["item"], child, problems)
            else:
                _check_leaf(item, spec["item"], child, problems)
        return
    raise ValueError(f"unknown spec type {kind}")  # a bug in SCHEMA


def _check_node(node, schema, path, problems):
    if not isinstance(node, dict):
        problems.append(f"{path or 'the file'}: must be a mapping")
        return
    for key, spec in schema.items():
        child = _join(path, key)
        if key not in node:
            if spec.get("optional") is True:
                continue
            problems.append(f"{child}: missing")
        elif isinstance(spec, dict) and "type" not in spec:
            _check_node(node[key], spec, child, problems)
        else:
            _check_leaf(node[key], spec, child, problems)
    for key in node:
        if key not in schema:
            problems.append(f"{_join(path, key)}: unknown key")


def _check_failed_calls(policy, problems):
    """One failed call must not make a window of min_prs pull requests inconclusive (#3062)."""
    shadow = policy.get("shadow")
    if not isinstance(shadow, dict):
        return
    prs, pct = shadow.get("min_prs"), shadow.get("max_failed_calls_pct")
    if any(isinstance(v, bool) or not isinstance(v, (int, float)) for v in (prs, pct)):
        return  # already reported as missing or the wrong type
    if prs >= 1 and pct * prs < 100:
        problems.append("shadow.max_failed_calls_pct: must allow one failed call in shadow.min_prs calls")


def check(policy):
    """Return the list of problems with a parsed policy (empty when valid)."""
    problems = []
    if not isinstance(policy, dict):
        return ["the file: must be a mapping"]
    _find_tbd(policy, "", problems)
    _check_node(policy, SCHEMA, "", problems)
    _check_failed_calls(policy, problems)
    version = policy.get("version")
    if isinstance(version, int) and not isinstance(version, bool) and version not in SUPPORTED_VERSIONS:
        problems.append(
            f"version: must be one of {', '.join(map(str, SUPPORTED_VERSIONS))} (got {version})"
        )
    return problems


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--policy", type=Path, default=DEFAULT_POLICY)
    args = parser.parse_args(argv)

    def error(msg):
        print(f"::error::model-rollout-policy: {msg}", file=sys.stderr)

    try:
        text = args.policy.read_text(encoding="utf-8")
    except (OSError, UnicodeError) as exc:
        error(f"could not read {args.policy}: {exc}")
        return 1
    try:
        policy = yaml.load(text, Loader=_UniqueKeyLoader)  # noqa: S506 - SafeLoader subclass
    except yaml.YAMLError as exc:
        error(f"{args.policy} is not valid YAML: {exc}")
        return 1

    problems = check(policy)
    for problem in problems:
        error(problem)
    if problems:
        return 1
    print(f"model-rollout-policy OK ({args.policy})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
