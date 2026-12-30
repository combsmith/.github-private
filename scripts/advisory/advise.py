#!/usr/bin/env python3
"""Ask the advisory readers about one PR, within a time and a cost limit (#3088, epic #3083, ADR-0026).

  advise.py --path single|deep --effort critical|elsewhere --rules FILE --diff FILE --out DIR
            [--day-left USD|unreadable] [--config FILE]

Follows combsmith/software-factory, `harness/advise.py`, at commit edc4a4ad2ba203468f2a7d2d6407e542a8b6852b, without its
Controller hand-off, digests, Google lane and "reach" part. The records the comments below number are software-factory's.

It asks the readers `config/advisory-readers.json` gives the path, and writes into DIR, one directory a review:

  advice.<reader>.json   each reader's Result, as scripts/advisory/advice.py shapes it, asked or not
  cost.json              {path, effort, final, asks, cost_usd, readers: {name: {family, asks, cost_usd}}}

`cost.json` is written before the first request with every ask at its worst case and `final` false, and replaced at the
end, so a step killed in between never reads as free. At the end an ask of unknown cost counts at its worst case, and
one that cannot have been billed (never sent, or a rate limit that counted no token) counts nothing.

It exits 0 whatever a reader does: a reader not asked, or that did not answer, has a Result with the reason. Only a
command line it cannot read exits 2.

Skipped, before anything is sent: `no_key`; `too_large`, a prompt of more than `prompt_characters` UTF-8 bytes (a token
is a byte at least, so this is what makes the worst case one); `budget`, a worst case over what the readers before it
in the config left of `ceiling_usd_per_review`; `not_called`, a fallback that was not needed.

The day (#3090). --day-left is what scripts/advisory/day_spend.py found left of the day's ceiling. Where the worst case
of all the readers to be asked is more than that, none is asked and every Result says `budget`; where it is no amount,
every Result says `budget_unreadable`. Left out, as in a run by hand, the day has no ceiling.

Fallback. A reader with `fallback_of` is asked only where that reader was not reached, ran out of time or was rate
limited at its second ask, and none of its asks can have been billed (record 2304).

Time. Each host family's readers are a lane, and the lanes run at once. A reader's turn ends where only the `share` of
each reader after it, its fallback too, is left of WHOLE, less CANCEL_WAIT for a background response's cancel and, where
a reader follows, DELETE_WAIT for its delete: each has a limit of its own, so slow polls cannot squeeze it. GRACE seconds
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
ASKS = ("create", "chat")                                       # the acts that may be billed
RUNNING = ("queued", "in_progress")
ENDED = ("completed", "incomplete", "failed", "cancelled")      # a response in any other state may still run
MILLIONTH = Decimal("0.000001")


class Closed(Exception):
    """The command has stopped waiting: nothing more is sent."""


class Read:
    """One reader's read: its settings, and what came of it."""

    def __init__(self, name: str, reader: dict, env: dict):
        self.name, self.reader = name, reader
        self.family = transport.family(reader.get("host"))
        self.key = env.get(KEYS.get(self.family, "")) or ""
        self.first = reader.get("fallback_of")      # the reader this one stands in for
        self.skip = None                            # why it is not asked, once known
        self.worst = Decimal(0)                     # the most its ask may cost, in USD
        self.asks = self.unbilled = self.unreached = 0
        self.created = self.unstored = 0            # responses asked for, and those known not to be stored
        self.began = None                           # when its read began, on the command's clock
        self.last = self.http = self.raised = None  # for the log: the last ask or poll, its status, what raised
        self.result = None
        self.done = threading.Event()

    def bought_nothing(self) -> bool:
        return self.asks == self.unbilled + self.unreached

    def calls_fallback(self) -> bool:
        reason = self.result["reason"] if self.result else None
        return self.bought_nothing() and (reason == "timed_out" or (reason == "transport" and self.unreached > 0)
                                          or (reason == "rate_limited" and self.asks > 1))

    def cost(self) -> Decimal:
        known = self.result["usage"]["cost_usd"] if self.result else None
        return Decimal(str(known)) if known is not None else Decimal(0) if self.bought_nothing() else self.worst


# ── Before anything is sent ──────────────────────────────────────────────────

def worst_case(reader: dict) -> Decimal:
    """The most one ask can cost, in USD: a token a byte of the longest prompt, and the whole output cap."""
    price = {way: Decimal(str(usd)) for way, usd in reader["usd_per_million"].items()}
    return (reader["prompt_characters"] * price["input"] + reader["output_tokens"] * price["output"]) / 1000000


