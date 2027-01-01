"""The advisory reads' command, `scripts/advisory/advise.py` (#3088): one class to a rule.

Run through tests/advisory_advise.bats, which names each class. Nothing here reaches the network: every reader is
asked through a stand-in transport, on a clock that only a stand-in sleep moves."""
from __future__ import annotations

import contextlib
import copy
import io
import json
import pathlib
import random
import re
import sys
import tempfile
import threading
import unittest
from decimal import Decimal
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "advisory"))

import advice  # noqa: E402  (found by the path set above)
import advise  # noqa: E402
import transport  # noqa: E402

CONFIG = json.loads((ROOT / "config" / "advisory-readers.json").read_text(encoding="utf-8"))
AZURE, BEDROCK = CONFIG["readers"]["astra"]["host"], CONFIG["readers"]["kimi"]["host"]
KEYS = {"ADVISORY_AZURE_KEY": "azure-azure-azure", "ADVISORY_BEDROCK_KEY": "bedrock-bedrock-bedrock"}
WORST = {"astra": 4.78, "kimi": 2.04, "kimiazure": 1.139995}
DIFF = """diff --git a/scripts/one.sh b/scripts/one.sh
index 1111111..2222222 100755
--- a/scripts/one.sh
+++ b/scripts/one.sh
@@ -1,2 +1,2 @@
 #!/usr/bin/env bash
-echo one
+echo two-in-the-diff
"""
CLEAN = '{"schema": "advice-answer/2", "findings": []}'
VENDOR = "the vendor's own words"


def answer(status: int, body, **headers) -> dict:
    return {"status": status, "headers": headers, "body": body}


def chat(name: str = "kimi", text: str = CLEAN) -> dict:
    return answer(200, {"model": CONFIG["readers"][name]["model"],
                        "choices": [{"finish_reason": "stop", "message": {"role": "assistant", "content": text}}],
                        "usage": {"prompt_tokens": 1000, "completion_tokens": 200, "total_tokens": 1200}})


def response(state: str, text: str = CLEAN) -> dict:
    body = {"id": "resp_1", "status": state, "model": CONFIG["readers"]["astra"]["model"], "error": None}
    if state == "completed":
        body.update(output=[{"type": "message", "status": "completed", "role": "assistant",
                             "content": [{"type": "output_text", "text": text}]}],
                    usage={"input_tokens": 1000, "output_tokens": 200, "total_tokens": 1200})
    return answer(200, body)


def limited(wait=None, **body) -> dict:
    said = dict({"error": {"code": "rate_limit_exceeded", "message": VENDOR}}, **body)
    return answer(429, said, **({} if wait is None else {"retry-after": wait}))


DELETED = answer(200, {"id": "resp_1", "deleted": True})


class Vendors:
    """The stand-in for `transport.Live`. `script` holds, by the deployment asked, what each ask, and by the act, what
    each later request, is answered: an answer, an error to raise, or a call to make. The last of a list repeats."""

    def __init__(self, clock, **script):
        self.clock, self.script, self.sent, self.lock = clock, {k: list(v) for k, v in script.items()}, [], threading.Lock()

    def __call__(self, host, key, seconds):
        return _Client(self, host, key, seconds)

    def acts(self, name=None) -> list:
        return [s["act"] for s in self.sent if name in (None, s["name"])]

    def asked(self) -> list:
        return [s["name"] for s in self.sent if s["act"] in ("create", "chat")]


class _Client:
    def __init__(self, vendors, host, key, seconds):
        self.vendors, self.host, self.key, self.seconds = vendors, host, key, seconds

    def send(self, request):
        transport.wire(request)                 # one the real transport would refuse is refused here too
        body, act = request["body"] or {}, request["act"]
        name = next((n for n, r in CONFIG["readers"].items() if r["deployment"] == body.get("model")), "astra")
        with self.vendors.lock:
            self.vendors.sent.append({"name": name, "act": act, "host": self.host, "key": self.key, "body": body,
                                      "seconds": self.seconds, "at": self.vendors.clock.now})
            script = self.vendors.script[name if act in ("create", "chat") else act]
            said = script.pop(0) if len(script) > 1 else script[0]
        if callable(said):
            said = said()
        if isinstance(said, BaseException):
            raise said
        return copy.deepcopy(said)


class Clock:
    def __init__(self):
        self.now, self.slept, self.lock = 0.0, [], threading.Lock()

    def __call__(self) -> float:
        return self.now

    def sleep(self, seconds) -> None:
        with self.lock:
            self.slept.append(seconds)
            self.now += seconds


class Case(unittest.TestCase):
    def setUp(self):
        held = tempfile.TemporaryDirectory()
        self.addCleanup(held.cleanup)
        self.folder = pathlib.Path(held.name)
        self.out = self.folder / "out"
        self.config = copy.deepcopy(CONFIG)
        self.clock = Clock()

    def run_it(self, path="single", *, env=None, diff=DIFF, rules="the base's rules", effort="elsewhere", day=None, **script):
        """Runs the command, which must end with 0; `self.log` is all it printed. Returns the Results by reader."""
        for name, text in (("diff", diff), ("rules", rules), ("config", json.dumps(self.config))):
            if text is not None:
                (self.folder / name).write_text(text, encoding="utf-8")
        script.setdefault("delete", [DELETED])
        script.setdefault("cancel", [response("cancelled")])
        self.vendors = Vendors(self.clock, **script)
        printed = io.StringIO()
        with contextlib.redirect_stderr(printed), contextlib.redirect_stdout(printed):
            code = advise.main(["--path", path, "--effort", effort, "--rules", str(self.folder / "rules"),
                                "--diff", str(self.folder / "diff"), "--out", str(self.out),
                                "--config", str(self.folder / "config")] + ([] if day is None else ["--day-left=" + day]),
                               KEYS if env is None else env, self.vendors, self.clock, self.clock.sleep)
        self.log = printed.getvalue()
        self.assertEqual(code, 0, self.log)
        return self.results()

    def results(self) -> dict:
        return {p.name.split(".")[1]: json.loads(p.read_text(encoding="utf-8")) for p in self.out.glob("advice.*.json")}

    def cost(self) -> dict:
        return json.loads((self.out / "cost.json").read_text(encoding="utf-8"))

    def reasons(self, results: dict) -> dict:
        for name, result in results.items():
            self.assertEqual(result["reader"], name)
            self.assertIn(result["reason"], (None,) + advice.REASONS)
        return {name: result["reason"] for name, result in results.items()}


