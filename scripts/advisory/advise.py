#!/usr/bin/env python3
"""Ask the advisory readers about one PR, within a time and a cost limit (#3088, epic #3083, ADR-0026).

  advise.py --path single|deep --effort critical|elsewhere --rules FILE --diff FILE --out DIR
            [--day-left USD|unreadable] [--already-read FILE] [--config FILE]

Follows combsmith/software-factory, `harness/advise.py`, at commit edc4a4ad2ba203468f2a7d2d6407e542a8b6852b, without its
Controller hand-off, digests, Google lane and "reach" part. The records the comments below number are software-factory's.

It asks the readers `config/advisory-readers.json` gives the path, and writes into DIR, one directory a review:

  advice.<reader>.json   each reader's Result, as scripts/advisory/advice.py shapes it, asked or not
  cost.json              {path, effort, final, asks, cost_usd, readers: {name: {family, asks, cost_usd}}}

`cost.json` is written before the first request with every reader's first ask at its worst case and `final` false, again
before each ask about a later part, with that ask's worst case in it, and replaced at the end: a step killed in between
never shows less than may have been spent. At the end an ask of unknown cost counts at its worst case, and
one that cannot have been billed (never sent, or a rate limit that counted no token) counts nothing.

It exits 0 whatever a reader does: a reader not asked, or that did not answer, has a Result with the reason. Only a
command line it cannot read exits 2.

Parts (#3175). A prompt holds at the most `prompt_characters` UTF-8 bytes (a token is a byte at least, so this is what
makes the worst case one). A longer diff is split by advice.py, source and workflows first, and a reader is asked about
each part in turn. Its one Result holds the findings of the parts it read, the sums of their usage, and

  parts   {count, read, not_read}: how many parts there were, how many it read, and the paths it did not read whole,
          those no part could show included. Paths are the PR author's text.

A sum with a count or a cost not known in it is null. A Result with a part not read, or a path no part could show, is
`incomplete`, with the reason of the first such part or `too_large`, and keeps its findings. A part that fails loses only
itself; but after a key or an account that was refused, no more is asked.

Money. A part after the first is asked only where what is spent, the worst case of every ask in flight and its own are
together within the review's ceiling and what is left of the day's. Where only an ask in flight stands in the way, it is
waited for. An ask that has ended counts what it cost.

Skipped, before anything is sent: `no_key`; `too_large`, a diff that no split can fit; `budget`, a worst case over what
the readers before it in the config left of `ceiling_usd_per_review`; `not_called`, a fallback that was not needed.

Read before (#3240). --already-read is what scripts/advisory/last_reads.py printed: the readers that have read this PR, with
too little changed since. Such a reader is not asked, and nor is its fallback. Its Result says `already_read`, and `head_read`
is the head it read. A file that cannot be read names nobody.

The day (#3090). --day-left is what scripts/advisory/day_spend.py found left of the day's ceiling. Where the worst case
of all the readers to be asked is more than that, none is asked and every Result says `budget`; where it is no amount,
every Result says `budget_unreadable`. Left out, as in a run by hand, the day has no ceiling.

Fallback. A reader with `fallback_of` is asked only where that reader was not reached, ran out of time or was rate
limited at its second ask, and none of its asks can have been billed (record 2304). This is held for each part by
itself, once that reader has done with all of them.

Time. Each host family's readers are a lane, and the lanes run at once. A reader's turn ends where only the `share` of
each reader after it, its fallback too, is left of WHOLE, less CANCEL_WAIT for a background response's cancel and, where
a reader follows, DELETE_WAIT for its delete: each has a limit of its own, so slow polls cannot squeeze it. A part after
the first is asked only while as long as the reader's longest part took, and a LEAST-th of its `share`, is left. GRACE seconds
later the command stops waiting for any lane. A lane still running then is in a request that hung past its own limit,
such as a look-up of its host's name, and a cancel or delete to that host would most likely hang the same way: none is
sent. Its response is counted in `undeleted`, and priced at its worst case.

Keys. ADVISORY_AZURE_KEY and ADVISORY_BEDROCK_KEY, each given only to the transport of its own family's host. The log,
on stderr, has one line a reader, of codes and counts: never a key, a prompt or a vendor's words.
"""
from __future__ import annotations

