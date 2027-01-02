#!/usr/bin/env python3
"""Which advisory readers have read this PR, and need not read it again (#3240, epic #3083, ADR-0026).

  last_reads.py --repo OWNER/NAME --pr OWNER/NAME/NUMBER --base REF --head SHA --diff FILE --path single|deep --reads DIR
                [--config FILE]

A reader reads a PR once. It reads again only when the share of the PR's code that changed since the last head it read is
`read_again_share` of `config/advisory-readers.json` or more. Prints, for `advise.py --already-read`:

  {"every": true, "readers": {"kimi": {"head": "<the sha it read>", "changed": 0.042}}}

`readers` holds those not to ask, and `every` says that no other is left on this path. A reader and its fallback are one
reader, under the first one's name.

Whatever cannot be read leaves its reader out, so that it is asked: the cost ceilings bound that. What was settled before
the failure stays.

Memory. A reader's last read is looked for in DIR, where this job left its Results, then in the artifacts named
advisory-read-<owner>-<name>-<number> of --repo, newest first, until each reader's is known. A Result counts as a read
where it is `completed` or read one part at least, and one that says `already_read` names the head that was read. An
artifact is passed over where it has expired or a fork's run made it; two PRs can share a name, so the paths in it count.

The change. The PR's diff at the old head, `compare/{base}...{old head}`, is set against its diff now, not one commit
against the other, so a rebase or a merge of the base is no change. The size is the added and removed lines found in only
one of the two, over the lines of the larger. Tests, docs and Markdown are left out, unless the PR has nothing else.

It is run without the readers' keys. `gh` reads its token from the environment.
"""
from __future__ import annotations

import argparse
import io
import json
import pathlib
import re
import subprocess
import sys
import time
import zipfile
from collections import Counter
from urllib.parse import quote

sys.dont_write_bytecode = True  # leave no __pycache__ beside the scripts

import advice  # noqa: E402  (beside this file)
from day_spend import CONFIG, CREATED, LARGEST, REPO, Unreadable, parse  # noqa: E402

WHOLE = 45      # the seconds all requests share: a review waits for them
ONE = 30        # the limit on one request, in seconds
SHA = re.compile(r"[0-9a-f]{40}")
PR = re.compile(r"[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/[0-9]+")
RESULT = re.compile(r"([0-9a-f]{40})/advice\.([a-z][a-z0-9-]*)\.json")


# ── The size of a change ─────────────────────────────────────────────────────

def is_code(path: str | None) -> bool:
    if path is None:
        return True
    # A workflow or an action is source whatever its name, unless it is Markdown.
    return not advice.DOCS.search(path) and (bool(advice.SOURCE.search(path)) or not advice.TESTS.search(path))


def lines_of(diff: str) -> tuple:
    """`(code, all)`: how often each added or removed line is in the code files, and in all files."""
    code, every = Counter(), Counter()
    for header, hunks in advice._files(diff):
        lines = Counter(line.rstrip("\n") for hunk in hunks for line in hunk[1:] if line[0] in "+-")
        every += lines
        if is_code(advice._path(header)):
            code += lines
    return code, every


def changed(old: str, new: str) -> float:
    """The share of the PR's diff that is not in both. A full rewrite is 2: each side's lines are in one only."""
    was, now = lines_of(old), lines_of(new)
    kind = 0 if now[0] else 1
    before, after = was[kind], now[kind]
    larger = max(sum(before.values()), sum(after.values()))
    return (sum((before - after).values()) + sum((after - before).values())) / larger if larger else 0.0


# ── What was read ────────────────────────────────────────────────────────────

def head_read(result, head: str) -> str | None:
    """The head a Result in the directory of `head` says was read, or None for a Result with no answer."""
    if not isinstance(result, dict):
        raise Unreadable("a Result is not as advise.py writes it")
    if result.get("reason") == "already_read":
        said = result.get("head_read")
        if not isinstance(said, str) or not SHA.fullmatch(said):
            raise Unreadable("a Result is not as advise.py writes it")
        return said
    parts = result.get("parts")
    read = parts.get("read") if isinstance(parts, dict) else None
    return head if result.get("status") == "completed" or (type(read) is int and read > 0) else None


class GitHub:
    def __init__(self):
        self.ends = time.monotonic() + WHOLE

    def get(self, path: str, *more: str) -> bytes:
        left = self.ends - time.monotonic()
        if left <= 0:
            raise Unreadable("the PR's earlier reads took too long to read")
        try:
            done = subprocess.run(["gh", "api", path, *more], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, timeout=min(ONE, left))
        except subprocess.TimeoutExpired:
            raise Unreadable("a request to GitHub timed out") from None
        if done.returncode != 0:
            raise Unreadable("a request to GitHub failed")
        return done.stdout


def here(reads: pathlib.Path, pr: str):
    """This job's own Results of the PR: `{head/advice.<reader>.json: text}`."""
    folder = reads / pr
    return {path.relative_to(folder).as_posix(): path.read_bytes() for path in folder.glob("*/advice.*.json")}