class PathsAndFiles(Case):
    def test_the_single_path_asks_kimi_alone(self):
        results = self.run_it("single", kimi=[chat()])
        self.assertEqual(self.reasons(results), {"kimi": None, "kimiazure": "not_called"})
        self.assertEqual(self.vendors.asked(), ["kimi"])
        self.assertEqual(sorted(p.name for p in self.out.iterdir()),
                         ["advice.kimi.json", "advice.kimiazure.json", "cost.json"])

    def test_the_deep_path_asks_both(self):
        results = self.run_it("deep", kimi=[chat()], astra=[response("completed")])
        self.assertEqual(self.reasons(results), {"astra": None, "kimi": None, "kimiazure": "not_called"})
        self.assertEqual(sorted(self.vendors.asked()), ["astra", "kimi"])

    def test_a_reader_is_asked_as_configured(self):
        for effort, astra_effort, kimi_effort in (("critical", "max", "xhigh"), ("elsewhere", "xhigh", "high")):
            self.run_it("deep", effort=effort, kimi=[chat()], astra=[response("completed")])
            asked = {s["name"]: s for s in self.vendors.sent if s["act"] in ("create", "chat")}
            astra, kimi = asked["astra"]["body"], asked["kimi"]["body"]
            self.assertEqual((astra["reasoning"], astra["max_output_tokens"], astra["background"], astra["store"]),
                             ({"effort": astra_effort}, 72000, True, True))
            self.assertEqual((kimi["reasoning_effort"], kimi["max_completion_tokens"]), (kimi_effort, 64000))
            self.assertEqual([m["role"] for m in kimi["messages"]], ["system", "user"])
            for told, data in ((astra["instructions"], astra["input"]), [m["content"] for m in kimi["messages"]]):
                self.assertIn("An advisory reader's instructions", told)
                self.assertNotIn("two-in-the-diff", told)
                self.assertIn("two-in-the-diff", data)
                self.assertIn("the base's rules", data)
            self.assertNotIn("tools", {**astra, **kimi})

    def test_rules_that_are_absent_stop_no_read(self):
        self.assertEqual(self.reasons(self.run_it(rules=None, kimi=[chat()]))["kimi"], None)

    def test_a_diff_that_cannot_be_read_asks_nobody(self):
        results = self.run_it("deep", diff=None)
        self.assertEqual(set(self.reasons(results).values()), {"transport"})
        self.assertEqual((self.vendors.sent, self.cost()["cost_usd"]), ([], 0))

    def test_a_config_that_cannot_be_read_still_ends_with_0(self):
        self.config = []
        self.assertEqual(self.run_it(), {})
        self.assertEqual(self.vendors.sent, [])
        self.assertIn("advise: ", self.log)


class SameTime(Case):
    def test_azure_and_bedrock_are_asked_at_the_same_time(self):
        # Each answers only once the other has been asked: in turn, the barrier would break and both would fail.
        both = threading.Barrier(2, timeout=10)

        def after(said):
            def wait():
                both.wait()
                return said
            return wait
        results = self.run_it("deep", kimi=[after(chat())], astra=[after(response("completed"))])
        self.assertEqual(self.reasons(results), {"astra": None, "kimi": None, "kimiazure": "not_called"})


class Background(Case):
    def alone(self, **script):
        """Astra alone, so that the clock is its own."""
        self.config["readers"] = {"astra": self.config["readers"]["astra"]}
        return self.run_it("deep", **script)["astra"]

    def test_a_response_is_polled_then_deleted(self):
        result = self.alone(astra=[response("queued")], read=[response("in_progress"), response("completed")])
        self.assertEqual((result["reason"], result["usage"]["asks"]), (None, 1))
        self.assertEqual(self.vendors.acts(), ["create", "read", "read", "delete"])
        self.assertEqual(self.clock.slept, [advise.POLL] * 2)

    def test_one_that_runs_out_of_time_is_cancelled_and_deleted(self):
        result = self.alone(astra=[response("queued")], read=[response("in_progress")])
        self.assertEqual(result["reason"], "timed_out")
        self.assertEqual(self.vendors.acts()[-3:], ["read", "cancel", "delete"])
        self.assertLessEqual(self.clock.now, advise.WHOLE)
        self.assertEqual(self.cost()["cost_usd"], WORST["astra"])       # it may have been billed to its cap

    def test_a_poll_that_fails_cancels_and_deletes_too(self):
        for failed in (answer(500, None), transport.Unanswered("x", why="cut"), transport.Unreached("x"), limited("5")):
            result = self.alone(astra=[response("queued")], read=[failed])
            self.assertIn(result["reason"], ("transport", "rate_limited"))
            self.assertEqual(self.vendors.acts(), ["create", "read", "cancel", "delete"])
            self.assertEqual(self.cost()["cost_usd"], WORST["astra"])

    def test_a_delete_or_a_cancel_that_fails_loses_no_read(self):
        for failed in (answer(500, None), OSError("x"), answer(200, {"id": "resp_2", "deleted": True})):
            result = self.alone(astra=[response("completed")], delete=[failed])
            self.assertEqual(result["reason"], None)
            self.assertIn("undeleted=1", self.log)
        result = self.alone(astra=[response("queued")], read=[answer(500, None)], cancel=[OSError("x")])
        self.assertEqual(self.vendors.acts()[-2:], ["cancel", "delete"])
        self.assertIn("undeleted=0", self.log)

    def test_a_cancel_has_a_limit_of_its_own_whatever_the_polls_took(self):
        slow = lambda: self.clock.sleep(5) or response("in_progress")       # noqa: E731
        self.alone(astra=[response("queued")], read=[slow])
        cancel = next(s for s in self.vendors.sent if s["act"] == "cancel")
        delete = next(s for s in self.vendors.sent if s["act"] == "delete")
        self.assertEqual((cancel["seconds"], delete["seconds"]), (advise.CANCEL_WAIT, advise.DELETE_WAIT))
        self.assertLessEqual(delete["at"], advise.WHOLE)

    def test_a_sleep_that_runs_long_is_followed_by_a_cancel_and_a_delete_and_no_poll(self):
        # astra alone: its turn ends at WHOLE less the time kept for the cancel; the sleep ends half a second short of it
        turn = advise.WHOLE - advise.CANCEL_WAIT
        self.clock.sleep = lambda seconds: Clock.sleep(self.clock, turn - 0.5 - self.clock.now)
        result = self.alone(astra=[response("queued")], read=[response("in_progress")])
        self.assertEqual(result["reason"], "timed_out")
        self.assertEqual(self.vendors.acts(), ["create", "cancel", "delete"])

    def test_a_poll_that_hangs_past_the_end_sends_no_cancel_and_no_delete(self):
        never, left = threading.Event(), threading.Event()

        def hang():
            never.wait(30)
            left.set()
            return response("in_progress")
        self.clock = mock.Mock(side_effect=advise.time.monotonic, now=0)
        self.config["readers"] = {"astra": self.config["readers"]["astra"]}
        with mock.patch.object(advise, "GRACE", 1 - advise.WHOLE):
            results = self.run_it("deep", astra=[response("queued")], read=[hang])
        self.assertEqual(results["astra"]["reason"], "timed_out")
        never.set()
        self.assertTrue(left.wait(10))
        for thread in [t for t in threading.enumerate() if t.name.startswith("lane-")]:
            thread.join(10)
        self.assertEqual(self.vendors.acts(), ["create", "read"])
        self.assertIn("undeleted=1", self.log)
        self.assertEqual(self.cost()["cost_usd"], WORST["astra"])