import argparse
import json
import os
import pathlib
import sys
import threading
import time
from decimal import ROUND_CEILING, Decimal

sys.dont_write_bytecode = True  # leave no __pycache__ beside the scripts

import advice  # noqa: E402  (beside this file)
import transport  # noqa: E402

CONFIG = pathlib.Path(__file__).resolve().parents[2] / "config" / "advisory-readers.json"
KEYS = {"azure": "ADVISORY_AZURE_KEY", "bedrock": "ADVISORY_BEDROCK_KEY"}
WHOLE = 1440            # the seconds the lanes share, from the command's start
GRACE = 45              # the seconds past WHOLE a lane still asking is waited for: with WHOLE, under 25 minutes;
                        # more than the last reader's delete, which runs after its turn
POLL = 10               # seconds between two reads of a response still running
LONGEST_WAIT = 90       # the longest wait a rate limit may name and be waited for
DELETE_WAIT = 10        # the limit on a stored response's delete, kept from the turn before a later reader's
CANCEL_WAIT = 10        # the limit on a running response's cancel, kept from every background reader's turn
LEAST = 3               # a part after the first needs this fraction of the reader's share, one third, left of its turn
REFUSED = ("no_key", "no_credit")                               # the reasons that hold for every later ask too
ASKS = ("create", "chat")                                       # the acts that may be billed
RUNNING = ("queued", "in_progress")
ENDED = ("completed", "incomplete", "failed", "cancelled")      # a response in any other state may still run
MILLIONTH = Decimal("0.000001")


class Closed(Exception):
    """The command has stopped waiting: nothing more is sent."""


class Part:
    """One reader's read of one part of the diff."""

    def __init__(self, prompt: tuple, paths: set):
        self.prompt, self.paths = prompt, paths
        self.size = len("".join(prompt).encode("utf-8", "replace"))
        self.asks = self.unbilled = self.unreached = 0
        self.result = None      # once it has ended, asked or not

    def bought_nothing(self) -> bool:
        return self.asks == self.unbilled + self.unreached

    def calls_fallback(self) -> bool:
        reason = self.result["reason"] if self.result else None
        return self.bought_nothing() and (reason == "timed_out" or (reason == "transport" and self.unreached > 0)
                                          or (reason == "rate_limited" and self.asks > 1))

    def cost(self, worst: Decimal) -> Decimal:
        known = self.result["usage"]["cost_usd"] if self.result else None
        return Decimal(str(known)) if known is not None else Decimal(0) if self.bought_nothing() else worst


class Read:
    """One reader's read: its settings, and what came of it."""

    def __init__(self, name: str, reader: dict, env: dict):
        self.name, self.reader = name, reader
        self.family = transport.family(reader.get("host"))
        self.key = env.get(KEYS.get(self.family, "")) or ""
        self.first = reader.get("fallback_of")      # the reader this one stands in for
        self.skip = None                            # why it is not asked, once known
        self.before = None                          # the read that makes another needless: {head, changed}
        self.worst = Decimal(0)                     # the most one ask may cost, in USD
        self.held = Decimal(0)                      # what is kept for its ask in flight, or for its first one
        self.parts, self.left_out = [], {}          # what it is asked about, and the paths no part can show
        self.now = None                             # the part it is being asked about
        self.created = self.unstored = 0            # responses asked for, and those known not to be stored
        self.began = None                           # when its read began, on the command's clock
        self.last = self.http = self.raised = None  # for the log: the last ask or poll, its status, what raised
        self.result = None
        self.done = threading.Event()

    @property
    def asks(self) -> int:
        return sum(part.asks for part in self.parts)

    def cost(self) -> Decimal:
        return sum((part.cost(self.worst) for part in self.parts), Decimal(0))

    def committed(self) -> Decimal:
        """What its ended asks cost, and what is held for the next."""
        return self.held + sum((part.cost(self.worst) for part in self.parts if part.result), Decimal(0))

    def unasked(self, reason: str, asks: int = 0) -> dict:
        return advice.unasked(self.name, dict({"model": None}, **self.reader), reason, asks)

    def joined(self, reason: str, changed: set, seconds: float) -> dict:
        """The one Result of all its parts. `reason` is why one that has not ended has none."""
        if self.before:
            return dict(self.unasked("already_read"), head_read=self.before["head"])
        for part in self.parts:
            part.result = part.result or self.unasked(reason, part.asks)
        results = [part.result for part in self.parts] or [self.unasked(self.skip or reason)]
        unread = [part for part in self.parts if part.result["reason"] is not None]
        read = [part for part in self.parts if part.result["reason"] is None]
        # A fallback's part that was not its to read says less than one it was asked about.
        lost = [part.result for part in unread if part.result["reason"] != "not_called"] or [part.result for part in unread]
        result = dict((lost or results)[0])
        if read and (unread or self.left_out):
            result.update(status="incomplete", reason=result["reason"] or "too_large")

        def total(name: str):
            counts = [part.result["usage"][name] for part in self.parts if not part.bought_nothing()]
            return None if not counts or None in counts else sum(Decimal(str(count)) for count in counts)
        tokens, cost = [total(name) for name in ("input_tokens", "output_tokens")], total("cost_usd")
        malformed = {rule: sum(each["malformed"].get(rule, 0) for each in results) for rule in advice.RULES}
        missed = set(self.left_out).union(changed.difference(*(part.paths for part in read)), *(part.paths for part in unread))
        result.update(findings=[finding for each in results for finding in each["findings"]],
                      malformed={rule: count for rule, count in malformed.items() if count},
                      off_change=sum(each["off_change"] for each in results),
                      usage={"input_tokens": None if tokens[0] is None else int(tokens[0]),
                             "output_tokens": None if tokens[1] is None else int(tokens[1]),
                             "cost_usd": None if cost is None else float(cost), "seconds": seconds, "asks": self.asks},
                      parts={"count": len(self.parts), "read": len(read), "not_read": sorted(missed)})
        return result