def refusal(read: Read, prompt: tuple | None, left: Decimal) -> str | None:
    """Why a reader is not asked, or None. `left` is what is left of the review's ceiling."""
    if not read.key or not read.key.isascii() or any(not c.isprintable() or c == " " for c in read.key):
        return "no_key"         # none, or one the transport would refuse
    if prompt is None:
        return "transport"
    if len("".join(prompt).encode("utf-8", "replace")) > read.reader["prompt_characters"]:
        return "too_large"
    read.worst = worst_case(read.reader)
    return None if read.worst <= left else "budget"


def choose(reads: dict, prompt: tuple | None, ceiling: Decimal) -> None:
    """Gives each reader that is not to be asked its reason, in the config's order."""
    left = ceiling
    seen = set()
    for read in reads.values():
        try:
            read.skip = refusal(read, prompt, left)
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


def stop_for_the_day(reads: dict, said: str | None) -> None:
    """Gives every reader the day's reason, where the day stops the reads. `said` is --day-left."""
    asked = [read for read in reads.values() if read.skip is None]
    if said is None or not asked:
        return
    try:
        limit = Decimal(said)
        if limit.is_nan():      # a NaN compares with nothing and raises nothing: refuse it here
            reason = "budget_unreadable"
        else:
            reason = "budget" if sum(read.worst for read in asked) > limit else None
    except ArithmeticError:
        reason = "budget_unreadable"
    if reason is not None:
        for read in reads.values():
            read.skip = reason


def prompt_of(rules: str, diff: str) -> tuple:
    """`(prompt, changed paths)`, or `(None, empty)` where there is no diff to ask about. Rules may be absent."""
    try:
        said = pathlib.Path(diff).read_bytes().decode("utf-8", "replace")
        try:
            base = pathlib.Path(rules).read_bytes().decode("utf-8", "replace")
        except FileNotFoundError:
            base = None
        return advice.build_prompt(base, said), advice.changed_paths(said)
    except Exception:
        return None, set()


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
    """What the readers' lanes share: the prompt, the clock, the transport, and the one gate that closes them."""

    def __init__(self, effort: str, prompt, changed: set, live, clock, sleep):
        self.effort, self.prompt, self.changed = effort, prompt, changed
        self.live, self.clock, self.sleep = live, clock, sleep
        self.gate, self.closed = threading.Lock(), False

    def send(self, read: Read, request: dict, seconds: int) -> dict:
        """Sends one request, and counts it before it goes, since one not answered may still be billed."""
        act, asked = request["act"], request["act"] in ASKS
        client = self.live(read.reader["host"], read.key, seconds)
        with self.gate:
            if self.closed:
                raise Closed
            read.asks += asked
            read.created += act == "create"
            if asked or act == "read":
                read.last, read.http = act, None
        try:
            answer = client.send(request)
        except transport.Unreached:
            read.unreached += asked
            read.unstored += act == "create"
            raise
        status = answer.get("status")
        if asked or act == "read":
            read.http = status if type(status) is int else None
        if asked and billed_nothing(answer):
            read.unbilled += 1
        if act == "create" and type(status) is int and 400 <= status < 500:     # a 5xx may have stored it
            read.unstored += 1
        return answer

    def ask(self, read: Read, turn: float) -> dict:
        """The last answer of one reader: asked once, and once more after the wait a rate limit names; a background
        response is read until it has ended, cancelled if it has not, and deleted."""
        def limit() -> int:
            return min(read.reader["seconds"], max(1, int(turn - self.clock())))
        request = request_of(read.reader, self.effort, self.prompt)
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

    def read(self, read: Read, first: Read | None, turn: float) -> dict:
        """One reader's Result. `first` is the reader it stands in for, waited for until its turn ends."""
        began = read.began = self.clock()

        def unasked(reason: str) -> dict:
            return advice.unasked(read.name, read.reader, reason, read.asks, round(self.clock() - began, 1))
        try:
            if read.skip is not None:
                return unasked(read.skip)
            if first is not None:
                if not first.done.wait(max(0.0, turn - self.clock())):
                    return unasked("timed_out")
                if not first.calls_fallback():
                    return unasked("not_called")
            if turn - self.clock() < 1:
                return unasked("timed_out")     # its turn is spent: an ask would run past it
            answer = self.ask(read, turn)
            return advice.read(read.name, read.reader, answer, self.changed, read.asks, round(self.clock() - began, 1))
        except Exception as err:    # whatever one reader's read raises is that reader's Result, and no other's
            read.raised = err
            return unasked("transport")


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
            result = asker.read(read, reads.get(read.first), turn)
        except Exception as err:
            read.raised, result = err, None
        with asker.gate:
            if asker.closed:
                return
            finish(read, result, out)