class RateLimit(Case):
    def test_one_that_billed_nothing_is_asked_once_more_after_its_wait(self):
        results = self.run_it(kimi=[limited("90"), chat()])
        self.assertEqual((results["kimi"]["reason"], results["kimi"]["usage"]["asks"]), (None, 2))
        self.assertEqual(([s["at"] for s in self.vendors.sent], self.clock.slept), ([0, 90], [90]))
        self.assertEqual(self.reasons(results)["kimiazure"], "not_called")
        self.assertEqual(self.cost()["readers"]["kimi"]["cost_usd"], 0.008)

    def test_one_not_to_be_waited_for_is_not_asked_again(self):
        for said in (limited("91"), limited(), limited("soon"), limited("-1"), limited("²"),
                     limited("5", usage={"total_tokens": 7}), limited("5", usage=None), answer(429, "text", **{"retry-after": "5"}),
                     limited("5", error={"code": "insufficient_quota"}), answer(503, {}, **{"retry-after": "5"})):
            results = self.run_it(kimi=[said])
            self.assertEqual((self.vendors.asked(), self.clock.slept), (["kimi"], []), said)
            self.assertEqual(results["kimiazure"]["reason"], "not_called", said)

    def test_it_is_never_asked_a_third_time(self):
        self.run_it(kimi=[limited("5")], kimiazure=[limited("5")])
        self.assertEqual(self.vendors.asked(), ["kimi", "kimi", "kimiazure", "kimiazure"])

    def test_a_wait_that_leaves_no_time_for_the_ask_is_not_waited_for(self):
        # Kimi's turn is WHOLE less its fallback's share: 80 s are left, and 90 + POLL would not fit.
        results = self.run_it(kimi=[lambda: self.clock.sleep(820) or limited("90"), chat()])
        self.assertEqual((self.vendors.asked(), self.clock.slept), (["kimi"], [820]))
        self.assertEqual(results["kimi"]["reason"], "rate_limited")

    def test_a_sleep_that_runs_long_is_not_followed_by_a_second_ask(self):
        self.clock.sleep = lambda seconds: Clock.sleep(self.clock, seconds + 1000)
        self.run_it(kimi=[limited("5"), chat()])
        self.assertEqual(self.vendors.asked(), ["kimi"])


class Fallback(Case):
    def called(self, *kimi, **more) -> dict:
        results = self.run_it(kimi=list(kimi), kimiazure=[chat("kimiazure")], **more)
        self.assertEqual("kimiazure" in self.vendors.asked(), results["kimiazure"]["reason"] is None)
        return results

    def test_it_is_asked_where_kimi_was_not_reached(self):
        results = self.called(transport.Unreached("x"))
        self.assertEqual(self.reasons(results), {"kimi": "transport", "kimiazure": None})
        # An ask that reached no host cost nothing, so the review pays for the fallback alone.
        cost = self.cost()
        self.assertEqual((cost["readers"]["kimi"]["cost_usd"], cost["cost_usd"]), (0, 0.0046))

    def test_it_is_asked_where_kimi_stayed_rate_limited(self):
        self.assertEqual(self.reasons(self.called(limited("5"))), {"kimi": "rate_limited", "kimiazure": None})
        self.assertEqual(self.reasons(self.called(limited("5"), transport.Unreached("x"))),
                         {"kimi": "transport", "kimiazure": None})

    def test_it_is_asked_where_kimis_time_ran_out_unasked(self):
        self.config["readers"]["kimi2"] = dict(self.config["readers"]["kimi"], deployment="kimi-2")
        readers = self.config["readers"]
        self.config["readers"] = {"kimi2": readers["kimi2"], "kimi": readers["kimi"], "kimiazure": readers["kimiazure"]}
        self.config["ceiling_usd_per_review"] = 100
        with mock.patch.dict(CONFIG["readers"], {"kimi2": readers["kimi2"]}):
            results = self.called(chat(), kimi2=[lambda: self.clock.sleep(advise.WHOLE - 540) or chat()])
        self.assertEqual((results["kimi"]["reason"], results["kimi"]["usage"]["asks"]), ("timed_out", 0))
        self.assertEqual(results["kimiazure"]["reason"], None)

    def test_it_is_not_asked_where_kimi_answered_or_may_have_been_billed(self):
        for said, reason in ((chat(), None), (chat(text="no JSON"), "unparsed"), (answer(500, None), "transport"),
                             (answer(401, None), "no_key"), (answer(402, None), "no_credit"),
                             (transport.Unanswered("x", why="timeout"), "transport"),
                             (transport.Unanswered("x", why="config"), "transport"), (RuntimeError("x"), "transport")):
            self.assertEqual(self.reasons(self.called(said)), {"kimi": reason, "kimiazure": "not_called"}, said)
        # A second ask that may have been billed bars it, though the first was not.
        results = self.called(limited("5"), limited("5", usage={"total_tokens": 7}))
        self.assertEqual(self.reasons(results), {"kimi": "rate_limited", "kimiazure": "not_called"})
        self.assertEqual(self.cost()["cost_usd"], WORST["kimi"])

    def test_it_is_not_asked_where_kimi_failed_before_it_was_sent(self):
        # A fault of ours is not a host that was not reached, though nothing was billed.
        made = Vendors.__call__

        def refuses(vendors, host, key, seconds):
            if host == BEDROCK:
                raise transport.Unanswered("x", why="config")
            return made(vendors, host, key, seconds)
        with mock.patch.object(Vendors, "__call__", refuses):
            self.assertEqual(self.reasons(self.called(chat())), {"kimi": "transport", "kimiazure": "not_called"})
        self.assertEqual(self.cost()["cost_usd"], 0)

    def test_it_is_not_asked_where_kimi_was_skipped(self):
        results = self.called(chat(), env={"ADVISORY_AZURE_KEY": KEYS["ADVISORY_AZURE_KEY"]})
        self.assertEqual(self.reasons(results), {"kimi": "no_key", "kimiazure": "not_called"})
        self.assertEqual((self.vendors.sent, self.cost()["cost_usd"]), ([], 0))

    def test_a_fallback_with_no_key_says_so(self):
        results = self.called(transport.Unreached("x"), env={"ADVISORY_BEDROCK_KEY": KEYS["ADVISORY_BEDROCK_KEY"]})
        self.assertEqual(self.reasons(results), {"kimi": "transport", "kimiazure": "no_key"})


