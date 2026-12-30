#!/usr/bin/env python3
"""Hand the advisory reads to the review model, and credit what it adopts (#3093, epic #3083, ADR-0026).

  handover.py claims --results DIR --out FILE
  handover.py settle --results DIR --verdict FILE [--earlier FILE]
  handover.py credit --results DIR --verdict FILE

DIR holds one review's Results, as scripts/advisory/advise.py wrote them. It may be missing: then nobody read.

claims  writes the completed Results' findings into FILE, as JSON. With no completed Result it writes no file.
        Control, bidirectional and zero-width characters are removed; a line break or a tab becomes a space.
settle  removes from a tier's verdict each `adopted_from` that names no reader of this change. With --earlier, a
        finding that lost its `adopted_from` between the two tiers gets it back, where file, line and category name
        one finding in each.
credit  makes the verdict ready to post. It settles it, turns each {{first-raised-by:NAME}} the review model wrote
        into a credit or into nothing, removes a reader's words copied as they stand, and adds the line that says who
        read the change. An adopted finding the text does not credit is named under that line.

A reader's name counts only if the config holds it and its read completed: another reader raised nothing.

What a reader wrote comes from the PR author's diff at one remove (ADR-0026, rule 12), and a verdict is a model's text.
So what this file adds to a post is its own words, the config's names, and the codes advice.py defines.
"""
from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys
import unicodedata

sys.dont_write_bytecode = True  # leave no __pycache__ beside the scripts

import advice  # noqa: E402  (beside this file)

CONFIG = pathlib.Path(__file__).resolve().parents[2] / "config" / "advisory-readers.json"
FIELDS = ("severity", "category", "file", "line", "title", "message")
CREDIT = re.compile(r"[ \t]*\{\{first-raised-by:([^{}]*)\}\}")
MARKER = re.compile(r"\s*<!-- pr-review-agent v1 [^>]*-->")
MENTION = re.compile(r"(?<![\w/.@-])@[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:/[\w.-]+)?")
REMOVED = "(an advisory reader's words, removed)"
# Shorter texts are also what a reviewer would write unprompted. One with an @ may name a person: it always counts.
LEAST_TEXT, LEAST_SENTENCE = 20, 40


# ── The Results ──────────────────────────────────────────────────────────────

def cleaned(value):
    """A text without the characters that hide or turn text, or steer a terminal. Any other value as it is."""
    if not isinstance(value, str):
        return value
    kept = []
    for char in value.replace("\r\n", "\n"):
        if char in "\n\r\t\u2028\u2029":
            kept.append(" ")
        elif unicodedata.category(char) in ("Cc", "Cf", "Cs") or char == "\u034f" \
                or "\ufe00" <= char <= "\ufe0f" or "\U000e0100" <= char <= "\U000e01ef":
            continue        # Cf holds the bidirectional and zero-width ones; the rest are marks of no width
        else:
            kept.append(char)
    return "".join(kept)


def object_in(path: pathlib.Path) -> dict | None:
    try:
        said = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError, RecursionError):
        return None
    return said if isinstance(said, dict) else None


def results_in(folder: pathlib.Path) -> dict:
    """`{name: Result}` in the config's order. A reader the review was to ask that left no Result is None."""
    names = json.loads(CONFIG.read_text(encoding="utf-8"))["readers"]
    costs = (object_in(folder / "cost.json") or {}).get("readers")
    found = {name: object_in(folder / ("advice.%s.json" % name)) for name in names}
    return {name: result for name, result in found.items()
            if result is not None or (isinstance(costs, dict) and name in costs)}


def completed(results: dict) -> dict:
    """`{name: findings}` of the reads that completed, their texts cleaned."""
    return {name: [{field: cleaned(said[field]) for field in FIELDS if field in said}
                   for said in result.get("findings") or [] if isinstance(said, dict)]
            for name, result in results.items() if result is not None and result.get("status") == "completed"}


def line_of(results: dict, readers: dict) -> str:
    """The one line that says who read the change, and why each other reader did not."""
    if not results:
        return "_Advisory reads: none was made for this change._"
    missed = []
    for name, result in results.items():
        if name not in readers:
            reason = "no_result" if result is None else result.get("reason")
            missed.append("%s (%s)" % (name, reason if reason in advice.REASONS + ("no_result",) else "unknown"))
    said = "%s read this change." % ", ".join(readers) if readers else "no reader read this change."
    return "_Advisory reads: %s%s_" % (said, " Not read: %s." % ", ".join(missed) if missed else "")


# ── The verdict ──────────────────────────────────────────────────────────────

def findings_of(verdict: dict) -> list:
    found = verdict.get("findings")
    return [each for each in found if isinstance(each, dict)] if isinstance(found, list) else []


def by_place(verdict: dict) -> dict:
    """The findings that alone name their file, line and category."""
    places: dict = {}
    for each in findings_of(verdict):
        if each.get("file"):
            key = (str(each["file"]), str(each.get("line")), str(each.get("category")).lower())
            places.setdefault(key, []).append(each)
    return {key: them[0] for key, them in places.items() if len(them) == 1}