# ── Before anything is sent ──────────────────────────────────────────────────

def worst_case(reader: dict) -> Decimal:
    """The most one ask can cost, in USD: a token a byte of the longest prompt, and the whole output cap."""
    price = {way: Decimal(str(usd)) for way, usd in reader["usd_per_million"].items()}
    return (reader["prompt_characters"] * price["input"] + reader["output_tokens"] * price["output"]) / 1000000


class Change:
    """The change the readers are asked about: `text`, its diff, or None where there is none to ask about."""

    def __init__(self, rules: str, diff: str):
        self.text, self.rules, self.paths, self.splits = None, None, set(), {}
        try:
            text = pathlib.Path(diff).read_bytes().decode("utf-8", "replace")
            try:
                self.rules = pathlib.Path(rules).read_bytes().decode("utf-8", "replace")
            except FileNotFoundError:       # rules may be absent
                pass
            advice.build_prompt(self.rules, "")     # raises where the instruction cannot be read
            self.paths, self.text = advice.changed_paths(text), text
        except Exception:
            pass

    def split(self, limit: int) -> tuple:
        """`(parts, left_out)` for a reader of this limit: a diff that fits as it is, a longer one in reading order."""
        if limit not in self.splits:
            _, parts, left_out = advice.split_prompt(self.rules, self.text, limit)
            if len(parts) != 1 or left_out:
                _, parts, left_out = advice.split_prompt(self.rules, advice.ordered(self.text), limit)
            self.splits[limit] = parts, left_out
        return self.splits[limit]


def refusal(read: Read, change: Change, first: Read, left: Decimal) -> str | None:
    """Why a reader is not asked, or None. `first` is the reader whose parts it is asked about, itself or the one it
    stands in for, and `left` what is left of the review's ceiling."""
    if change.text is not None:
        parts, read.left_out = change.split(first.reader["prompt_characters"])
        read.parts = [Part(*part) for part in parts]
    if not read.key or not read.key.isascii() or any(not c.isprintable() or c == " " for c in read.key):
        return "no_key"         # none, or one the transport would refuse
    if change.text is None:
        return "transport"
    if all(part.size > read.reader["prompt_characters"] for part in read.parts):
        return "too_large"      # also where there is no part
    read.worst = worst_case(read.reader)
    return None if read.worst <= left else "budget"