class Skipped(Case):
    def test_no_key(self):
        for env in ({}, dict.fromkeys(KEYS, ""), dict.fromkeys(KEYS, "two words"), dict.fromkeys(KEYS, "k\n")):
            results = self.run_it("deep", env=env)
            self.assertEqual(set(self.reasons(results).values()), {"no_key"})
            self.assertEqual((self.vendors.sent, self.cost()["cost_usd"], self.cost()["asks"]), ([], 0, 0))

    def test_too_large(self):
        self.run_it(kimi=[chat()])
        size = sum(len(m["content"].encode()) for m in self.vendors.sent[0]["body"]["messages"])
        for bound, reason in ((size, None), (size - 1, "too_large")):
            self.config["readers"]["kimi"]["prompt_characters"] = bound
            self.assertEqual(self.run_it(kimi=[chat()])["kimi"]["reason"], reason)
        self.assertEqual(self.vendors.sent, [])
        # A token is a byte at least, so the bound that prices the worst case counts bytes: "é" is two.
        self.config["readers"]["kimi"]["prompt_characters"] = size + 1
        self.assertEqual(self.run_it(kimi=[chat()], diff=DIFF + "é")["kimi"]["reason"], "too_large")

    def test_budget(self):
        # Each reader takes its worst case from the ceiling, in the config's order; what does not fit what is left is
        # skipped, and one after it that does is asked.
        for ceiling, skipped in ((7.959995, []), (7.959994, ["kimiazure"]), (6.82, ["kimiazure"]), (6.81, ["kimi"]),
                                 (4.78, ["kimi", "kimiazure"]), (4.77, ["astra"]), (1, ["astra", "kimi", "kimiazure"])):
            self.config["ceiling_usd_per_review"] = ceiling
            reasons = self.reasons(self.run_it("deep", kimi=[chat()], astra=[response("completed")]))
            self.assertEqual({name for name in reasons if reasons[name] == "budget"}, set(skipped), ceiling)
            self.assertEqual(set(self.vendors.asked()), {"astra", "kimi"} - set(skipped), ceiling)

    def test_a_reader_not_asked_takes_nothing_from_the_ceiling(self):
        self.config["ceiling_usd_per_review"] = 5
        env = {"ADVISORY_BEDROCK_KEY": KEYS["ADVISORY_BEDROCK_KEY"]}
        self.assertEqual(self.reasons(self.run_it("deep", env=env, kimi=[chat()])),
                         {"astra": "no_key", "kimi": None, "kimiazure": "no_key"})

    def test_a_fallback_that_is_never_called_does_not_reserve_budget_for_a_reader_after_it(self):
        readers = self.config["readers"]
        self.config["readers"] = {name: readers[name] for name in ("kimi", "kimiazure", "astra")}
        self.config["ceiling_usd_per_review"] = 4.78
        env = {"ADVISORY_AZURE_KEY": KEYS["ADVISORY_AZURE_KEY"]}
        self.assertEqual(self.reasons(self.run_it("deep", env=env, astra=[response("completed")])),
                         {"kimi": "no_key", "kimiazure": "not_called", "astra": None})


class Raises(Case):
    def test_a_reader_that_raises_is_its_own_loss(self):
        for raised in (RuntimeError(VENDOR), KeyError("x"), transport.Unanswered(VENDOR, why="cut"), MemoryError()):
            results = self.run_it("deep", astra=[raised], kimi=[chat()])
            self.assertEqual(self.reasons(results), {"astra": "transport", "kimi": None, "kimiazure": "not_called"})
            self.assertEqual(results["astra"]["usage"]["asks"], 1)
            self.assertEqual(self.cost()["readers"]["astra"]["cost_usd"], WORST["astra"])

    def test_an_entry_that_cannot_be_read_is_its_own_loss(self):
        del self.config["readers"]["astra"]["usd_per_million"]
        self.assertEqual(self.reasons(self.run_it("deep", kimi=[chat()])),
                         {"astra": "transport", "kimi": None, "kimiazure": "not_called"})


