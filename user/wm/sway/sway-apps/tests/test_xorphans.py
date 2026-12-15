"""X11 orphans (SWAY-20): detection rules, the watcher's event/check/rescue/verify flow, the connection
lifecycle that must not keep a lazy Xwayland alive, and the overview's off-screen column."""
from __future__ import annotations

import json
import os
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
os.environ.setdefault("SWAY_APPS_LOCAL_STATE_DIR", tempfile.mkdtemp())

from sway_apps import overview as ov, xorphans as xo  # noqa: E402

DP1 = (3155, 2091, 3840, 2160)
DP2 = (6995, 1179, 1440, 2560)
XC = types.SimpleNamespace(MapNotify=19, UnmapNotify=18, DestroyNotify=17, ReparentNotify=21)


def tree(managed=(), focus_output="DP-1"):
    """Two outputs; `managed` X ids become xwayland views on DP-1's workspace 19."""
    views = [{"id": 500 + i, "type": "con", "pid": 1, "name": f"w{i}", "window": xid, "nodes": [], "floating_nodes": [],
              "rect": {"x": 0, "y": 0, "width": 10, "height": 10}} for i, xid in enumerate(managed)]
    outs = [{"id": 1, "type": "output", "name": "DP-1", "current_workspace": "19", "scale": 1.5, "focus": [10],
             "rect": {"x": 2103, "y": 1394, "width": 2560, "height": 1440},
             "nodes": [{"id": 10, "type": "workspace", "name": "19", "num": 19, "nodes": views, "floating_nodes": []}]},
            {"id": 2, "type": "output", "name": "DP-2", "current_workspace": "22", "scale": 1.25, "focus": [20],
             "rect": {"x": 4663, "y": 786, "width": 1152, "height": 2048},
             "nodes": [{"id": 20, "type": "workspace", "name": "22", "num": 22, "nodes": [], "floating_nodes": []}]}]
    return {"id": 0, "type": "root", "focus": [1 if focus_output == "DP-1" else 2], "nodes": outs}


def win(xid, x=1697, y=1919, w=446, h=192, viewable=True, override_redirect=False, input_only=False,
        wm_state=None, parent_is_root=True, title="Select Setup Language"):
    return {"xid": xid, "viewable": viewable, "override_redirect": override_redirect, "input_only": input_only,
            "x": x, "y": y, "w": w, "h": h, "wm_state": wm_state, "parent_is_root": parent_is_root,
            "title": title, "class": "steam_proton"}


class FakeX:
    X = XC

    def __init__(self, windows):
        self.windows = windows        # xid -> win() dict
        self.calls: list[tuple] = []
        self.root = "ROOT"
        self.events: list = []

    def attrs(self, xid):
        w = self.windows.get(xid)
        return None if w is None else (w["viewable"], w["override_redirect"], w["input_only"])

    def details(self, xid):
        w = self.windows.get(xid)
        return None if w is None else {k: w[k] for k in ("xid", "x", "y", "w", "h", "title", "class", "parent_is_root", "wm_state")}

    orphan = xo.XSide.orphan

    def monitors(self):
        return {"DP-1": DP1, "DP-2": DP2}

    def configure(self, xid, x, y):
        self.calls.append(("configure", xid, x, y))

    def remap(self, xid):
        self.calls.append(("remap", xid))

    def pending(self):
        evs, self.events = self.events, []
        return evs

    def other_clients(self):
        return self.others

    def close(self):
        self.calls.append(("close",))


class FakeCtx:
    def __init__(self, t):
        self.t = t
        self.timers: dict[str, tuple[float, object]] = {}
        self.readers: list = []
        self.conn = object()

    def tree(self):
        return self.t

    def schedule(self, key, delay, fn):
        self.timers[key] = (delay, fn)

    def cancel(self, key):
        self.timers.pop(key, None)

    def run(self, key):
        _delay, fn = self.timers.pop(key)
        fn(self)

    def reader(self, obj, _fn):
        self.readers.append(obj)

    def drop_reader(self, obj):
        self.readers.remove(obj)