def finish(read: Read, result: dict | None, out: pathlib.Path, reason: str = "transport", seconds: float = 0) -> None:
    """Writes a reader's Result and its line in the log, and lets its fallback go on."""
    try:
        read.result = result or advice.unasked(read.name, dict({"model": None}, **read.reader), reason, read.asks, seconds)
        write(out / ("advice.%s.json" % read.name), read.result)
    except Exception as err:        # one not written is that reader's loss alone
        read.raised = read.raised or err
    finally:
        read.done.set()
        log(line_of(read))


def line_of(read: Read) -> str:
    """One reader's line in the log: codes and counts alone."""
    result = read.result or {"status": "failed", "reason": "transport", "findings": [], "off_change": 0, "usage": {}}
    usage = result["usage"]
    words = ["advise: " + read.name, "status=" + result["status"], "reason=" + (result["reason"] or "none"),
             "findings=%d" % len(result["findings"]), "off_change=%d" % result["off_change"], "asks=%d" % read.asks]
    if result.get("fault"):
        words.insert(3, "fault=" + result["fault"])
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
    """`cost.json`: before the first request each reader to be asked at its worst case, at the end what each cost."""
    def usd(value: Decimal) -> float:
        return float(value.quantize(MILLIONTH, ROUND_CEILING))      # up, so that a billed read is never 0
    costs = {name: read.cost() if final else read.worst if read.skip is None else Decimal(0) for name, read in reads.items()}
    return {"path": args.path, "effort": args.effort, "final": final, "asks": sum(read.asks for read in reads.values()),
            "cost_usd": usd(sum(costs.values(), Decimal(0))),
            "readers": {name: {"family": read.family, "asks": read.asks, "cost_usd": usd(costs[name])}
                        for name, read in reads.items()}}


def job(args, env: dict, live, clock, sleep) -> None:
    until, ends = clock() + WHOLE, time.monotonic() + WHOLE + GRACE
    config = json.loads(pathlib.Path(args.config).read_text(encoding="utf-8"))
    reads = {name: Read(name, reader, env) for name, reader in config["readers"].items() if args.path in reader["paths"]}
    prompt, changed = prompt_of(args.rules, args.diff)
    if prompt is None:
        log("advise: the diff, the rules or the instruction could not be read; no reader is asked")
    choose(reads, prompt, Decimal(str(config["ceiling_usd_per_review"])))
    stop_for_the_day(reads, args.day_left)
    out = pathlib.Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    try:
        write(out / "cost.json", cost_of(args, reads, False))
    except OSError:         # a spend that cannot be recorded is not made
        for read in reads.values():
            read.skip = "transport"
        log("advise: cost.json could not be written; no reader is asked")

    asker = Asker(args.effort, prompt, changed, live, clock, sleep)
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
                finish(read, None, out, read.skip or "timed_out",
                       0 if read.began is None else round(clock() - read.began, 1))
        write(out / "cost.json", cost_of(args, reads, True))


def main(argv: list, env: dict, live=transport.Live, clock=time.monotonic, sleep=time.sleep) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--path", required=True, choices=("single", "deep"))
    ap.add_argument("--effort", required=True, choices=("critical", "elsewhere"))
    ap.add_argument("--rules", required=True, help="the base branch's rules; may be absent or empty")
    ap.add_argument("--diff", required=True, help="the PR's unified diff")
    ap.add_argument("--out", required=True, help="the directory the Results and cost.json are written into")
    ap.add_argument("--day-left", help="the USD left of the day's ceiling, or `unreadable`; left out, no ceiling")
    ap.add_argument("--config", default=CONFIG)
    args = ap.parse_args(argv)
    try:
        job(args, env, live, clock, sleep)
    except Exception as err:    # the review goes on without the readers; an error's own words may quote a file
        log("advise: stopped by %s" % type(err).__name__)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:], dict(os.environ)))