class Time(Case):
    def test_the_whole_command_fits_25_minutes(self):
        self.assertLess(advise.WHOLE + advise.GRACE, 25 * 60)
        self.assertGreater(advise.GRACE, 2 * advise.DELETE_WAIT)
        self.assertGreater(advise.GRACE, advise.CANCEL_WAIT + advise.DELETE_WAIT)

    def test_a_background_reader_with_another_after_it_ends_early_enough_to_delete(self):
        # Its cancel and its delete each take their whole limit: both end before the later reader's share begins.
        slow = lambda: self.clock.sleep(5) or response("in_progress")       # noqa: E731
        self.run_it("deep", kimi=[chat()], astra=[response("queued")], read=[slow],
                    cancel=[lambda: self.clock.sleep(advise.CANCEL_WAIT) or response("cancelled")],
                    delete=[lambda: self.clock.sleep(advise.DELETE_WAIT) or DELETED])
        self.assertEqual(self.vendors.acts("astra")[-2:], ["cancel", "delete"])
        self.assertLessEqual(self.clock.now, advise.WHOLE - CONFIG["readers"]["kimiazure"]["share"])

    def test_the_committed_shares_fit_the_time(self):
        # Azure's lane holds Astra and Kimi's fallback; Bedrock's leaves the fallback its share.
        share = {name: reader["share"] for name, reader in CONFIG["readers"].items()}
        self.assertLessEqual(share["astra"] + share["kimiazure"], advise.WHOLE)
        self.assertLessEqual(share["kimi"] + share["kimiazure"], advise.WHOLE)

    def test_a_first_reader_leaves_its_fallback_its_share(self):
        self.run_it(kimi=[lambda: self.clock.sleep(890) or transport.Unreached("x")], kimiazure=[chat("kimiazure")])
        self.assertEqual([(s["name"], s["seconds"]) for s in self.vendors.sent],
                         [("kimi", 900), ("kimiazure", advise.WHOLE - 890)])
        self.config["readers"]["kimiazure"]["share"] = 1000
        self.run_it(kimi=[chat()])
        self.assertEqual(self.vendors.sent[0]["seconds"], advise.WHOLE - 1000)

    def test_a_reader_that_never_answers_is_left(self):
        never = threading.Event()
        self.addCleanup(never.set)
        self.clock = mock.Mock(side_effect=advise.time.monotonic, now=0)
        with mock.patch.object(advise, "WHOLE", 0), mock.patch.object(advise, "GRACE", 0.5):
            # The lane itself hangs, as one in a look-up of its host's name would.
            with mock.patch.object(advise, "_lane", lambda *a: never.wait(30)):
                results = self.run_it("deep")
        self.assertEqual(set(self.reasons(results).values()), {"timed_out"})
        self.assertEqual(self.cost()["cost_usd"], 0)
        self.assertEqual({r["usage"]["seconds"] for r in results.values()}, {0})        # none of them began

    def test_one_left_while_asking_counts_its_worst_case_and_writes_nothing_more(self):
        never, left = threading.Event(), threading.Event()

        def hang():
            never.wait(30)
            left.set()
            return chat()
        self.clock = mock.Mock(side_effect=advise.time.monotonic, now=0)
        with mock.patch.object(advise, "GRACE", 1 - advise.WHOLE):
            results = self.run_it("single", kimi=[hang])
        self.assertEqual(results["kimi"]["reason"], "timed_out")
        self.assertEqual(results["kimi"]["usage"]["asks"], 1)
        self.assertGreater(results["kimi"]["usage"]["seconds"], 0)      # the time it was asking, not 0
        self.assertEqual(self.cost()["cost_usd"], WORST["kimi"])
        held = {p.name: p.read_bytes() for p in self.out.iterdir()}
        never.set()
        self.assertTrue(left.wait(10))
        for thread in [t for t in threading.enumerate() if t.name.startswith("lane-")]:
            thread.join(10)
        self.assertEqual({p.name: p.read_bytes() for p in self.out.iterdir()}, held)


class KeysAndLog(Case):
    def test_a_key_goes_to_its_own_familys_host_alone(self):
        self.run_it("deep", kimi=[transport.Unreached("x")], kimiazure=[chat("kimiazure")],
                    astra=[response("queued")], read=[response("completed")])
        self.assertEqual({(s["host"], s["key"]) for s in self.vendors.sent},
                         {(AZURE, KEYS["ADVISORY_AZURE_KEY"]), (BEDROCK, KEYS["ADVISORY_BEDROCK_KEY"])})

    def test_the_log_has_one_line_a_reader_of_codes_and_counts(self):
        self.run_it("deep", kimi=[limited("5")], kimiazure=[answer(500, {"error": {"code": VENDOR, "message": VENDOR}})],
                    astra=[transport.Unanswered(VENDOR, why="cut")])
        lines = self.log.splitlines()
        self.assertEqual(sorted(line.split()[1] for line in lines), ["astra", "kimi", "kimiazure"])
        for line in lines:
            self.assertRegex(line, r"\Aadvise: [a-z]+( [a-z_]+=[A-Za-z0-9_.$-]+)+\Z")
        self.assertIn("raised=Unanswered why=cut", self.log)
        self.assertIn("http=500", self.log)
        written = "".join(p.read_text(encoding="utf-8") for p in self.out.iterdir())
        for held in (*KEYS.values(), VENDOR, "vendor", "two-in-the-diff", "the base's rules"):
            self.assertNotIn(held, self.log)
            self.assertNotIn(held, written)

    def test_the_log_says_why_an_answer_was_unusable_and_what_was_malformed(self):
        good = {"category": "data-integrity", "file": None, "line": "3-9", "title": "T", "message": "M", "effect": "E",
                "condition": "C"}
        text = json.dumps({"schema": "advice-answer/2", "findings": [good, dict(good, line=None), dict(good, title="")]})
        self.run_it("deep", kimi=[chat(text=text)], astra=[response("completed", text="no JSON")])
        line = {line.split()[1]: line.split() for line in self.log.splitlines()}
        for word in ("status=completed", "findings=2", "malformed_category=3", "malformed_line=2", "malformed_title=1"):
            self.assertIn(word, line["kimi"])
        self.assertNotIn("fault=", " ".join(line["kimi"]))
        self.assertIn("fault=not_json", line["astra"])
        self.assertNotIn("malformed", " ".join(line["astra"]))
        self.assertNotIn("data-integrity", self.log)

    def test_an_error_of_a_class_of_its_own_is_not_named(self):
        named = type("Secret" + KEYS["ADVISORY_AZURE_KEY"], (Exception,), {})
        self.run_it("deep", kimi=[chat()], astra=[named()])
        self.assertIn("raised=other", self.log)
        self.assertNotIn("Secret", self.log)