def choose(reads: dict, change: Change, ceiling: Decimal) -> None:
    """Gives each reader that is not to be asked its reason, in the config's order."""
    left = ceiling
    seen = set()
    for read in reads.values():
        first = reads.get(read.first, read)
        try:
            if read.before:
                read.skip = "already_read"
            elif first.before:      # its fallback is not needed, with a key or without one (#3240)
                read.skip = "not_called"
            else:
                read.skip = refusal(read, change, first, left)
        except Exception:       # an entry that cannot be read is that reader's loss alone
            read.skip = "transport"
        if read.skip is None and read.first is not None and (read.first not in reads or (read.first in seen and reads[read.first].skip)):
            read.skip = "not_called"    # certainly never called: it must not reserve budget for those after it
        seen.add(read.name)
        if read.skip is None:
            left -= read.worst
    for read in reads.values():
        if read.skip is None and read.first is not None and (read.first not in reads or reads[read.first].skip):
            read.skip = "not_called"


def stop_for_the_day(reads: dict, said: str | None) -> Decimal | None:
    """What is left of the day's ceiling, or None for no such limit. `said` is --day-left. Where the day stops the reads,
    every reader is given its reason."""
    asked = [read for read in reads.values() if read.skip is None]
    if said is None or not asked:
        return None
    limit = None
    try:
        limit = Decimal(said)
        if limit.is_nan():      # a NaN compares with nothing and raises nothing: refuse it here
            reason, limit = "budget_unreadable", None   # and it is no limit for `min` to meet
        else:
            reason = "budget" if sum(read.worst for read in asked) > limit else None
    except ArithmeticError:
        reason = "budget_unreadable"
    if reason is not None:
        for read in reads.values():
            if not (read.before or (read.first in reads and reads[read.first].before)):     # those need no read
                read.skip = reason
    return limit


def read_before(said: str | None) -> dict:
    """`{name: {head, changed}}` of the readers --already-read names."""
    try:
        readers = json.loads(pathlib.Path(said).read_text(encoding="utf-8"))["readers"] if said else {}
        return {name: {"head": str(read["head"]), "changed": float(read["changed"])} for name, read in readers.items()}
    except Exception:       # then they are asked
        log("advise: --already-read could not be read; it names no reader")
        return {}


# ── One reader ───────────────────────────────────────────────────────────────

def request_of(reader: dict, effort: str, prompt: tuple) -> dict:
    told, data = prompt
    level = reader["effort"][effort]
    if reader["api"] == "responses":
        return transport.create({"model": reader["deployment"], "instructions": told, "input": data,
                                 "max_output_tokens": reader["output_tokens"], "reasoning": {"effort": level},
                                 "background": True, "store": True})
    return transport.chat({"model": reader["deployment"],
                           "messages": [{"role": "system", "content": told}, {"role": "user", "content": data}],
                           "max_completion_tokens": reader["output_tokens"], "reasoning_effort": level})


def billed_nothing(answer: dict) -> bool:
    """Whether an answer is a 429 whose body was read and counts no token. Any other may have been billed."""
    body = answer.get("body")
    if answer.get("status") != 429 or not isinstance(body, dict):
        return False
    usage = body.get("usage", {})
    return isinstance(usage, dict) and all(type(count) is int and count == 0 for count in usage.values())


def wait_of(read: Read, answer: dict, left: float) -> int | None:
    """The seconds to wait before a second ask, or None for none: the first billed nothing and is a rate limit, not an
    empty account, that names a wait short enough to leave time for the ask."""
    if not billed_nothing(answer) or advice.read(read.name, read.reader, answer, set(), 1, 0)["reason"] != "rate_limited":
        return None
    said = answer["headers"].get("retry-after", "")
    seconds = int(said) if said.isascii() and said.isdigit() and len(said) < 4 else None
    return seconds if seconds is not None and seconds <= LONGEST_WAIT and seconds + POLL <= left else None


