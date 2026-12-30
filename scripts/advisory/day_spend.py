#!/usr/bin/env python3
"""What is left of the day's ceiling for advisory reads (#3090, epic #3083, ADR-0026 rule 8).

  day_spend.py --repo OWNER/NAME --reads DIR [--ceiling USD] [--config FILE]

Prints one word for `advise.py --day-left`: the dollars left of the ceiling, 0 or less where it is spent, or
`unreadable`. It fails closed: whatever it cannot read in full is `unreadable`, and then no reader is asked.

The ceiling is `ceiling_usd_per_day` of `config/advisory-readers.json`, or --ceiling, the repository variable
PR_REVIEW_ADVISORY_DAY_USD, where that is not empty: a plain decimal number from 0 to 500.

The spend is every `cost.json` in the `advisory-reads` artifacts created in the repository since 00:00 UTC, and in DIR,
where the reviews before this one in the same job left theirs, not uploaded yet. A null cost counts as that read's worst
case. Reviews in other jobs at the same time are not seen (ADR-0026, Consequences).

The API budget is the whole fleet's. The list is by id, highest first, so paging stops at the page with the first
artifact older than today. Ids follow the time of creation only roughly (up to 42 minutes apart, measured 2026-12-29), so
on a day of more than 100 artifacts a few made just after midnight can be missed at a page's edge. No download is made
once the ceiling is spent; and an artifact never changes, so what each cost is kept in DIR.day, beside DIR and not
uploaded, and one job downloads it at most once.

It is run without the readers' keys. `gh` reads its token from the environment.
"""
from __future__ import annotations

import argparse
import datetime
import io
import json
import pathlib
import re
import subprocess
import sys
import time
import zipfile
from decimal import Decimal

sys.dont_write_bytecode = True  # leave no __pycache__ beside the scripts

from advise import CONFIG, worst_case  # noqa: E402  (beside this file)

UNREADABLE = "unreadable"
NAME = "advisory-reads"         # the artifact's name in .github/workflows/pr-review.yml
MOST = 500                      # the highest ceiling the variable may set, in USD
WHOLE = 180                     # the seconds all requests share: a review waits for them
ONE = 60                        # the limit on one request, in seconds
LARGEST = 1000000               # the most bytes a cost.json may hold: any workflow run here can upload an artifact
AMOUNT = re.compile(r"[0-9]{1,3}(\.[0-9]{1,9})?")
REPO = re.compile(r"[A-Za-z0-9._-]+/[A-Za-z0-9._-]+")
CREATED = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z")


class Unreadable(Exception):
    """The day's spend is not known in full. Its message is ours alone, never a file's or GitHub's words."""


def parse(text: str | bytes):
    """JSON with every number that has a fraction exact; NaN and Infinity are refused."""
    def refuse(name):
        raise ValueError(name)
    return json.loads(text, parse_float=Decimal, parse_constant=refuse)


def ceiling_of(said: str, config: dict) -> Decimal:
    if not said:
        return Decimal(str(config["ceiling_usd_per_day"]))
    if not AMOUNT.fullmatch(said) or Decimal(said) > MOST:
        raise Unreadable("PR_REVIEW_ADVISORY_DAY_USD is not a number from 0 to %d" % MOST)
    return Decimal(said)


# ── One cost.json ────────────────────────────────────────────────────────────

def amount(value) -> Decimal | None:
    """A cost, or None for null."""
    if value is None:
        return None
    if type(value) not in (int, Decimal) or value < 0:
        raise Unreadable("a cost.json has a cost that is no amount")
    return Decimal(value)


def spent_in(text: bytes, readers: dict) -> Decimal:
    """What one review spent: its readers' costs, or its own total where that is more."""
    cost = parse(text)
    if not isinstance(cost, dict) or "cost_usd" not in cost or not isinstance(cost.get("readers"), dict):
        raise Unreadable("a cost.json is not as advise.py writes it")
    total = Decimal(0)
    for name, read in cost["readers"].items():
        if not isinstance(read, dict) or "cost_usd" not in read:
            raise Unreadable("a cost.json is not as advise.py writes it")
        known = amount(read["cost_usd"])
        if known is None and name not in readers:
            raise Unreadable("a read of unknown cost is by a reader the config does not have")
        total += worst_case(readers[name]) if known is None else known
    return max(total, amount(cost["cost_usd"]) or Decimal(0))


# ── The artifacts ────────────────────────────────────────────────────────────