class CostFile(Case):
    def test_it_holds_the_worst_case_before_the_first_request(self):
        seen = []

        def look():
            seen.append(self.cost())
            return chat()
        self.run_it("deep", kimi=[look], astra=[response("completed")])
        self.assertEqual((seen[0]["final"], seen[0]["cost_usd"]), (False, 7.959995))
        self.assertEqual({n: r["cost_usd"] for n, r in seen[0]["readers"].items()}, WORST)
        cost = self.cost()
        self.assertEqual((cost["final"], cost["asks"], cost["path"]), (True, 2, "deep"))
        self.assertEqual({n: (r["family"], r["asks"], r["cost_usd"]) for n, r in cost["readers"].items()},
                         {"astra": ("azure", 1, 0.018), "kimi": ("bedrock", 1, 0.008), "kimiazure": ("azure", 0, 0)})
        self.assertEqual(cost["cost_usd"], 0.026)

    def test_nobody_is_asked_where_it_cannot_be_written(self):
        self.out.mkdir()
        (self.out / "cost.json").mkdir()
        results = self.run_it("deep")
        self.assertEqual((self.vendors.sent, set(self.reasons(results).values())), ([], {"transport"}))


def file_of(name: str, *lines: str) -> str:
    """The diff of a new file. With no line given it has a hundred, about 2 kB."""
    lines = lines or ["+line %03d of a file" % n for n in range(100)]
    return "diff --git a/%s b/%s\n--- /dev/null\n+++ b/%s\n@@ -0,0 +1,%d @@\n%s\n" % (name, name, name, len(lines), "\n".join(lines))


def said(*findings) -> str:
    """The text of an answer with a finding, `(file, title)`, for each."""
    return json.dumps({"schema": "advice-answer/2", "findings": [
        {"category": "functional", "file": file, "line": 1, "title": title, "message": "M", "effect": "E", "condition": "C"}
        for file, title in findings]})


class Long(Case):
    """A diff of `count` files that a reader can take one at a time: `count` parts, `src/0.py` in the first."""
    RULES = "the base's rules"

    def setUp(self):
        super().setUp()
        self.config["ceiling_usd_per_review"] = 100
        limit = len("".join(advice.build_prompt(self.RULES, "")).encode()) + 3400
        for reader in self.config["readers"].values():
            reader["prompt_characters"] = limit
        self.worst = {name: float(advise.worst_case(reader)) for name, reader in self.config["readers"].items()}

    def read_it(self, count=3, path="single", **more) -> dict:
        self.paths = ["src/%d.py" % n for n in range(count)]
        more.setdefault("diff", "".join(map(file_of, self.paths)))
        return self.run_it(path, rules=self.RULES, **more)

    def alone(self, name: str) -> None:
        self.config["readers"] = {name: self.config["readers"][name]}

    def told(self, name: str) -> list:
        """The number of the part each ask of a reader was about."""
        asks = [s["body"] for s in self.vendors.sent if s["name"] == name and s["act"] in ("create", "chat")]
        return [int(re.search(r"This is part (\d+) of", json.dumps(body)).group(1)) for body in asks]


class Parts(Long):
    def test_every_reader_is_asked_about_every_part(self):
        results = self.read_it(path="deep", kimi=[chat()], astra=[response("completed")])
        self.assertEqual((self.told("kimi"), self.told("astra")), ([1, 2, 3], [1, 2, 3]))
        self.assertEqual(self.reasons(results), {"astra": None, "kimi": None, "kimiazure": "not_called"})
        self.assertEqual(self.vendors.acts("astra").count("delete"), 3)

    def test_one_result_holds_the_findings_of_all_and_the_sums(self):
        # The first part's answer names a file only the last shows: that is in the change. `other.py` is not.
        result = self.read_it(kimi=[chat(text=said(("src/2.py", "A"), ("other.py", "B"))), chat(),
                                    chat(text=said(("src/2.py", "C"), ("other.py", "D"), ("src/2.py", "")))])["kimi"]
        self.assertEqual([f["title"] for f in result["findings"]], ["A", "C"])
        self.assertEqual([(f["effect"], f["condition"]) for f in result["findings"]], [("E", "C")] * 2)
        self.assertEqual((result["status"], result["reason"], result["off_change"], result["malformed"]),
                         ("completed", None, 2, {"title": 1}))
        usage = dict(result["usage"], seconds=0)
        self.assertEqual(usage, {"input_tokens": 3000, "output_tokens": 600, "cost_usd": 0.024, "seconds": 0, "asks": 3})
        self.assertEqual(result["parts"], {"count": 3, "read": 3, "not_read": []})
        self.assertEqual((self.cost()["cost_usd"], self.cost()["asks"], self.cost()["final"]), (0.024, 3, True))

    def test_a_diff_that_fits_is_one_ask_and_todays_result(self):
        results = self.read_it(1, kimi=[chat(text=said(("src/0.py", "A")))])
        self.assertEqual(self.vendors.asked(), ["kimi"])
        self.assertNotIn("This is part", json.dumps(self.vendors.sent))
        self.assertEqual(results["kimi"].pop("parts"), {"count": 1, "read": 1, "not_read": []})
        today = advice.read("kimi", self.config["readers"]["kimi"], chat(text=said(("src/0.py", "A"))), {"src/0.py"}, 1, 0.0)
        self.assertEqual(results["kimi"], today)
        self.assertEqual(results["kimiazure"].pop("parts"), {"count": 1, "read": 0, "not_read": ["src/0.py"]})
        self.assertEqual(results["kimiazure"], advice.unasked("kimiazure", self.config["readers"]["kimiazure"], "not_called", 0, 0.0))

    def test_a_diff_that_fits_keeps_its_own_order(self):
        self.config = copy.deepcopy(CONFIG)
        self.run_it(diff=file_of("docs/a.md") + file_of("src/a.py"), kimi=[chat()])
        data = self.vendors.sent[0]["body"]["messages"][1]["content"]
        self.assertLess(data.index("+++ b/docs/a.md"), data.index("+++ b/src/a.py"))

    def test_the_parts_most_likely_to_matter_are_asked_about_first(self):
        paths = ["docs/a.md", "go.sum", "tests/test_a.py", ".github/workflows/a.yml", "src/a.py"]
        self.read_it(diff="".join(map(file_of, paths)), kimi=[chat()])
        shown = [re.findall(r"^\+\+\+ b/(.*)$", s["body"]["messages"][1]["content"], re.M) for s in self.vendors.sent]
        self.assertEqual(shown, [[".github/workflows/a.yml"], ["src/a.py"], ["tests/test_a.py"], ["docs/a.md"], ["go.sum"]])

    def test_a_part_that_fails_loses_only_that_part(self):
        for failed, reason in ((answer(500, None), "transport"), (chat(text="no JSON"), "unparsed"), (RuntimeError(VENDOR), "transport")):
            result = self.read_it(kimi=[chat(text=said(("src/0.py", "A"))), failed, chat(text=said(("src/2.py", "C")))])["kimi"]
            self.assertEqual(self.told("kimi"), [1, 2, 3])
            self.assertEqual([f["title"] for f in result["findings"]], ["A", "C"])
            self.assertEqual([(f["effect"], f["condition"]) for f in result["findings"]], [("E", "C")] * 2)
            self.assertEqual((result["status"], result["reason"]), ("incomplete", reason))
            self.assertEqual(result["parts"], {"count": 3, "read": 2, "not_read": ["src/1.py"]})
        self.assertIn("parts=3 parts_read=2 files_not_read=1", self.log)

    def test_a_part_of_unknown_cost_leaves_the_sum_unknown_and_counts_its_worst_case(self):
        result = self.read_it(kimi=[chat(), answer(500, None), chat()])["kimi"]
        self.assertEqual([result["usage"][n] for n in ("input_tokens", "output_tokens", "cost_usd")], [None] * 3)
        self.assertAlmostEqual(self.cost()["cost_usd"], 0.016 + self.worst["kimi"], places=5)

    def test_a_part_that_billed_nothing_leaves_the_sum_known(self):
        result = self.read_it(kimi=[chat(), limited(), chat()])["kimi"]
        self.assertEqual((result["reason"], result["usage"]["cost_usd"], result["usage"]["input_tokens"]), ("rate_limited", 0.016, 2000))
        self.assertEqual(self.cost()["cost_usd"], 0.016)

    def test_a_key_or_an_account_that_is_refused_is_not_asked_again(self):
        for status, reason in ((401, "no_key"), (402, "no_credit")):
            result = self.read_it(kimi=[answer(status, None)])["kimi"]
            self.assertEqual((self.told("kimi"), result["reason"], result["status"]), ([1], reason, "failed"))
            self.assertEqual(result["parts"], {"count": 3, "read": 0, "not_read": self.paths})

    def test_a_file_that_cannot_be_split_is_not_read(self):
        blob = file_of("blob.js", "+" + "x" * 9000)
        result = self.read_it(diff=file_of("src/0.py") + blob, kimi=[chat(text=said(("src/0.py", "A")))])["kimi"]
        self.assertEqual((result["status"], result["reason"], len(result["findings"])), ("incomplete", "too_large", 1))
        self.assertEqual(result["parts"], {"count": 1, "read": 1, "not_read": ["blob.js"]})
        result = self.read_it(diff=blob, kimi=[chat()])["kimi"]
        self.assertEqual((self.vendors.sent, result["reason"], result["parts"]),
                         ([], "too_large", {"count": 0, "read": 0, "not_read": ["blob.js"]}))

    def test_a_file_shown_in_two_parts_is_read_only_if_both_are(self):
        long = file_of("src/a.py", *["+line %03d of a file" % n for n in range(200)])
        result = self.read_it(diff=long, kimi=[chat(), answer(500, None)])["kimi"]
        self.assertEqual((result["parts"]["read"], result["parts"]["not_read"]), (1, ["src/a.py"]))


