"""Host-side tests: a fake `docker` on PATH prints canned JSON; --sink captures what would be sent."""
import json
import os
import stat
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", ".."))
import notify  # noqa: E402


class Case(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.bin = os.path.join(self.d, "bin")
        os.mkdir(self.bin)
        self.sink = os.path.join(self.d, "sink.jsonl")
        self.env = {"PATH": self.bin + ":" + os.environ.get("PATH", ""), "STATE_DIRECTORY": self.d, "BB_CHAT": "-100", "BB_THREAD": "7"}
        self.old = dict(os.environ)
        os.environ.update(self.env)

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self.old)

    def docker(self, stdout, code=0):
        p = os.path.join(self.bin, "docker")
        with open(os.path.join(self.d, "out.txt"), "w") as f:
            f.write(stdout)
        with open(p, "w") as f:
            f.write(f"#!/bin/sh\ncat '{self.d}/out.txt'\nexit {code}\n")
        os.chmod(p, os.stat(p).st_mode | stat.S_IEXEC)

    def sent(self):
        if not os.path.exists(self.sink):
            return []
        return [json.loads(x) for x in open(self.sink)]

    def run_(self, what):
        return notify.main([what, "--sink", self.sink])


class DigestTests(Case):
    def test_escaped_once_per_day_with_thread(self):
        self.docker(json.dumps({"ok": True, "date": "2026-11-22", "messages": [{"child": "e", "text": "Baby <b>&</b>"}]}))
        self.assertEqual(self.run_("digest"), 0)
        self.assertEqual(self.run_("digest"), 0)  # same day again: nothing
        s = self.sent()
        self.assertEqual(len(s), 1)
        self.assertEqual(s[0], {"chat": "-100", "thread": "7", "text": "Baby <b>&</b>"})  # plain text, sent without parse_mode

    def test_failures_send_nothing_and_raise(self):
        for out, code in (("not json", 0), (json.dumps({"ok": False}), 0), ('{"ok": true}\nextra', 0), ("{}", 1),
                          (json.dumps({"ok": True, "date": "d", "messages": [{"child": "e", "text": ""}]}), 0)):
            self.docker(out, code)
            with self.assertRaises(Exception):
                self.run_("digest")
        self.assertEqual(self.sent(), [])

    def test_caps(self):
        self.docker(json.dumps({"ok": True, "date": "d", "messages": [{"child": "e", "text": "&" * 5000}]}))
        self.run_("digest")
        self.assertEqual(len(self.sent()[0]["text"]), notify.TEXT_CAP)
        self.docker(json.dumps({"ok": True, "date": "d2", "messages": [{"child": f"c{i}", "text": "x"} for i in range(9)]}))
        with self.assertRaises(RuntimeError):
            self.run_("digest")
        self.assertEqual(len(self.sent()), 1)  # refused before the first send of that run
        self.docker(json.dumps({"ok": True, "date": "d3", "messages": [{"child": "a", "text": "x"}, {"child": "b", "text": ""}]}))
        with self.assertRaises(RuntimeError):
            self.run_("digest")
        self.assertEqual(len(self.sent()), 1)  # a bad text anywhere: nothing of that run is sent

    def test_corrupt_state_starts_over(self):
        with open(os.path.join(self.d, "digest-sent.json"), "w") as f:
            f.write("{garbage")
        self.docker(json.dumps({"ok": True, "date": "d", "messages": [{"child": "e", "text": "x"}]}))
        self.assertEqual(self.run_("digest"), 0)
        self.assertEqual(len(self.sent()), 1)

    def test_live_mode_needs_thread(self):
        os.environ["BB_THREAD"] = ""
        os.environ["TELEGRAM_BOT_TOKEN"] = "t"
        self.docker(json.dumps({"ok": True, "date": "d", "messages": []}))
        with self.assertRaises(RuntimeError):
            notify.main(["digest"])


class FeedGapTests(Case):
    def test_misconfiguration_is_counted_not_paging(self):
        os.environ.pop("BB_THREAD")
        os.environ["TELEGRAM_BOT_TOKEN"] = "t"
        self.gap(True)
        self.assertEqual([notify.main(["feedgap"]) for _ in range(4)], [0, 0, 1, 0])

    def test_bad_state_shapes_repair(self):
        with open(os.path.join(self.d, "feedgap.json"), "w") as f:
            json.dump({"alerted": [], "failures": "x"}, f)
        self.gap(True)
        self.assertEqual(self.run_("feedgap"), 0)
        self.assertEqual(len(self.sent()), 1)

    def test_non_ascii_text(self):
        self.docker(json.dumps({"ok": True, "now": "x", "children": [{"child": "e", "last_id": 1, "last_start": "s", "due": True, "text": "Baby · 3 h – żółw"}]}, ensure_ascii=False))
        self.run_("feedgap")
        self.assertEqual(self.sent()[0]["text"], "Baby · 3 h – żółw")

    def gap(self, due, last_id=1, start="2026-11-23T05:00:00+00:00"):
        self.docker(json.dumps({"ok": True, "now": "x", "children": [{"child": "e", "last_id": last_id, "last_start": start, "due": due, "text": "Baby: no feed"}]}))

    def test_one_message_per_gap_and_corrected_start(self):
        self.gap(True)
        self.run_("feedgap"); self.run_("feedgap")
        self.assertEqual(len(self.sent()), 1)
        self.gap(True, start="2026-11-23T05:10:00+00:00")  # start corrected: a new pair
        self.run_("feedgap")
        self.assertEqual(len(self.sent()), 2)
        self.gap(False, last_id=2)
        self.run_("feedgap")
        self.assertEqual(len(self.sent()), 2)

    def test_state_survives_restart(self):
        self.gap(True)
        self.run_("feedgap")
        self.assertEqual(json.load(open(os.path.join(self.d, "feedgap.json")))["alerted"]["e"], [1, "2026-11-23T05:00:00+00:00"])
        self.run_("feedgap")  # a new process reads the state file
        self.assertEqual(len(self.sent()), 1)

    def test_third_failure_fails_once_then_quiet_then_reset(self):
        self.docker("boom", 1)
        self.assertEqual([self.run_("feedgap") for _ in range(5)], [0, 0, 1, 0, 0])
        self.gap(False)
        self.assertEqual(self.run_("feedgap"), 0)
        self.assertEqual(json.load(open(os.path.join(self.d, "feedgap.json")))["failures"], 0)
        self.docker("boom", 1)
        self.assertEqual([self.run_("feedgap") for _ in range(3)], [0, 0, 1])
        self.assertEqual(self.sent(), [])


if __name__ == "__main__":
    unittest.main()