class GitHub:
    def __init__(self, repo: str):
        if not REPO.fullmatch(repo):
            raise Unreadable("GITHUB_REPOSITORY is not a repository")
        self.base, self.ends = "repos/%s/actions/artifacts" % repo, time.monotonic() + WHOLE

    def get(self, path: str) -> bytes:
        left = self.ends - time.monotonic()
        if left <= 0:
            raise Unreadable("the day's artifacts took too long to read")
        try:
            done = subprocess.run(["gh", "api", self.base + path], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, timeout=min(ONE, left))
        except subprocess.TimeoutExpired:
            raise Unreadable("a request to GitHub timed out") from None
        if done.returncode != 0:
            raise Unreadable("a request to GitHub failed")
        return done.stdout

    def since(self, start: str) -> list:
        """The ids of the artifacts created since `start`, in the list's order."""
        ids, seen, expected, page = [], set(), None, 0
        while expected is None or len(seen) < expected:
            page += 1
            said = parse(self.get("?name=%s&per_page=100&page=%d" % (NAME, page)))
            total, listed = (said.get("total_count"), said.get("artifacts")) if isinstance(said, dict) else (None, None)
            if type(total) is not int or not isinstance(listed, list):
                raise Unreadable("the list of artifacts is not one")
            if expected is None:
                expected = total        # one added while the pages are read is a review at the same time
            if not listed and len(seen) < expected:
                raise Unreadable("a page of the list of artifacts is missing")
            older = False
            for artifact in listed:
                ident, created = (artifact.get("id"), artifact.get("created_at")) if isinstance(artifact, dict) else (None, None)
                if type(ident) is not int or not isinstance(created, str) or not CREATED.fullmatch(created):
                    raise Unreadable("the list of artifacts is not one")
                if created < start:
                    older = True
                elif ident not in seen:
                    ids.append(ident)
                seen.add(ident)
            if older:
                break
        return ids

    def spent(self, ident: int, readers: dict) -> Decimal:
        """What the reviews in one artifact spent. Nothing is unpacked to disk."""
        with zipfile.ZipFile(io.BytesIO(self.get("/%d/zip" % ident))) as held:
            files = [each for each in held.infolist() if not each.is_dir()]
            costs = [each for each in files if pathlib.PurePosixPath(each.filename).name == "cost.json"]
            # Each review's directory (one holding an advice.*.json) has one.
            advice = {pathlib.PurePosixPath(each.filename).parent for each in files
                      if pathlib.PurePosixPath(each.filename).name.startswith("advice.")}
            if not costs or not advice <= {pathlib.PurePosixPath(each.filename).parent for each in costs}:
                raise Unreadable("an artifact has a review without its cost.json")
            total = Decimal(0)
            for each in costs:
                if each.file_size > LARGEST:
                    raise Unreadable("a cost.json is too large")
                total += spent_in(held.read(each), readers)
            return total


def kept(path: pathlib.Path) -> Decimal | None:
    """What an artifact cost, if this job has read it before."""
    try:
        return Decimal(path.read_text(encoding="ascii"))
    except (OSError, ValueError, ArithmeticError):
        return None


def keep(path: pathlib.Path, spent: Decimal) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(str(spent), encoding="ascii")
    except OSError:     # it is downloaded again, no more
        pass


# ── The day ──────────────────────────────────────────────────────────────────

def left_of(args) -> Decimal:
    config = parse(pathlib.Path(args.config).read_bytes())
    readers, ceiling = config["readers"], ceiling_of(args.ceiling, config)
    start = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT00:00:00Z")
    here = pathlib.Path(args.reads)
    spent = sum((spent_in(path.read_bytes(), readers) for path in here.rglob("cost.json")), Decimal(0))
    count = 0
    if spent < ceiling:
        github = GitHub(args.repo)
        for ident in github.since(start):
            if spent >= ceiling:
                break
            beside = here.with_name(here.name + ".day") / str(ident)
            cost = kept(beside)
            if cost is None:
                cost = github.spent(ident, readers)
                keep(beside, cost)
            spent += cost
            count += 1
    print("advise: day spent=$%.2f ceiling=$%.2f artifacts=%d" % (spent, ceiling, count), file=sys.stderr)
    return ceiling - spent


def main(argv: list) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--repo", required=True, help="the repository whose artifacts hold the day's spend")
    ap.add_argument("--reads", required=True, help="the directory this job's Results are written under")
    ap.add_argument("--ceiling", default="", help="replaces the config's ceiling_usd_per_day, unless empty")
    ap.add_argument("--config", default=CONFIG)
    args = ap.parse_args(argv)
    try:
        print(format(left_of(args), "f"))
    except Exception as err:    # an error's own words may quote a file
        why = str(err) if isinstance(err, Unreadable) else "stopped by %s" % type(err).__name__
        print("::warning::[advisory] no reader is asked: %s" % why, file=sys.stderr)
        print(UNREADABLE)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