class PartsMoney(Long):
    def test_no_sequence_of_parts_passes_a_ceiling_or_is_understated(self):
        # `ledger` is what the vendors may have billed: an ask's worst case while it runs, then what it cost. A step
        # killed at any moment leaves the cost.json of that moment, so each look is a kill.
        dice = random.Random(3175)
        stopped = later = 0
        for _ in range(150):
            for name, reader in self.config["readers"].items():
                self.worst[name] = advise.worst_case(reader)
            ceiling, day = (Decimal(dice.randint(200, 1400)) / 100 for _ in range(2))
            self.config["ceiling_usd_per_review"] = float(ceiling)
            limit, ledger, lock, looks, seed = min(ceiling, day), [], threading.Lock(), [], dice.random()

            def look():
                looks.append((sum(ledger), Decimal(str(self.cost()["cost_usd"]))))

            def vendor(name, seed):
                own, reader = random.Random("%s %s" % (name, seed)), self.config["readers"][name]

                def ask():
                    with lock:
                        ledger.append(self.worst[name])
                        mine = len(ledger) - 1
                        look()
                    kind = own.choice(["paid", "paid", "dear", "failed", "unreached", "limited"])
                    said = {"failed": answer(500, None), "unreached": transport.Unreached("x"), "limited": limited("5")}.get(kind)
                    cost = self.worst[name] if kind == "failed" else Decimal(0)
                    if said is None:
                        said = response("completed") if name == "astra" else chat(name)
                        tokens = (reader["prompt_characters"], reader["output_tokens"]) if kind == "dear" else (3000, 9000)
                        usage = said["body"]["usage"] = dict(zip(("input_tokens", "output_tokens") if name == "astra"
                                                                 else ("prompt_tokens", "completion_tokens"), tokens))
                        cost = sum(n * Decimal(str(usd)) for n, usd in zip(usage.values(), reader["usd_per_million"].values())) / 1000000
                    with lock:
                        ledger[mine] = cost
                        look()
                    if isinstance(said, Exception):
                        raise said
                    return said
                return [ask]
            self.read_it(dice.randint(2, 6), "deep", day=str(day), **{name: vendor(name, seed) for name in self.config["readers"]})
            looks.append((sum(ledger), Decimal(str(self.cost()["cost_usd"]))))
            for spent, shown in looks:
                self.assertLessEqual(spent, shown)
                self.assertLessEqual(shown, limit + Decimal("0.00001"))     # cost.json rounds up
            stopped += "reason=budget" in self.log and bool(ledger)
            later += len(ledger) > 3
        self.assertGreater(min(stopped, later), 10)     # the ceilings did stop reads, and later parts were asked about

    def test_the_reviews_and_the_days_ceiling_each_stop_the_parts(self):
        self.alone("kimi")
        worst = self.worst["kimi"]
        for ceiling, day in ((2.5 * worst, None), (100, "%.6f" % (2.5 * worst))):
            self.config["ceiling_usd_per_review"] = ceiling
            result = self.read_it(5, day=day, kimi=[chat(text=said(("src/0.py", "A"))), answer(500, None)])["kimi"]
            self.assertEqual(self.told("kimi"), [1, 2, 3])      # the second and the third may each have cost it all
            self.assertEqual((result["status"], result["reason"], len(result["findings"])), ("incomplete", "transport", 1))
            self.assertEqual(result["parts"], {"count": 5, "read": 1, "not_read": self.paths[1:]})
            result = self.read_it(5, day=day, kimi=[chat(), chat(text=said())])["kimi"]
            self.assertEqual(self.told("kimi"), [1, 2, 3, 4, 5])        # each cost far less than its worst case
        self.config["ceiling_usd_per_review"] = worst + 0.001
        result = self.read_it(kimi=[chat()])["kimi"]
        self.assertEqual((self.told("kimi"), result["status"], result["reason"]), ([1], "incomplete", "budget"))

    def test_an_ask_waits_for_the_money_another_in_flight_may_not_need(self):
        del self.config["readers"]["kimiazure"]
        self.config["ceiling_usd_per_review"] = self.worst["astra"] + self.worst["kimi"] + 0.001
        first = threading.Event()

        def slow():
            first.wait(10)
            advise.time.sleep(0.2)
            return response("completed")
        results = self.read_it(2, "deep", kimi=[lambda: first.set() or chat()], astra=[slow])
        self.assertEqual(self.told("kimi"), [1, 2])
        self.assertEqual(self.reasons(results)["kimi"], None)

    def test_what_a_fallback_was_promised_is_free_once_its_first_part_is_not_called_for(self):
        self.config["ceiling_usd_per_review"] = self.worst["kimi"] + self.worst["kimiazure"] + 0.001
        self.read_it(2, kimi=[chat()])
        self.assertEqual(self.told("kimi"), [1, 2])

    def test_a_worst_case_that_cannot_be_recorded_is_not_asked(self):
        def spoil():
            (self.out / "cost.json").unlink()
            (self.out / "cost.json").mkdir()
            return chat()
        result = self.read_it(kimi=[spoil])["kimi"]
        self.assertEqual((self.told("kimi"), result["reason"], result["parts"]["read"]), ([1], "transport", 1))


