"""outputguard: sway-vs-kernel mismatch detection, repair plan, escalation (fake DRM sysfs + fake ctx)."""
from __future__ import annotations

import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
os.environ.setdefault("SWAY_APPS_LOCAL_STATE_DIR", tempfile.mkdtemp())

from sway_apps import outputguard as og  # noqa: E402


def out(name, w, h, hz, active=True, power=True):
    return {"name": name, "active": active, "power": power, "current_mode": {"width": w, "height": h, "refresh": hz}}


DP1 = lambda **k: out("DP-1", 3840, 2160, 120000, **k)  # noqa: E731
DP2 = lambda **k: out("DP-2", 2560, 1440, 144000, **k)  # noqa: E731


class FakeDrm:
    def __init__(self):
        self.root = Path(tempfile.mkdtemp())
        og.DRM = self.root

    def set(self, conn, status="connected", enabled="enabled", dpms="On", card="card1"):
        d = self.root / f"{card}-{conn}"
        d.mkdir(exist_ok=True)
        (d / "status").write_text(status + "\n")
        (d / "enabled").write_text(enabled + "\n")
        (d / "dpms").write_text(dpms + "\n")


class FakeCtx:
    """Runs the guard's timers in virtual time; sway commands are recorded and may flip the fake kernel state."""

    def __init__(self, outputs, on_command=None):
        self._outputs = outputs
        self.commands: list[str] = []
        self.timers: dict[str, tuple[float, object]] = {}
        self.now = 0.0
        self.on_command = on_command
        self.conn = self

    def outputs(self):
        return self._outputs

    def command(self, cmd):
        self.commands.append(cmd)
        if self.on_command:
            self.on_command(cmd)
        return [{"success": True}]

    def schedule(self, key, delay, fn):
        self.timers[key] = (self.now + delay, fn)

    def run(self, until):
        while self.timers:
            key, (due, fn) = min(self.timers.items(), key=lambda kv: kv[1][0])
            if due > until:
                break
            del self.timers[key]
            self.now = due
            fn(self)


class Detection(unittest.TestCase):
    def setUp(self):
        self.drm = FakeDrm()

    def test_disabled_connector_while_sway_drives_is_broken(self):
        self.drm.set("DP-1", enabled="disabled", dpms="Off")
        self.drm.set("DP-2")
        self.assertEqual([o["name"] for o in og.broken([DP1(), DP2()])], ["DP-1"])

    def test_sway_power_off_is_not_broken(self):  # swayidle DPMS: kernel off is expected
        self.drm.set("DP-1", enabled="disabled", dpms="Off")
        self.assertEqual(og.broken([DP1(power=False)]), [])

    def test_inactive_and_disconnected_ignored(self):
        self.drm.set("DP-1", enabled="disabled")
        self.drm.set("DP-2", status="disconnected", enabled="disabled")
        self.assertEqual(og.broken([DP1(active=False), DP2()]), [])

    def test_prefers_connected_card(self):  # card0 (iGPU) has the same connector name, disconnected
        self.drm.set("DP-1", status="disconnected", enabled="disabled", card="card0")
        self.drm.set("DP-1")
        self.assertEqual(og.broken([DP1()]), [])


class Plan(unittest.TestCase):
    def test_off_then_cheapest_link_first(self):
        steps = og.plan([DP1(), DP2()])
        self.assertEqual(steps[0], (0.0, "output DP-1 power off; output DP-2 power off"))
        self.assertEqual(steps[1:], [(og.OFF_HOLD, "output DP-2 power on"), (og.STEP, "output DP-1 power on")])


class Repair(unittest.TestCase):
    def setUp(self):
        self.drm = FakeDrm()
        self.drm.set("DP-1", enabled="disabled", dpms="Off")
        self.drm.set("DP-2", enabled="disabled", dpms="Off")
        og._notify = lambda text: None

    def fixing(self, cmd):
        if cmd.endswith("power on"):
            self.drm.set(cmd.split()[1])

    def test_repairs_after_settle(self):
        ctx = FakeCtx([DP1(), DP2()], self.fixing)
        g = og.Guard()
        g.check(ctx)
        self.assertEqual(ctx.commands, [])  # waits SETTLE first
        ctx.run(100)
        self.assertEqual(ctx.commands, ["output DP-1 power off; output DP-2 power off",
                                        "output DP-2 power on", "output DP-1 power on"])
        self.assertEqual((g.attempt, g.busy), (0, False))

    def test_transient_mismatch_is_left_alone(self):
        ctx = FakeCtx([DP1(), DP2()])
        g = og.Guard()
        g.check(ctx)
        self.drm.set("DP-1"); self.drm.set("DP-2")  # modeset finished on its own
        ctx.run(100)
        self.assertEqual(ctx.commands, [])

    def test_repeated_triggers_do_not_postpone_confirm(self):
        ctx = FakeCtx([DP1(), DP2()], self.fixing)
        g = og.Guard()
        for t in range(10):  # a uevent storm: check every second
            ctx.now = float(t)
            g.check(ctx)
        self.assertEqual(ctx.timers["outputguard.confirm"][0], og.SETTLE)

    def test_escalates_to_all_outputs_then_gives_up(self):
        self.drm.set("DP-2")  # only DP-1 broken, never recovers
        ctx = FakeCtx([DP1(), DP2()])
        g = og.Guard()
        g.check(ctx)
        ctx.run(10_000)
        offs = [c for c in ctx.commands if c.endswith("power off")]
        self.assertEqual(offs[0], "output DP-1 power off")
        self.assertTrue(all(c == "output DP-1 power off; output DP-2 power off" for c in offs[1:]))
        self.assertEqual(len(offs), len(og.BACKOFF) + 1)
        self.assertTrue(g.gave_up)
        g.check(ctx); ctx.run(20_000)
        self.assertEqual(len([c for c in ctx.commands if c.endswith("power off")]), len(offs))  # stays quiet
        self.drm.set("DP-1")
        g.check(ctx)
        self.assertEqual((g.gave_up, g.attempt), (False, 0))


