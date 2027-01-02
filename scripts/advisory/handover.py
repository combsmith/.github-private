#!/usr/bin/env python3
"""Hand the advisory reads to the review model, and credit what it adopts (#3093, epic #3083, ADR-0026).

  handover.py claims --results DIR --out FILE
  handover.py settle --results DIR --verdict FILE [--earlier FILE]
  handover.py credit --results DIR --verdict FILE

DIR holds one review's Results, as scripts/advisory/advise.py wrote them. It may be missing: then nobody read.

claims  writes the findings of the reads that completed, or were partial, into FILE, as JSON. With none it writes no
        file. Beside a partial read's findings stands `partial`: {parts, parts_read, not_read, more_not_read}, the last
        two a bounded list of the paths it did not read whole and the count of those the list leaves out (#3183).
        Control, bidirectional and zero-width characters are removed; a line break or a tab becomes a space.
        A finding holds what FIELDS names. A Result from before #3202 has a `severity`, left out since the review model
        rates a finding (#3201), and no `effect` or `condition`.
settle  removes from a tier's verdict each `adopted_from` that names no reader of this change. With --earlier, a
        finding that lost its `adopted_from` between the two tiers gets it back, where file, line and category name
        one finding in each.
credit  makes the verdict ready to post. It settles it, turns each {{first-raised-by:NAME}} the review model wrote
        into a credit or, with no finding adopted from NAME, into nothing. It removes a reader's title or sentence
        copied as it stands (see copied()), and adds the line that says who read the change. An adopted finding the
        text does not credit is named under that line. For an escalation, `first_raised` records that naming, for
        scripts/lib/escalation-findings.sh to shorten it by what the comment's list credits (#3224).

A reader's name counts only if the config holds it and its read completed or was partial: another reader raised nothing.
A read is partial where its Result is `incomplete` and its `parts` say that one was read. A Result from before #3175 has
no `parts`, and is a whole read or none.

What a reader wrote comes from the PR author's diff at one remove (ADR-0026, rule 12), and a verdict is a model's text.
So what this file adds to a post is its own words, the config's names, and the codes advice.py defines.
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import shutil
import sys
import tempfile
import unicodedata

sys.dont_write_bytecode = True  # leave no __pycache__ beside the scripts

import advice  # noqa: E402  (beside this file)

CONFIG = pathlib.Path(__file__).resolve().parents[2] / "config" / "advisory-readers.json"
FIELDS = ("category", "file", "line", "title", "message", "effect", "condition")
CREDIT = re.compile(r"[ \t]*\{\{first-raised-by:([^{}]*)\}\}")
MARKER = re.compile(r"\s*<!-- pr-review-agent v1 [^>]*-->")
# Not inside a longer word: `checkout@v4` names nobody. An underscore before the @ is part of a word only if a letter or
# digit is before it: `_@name_` is an emphasised mention.
OUTSIDE = r"(?<![^\W_])(?<![^\W_]_)"
MENTION = re.compile(OUTSIDE + r"(?<![/.@-])@[A-Za-z0-9]")
REMOVED = "(an advisory reader's words, removed)"
# A shorter text is also what a reviewer would write unprompted. One that mentions somebody always counts.
LEAST_TEXT = 40
# The paths a partial read's note names at the most, and the characters of each.
MOST_PATHS = 50
LONGEST_PATH = 200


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

    def needless(name: str) -> bool:
        """Whether it is the fallback of a reader that read the PR before: the two are one reader (#3240)."""
        return bool(found[name]) and found[name].get("reason") == "not_called" \
            and head_read(found.get(names[name].get("fallback_of"))) is not None
    costs = (object_in(folder / "cost.json") or {}).get("readers")
    found = {name: object_in(folder / ("advice.%s.json" % name)) for name in names}
    return {name: result for name, result in found.items()
            if (result is not None or (isinstance(costs, dict) and name in costs)) and not needless(name)}


def head_read(result: dict | None) -> str | None:
    """The head a reader not asked again read before (#3240), or None for any other Result."""
    head = result.get("head_read") if result is not None and result.get("reason") == "already_read" else None
    return head if isinstance(head, str) and re.fullmatch("[0-9a-f]{40}", head) else None


def partial(result: dict | None) -> dict | None:
    """A partial read's `parts`, or None for a whole read, for none, and for parts of another shape."""
    parts = result.get("parts") if result is not None and result.get("status") == "incomplete" else None
    if not isinstance(parts, dict) or not isinstance(parts.get("not_read"), list):
        return None
    count, read = parts.get("count"), parts.get("read")
    return parts if type(count) is int and type(read) is int and 1 <= read <= count else None


def note_of(parts: dict) -> dict:
    """What the review model is told of a partial read. The paths are the PR author's text: cleaned, and bounded."""
    paths = [cleaned(path) for path in parts["not_read"] if isinstance(path, str)]
    named = [path if len(path) <= LONGEST_PATH else path[:LONGEST_PATH] + "\u2026" for path in paths[:MOST_PATHS]]
    return {"parts": parts["count"], "parts_read": parts["read"], "not_read": named,
            "more_not_read": len(parts["not_read"]) - len(named)}


def given(results: dict) -> dict:
    """`{name: findings}` of the reads that completed or were partial, their texts cleaned."""
    return {name: [{field: cleaned(said[field]) for field in FIELDS if field in said}
                   for said in result.get("findings") or [] if isinstance(said, dict)]
            for name, result in results.items()
            if result is not None and (result.get("status") == "completed" or partial(result))}


def line_of(results: dict, readers: dict) -> str:
    """The one line that says who read the change, who read a part of it or read it before, and why each other reader did
    not."""
    if not results:
        return "_Advisory reads: none was made for this change._"
    whole_reads, in_part, before, missed = [], [], [], []
    for name, result in results.items():
        parts = partial(result)
        if parts:
            count, files = parts["count"], len(parts["not_read"])
            in_part.append("%s (%d of %d part%s, %d file%s not read whole)"
                           % (name, parts["read"], count, "" if count == 1 else "s", files, "" if files == 1 else "s"))
        elif name in readers:
            whole_reads.append(name)
        elif head_read(result):
            before.append("%s (at `%s`)" % (name, head_read(result)[:10]))
        else:
            reason = "no_result" if result is None else result.get("reason")
            missed.append("%s (%s)" % (name, reason if reason in advice.REASONS + ("no_result",) else "unknown"))
    said = "%s read %sthis change." % (", ".join(whole_reads) or "no reader", "all of " if in_part and not whole_reads else "")
    told = ["Read in part: %s." % ", ".join(in_part)] if in_part else []
    if before:
        told.append("Read before, and not again since too little has changed: %s." % ", ".join(before))
    if missed:
        told.append("Not read: %s." % ", ".join(missed))
    # "no reader read this change" would be untrue where one read it before.
    return "_Advisory reads: %s_" % " ".join(([said] if whole_reads or in_part or not before else []) + told)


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


def whole(text: str, cut: bool = False) -> str:
    """A pattern for the text as it stands, however its words are spaced, that never starts or ends inside a word.

    A text that was cut short (`cut`) may end inside a word, which the review finishes: no guard at its end.
    """
    before = OUTSIDE + ("(?<!/)" if text[0] == "@" else "") if re.match(r"[\w@]", text) else ""
    after = r"(?![^\W_]|[_-]+[^\W_])" if not cut and re.search(r"\w$", text) else ""
    return before + r"\s+".join(map(re.escape, text.split())) + after


def copied(readers: dict) -> re.Pattern | None:
    """What matches a reader's title, or a sentence of any of its texts, that a review must not repeat.

    That is prose of LEAST_TEXT characters or more, or a text of any length that mentions somebody. A single word is
    not prose: it names a path, a variable or a function, which the review may name too.
    """
    texts, stems = set(), set()
    for findings in readers.values():
        for said in findings:
            for field in ("title",) + advice.TEXTS:
                if not isinstance(said.get(field), str):
                    continue
                text = " ".join(said[field].split())
                parts = re.split(r"(?<=[.!?])\s+", text)
                texts.update(parts + [text] if field == "title" else parts)
    # A text cut short ends in an ellipsis (see advice.py): the review repeats it without that, or finishes its word.
    stems = {text[:-1].rstrip() for text in texts if text.endswith("\u2026")} - {""}
    keep = lambda text: MENTION.search(text) or (len(text) >= LEAST_TEXT and " " in text)
    texts, stems = {text for text in texts if keep(text)}, {text for text in stems if keep(text)} - texts
    if not texts and not stems:
        return None
    every = [(text, False) for text in texts] + [(text, True) for text in stems]
    return re.compile("|".join(whole(text, cut) for text, cut in sorted(every, key=lambda each: (-len(each[0]), each[0]))))


def place_of(finding: dict) -> str:
    """Where a finding is, as text that cannot leave its code span."""
    named = finding.get("file") or finding.get("category") or "a finding"
    where = "%s:%s" % (named, finding["line"]) if finding.get("file") and finding.get("line") else str(named)
    return "`%s`" % " ".join(cleaned(where).replace("`", "").split())[:200]


def credit(verdict: dict, results: dict) -> None:
    readers = given(results)
    settle(verdict, readers)
    verdict.pop("first_raised", None)   # this file's own to write
    words = copied(readers)
    adopted = [each["adopted_from"] for each in findings_of(verdict) if "adopted_from" in each]
    credited: list = []
    skip: set = set()

    def named(found) -> str:
        name = found.group(1).strip()
        if name not in adopted or name in skip:
            return ""
        credited.append(name)
        return " _(first raised by the advisory reader %s)_" % name

    def own(text: str) -> str:
        return CREDIT.sub(named, words.sub(REMOVED, text) if words else text)

    def guarded(text: str) -> str:
        # The review's own marker is not a reader's to remove, wherever it stands: without it an approval is refused.
        out, end = "", 0
        for marker in MARKER.finditer(text):
            out += own(text[end:marker.start()]) + marker.group(0)
            end = marker.end()
        return out + own(text[end:])

    # A marker in a finding's fields must not count: .body and .summary do not show them, and the list
    # in an escalation's comment takes its credits from adopted_from (#3224).
    for each in findings_of(verdict):
        for field in ("title", "message", "description"):
            if isinstance(each.get(field), str):
                each[field] = own(each[field])
    if isinstance(verdict.get("findings"), list):
        verdict["findings"] = [own(each) if isinstance(each, str) else each for each in verdict["findings"]]
    credited.clear()
    note = line_of(results, readers)

    def render(text: str, step) -> tuple:
        """The text, and the readers with an adopted finding it does not credit one by one."""
        skip.clear()
        credited.clear()
        out = step(text)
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
            # an escalation to a human posts the summary and a list of the findings, not the body
            out, short = render(summary, own)
            line = uncredited(short)
            verdict["summary"] = out + "\n\n" + note + line
            if line:
                # post-pr-review.sh lists the findings, and takes from the line those its list credits (#3224)
                verdict["first_raised"] = {"line": line.strip(), "findings": [
                    {"index": index, "text": "%s (%s)" % (place_of(each), each["adopted_from"])}
                    for index, each in enumerate(verdict["findings"])
                    if isinstance(each, dict) and each.get("adopted_from") in short]}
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

def replace(path: pathlib.Path, text: str) -> None:
    """Write the file whole or leave it as it was."""
    handle, name = tempfile.mkstemp(dir=path.parent, prefix=".handover.")
    try:
        with open(handle, "w", encoding="utf-8") as out:
            out.write(text)
        shutil.copymode(path, name)     # mkstemp's own mode shuts the model's user out
        os.replace(name, path)
    except BaseException:
        os.unlink(name)
        raise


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
    readers = given(results)
    if args.act == "claims":
        if readers:
            reads = []
            for name, findings in readers.items():
                parts = partial(results[name])
                reads.append({"reader": name, **({"partial": note_of(parts)} if parts else {}), "findings": findings})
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
    try:
        replace(args.verdict, json.dumps(verdict, indent=2) + "\n")
    except OSError as error:
        print("handover: the verdict could not be written: %s" % error.strerror, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
