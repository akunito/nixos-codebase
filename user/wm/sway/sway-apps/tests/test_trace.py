"""trace feature: marker-gated recorder, title events, rotation, CLI on/off, show filters.
Run: python3 -m unittest discover -s tests"""
from __future__ import annotations

import argparse
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
os.environ.setdefault("SWAY_APPS_LOCAL_STATE_DIR", tempfile.mkdtemp())

from sway_apps import paths, trace  # noqa: E402
from sway_apps.watch import Registry  # noqa: E402

WIN = {"change": "floating", "container": {"id": 16, "type": "floating_con", "app_id": "zen-beta", "pid": 6760,
                                           "name": "Discover - Jellyseerr — Zen Browser", "focused": True, "sticky": False,
                                           "pinned": False, "fullscreen_mode": 0, "marks": [],
                                           "rect": {"x": 2813, "y": 1394, "width": 1140, "height": 1440}}}


def recorder(tmp: Path, max_bytes: int = 1 << 20) -> trace.Recorder:
    rec = trace.Recorder(marker=tmp / "trace.on", out=tmp / "trace.jsonl", max_bytes=max_bytes)
    rec._checked = -10  # first active() call stats the marker right away
    return rec


class RecorderTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())

    def test_off_writes_nothing(self):
        rec = recorder(self.tmp)
        rec.record("window", WIN)
        rec.command("floating enable", [{"success": True}])
        self.assertFalse((self.tmp / "trace.jsonl").exists())

    def test_on_records_window_fields(self):
        (self.tmp / "trace.on").touch()
        rec = recorder(self.tmp)
        rec.record("window", WIN)
        line = json.loads((self.tmp / "trace.jsonl").read_text().splitlines()[0])
        self.assertEqual((line["ev"], line["change"], line["id"], line["type"], line["app"]),
                         ("window", "floating", 16, "floating_con", "zen-beta"))
        self.assertEqual(line["rect"], [2813, 1394, 1140, 1440])
        self.assertTrue(line["focused"])
        self.assertRegex(line["t"], r"^\d\d:\d\d:\d\d\.\d{3}$")

    def test_title_event_and_x11_class(self):
        (self.tmp / "trace.on").touch()
        rec = recorder(self.tmp)
        body = {"change": "title", "container": {"id": 3, "type": "con", "app_id": None, "name": "x",
                                                 "window_properties": {"class": "Steam"}, "rect": {}}}
        rec.record("window:title", body)
        line = json.loads((self.tmp / "trace.jsonl").read_text())
        self.assertEqual((line["ev"], line["change"], line["app"]), ("window", "title", "Steam"))

    def test_command_hook_records_errors(self):
        (self.tmp / "trace.on").touch()
        rec = recorder(self.tmp)
        rec.command("[con_id=7] move to workspace 30", [{"success": False, "error": "Can't move sticky container"}])
        line = json.loads((self.tmp / "trace.jsonl").read_text())
        self.assertEqual((line["ev"], line["ok"]), ("cmd", False))
        self.assertIn("sticky", line["error"])

    def test_marker_removed_stops_recording(self):
        (self.tmp / "trace.on").touch()
        rec = recorder(self.tmp)
        rec.record("workspace", {"change": "focus", "current": {"name": "11"}, "old": {"name": "21"}})
        (self.tmp / "trace.on").unlink()
        rec._checked = -10
        rec.record("workspace", {"change": "focus", "current": {"name": "21"}, "old": {"name": "11"}})
        self.assertEqual(len((self.tmp / "trace.jsonl").read_text().splitlines()), 1)

    def test_rotation(self):
        (self.tmp / "trace.on").touch()
        rec = recorder(self.tmp, max_bytes=300)
        for _ in range(6):
            rec.record("window", WIN)
        self.assertTrue((self.tmp / "trace.jsonl.1").exists())
        self.assertLess((self.tmp / "trace.jsonl").stat().st_size, 600)