def settle(verdict: dict, readers: dict, earlier: dict | None = None) -> None:
    for each in findings_of(verdict):
        name = each.get("adopted_from")
        if "adopted_from" in each and not (isinstance(name, str) and name in readers):
            del each["adopted_from"]
    if earlier is not None:
        before = by_place(earlier)
        for key, each in by_place(verdict).items():
            name = before.get(key, {}).get("adopted_from")
            if isinstance(name, str) and name in readers:
                each.setdefault("adopted_from", name)


def copied(readers: dict) -> re.Pattern | None:
    """What matches a reader's title or message, or a long sentence of one, however its words are spaced."""
    texts = set()
    for findings in readers.values():
        for said in findings:
            for text in (said.get("title"), said.get("message")):
                if not isinstance(text, str):
                    continue
                whole = " ".join(text.split())
                if len(whole) >= LEAST_TEXT or MENTION.search(whole):
                    texts.add(whole)
                for part in re.split(r"(?<=[.!?])\s+", whole):
                    if len(part) >= LEAST_SENTENCE or MENTION.search(part):
                        texts.add(part)
    texts.discard("")
    if not texts:
        return None
    longest_first = sorted(texts, key=lambda text: (-len(text), text))
    return re.compile("|".join(r"\s+".join(map(re.escape, text.split())) for text in longest_first))


def place_of(finding: dict) -> str:
    """Where a finding is, as text that cannot leave its code span."""
    named = finding.get("file") or finding.get("category") or "a finding"
    where = "%s:%s" % (named, finding["line"]) if finding.get("file") and finding.get("line") else str(named)
    return "`%s`" % " ".join(cleaned(where).replace("`", "").split())[:200]


def credit(verdict: dict, results: dict) -> None:
    readers = completed(results)
    settle(verdict, readers)
    words = copied(readers)
    credited: list = []
    skip: set = set()

    def named(found) -> str:
        name = found.group(1).strip()
        if name not in readers or name in skip:
            return ""
        credited.append(name)
        return " _(first raised by the advisory reader %s)_" % name

    def own(text: str) -> str:
        return CREDIT.sub(named, words.sub(REMOVED, text) if words else text)

    def guarded(text: str) -> str:
        # The review's own marker is not a reader's to remove, wherever it stands: without it an approval is refused.
        marker = MARKER.search(text)
        if not marker:
            return own(text)
        return own(text[:marker.start()]) + marker.group(0) + own(text[marker.end():])

    # Only .body (or .summary, for an escalation) is posted, never a finding's fields: a marker
    # in a finding credits nobody the reader can see, so it must not count.
    for each in findings_of(verdict):
        for field in ("title", "message", "description"):
            if isinstance(each.get(field), str):
                each[field] = own(each[field])
    credited.clear()
    note = line_of(results, readers)

    def render(text: str, step) -> tuple:
        """The text, and the readers with an adopted finding it does not credit one by one."""
        skip.clear()
        credited.clear()
        out = step(text)
        adopted = [each["adopted_from"] for each in findings_of(verdict) if "adopted_from" in each]
        short = {name for name in adopted if credited.count(name) != adopted.count(name)}
        if short:
            # a count cannot say which finding lacks (or repeats) its credit: list that reader's findings in one place only
            skip.update(short)
            credited.clear()
            out = step(text)
        skip.clear()
        return out, short

    def uncredited(short: set) -> str:
        if not short:
            return ""
        return "\n\n_First raised by an advisory reader: %s._" % ", ".join(
            "%s (%s)" % (place_of(each), each["adopted_from"]) for each in findings_of(verdict)
            if each.get("adopted_from") in short)

    summary = verdict.get("summary")
    if isinstance(summary, str):
        if verdict.get("decision") == "escalate":
            # an escalation to a human posts the summary, not the body
            out, short = render(summary, own)
            verdict["summary"] = out + "\n\n" + note + uncredited(short)
        else:
            verdict["summary"] = own(summary)
    body = verdict.get("body")
    if not isinstance(body, str) or not body:
        return
    text, short = render(body, guarded)
    note += uncredited(short)
    before, heading, after = text.partition("\n### Findings")
    verdict["body"] = (before.rstrip("\n") + "\n\n" + note + "\n" + heading + after if heading
                       else text + "\n\n" + note)


# ── The command ──────────────────────────────────────────────────────────────

def main(argv: list) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("act", choices=("claims", "settle", "credit"))
    ap.add_argument("--results", required=True, type=pathlib.Path)
    ap.add_argument("--out", type=pathlib.Path)
    ap.add_argument("--verdict", type=pathlib.Path)
    ap.add_argument("--earlier", type=pathlib.Path)
    args = ap.parse_args(argv)
    if (args.out if args.act == "claims" else args.verdict) is None:
        ap.error("%s needs %s" % (args.act, "--out" if args.act == "claims" else "--verdict"))
    results = results_in(args.results)
    readers = completed(results)
    if args.act == "claims":
        if readers:
            reads = [{"reader": name, "findings": findings} for name, findings in readers.items()]
            args.out.write_text(json.dumps({"reads": reads}, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        return 0
    verdict = object_in(args.verdict)
    if verdict is None:
        print("handover: the verdict is not a JSON object", file=sys.stderr)
        return 1
    if args.act == "credit":
        credit(verdict, results)
    else:
        settle(verdict, readers, object_in(args.earlier) if args.earlier else None)
    text = json.dumps(verdict, indent=2) + "\n"     # whole before the file is opened
    args.verdict.write_text(text, encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