class PartsTime(Long):
    def test_a_part_is_asked_about_only_while_enough_of_the_turn_is_left(self):
        self.alone("kimi")
        # As long as the longest part took: of 1440 s, two of 573 s leave 294.
        result = self.read_it(5, kimi=[lambda: self.clock.sleep(573) or chat(text=said(("src/0.py", "A")))])["kimi"]
        self.assertEqual((self.told("kimi"), result["status"], result["reason"]), ([1, 2], "incomplete", "timed_out"))
        self.assertEqual((len(result["findings"]), result["parts"]), (2, {"count": 5, "read": 2, "not_read": self.paths[2:]}))
        self.assertEqual(result["usage"]["seconds"], 1146)
        # And at the least a third of the reader's share, 180 s for Kimi, however quick the parts were.
        for whole, asked in ((280, [1, 2]), (279, [1])):
            self.clock = Clock()
            with mock.patch.object(advise, "WHOLE", whole):
                self.read_it(kimi=[lambda: self.clock.sleep(100) or chat()])
            self.assertEqual(self.told("kimi"), asked)

    def test_a_part_that_hangs_keeps_the_findings_of_those_before_it(self):
        never = threading.Event()
        self.addCleanup(never.set)
        self.alone("kimi")
        self.clock = mock.Mock(side_effect=advise.time.monotonic, now=0)
        with mock.patch.object(advise, "GRACE", 1 - advise.WHOLE):
            result = self.read_it(kimi=[chat(text=said(("src/0.py", "A"))), lambda: never.wait(30) and chat()])["kimi"]
        self.assertEqual((result["status"], result["reason"], len(result["findings"])), ("incomplete", "timed_out", 1))
        self.assertEqual((result["parts"]["not_read"], result["usage"]["asks"]), (self.paths[1:], 2))
        self.assertAlmostEqual(self.cost()["cost_usd"], 0.008 + self.worst["kimi"], places=5)


class PartsFallback(Long):
    def test_it_takes_over_only_a_part_that_billed_nothing(self):
        results = self.read_it(4, kimi=[chat(), transport.Unreached("x"), answer(500, None), chat()],
                               kimiazure=[chat("kimiazure", said(("src/1.py", "B")))])
        self.assertEqual((self.told("kimi"), self.told("kimiazure")), ([1, 2, 3, 4], [2]))
        self.assertEqual(results["kimi"]["parts"], {"count": 4, "read": 2, "not_read": ["src/1.py", "src/2.py"]})
        azure = results["kimiazure"]
        self.assertEqual((azure["status"], azure["reason"], len(azure["findings"])), ("incomplete", "not_called", 1))
        self.assertEqual(azure["parts"], {"count": 4, "read": 1, "not_read": ["src/0.py", "src/2.py", "src/3.py"]})

    def test_it_reads_the_whole_where_kimi_was_never_reached(self):
        results = self.read_it(kimi=[transport.Unreached("x")], kimiazure=[chat("kimiazure")])
        self.assertEqual(self.told("kimiazure"), [1, 2, 3])
        self.assertEqual((results["kimiazure"]["status"], results["kimiazure"]["parts"]["not_read"]), ("completed", []))

    def test_it_takes_over_the_parts_kimi_had_no_time_for(self):
        self.read_it(kimi=[lambda: self.clock.sleep(573) or chat()], kimiazure=[chat("kimiazure")])
        self.assertEqual((self.told("kimi"), self.told("kimiazure")), ([1], [2, 3]))

    def test_it_does_not_take_over_a_part_there_was_no_money_for(self):
        self.config["ceiling_usd_per_review"] = self.worst["kimi"] + self.worst["kimiazure"]
        results = self.read_it(kimi=[answer(500, None)], kimiazure=[chat("kimiazure")])
        self.assertEqual((self.told("kimi"), results["kimiazure"]["reason"]), ([1], "not_called"))

    def test_a_part_over_its_own_limit_is_too_large(self):
        self.config["readers"]["kimiazure"]["prompt_characters"] -= 700
        diff = file_of("src/0.py") + file_of("src/1.py", "+short") + file_of("src/2.py", *["+line %03d of a file" % n for n in range(120)])
        results = self.read_it(diff=diff, kimi=[transport.Unreached("x")], kimiazure=[chat("kimiazure")])
        self.assertEqual((self.told("kimi"), self.told("kimiazure")), ([1, 2], [1]))
        self.assertEqual((results["kimiazure"]["status"], results["kimiazure"]["reason"]), ("incomplete", "too_large"))


if __name__ == "__main__":
    unittest.main()