class Asker:
    """What the readers' lanes share: the money, the clock, the transport, and the one gate that closes them."""

    def __init__(self, effort: str, changed: set, reads: dict, limit: Decimal, record, live, clock, sleep):
        self.effort, self.changed, self.reads = effort, changed, reads
        self.limit, self.record = limit, record     # the most all asks may cost together, and what writes cost.json
        self.live, self.clock, self.sleep = live, clock, sleep
        self.gate, self.closed = threading.Condition(), False       # notified where an ask ends

    def reserve(self, read: Read, part: Part, late: float) -> str | None:
        """Holds the worst case of a reader's next ask, in cost.json before it is sent, or says why it is not asked.
        `late` is when it is too late to ask."""
        with self.gate:
            while True:
                if self.closed:
                    raise Closed
                if late - self.clock() < 0:
                    return "timed_out"
                if read.held:           # its first ask, held for since before the first request
                    break
                if sum((each.committed() for each in self.reads.values()), read.worst) <= self.limit:
                    read.held = read.worst
                    try:
                        self.record()
                    except OSError:     # a spend that cannot be recorded is not made
                        read.held = Decimal(0)
                        return "transport"
                    break
                if all(each.now is None for each in self.reads.values()):
                    return "budget"
                self.gate.wait(late - self.clock())
            read.now = part
        return None

    def end(self, read: Read, part: Part, result: dict) -> None:
        """Gives a part its result, and what was held for its ask back."""
        with self.gate:
            if self.closed:
                raise Closed
            part.result = result
            if read.now is part:
                read.now, read.held = None, Decimal(0)
                for each in self.reads.values():    # and what a fallback was promised, where no part calls it yet
                    if each.first == read.name and not any(its.calls_fallback() for its in read.parts):
                        each.held = Decimal(0)
                self.gate.notify_all()

    def send(self, read: Read, request: dict, seconds: int) -> dict:
        """Sends one request, and counts it before it goes, since one not answered may still be billed."""
        act, asked, part = request["act"], request["act"] in ASKS, read.now
        client = self.live(read.reader["host"], read.key, seconds)
        with self.gate:
            if self.closed:
                raise Closed
            part.asks += asked
            read.created += act == "create"
            if asked or act == "read":
                read.last, read.http = act, None
        try:
            answer = client.send(request)
        except transport.Unreached:
            part.unreached += asked
            read.unstored += act == "create"
            raise
        status = answer.get("status")
        if asked or act == "read":
            read.http = status if type(status) is int else None
        if asked and billed_nothing(answer):
            part.unbilled += 1
        if act == "create" and type(status) is int and 400 <= status < 500:     # a 5xx may have stored it
            read.unstored += 1
        return answer

    def ask(self, read: Read, turn: float) -> dict:
        """The last answer of one reader about one part: asked once, and once more after the wait a rate limit names; a
        background response is read until it has ended, cancelled if it has not, and deleted."""
        def limit() -> int:
            return min(read.reader["seconds"], max(1, int(turn - self.clock())))
        request = request_of(read.reader, self.effort, read.now.prompt)
        answer = self.send(read, request, limit())
        wait = wait_of(read, answer, turn - self.clock())
        if wait is not None:
            self.sleep(wait)
            if self.clock() + POLL <= turn:
                answer = self.send(read, request, limit())
        body = answer.get("body")
        if request["act"] != "create" or answer.get("status") != 200 or not isinstance(body, dict):
            return answer
        ident, state = body.get("id"), body.get("status")
        try:
            while state in RUNNING and self.clock() + POLL < turn:
                self.sleep(POLL)
                if turn - self.clock() < 1:     # the sleep ran long: what is left is kept for the cancel and delete
                    break
                state = None       # not known again until this read is answered whole
                answer = self.send(read, transport.read(ident), limit())
                body = answer.get("body")
                if answer.get("status") != 200 or not isinstance(body, dict):
                    break
                state = body.get("status")
        finally:
            if state not in ENDED:      # not left to run on and be billed
                self.tidy(read, transport.cancel, ident, CANCEL_WAIT)
            gone = self.tidy(read, transport.delete, ident, DELETE_WAIT)
            said = gone.get("body")
            if gone.get("status") == 200 and isinstance(said, dict) and said.get("deleted") is True \
                    and said.get("id") == ident:
                read.unstored += 1
        return answer

    def tidy(self, read: Read, act, ident, seconds: int) -> dict:
        """A cancel or a delete: one that fails is counted in the log and changes no Result."""
        try:
            return self.send(read, act(ident), seconds)
        except Exception:
            return {}

    def read(self, read: Read, first: Read | None, turn: float) -> None:
        """Gives each part of one reader its result. `first` is the reader it stands in for, waited for until its turn
        ends."""
        read.began = self.clock()
        reason, longest = read.skip, None
        if reason is None and first is not None:
            if first.done.wait(max(0.0, turn - self.clock())):
                for part, its in zip(read.parts, first.parts):
                    if not its.calls_fallback():
                        self.end(read, part, read.unasked("not_called"))
            else:
                reason = "timed_out"
        for part in read.parts:
            if part.result is not None:
                continue
            if reason is None and part.size > read.reader["prompt_characters"]:
                self.end(read, part, read.unasked("too_large"))
                continue
            if reason is None:      # with less than a second left, a first ask would run past the turn
                enough = 1 if longest is None else max(longest, read.reader["share"] / LEAST)
                reason = self.reserve(read, part, turn - enough)
            if reason is not None:
                self.end(read, part, read.unasked(reason))
                continue
            began = self.clock()
            try:
                result = advice.read(read.name, read.reader, self.ask(read, turn), self.changed, part.asks, 0)
            except Exception as err:    # whatever one part's read raises is that part's result, and no other's
                read.raised, result = err, read.unasked("transport", part.asks)
            self.end(read, part, result)
            longest = max(longest or 0, self.clock() - began)
            if result["reason"] in REFUSED:
                reason = result["reason"]