def stored(github: GitHub, repo: str, pr: str):
    """The same for each artifact of the PR, newest first. Nothing is unpacked to disk."""
    if not REPO.fullmatch(repo):
        raise Unreadable("GITHUB_REPOSITORY is not a repository")
    base = "repos/%s/actions/artifacts" % repo
    said = parse(github.get("%s?name=advisory-read-%s&per_page=100" % (base, pr.replace("/", "-"))))
    listed = said.get("artifacts") if isinstance(said, dict) else None
    if not isinstance(listed, list):
        raise Unreadable("the list of the PR's artifacts is not one")
    found = []
    for each in listed:
        ident, created = (each.get("id"), each.get("created_at")) if isinstance(each, dict) else (None, None)
        if type(ident) is not int or not isinstance(created, str) or not CREATED.fullmatch(created):
            raise Unreadable("the list of the PR's artifacts is not one")
        run = each.get("workflow_run") or {}
        ours = type(run.get("repository_id")) is int and run.get("head_repository_id") == run["repository_id"]
        if ours and not each.get("expired"):
            found.append((created, ident))
    for _, ident in sorted(found, reverse=True):
        with zipfile.ZipFile(io.BytesIO(github.get("%s/%d/zip" % (base, ident)))) as held:
            texts = {}
            for each in held.infolist():
                name = each.filename.removeprefix(pr + "/")
                if name != each.filename and RESULT.fullmatch(name):
                    if each.file_size > LARGEST:
                        raise Unreadable("a Result is too large")
                    texts[name] = held.read(each)
        yield texts


def warn(err: Exception) -> None:
    """An error's own words may quote a file, so only ours are shown."""
    why = str(err) if isinstance(err, Unreadable) else "stopped by %s" % type(err).__name__
    print("::warning::[advisory] what was read of this PR is not known in full, so a reader may be asked again: %s" % why,
          file=sys.stderr)


def settle(args, config: dict, known: dict) -> None:
    """Fills `known`, `{reader: (head, share)}`, as each reader's last read is found. The share is None where the old diff
    could not be read: that reader is asked, and the search goes on for the others."""
    if not PR.fullmatch(args.pr) or not SHA.fullmatch(args.head):
        raise Unreadable("the PR or its head is not one")
    # Each reader of this path, and under which name it counts.
    names = {name: reader.get("fallback_of") or name for name, reader in config["readers"].items()
             if args.path in reader["paths"]}
    github, now = GitHub(), pathlib.Path(args.diff).read_bytes().decode("utf-8", "replace")
    shares = {args.head: 0.0}

    def share(head: str) -> float:
        if head not in shares:
            old = github.get("repos/%s/compare/%s...%s" % (args.pr.rpartition("/")[0], quote(args.base, safe=""), head),
                             "-H", "Accept: application/vnd.github.diff")
            shares[head] = changed(old.decode("utf-8", "replace"), now)
        return shares[head]

    def sources():
        yield here(pathlib.Path(args.reads), args.pr)
        yield from stored(github, args.repo, args.pr)

    for texts in sources():
        heads = {}
        for path, text in texts.items():
            found = RESULT.fullmatch(path)
            reader = names.get(found[2]) if found else None
            if reader is None or reader in known:
                continue
            head = head_read(parse(text), found[1])
            if head is not None:
                heads.setdefault(reader, set()).add(head)
        for reader, them in heads.items():
            # One job can have read two heads, if the PR moved in it. Their order is not recorded: the nearer one counts.
            try:
                known[reader] = min(((head, share(head)) for head in sorted(them)), key=lambda each: each[1])
            except Unreadable as err:
                known[reader] = (min(them), None)
                warn(err)
        if set(known) >= set(names.values()):
            return


def main(argv: list) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--repo", required=True, help="the repository whose artifacts hold the earlier reads")
    ap.add_argument("--pr", required=True, help="the PR, as OWNER/NAME/NUMBER")
    ap.add_argument("--base", required=True, help="the PR's base branch")
    ap.add_argument("--head", required=True, help="the PR's head now")
    ap.add_argument("--diff", required=True, help="the PR's unified diff now")
    ap.add_argument("--path", required=True, choices=("single", "deep"))
    ap.add_argument("--reads", required=True, help="the directory this job's Results are written under")
    ap.add_argument("--config", default=CONFIG)
    args = ap.parse_args(argv)
    known, readers, every = {}, {}, False
    try:
        config = json.loads(pathlib.Path(args.config).read_text(encoding="utf-8"))
        again = config["read_again_share"]
        try:
            settle(args, config, known)
        finally:
            readers = {name: {"head": head, "changed": share} for name, (head, share) in known.items()
                       if share is not None and share < again}
            for name, (head, share) in known.items():
                if name not in readers and share is not None:
                    print("advise: %s reads again: head=%s changed=%.1f%%" % (name, head, share * 100), file=sys.stderr)
        every = all(name in readers or reader.get("fallback_of") in readers
                    for name, reader in config["readers"].items() if args.path in reader["paths"])
    except Exception as err:
        warn(err)
    print(json.dumps({"every": every, "readers": readers}))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