class FloodCounterTest(unittest.TestCase):
    def test_threshold_window_and_cooldown(self):
        c = og.FloodCounter(window=10, threshold=100, cooldown=600)
        self.assertFalse(any(c.add(10, t) for t in range(10)))  # 100 in 10 s: not above
        self.assertTrue(c.add(1, 9.5))  # 101 in the window
        self.assertEqual(c.tripped, 101)
        self.assertFalse(any(c.add(50, 10 + t) for t in range(500)))  # flood goes on: held
        self.assertEqual(c.since_fire, 25_000)
        self.assertTrue(c.add(200, 610.0))  # cooldown over, still flooding

    def test_slow_trickle_never_fires(self):
        c = og.FloodCounter(window=10, threshold=100, cooldown=600)
        self.assertFalse(any(c.add(5, t) for t in range(3600)))  # 5/s = 50 per window

    def test_simulate_replays_journal_dump(self):
        lines = ["[  100.000000] nixosaku kernel: amdgpu 0000:03:00.0: [drm] No EDID found on connector: DP-1"]
        lines += [f"[  {100 + i * 0.01:.6f}] nixosaku kernel: amdgpu 0000:03:00.0: [drm] Adding stream 0000000012 to context failed with err 28!"
                  for i in range(70_000)]  # 100 lines/s for 700 s
        res = og.simulate(lines)
        self.assertEqual(res[0]["matched"], 70_000)
        self.assertEqual([round(r["t"], 2) for r in res[1:]], [101.0, 702.0])  # cooldown ends at 701, window refills in 1.01 s


class FakeSub:
    """subprocess stand-in: run() writes nothing, Popen() is a sudo -n that fails at once (no NOPASSWD rule)."""
    PIPE = DEVNULL = -1
    TimeoutExpired = og.subprocess.TimeoutExpired

    def __init__(self):
        self.calls = []

    def run(self, cmd, **kw):
        self.calls.append(cmd)
        return type("P", (), {"returncode": 1 if cmd[0] == "sudo" else 0, "stderr": b"a password is required"})()

    def Popen(self, cmd, **kw):
        self.calls.append(cmd)
        import io
        return type("P", (), {"wait": lambda s, timeout=None: 1, "poll": lambda s: 1,
                              "stderr": io.BytesIO(b"sudo: a password is required")})()


class FloodRepair(unittest.TestCase):
    def setUp(self):
        self.drm = FakeDrm()
        self.drm.set("DP-1", enabled="disabled", dpms="Off")
        self.drm.set("DP-2")
        self.notes = []
        og._notify = self.notes.append
        self.sub = FakeSub()
        self._real_sub = og.subprocess
        og.subprocess = self.sub

    def tearDown(self):
        og.subprocess = self._real_sub
        og._now = og.time.monotonic

    def test_fire_snapshots_cycles_once_and_holds(self):
        ctx = FakeCtx([DP1(), DP2()])  # never recovers
        og._now = lambda: ctx.now
        g = og.Guard()
        fw = og.FloodWatch(g)
        fw.counter.add(500, 0.0)
        fw.fire(ctx)
        fw.counter.add(1000, 5.0)  # flood continues after the cycle
        ctx.run(30)
        offs = [c for c in ctx.commands if c.endswith("power off")]
        self.assertEqual(offs, ["output DP-1 power off; output DP-2 power off"])
        snaps = sorted(og.paths.LOCAL_STATE_DIR.glob("err28-*"))
        self.assertTrue(snaps)
        d = snaps[-1]
        for f in ("outputs.json", "connectors.txt", "kernel.log", "amdgpu-debugfs.txt", "drm_info.txt", "guard.json", "summary.txt"):
            self.assertTrue((d / f).exists(), f)
        self.assertIn("needs root", (d / "amdgpu-debugfs.txt").read_text())
        self.assertIn("needs root", (d / "summary.txt").read_text())
        self.assertEqual(len(self.notes), 1)
        for t in range(30, 590, 20):  # the 20 s poll keeps finding DP-1 broken
            ctx.now = float(t)
            g.check(ctx)
            ctx.run(t + 19)
        self.assertEqual(len([c for c in ctx.commands if c.endswith("power off")]), 1)  # held 10 min
        ctx.run(700)
        self.assertGreater(len([c for c in ctx.commands if c.endswith("power off")]), 1)  # hold over: guard resumes

    def test_flood_stopped_releases_hold(self):
        ctx = FakeCtx([DP1(), DP2()])
        og._now = lambda: ctx.now
        g = og.Guard()
        fw = og.FloodWatch(g)
        fw.counter.add(500, 0.0)
        fw.fire(ctx)
        ctx.run(30)  # no err-28 lines after the cycle
        self.assertEqual(g.hold_until, 0.0)
        g.check(ctx)
        ctx.run(60)
        self.assertGreater(len([c for c in ctx.commands if c.endswith("power off")]), 1)


if __name__ == "__main__":
    unittest.main()