# ── All of them ──────────────────────────────────────────────────────────────

def _lane(asker: Asker, members: list, reads: dict, until: float, out: pathlib.Path) -> None:
    """Reads the members of one host family in turn, each leaving the share of those after it and of its fallback."""
    for n, read in enumerate(members):
        try:
            firsts = {each.name for each in members[n:]}
            later = [each for each in reads.values() if each.skip is None and (each in members[n + 1:] or each.first in firsts)]
            turn = until - sum(each.reader["share"] for each in later)
            if read.reader["api"] == "responses":
                turn -= CANCEL_WAIT + (DELETE_WAIT if later else 0)
            asker.read(read, reads.get(read.first), turn)
        except Exception as err:    # whatever one reader's read raises is that reader's loss, and no other's
            read.raised = err
        with asker.gate:
            if asker.closed:
                return
            finish(asker, read, "transport", out)
            asker.gate.notify_all()


def finish(asker: Asker, read: Read, reason: str, out: pathlib.Path) -> None:
    """Writes a reader's Result and its line in the log, and lets its fallback go on. `reason` is why a part that has not
    ended has no answer. The caller holds the gate."""
    try:
        read.result = read.joined(reason, asker.changed, 0 if read.began is None else round(asker.clock() - read.began, 1))
        write(out / ("advice.%s.json" % read.name), read.result)
    except Exception as err:        # one not written is that reader's loss alone
        read.raised = read.raised or err
    finally:
        read.now, read.held = None, Decimal(0)
        read.done.set()
        log(line_of(read))


def line_of(read: Read) -> str:
    """One reader's line in the log: codes and counts alone."""
    result = read.result or {"status": "failed", "reason": "transport", "findings": [], "off_change": 0, "usage": {}}
    usage = result["usage"]
    words = ["advise: " + read.name, "status=" + result["status"], "reason=" + (result["reason"] or "none"),
             "findings=%d" % len(result["findings"]), "off_change=%d" % result["off_change"], "asks=%d" % read.asks]
    if read.before:
        words += ["head=" + read.before["head"], "changed=%.1f%%" % (read.before["changed"] * 100)]
    if result.get("fault"):
        words.insert(3, "fault=" + result["fault"])
    parts = result.get("parts", {"count": 0, "read": 0, "not_read": []})
    if parts["count"] > 1 or (parts["read"] and parts["not_read"]):
        words += ["parts=%d" % parts["count"], "parts_read=%d" % parts["read"], "files_not_read=%d" % len(parts["not_read"])]
    words += ["malformed_%s=%d" % counted for counted in result.get("malformed", {}).items()]
    words += ["%s=%d" % (name, usage[name]) for name in ("input_tokens", "output_tokens") if usage.get(name) is not None]
    words += ["seconds=%.1f" % usage.get("seconds", 0), "cost=$%.2f" % read.cost()]
    if read.created:
        words.append("undeleted=%d" % (read.created - read.unstored))
    if read.last:
        words.append("act=" + read.last)
    if read.http is not None:
        words.append("http=%d" % read.http)
    err = read.raised
    if err is not None:
        kind = "Unreached" if isinstance(err, transport.Unreached) else "Unanswered" if isinstance(err, transport.Unanswered) \
            else type(err).__name__ if type(err).__module__ == "builtins" else "other"
        words.append("raised=" + kind)
        if kind == "Unanswered":
            words.append("why=" + (err.why if err.why in transport.WHYS else "unnamed"))
    return " ".join(words)