def ev(kind, xid, override=0):
    return types.SimpleNamespace(type=getattr(XC, kind), event="ROOT", window=types.SimpleNamespace(id=xid), override=override)


class Rules(unittest.TestCase):
    def test_managed_xids_walks_tiles_floats_and_scratchpad(self):
        t = tree(managed=(0x1e00004,))
        t["nodes"].append({"type": "output", "name": "__i3", "nodes": [{"type": "workspace", "name": "__i3_scratch",
                           "nodes": [], "floating_nodes": [{"id": 9, "window": 0x42, "nodes": [], "floating_nodes": []}]}]})
        self.assertEqual(xo.managed_xids(t), {0x1e00004, 0x42})

    def test_candidate_prefilter(self):
        self.assertTrue(xo.is_candidate(True, False, False))
        self.assertFalse(xo.is_candidate(True, True, False), "override-redirect = popup/menu/tooltip")
        self.assertFalse(xo.is_candidate(False, False, False), "unmapped")
        self.assertFalse(xo.is_candidate(True, False, True), "InputOnly")

    def test_is_orphan(self):
        m = {7}
        self.assertTrue(xo.is_orphan(win(5), m))
        self.assertTrue(xo.is_orphan(win(5, wm_state=0), m), "Withdrawn")
        self.assertFalse(xo.is_orphan(win(5, wm_state=1), m),
                         "WM_STATE Normal = the xwm managed it (Inno's 'Setup', a slow first commit): remapping cannot help")
        self.assertFalse(xo.is_orphan(win(7), m), "in sway's tree")
        self.assertFalse(xo.is_orphan(win(5, w=1, h=1), m), "Wine's 1x1 helper")
        self.assertFalse(xo.is_orphan(win(5, w=196, h=1), m), "Wine's 'Input' 196x1")
        self.assertFalse(xo.is_orphan(win(5, parent_is_root=False), m), "reparented away")

    def test_outside_all_and_place(self):
        mons = {"DP-1": DP1, "DP-2": DP2}
        self.assertTrue(xo.outside_all(win(1), mons), "the 2026-11-22 dialog at 1697,1919")
        self.assertFalse(xo.outside_all(win(1, x=3000, y=2100), mons), "partly on DP-1")
        self.assertEqual(xo.place(win(1), mons, "DP-2"), (6995 + (1440 - 446) // 2, 1179 + (2560 - 192) // 2))
        self.assertEqual(xo.place(win(1, x=4852, y=3101), mons, "DP-2"), (4853, 3101),
                         "on screen: 1 px, a configure to the same position heals nothing (measured)")

    def test_focused_output(self):
        self.assertEqual(xo.focused_output(tree(focus_output="DP-2")), "DP-2")
        self.assertIsNone(xo.focused_output({"nodes": []}))

    def test_other_clients_excludes_server_wm_and_self(self):
        x = xo.XSide.__new__(xo.XSide)
        x.own_base = 0x2000000
        clients = [mock.Mock(resource_base=b) for b in (0x0, 0x200000, 0x2000000)]
        x.d = mock.Mock(**{"res_query_clients.return_value": mock.Mock(clients=clients)})
        self.assertEqual(x.other_clients(), 0)
        clients.append(mock.Mock(resource_base=0x400000))
        self.assertEqual(x.other_clients(), 1)


class SessionDisplay(unittest.TestCase):
    NET_UNIX = ("Num       RefCount Protocol Flags    Type St Inode Path\n"
                "0000: 00000002 00000000 00010000 0001 01 42431 /tmp/.X11-unix/X1\n"
                "0000: 00000002 00000000 00010000 0001 01 42430 @/tmp/.X11-unix/X1\n"
                "0000: 00000002 00000000 00010000 0001 01 99999 /tmp/.X11-unix/X7\n")

    def _patch(self, fds):
        real_open = open

        def fake_open(path, *a, **k):
            if path == "/proc/net/unix":
                return mock.mock_open(read_data=self.NET_UNIX)()
            return real_open(path, *a, **k)
        return (mock.patch("os.listdir", return_value=list(fds)),
                mock.patch("os.readlink", side_effect=lambda p: fds[p.rsplit("/", 1)[1]]),
                mock.patch("builtins.open", side_effect=fake_open))

    def test_display_of_the_sway_holding_the_listen_socket(self):
        """X7 belongs to another sway: only the inode this sway holds counts."""
        p1, p2, p3 = self._patch({"3": "socket:[42430]", "4": "pipe:[5]", "5": "/dev/null"})
        with p1, p2, p3:
            self.assertEqual(xo.sway_display(4458), ":1")

    def test_no_x_socket_no_display(self):
        p1, p2, p3 = self._patch({"3": "socket:[1]"})
        with p1, p2, p3:
            self.assertIsNone(xo.sway_display(4458))


class Base(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.env = mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": self.dir})
        self.env.start()

    def tearDown(self):
        self.env.stop()

    def watcher(self, windows, auto=True):
        w = xo.Watcher(auto)
        w.x = FakeX(windows)
        return w


class StrandedFile(Base):
    def test_roundtrip_and_removal(self):
        xo._write_stranded({5: {"xid": 5, "title": "t", "class": "c"}})
        self.assertEqual(xo.read_stranded(), [{"xid": 5, "title": "t", "class": "c"}])
        xo._write_stranded({})
        self.assertFalse(xo.stranded_file().exists())
        self.assertEqual(xo.read_stranded(), [])

    def test_garbage_is_empty(self):
        xo.stranded_file().write_text("{not json")
        self.assertEqual(xo.read_stranded(), [])
        xo.stranded_file().write_text(json.dumps([{"xid": "bad"}, 3, {"xid": 9}]))
        self.assertEqual(xo.read_stranded(), [{"xid": 9}])


class Flow(Base):
    def test_orphan_confirmed_then_configured_onto_focused_output(self):
        w = self.watcher({7: win(7)})
        ctx = FakeCtx(tree(focus_output="DP-2"))
        w.check(ctx, 7, 0)
        self.assertEqual(w.x.calls, [], "never on the first look")
        ctx.run("xorphans.check.7")
        self.assertEqual(w.x.calls, [("configure", 7, *xo.place(win(7), w.x.monitors(), "DP-2"))])
        self.assertIn("xorphans.verify.7", ctx.timers)

    def test_second_step_is_unmap_map_then_stranded(self):
        w = self.watcher({7: win(7)})
        ctx = FakeCtx(tree())
        w.check(ctx, 7, 1)
        ctx.run("xorphans.verify.7")          # still an orphan after the configure
        self.assertEqual(w.x.calls[-1], ("remap", 7))
        self.assertIn(7, w.own_unmap)
        ctx.run("xorphans.verify.7")          # still an orphan after the remap
        self.assertEqual([d["xid"] for d in xo.read_stranded()], [7])
        w.check(ctx, 7, 1)
        self.assertEqual(len(w.x.calls), 2, "capped: our own MapNotify must not loop")

    def test_success_resets_attempts(self):
        """Wine reuses windows: a dialog orphaned again later starts from rescue 1."""
        w = self.watcher({7: win(7)})
        ctx = FakeCtx(tree())
        w.check(ctx, 7, 1)
        w.x.windows[7] = win(7, wm_state=1)   # the configure healed it
        ctx.run("xorphans.verify.7")
        self.assertEqual((w.rescued, w.attempts), (1, {}))

    def test_managed_on_second_look_left_alone(self):
        w = self.watcher({7: win(7)})
        ctx = FakeCtx(tree())
        w.check(ctx, 7, 0)
        ctx.t = tree(managed=(7,))
        ctx.run("xorphans.check.7")
        self.assertEqual(w.x.calls, [])

    def test_wm_state_normal_never_touched_and_needs_no_tree(self):
        w = self.watcher({7: win(7, wm_state=1)})
        ctx = FakeCtx(None)   # every managed window's MapNotify must not cost a get_tree
        ctx.tree = lambda: self.fail("tree fetched for a managed window")
        w.check(ctx, 7, 1)
        self.assertEqual(w.x.calls, [])

    def test_sway_unreachable_decides_nothing(self):
        w = self.watcher({7: win(7)})
        ctx = FakeCtx(tree())
        ctx.tree = lambda: (_ for _ in ()).throw(OSError("sway socket gone"))
        w.check(ctx, 7, 1)
        self.assertEqual(w.x.calls, [])
        self.assertIsNotNone(w.x, "an IPC error is not a lost X connection")

    def test_override_redirect_needs_no_tree(self):
        w = self.watcher({7: win(7, override_redirect=True)})
        ctx = FakeCtx(None)   # a tree fetch would blow up on None
        w.check(ctx, 7, 1)
        self.assertEqual(w.x.calls, [])

    def test_auto_rescue_off_only_lists(self):
        w = self.watcher({7: win(7)}, auto=False)
        w.check(FakeCtx(tree()), 7, 1)
        self.assertEqual(w.x.calls, [])
        self.assertEqual([d["xid"] for d in xo.read_stranded()], [7])

    def test_gone_window_ignored(self):
        w = self.watcher({})
        w.check(FakeCtx(tree()), 7, 1)
        self.assertEqual(w.x.calls, [])


class Events(Base):
    def test_map_override_schedules_late_checks(self):
        w = self.watcher({})
        ctx = FakeCtx(tree())
        w.x.events = [ev("MapNotify", 7, override=1), ev("MapNotify", 8)]
        w.on_x(ctx)
        self.assertEqual(sorted(ctx.timers), ["xorphans.check.7", "xorphans.check.8", "xorphans.late0.7", "xorphans.late1.7"])

    def test_own_unmap_keeps_stranded_foreign_unmap_drops_it(self):
        w = self.watcher({})
        ctx = FakeCtx(tree())
        w.stranded = {7: {"xid": 7}, 8: {"xid": 8}}
        w.own_unmap = {7}
        w.x.events = [ev("UnmapNotify", 7), ev("UnmapNotify", 8)]
        w.on_x(ctx)
        self.assertEqual(list(w.stranded), [7])
        self.assertEqual(w.own_unmap, set())

    def test_foreign_unmap_resets_attempts(self):
        """Stranded after 2 rescues, then the overview remaps it (or Wine hides and reuses it): a new life."""
        w = self.watcher({})
        ctx = FakeCtx(tree())
        w.attempts = {7: xo.MAX_ATTEMPTS}
        w.stranded = {7: {"xid": 7}}
        w.x.events = [ev("UnmapNotify", 7)]
        w.on_x(ctx)
        self.assertEqual((w.attempts, w.stranded), ({}, {}))

    def test_reparent_cancels_pending_checks(self):
        w = self.watcher({})
        ctx = FakeCtx(tree())
        w.x.events = [ev("MapNotify", 7, override=1)]
        w.on_x(ctx)
        w.x.events = [ev("ReparentNotify", 7)]
        w.on_x(ctx)
        self.assertEqual(ctx.timers, {})

    def test_events_of_other_windows_ignored(self):
        w = self.watcher({})
        ctx = FakeCtx(tree())
        e = ev("MapNotify", 7)
        e.event = "SOME_CHILD"
        w.x.events = [e]
        w.on_x(ctx)
        self.assertEqual(ctx.timers, {})


class Lifecycle(Base):
    """Connect only to a running Xwayland; never re-arm the one we left idle unless a new client arrived."""

    def setUp(self):
        super().setUp()
        self.connects = 0

    def _new_x(self):
        x = FakeX({})
        x.others = 1
        x.root_children = lambda: []
        x.listen = lambda: None
        self.connects += 1
        return x

    def run_presence(self, w, ctx, sd, sockets=frozenset()):
        with mock.patch.object(xo, "session_display", return_value=sd), \
             mock.patch.object(xo, "socket_set", return_value=frozenset(sockets)), \
             mock.patch.object(xo, "XSide", side_effect=lambda d: self._new_x()):
            w.presence(ctx)

    def test_no_xwayland_no_connect(self):
        w, ctx = xo.Watcher(), FakeCtx(tree())
        self.run_presence(w, ctx, None)
        self.assertIsNone(w.x)
        self.assertEqual(ctx.timers["xorphans.presence"][0], xo.PRESENCE_POLL)

    def test_idle_drop_then_no_reconnect_until_a_new_client(self):
        w, ctx = xo.Watcher(), FakeCtx(tree())
        self.run_presence(w, ctx, (":1", 100))
        self.assertEqual((self.connects, ctx.timers["xorphans.presence"][0]), (1, xo.IDLE_CHECK))
        w.x.others = 0
        self.run_presence(w, ctx, (":1", 100), sockets={"listen", "wm", "us"})
        self.assertIsNone(w.x, "dropped: no other X client")
        self.assertEqual(w.left, (100, frozenset({"listen", "wm", "us"})), "inodes recorded BEFORE our socket closed")
        self.run_presence(w, ctx, (":1", 100), sockets={"listen", "wm"})     # ours gone: nothing new
        self.assertEqual(self.connects, 1)
        self.run_presence(w, ctx, (":1", 100), sockets={"listen", "wm", "wine"})
        self.assertEqual(self.connects, 2, "a socket it did not hold when we left = a new client")

    def test_leave_and_join_at_once_is_still_a_new_client(self):
        """A count would stay equal here and hide Wine (second audit)."""
        w, ctx = xo.Watcher(), FakeCtx(tree())
        w.left = (100, frozenset({"listen", "wm", "telegram"}))
        self.run_presence(w, ctx, (":1", 100), sockets={"listen", "wm", "wine"})
        self.assertEqual(self.connects, 1)

    def test_new_xwayland_pid_connects_at_once(self):
        w, ctx = xo.Watcher(), FakeCtx(tree())
        w.left = (100, frozenset({"a"}))
        self.run_presence(w, ctx, (":1", 200), sockets={"a"})
        self.assertEqual(self.connects, 1)

    def test_xwayland_gone_forgets_the_left_pid(self):
        w, ctx = xo.Watcher(), FakeCtx(tree())
        w.left = (100, frozenset())
        self.run_presence(w, ctx, None)
        self.assertIsNone(w.left)


class OverviewGroup(unittest.TestCase):
    def test_stranded_column_on_focused_output_with_negative_ids(self):
        views = ov.build(tree(focus_output="DP-2"), [{"xid": 0x1e00004, "title": "Select Setup Language", "class": "steam_proton"}])
        dp2 = next(v for v in views if v.name == "DP-2")
        g = dp2.groups[-1]
        self.assertTrue(g.orphans)
        self.assertEqual([c.id for c in g.cards], [-0x1e00004])
        self.assertEqual(ov.orphan_xid(g.cards[0].id), 0x1e00004)
        self.assertIsNone(ov.orphan_xid(500))
        self.assertFalse(any(gg.orphans for v in views if v.name == "DP-1" for gg in v.groups))

    def test_stale_entry_of_a_managed_window_is_not_a_card(self):
        views = ov.build(tree(managed=(0x55,)), [{"xid": 0x55}])
        self.assertFalse(any(g.orphans for v in views for g in v.groups))

    def test_no_stranded_no_column_and_signature_changes(self):
        t = tree()
        plain = ov.build(t)
        self.assertFalse(any(g.orphans for v in plain for g in v.groups))
        self.assertNotEqual(ov.signature(plain), ov.signature(ov.build(t, [{"xid": 5}])))

    def test_initial_selection_never_an_orphan_card(self):
        views = ov.build(tree(), [{"xid": 5}])   # focused DP-1 has no window: only the off-screen card
        self.assertIsNone(ov.initial_selection(views))

    def test_navigation_reaches_the_orphan_card(self):
        views = ov.build(tree(managed=(0x10,)), [{"xid": 5}])
        self.assertEqual(ov.move(views, ov.initial_selection(views), "next"), -5)


if __name__ == "__main__":
    unittest.main()