class RegistryTests(unittest.TestCase):
    def test_title_suffix_not_subscribed_but_dispatched(self):
        reg = Registry()
        seen = []
        trace_rec = trace.Recorder(marker=Path(tempfile.mkdtemp()) / "none", out=Path(tempfile.mkdtemp()) / "t.jsonl")
        reg.on("window:title", lambda body, _ctx: seen.append(body["change"]))
        reg.on("window", lambda body, _ctx: seen.append("plain"))
        reg.command_hook = trace_rec.command
        self.assertEqual(reg.events(), ["binding", "shutdown", "window"] if reg.verbs else ["shutdown", "window"])
        reg.dispatch("window:title", {"change": "title"})
        self.assertEqual(seen, ["title"])

    def test_setup_registers_every_event_and_hook(self):
        reg = Registry()
        trace.setup_watch(reg)
        self.assertEqual(set(reg.handlers), set(trace.EVENTS))
        self.assertIsNotNone(reg.command_hook)
        self.assertEqual(reg.events(), ["binding", "mode", "shutdown", "window", "workspace"])


class CliTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self._saved = (paths.TRACE_MARKER, paths.TRACE_FILE, paths.APP_TOGGLE_DEBUG_MARKER)
        paths.TRACE_MARKER = self.tmp / "trace.on"
        paths.TRACE_FILE = self.tmp / "trace.jsonl"
        paths.APP_TOGGLE_DEBUG_MARKER = self.tmp / "cfg" / "sway" / "app-toggle.debug"
        trace._daemon_active = lambda: True

    def tearDown(self):
        paths.TRACE_MARKER, paths.TRACE_FILE, paths.APP_TOGGLE_DEBUG_MARKER = self._saved

    def test_on_off_flip_both_markers(self):
        d = trace.set_on(True)
        self.assertTrue(d["on"] and d["app_toggle_debug"])
        self.assertTrue(paths.APP_TOGGLE_DEBUG_MARKER.exists())
        d = trace.set_on(False)
        self.assertFalse(d["on"] or d["app_toggle_debug"])
        self.assertFalse(paths.TRACE_MARKER.exists())
        trace.set_on(False)  # idempotent

    def test_show_filters(self):
        recs = [{"t": "11:41:38.508", "ev": "workspace", "change": "focus", "ws": "11", "old": "21"},
                {"t": "11:41:39.716", "ev": "window", "change": "title", "id": 16, "app": "zen-beta", "title": "Discover"},
                {"t": "11:41:39.716", "ev": "window", "change": "floating", "id": 16, "app": "zen-beta", "title": "Discover",
                 "type": "floating_con", "rect": [1, 2, 3, 4], "sticky": True},
                {"t": "11:41:40.000", "ev": "window", "change": "focus", "id": 9, "app": "kitty", "title": "tmux"},
                {"t": "11:41:41.000", "ev": "cmd", "cmd": "floating enable", "ok": True}]
        paths.TRACE_FILE.write_text("".join(json.dumps(r) + "\n" for r in recs) + "garbage\n")
        self.assertEqual(len(trace.read()), 5)
        self.assertEqual([r["t"] for r in trace.select(trace.read(), since="11:41:39")][0], "11:41:39.716")
        zen = trace.select(trace.read(), app="zen-beta", titles=False)
        self.assertEqual([r["ev"] for r in zen], ["workspace", "window", "cmd"])
        self.assertEqual(zen[1]["change"], "floating")
        self.assertEqual(len(trace.select(trace.read(), last=2)), 2)
        out = io.StringIO()
        with redirect_stdout(out):
            trace._cli_show(argparse.Namespace(json=False, lines=0, since=None, app=None, no_title=True))
        text = out.getvalue()
        self.assertIn("#16 floating_con zen-beta", text)
        self.assertIn("sticky", text)
        self.assertNotIn("title     ", text)
        self.assertIn("cmd        ok  floating enable", text)


if __name__ == "__main__":
    unittest.main()