def log(line: str) -> None:
    try:
        print(line, file=sys.stderr, flush=True)
    except (OSError, ValueError):       # a stderr that cannot be written loses no Result
        pass


def write(path: pathlib.Path, document: dict) -> None:
    """The file whole, or as it was."""
    beside = path.with_name(path.name + ".new")
    beside.write_text(json.dumps(document, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    os.replace(beside, path)


def cost_of(args, reads: dict, final: bool) -> dict:
    """`cost.json`: what each reader's ended asks cost and the worst case of those held for, and at the end what each cost."""
    def usd(value: Decimal) -> float:
        return float(value.quantize(MILLIONTH, ROUND_CEILING))      # up, so that a billed read is never 0
    costs = {name: read.cost() if final else read.committed() for name, read in reads.items()}
    return {"path": args.path, "effort": args.effort, "final": final, "asks": sum(read.asks for read in reads.values()),
            "cost_usd": usd(sum(costs.values(), Decimal(0))),
            "readers": {name: {"family": read.family, "asks": read.asks, "cost_usd": usd(costs[name])}
                        for name, read in reads.items()}}


def job(args, env: dict, live, clock, sleep) -> None:
    until, ends = clock() + WHOLE, time.monotonic() + WHOLE + GRACE
    config = json.loads(pathlib.Path(args.config).read_text(encoding="utf-8"))
    reads = {name: Read(name, reader, env) for name, reader in config["readers"].items() if args.path in reader["paths"]}
    for name, before in read_before(args.already_read).items():
        if name in reads:
            reads[name].before = before
    change = Change(args.rules, args.diff)
    if change.text is None:
        log("advise: the diff, the rules or the instruction could not be read; no reader is asked")
    ceiling = Decimal(str(config["ceiling_usd_per_review"]))
    choose(reads, change, ceiling)
    day = stop_for_the_day(reads, args.day_left)
    for read in reads.values():
        read.held = read.worst if read.skip is None else Decimal(0)
    out = pathlib.Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    try:
        write(out / "cost.json", cost_of(args, reads, False))
    except OSError:         # a spend that cannot be recorded is not made
        for read in reads.values():
            read.skip, read.held = "transport", Decimal(0)
        log("advise: cost.json could not be written; no reader is asked")

    asker = Asker(args.effort, change.paths, reads, ceiling if day is None else min(ceiling, day),
                  lambda: write(out / "cost.json", cost_of(args, reads, False)), live, clock, sleep)
    lanes = {}
    for read in sorted(reads.values(), key=lambda each: each.first is not None):    # a fallback after its lane's own
        lanes.setdefault(read.family, []).append(read)
    # Daemons, so that one still in a look-up when the command ends holds up no exit.
    threads = [threading.Thread(target=_lane, args=(asker, members, reads, until, out), name="lane-" + family, daemon=True)
               for family, members in lanes.items()]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join(max(0.0, ends - time.monotonic()))
    with asker.gate:
        asker.closed = True     # from here a lane left behind sends, writes and logs nothing
        for read in reads.values():
            if read.result is None:
                finish(asker, read, read.skip or "timed_out", out)
        write(out / "cost.json", cost_of(args, reads, True))


def main(argv: list, env: dict, live=transport.Live, clock=time.monotonic, sleep=time.sleep) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--path", required=True, choices=("single", "deep"))
    ap.add_argument("--effort", required=True, choices=("critical", "elsewhere"))
    ap.add_argument("--rules", required=True, help="the base branch's rules; may be absent or empty")
    ap.add_argument("--diff", required=True, help="the PR's unified diff")
    ap.add_argument("--out", required=True, help="the directory the Results and cost.json are written into")
    ap.add_argument("--day-left", help="the USD left of the day's ceiling, or `unreadable`; left out, no ceiling")
    ap.add_argument("--already-read", help="what last_reads.py printed; left out, every reader is asked")
    ap.add_argument("--config", default=CONFIG)
    args = ap.parse_args(argv)
    try:
        job(args, env, live, clock, sleep)
    except Exception as err:    # the review goes on without the readers; an error's own words may quote a file
        log("advise: stopped by %s" % type(err).__name__)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], dict(os.environ)))
