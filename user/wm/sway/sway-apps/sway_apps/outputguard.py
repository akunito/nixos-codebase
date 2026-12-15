"""Output guard: repair outputs sway drives while the kernel has no CRTC on them.

Measured on DESK 2026-10-19 (RX 9070 XT; Odyssey G70NC 4K@120 on DP-1, NSL 1440p@144 on DP-2): on monitor
wake amdgpu rejected every modeset with "Adding stream … to context failed with err 28" (ENOSPC, ~180k kernel
lines in 2 min; the EDID read on DP-1 failed too). Afterwards sway reported both outputs active + power on while
/sys/class/drm/card1-DP-*/enabled was "disabled" and dpms "Off": black screens, grim hung. Two suspend/resume
cycles did not help: after-resume lives in swayidle, which the idle inhibitor stops, and `power on` on an output
sway already thinks is on changes nothing. What fixed it: `output * power off`, 2 s, power on DP-2, 3 s, DP-1.

Triggers: DRM uevents (kernel netlink, no udev needed), a resume (CLOCK_BOOTTIME pulls ahead of
CLOCK_MONOTONIC) and a POLL backstop, since a DP monitor leaving standby does not always raise a uevent.
A mismatch must survive SETTLE (a modeset in flight reads "disabled" for a moment) before a repair.
Attempt 1 cycles only the broken outputs, later attempts all of them (err 28 is a shared-resource failure).

err-28 flood detector (AINF-444, 2026-10-22; instrumentation, root cause still unproven): 2026-10-19 logged
45 522 err-28 lines in one hour while sway looped on modesets, and the flood rotated the context out of the
journal. A `journalctl -k -f --grep` child (journald does the matching; the watch loop wakes only on matching
lines, zero cost when quiet; /dev/kmsg is not readable: dmesg_restrict=1) feeds FloodCounter. More than
FLOOD_THRESHOLD lines in FLOOD_WINDOW s, at most once per FLOOD_COOLDOWN:
  1. snapshot to ~/.local/state/sway-apps/err28-<YYYYmmdd-HHMMSS>/ (outputs.json, connectors.txt, kernel.log =
     last 200 kernel lines, amdgpu-debugfs.txt = dtn_log + atomic state via the root helper, drm_info.txt,
     guard.json, summary.txt; newest KEEP_SNAPSHOTS kept),
  2. drm.debug=0x14 (KMS|ATOMIC) for DRM_DEBUG_HOLD s through `sudo -n sway-apps-drmdiag pulse` — the helper
     restores the old value itself, so a dying daemon cannot leave debug on — then drm-debug.log,
  3. one power-cycle of every driven output, then Guard.hold_until: no cycle at all for FLOOD_COOLDOWN while the
     flood goes on (the 2026-10-19 repair loop was part of the storm); a flood that stopped releases the hold,
  4. one notify-send + one WARNING summary line in sway-apps.log / journal.
Without the sudo rule (system/wm/sway-apps-helper.nix) 1 records "needs root" and 2 is skipped.
Offline check: `sway-apps outputguard flood-sim <journalctl -k -o short-monotonic dump>`.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import socket
import subprocess
import time
from collections import deque
from pathlib import Path
from typing import Any

from . import log, monitors as mon, paths

_log = log.get("outputguard")

SETTINGS_KEY = "outputguard"
SETTINGS_DEFAULTS: dict = {"enabled": True, "err28_flood": True}

DRM = Path(os.environ.get("SWAY_APPS_DRM_SYSFS", "/sys/class/drm"))
POLL = 20.0
SETTLE = 4.0
UEVENT_DELAY = 2.0
OFF_HOLD = 2.0
STEP = 3.0
VERIFY = 5.0
BACKOFF = (10.0, 30.0, 60.0, 120.0)  # wait before attempts 2..5; then give up until healthy
RESUME_JUMP = 2.0
NETLINK_KOBJECT_UEVENT = 15

FLOOD_GREP = "Adding stream .* failed with err 28"  # PCRE for journalctl --grep and Python re alike
FLOOD_RE = re.compile(FLOOD_GREP)
FLOOD_WINDOW = 10.0
FLOOD_THRESHOLD = 100  # > this many lines in FLOOD_WINDOW; 2026-10-19 peaked at ~1500/s
FLOOD_COOLDOWN = 600.0
FLOOD_RESTART = 60.0  # journalctl follower died: retry after
DRM_DEBUG_MASK = "0x14"
DRM_DEBUG_HOLD = 30
DRM_DEBUG_LINES = 20000  # cap of drm-debug.log (0x14 during a modeset loop is huge)
KEEP_SNAPSHOTS = 12
DIAG_HELPER = "sway-apps-drmdiag"  # root helper, system/wm/sway-apps-helper.nix
_TS = re.compile(r"\s*\[?\s*(\d+(?:\.\d+)?)\]?\s")
_now = time.monotonic  # tests swap in virtual time


def _read(p: Path) -> str | None:
    try:
        return p.read_text().strip()
    except OSError:
        return None


def connector_dir(name: str) -> Path | None:
    for c in sorted(DRM.glob(f"card*-{name}")):
        if _read(c / "status") == "connected":
            return c
    return None


def _driven(o: dict[str, Any]) -> bool:
    return bool(o.get("active")) and bool(o.get("power", o.get("dpms", True))) and not mon.skip_output(o.get("name", ""))


def broken(outputs: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Outputs sway drives (active, power on) whose connected connector the kernel reports disabled."""
    out = []
    for o in outputs:
        if not _driven(o):
            continue
        c = connector_dir(o["name"])
        if c is not None and _read(c / "enabled") == "disabled":
            out.append(o)
    return out


def _pixel_rate(o: dict[str, Any]) -> int:
    m = o.get("current_mode") or {}
    return (m.get("width") or 0) * (m.get("height") or 0) * (m.get("refresh") or 0)


def plan(targets: list[dict[str, Any]]) -> list[tuple[float, str]]:
    """(delay before, sway command): all off, then on one at a time, cheapest link first (DP-2 before DP-1 here)."""
    names = [o["name"] for o in targets]
    steps: list[tuple[float, str]] = [(0.0, "; ".join(f"output {n} power off" for n in names))]
    for i, o in enumerate(sorted(targets, key=_pixel_rate)):
        steps.append((OFF_HOLD if i == 0 else STEP, f"output {o['name']} power on"))
    return steps


def status(outputs: list[dict[str, Any]]) -> list[dict[str, Any]]:
    rows = []
    for o in outputs:
        if mon.skip_output(o.get("name", "")):
            continue
        c = connector_dir(o["name"])
        rows.append({
            "output": o["name"], "active": bool(o.get("active")), "power": bool(o.get("power", o.get("dpms", True))),
            "connector": c.name if c else None, "kernel_enabled": _read(c / "enabled") if c else None,
            "kernel_dpms": _read(c / "dpms") if c else None,
        })
    bad = {o["name"] for o in broken(outputs)}
    for r in rows:
        r["broken"] = r["output"] in bad
    return rows


def _notify(text: str) -> None:
    subprocess.run(["notify-send", "-t", "8000", "sway-apps", text], check=False)


def _uevent_socket() -> socket.socket | None:
    try:
        s = socket.socket(socket.AF_NETLINK, socket.SOCK_DGRAM | socket.SOCK_NONBLOCK, NETLINK_KOBJECT_UEVENT)
        s.bind((0, 1))  # group 1 = raw kernel uevents; readable without privileges
        return s
    except OSError as exc:
        _log.warning("uevent socket unavailable (%s); polling only", exc)
        return None


def _clock_gap() -> float:
    return time.clock_gettime(time.CLOCK_BOOTTIME) - time.clock_gettime(time.CLOCK_MONOTONIC)


class Guard:
    def __init__(self) -> None:
        self.attempt = 0
        self.busy = False
        self.confirm_pending = False
        self.gave_up = False
        self.steps: list[tuple[float, str]] = []
        self.gap = _clock_gap()
        self.sock: socket.socket | None = None
        self.hold_until = 0.0
        self.flood_cycle = False
        self.flood: FloodWatch | None = None

    # ---- triggers ------------------------------------------------------------
    def _resumed(self) -> bool:
        g = _clock_gap()
        jumped = g - self.gap > RESUME_JUMP
        self.gap = g
        return jumped

    def on_uevent(self, ctx) -> None:
        drm = False
        while True:
            try:
                msg = self.sock.recv(8192)
            except BlockingIOError:
                break
            except OSError:
                return
            if b"\0SUBSYSTEM=drm\0" in msg:
                drm = True
        if self._resumed():
            _log.info("resume detected")
            drm = True
        if drm:
            ctx.schedule("outputguard.check", UEVENT_DELAY, self.check)

    def poll(self, ctx) -> None:
        if self._resumed():
            _log.info("resume detected")
        self.check(ctx)
        ctx.schedule("outputguard.poll", POLL, self.poll)

    # ---- decision ------------------------------------------------------------
    def check(self, ctx) -> None:
        if self.busy or self.confirm_pending:
            return
        if not broken(ctx.conn.outputs()):
            self._healthy()
            return
        self.confirm_pending = True
        ctx.schedule("outputguard.confirm", SETTLE, self.confirm)

    def _healthy(self) -> None:
        if self.attempt or self.gave_up:
            _log.warning("outputs healthy again (after %d repair attempt(s))", self.attempt)
        self.attempt = 0
        self.gave_up = False

    def confirm(self, ctx) -> None:
        self.confirm_pending = False
        if self.busy or self.gave_up:
            return
        wait = self.hold_until - _now()
        if wait > 0:
            self.confirm_pending = True
            ctx.schedule("outputguard.confirm", wait, self.confirm)
            return
        outs = ctx.conn.outputs()
        bad = broken(outs)
        if not bad:
            self._healthy()
            return
        self.attempt += 1
        targets = bad if self.attempt == 1 else [o for o in outs if _driven(o)]
        _log.warning("sway drives %s but the kernel has them disabled; repair attempt %d on %s",
                     [o["name"] for o in bad], self.attempt, [o["name"] for o in targets])
        self.busy = True
        self.steps = plan(targets)
        self._step(ctx)

    def _step(self, ctx) -> None:
        _delay, cmd = self.steps.pop(0)
        res = ctx.command(cmd)
        if not all(r.get("success") for r in res):
            _log.warning("%s -> %s", cmd, res)
        if self.steps:
            ctx.schedule("outputguard.step", self.steps[0][0], self._step)
        else:
            ctx.schedule("outputguard.verify", VERIFY, self.verify)

    def verify(self, ctx) -> None:
        self.busy = False
        bad = broken(ctx.conn.outputs())
        if self.flood_cycle:
            self.flood_cycle = False
            n = self.flood.counter.since_fire if self.flood else 0
            if n == 0:
                self.hold_until = 0.0
            _log.warning("err-28 flood cycle done: broken now %s; %d err-28 lines since the flood fired; %s",
                         [o["name"] for o in bad], n,
                         "flood stopped, guard resumes" if n == 0 else f"no further cycle for {FLOOD_COOLDOWN / 60:.0f} min")
            if not bad:
                self.attempt = 0
            return
        if not bad:
            _log.warning("repair attempt %d restored the outputs", self.attempt)
            _notify(f"Monitors restored (kernel had disabled them; attempt {self.attempt})")
            self.attempt = 0
            return
        if self.attempt > len(BACKOFF):
            self.gave_up = True
            _log.error("giving up after %d attempts; still broken: %s", self.attempt, [o["name"] for o in bad])
            _notify(f"Monitors still dark after {self.attempt} repairs: {', '.join(o['name'] for o in bad)}")
            return
        self.confirm_pending = True
        ctx.schedule("outputguard.confirm", BACKOFF[self.attempt - 1], self.confirm)

    def flood_repair(self, ctx) -> str:
        """One cycle of every driven output; holds every further cycle (own or escalation) for FLOOD_COOLDOWN."""
        self.hold_until = _now() + FLOOD_COOLDOWN
        if self.busy:
            return "cycle skipped (repair already running)"
        targets = [o for o in ctx.conn.outputs() if _driven(o)]
        if not targets:
            return "cycle skipped (no driven outputs)"
        self.busy = True
        self.flood_cycle = True
        self.steps = plan(targets)
        self._step(ctx)
        return "cycled " + ",".join(o["name"] for o in targets)


# --------------------------------------------------------------------------
# err-28 flood detector

class FloodCounter:
    """Sliding-window line counter; trips once, then only counts (since_fire) until the cooldown ends."""

    def __init__(self, window: float = FLOOD_WINDOW, threshold: int = FLOOD_THRESHOLD,
                 cooldown: float = FLOOD_COOLDOWN) -> None:
        self.window, self.threshold, self.cooldown = window, threshold, cooldown
        self.buckets: deque[tuple[float, int]] = deque()
        self.total = 0
        self.fired_at: float | None = None
        self.tripped = 0
        self.since_fire = 0

    def add(self, n: int, now: float) -> bool:
        if self.fired_at is not None and now - self.fired_at < self.cooldown:
            self.since_fire += n
            return False
        b = self.buckets
        b.append((now, n))
        self.total += n
        lim = now - self.window
        while b[0][0] <= lim:
            self.total -= b.popleft()[1]
        if self.total <= self.threshold:
            return False
        self.fired_at, self.tripped, self.since_fire = now, self.total, 0
        b.clear()
        self.total = 0
        return True


def _journalctl() -> str:
    return shutil.which("journalctl") or "/run/current-system/sw/bin/journalctl"


def _run_to(path: Path, cmd: list[str], timeout: float = 10.0) -> int:
    with open(path, "wb") as f:
        try:
            p = subprocess.run(cmd, stdout=f, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=timeout)
        except (OSError, subprocess.TimeoutExpired) as exc:
            f.write(f"\n# {' '.join(cmd)}: {exc}\n".encode())
            return -1
        if p.returncode:
            f.write(f"\n# {' '.join(cmd)}: rc={p.returncode} {p.stderr.decode(errors='replace').strip()}\n".encode())
    return p.returncode


def _prune_snapshots() -> None:
    old = sorted(paths.LOCAL_STATE_DIR.glob("err28-*"))[:-(KEEP_SNAPSHOTS - 1)]  # room for the one being written
    for d in old:
        shutil.rmtree(d, ignore_errors=True)


def snapshot(d: Path, ctx, guard: Guard) -> None:
    d.mkdir(parents=True, exist_ok=True)
    try:
        outs = ctx.conn.outputs()
        (d / "outputs.json").write_text(json.dumps(outs, indent=1))
    except Exception as exc:
        outs = []
        (d / "outputs.json").write_text(json.dumps({"error": repr(exc)}))
    lines = []
    for c in sorted(DRM.glob("card*-*")):
        lines.append(f"{c.name}: status={_read(c / 'status')} enabled={_read(c / 'enabled')} dpms={_read(c / 'dpms')}")
        modes = (_read(c / "modes") or "").splitlines()[:10]
        if modes:
            lines.append("  modes: " + " ".join(modes))
    (d / "connectors.txt").write_text("\n".join(lines) + "\n")
    _run_to(d / "kernel.log", [_journalctl(), "-k", "-n", "200", "-o", "short-monotonic", "-q", "--no-pager"])
    if _run_to(d / "amdgpu-debugfs.txt", ["sudo", "-n", DIAG_HELPER, "snapshot"]):
        with open(d / "amdgpu-debugfs.txt", "a") as f:
            f.write(f"# needs root: NOPASSWD sudo rule for /run/current-system/sw/bin/{DIAG_HELPER} missing?\n")
    if shutil.which("drm_info"):
        _run_to(d / "drm_info.txt", ["drm_info"])
    else:
        (d / "drm_info.txt").write_text("drm_info not in PATH\n")
    (d / "guard.json").write_text(json.dumps({
        "attempt": guard.attempt, "busy": guard.busy, "gave_up": guard.gave_up,
        "hold_remaining": max(0.0, guard.hold_until - _now()), "status": status(outs) if outs else [],
    }, indent=1))


class FloodWatch:
    def __init__(self, guard: Guard) -> None:
        self.guard = guard
        guard.flood = self
        self.counter = FloodCounter()
        self.proc: subprocess.Popen | None = None
        self.debug_proc: subprocess.Popen | None = None
        self.debug_since = 0.0
        self.debug_dir: Path | None = None

    def start(self, owner) -> None:
        """owner: the Registry at setup, the Ctx on a restart (both have .reader)."""
        try:
            self.proc = subprocess.Popen(
                [_journalctl(), "-k", "-f", "-n0", "-q", "-o", "cat", "--grep", FLOOD_GREP],
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL)
        except OSError as exc:
            _log.warning("err-28 detector off: %s", exc)
            return
        os.set_blocking(self.proc.stdout.fileno(), False)
        owner.reader(self.proc.stdout, self.on_lines)

    def on_lines(self, ctx) -> None:
        fd = self.proc.stdout.fileno()
        n = 0
        eof = False
        while True:
            try:
                chunk = os.read(fd, 65536)
            except BlockingIOError:
                break
            if not chunk:
                eof = True
                break
            n += chunk.count(b"\n")
        if n and self.counter.add(n, _now()):
            self.fire(ctx)
        if eof:
            ctx.drop_reader(self.proc.stdout)
            self.proc.stdout.close()
            _log.warning("err-28 journal follower exited rc=%s; restart in %.0f s", self.proc.wait(), FLOOD_RESTART)
            ctx.schedule("outputguard.flood_restart", FLOOD_RESTART, self.start)

    def fire(self, ctx) -> None:
        d = paths.LOCAL_STATE_DIR / time.strftime("err28-%Y%m%d-%H%M%S")
        try:
            _prune_snapshots()
            snapshot(d, ctx, self.guard)
        except Exception as exc:
            _log.exception("err-28 snapshot failed: %s", exc)
        dbg = self._debug_pulse(ctx, d)
        try:
            cyc = self.guard.flood_repair(ctx)
        except Exception as exc:
            cyc = f"cycle failed ({exc})"
            self.guard.busy = self.guard.flood_cycle = False
        until = time.strftime("%H:%M", time.localtime(time.time() + FLOOD_COOLDOWN))
        line = (f"amdgpu err-28 flood: {self.counter.tripped} lines in {FLOOD_WINDOW:.0f} s; snapshot {d}; "
                f"drm.debug {dbg}; {cyc}; next flood action not before {until}")
        _log.warning("%s", line)
        try:
            (d / "summary.txt").write_text(line + "\n")
        except OSError:
            pass
        _notify(f"amdgpu err-28 flood ({self.counter.tripped}/{FLOOD_WINDOW:.0f} s): diagnostics in {d.name}; "
                f"outputs cycled once, no more cycles until {until}")

    def _debug_pulse(self, ctx, d: Path) -> str:
        if self.debug_proc is not None and self.debug_proc.poll() is None:
            return "already on"
        try:
            p = subprocess.Popen(["sudo", "-n", DIAG_HELPER, "pulse", str(DRM_DEBUG_HOLD)],
                                 stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL)
        except OSError as exc:
            return f"skipped ({exc})"
        try:  # sudo -n without a rule fails at once; a working pulse sleeps DRM_DEBUG_HOLD
            rc = p.wait(timeout=0.5)
            err = p.stderr.read().decode(errors="replace").strip()
            return f"skipped (needs root: rc={rc} {err})"
        except subprocess.TimeoutExpired:
            pass
        self.debug_proc, self.debug_since, self.debug_dir = p, time.time(), d
        ctx.schedule("outputguard.drmdebug_done", DRM_DEBUG_HOLD + 2, self._debug_done)
        return f"{DRM_DEBUG_MASK} for {DRM_DEBUG_HOLD} s"

    def _debug_done(self, ctx) -> None:
        p = self.debug_proc
        if p is not None and p.poll() is None:
            ctx.schedule("outputguard.drmdebug_done", 2.0, self._debug_done)
            return
        self.debug_proc = None
        if p is not None:
            if p.returncode:
                _log.warning("%s pulse rc=%s %s", DIAG_HELPER, p.returncode, p.stderr.read().decode(errors="replace").strip())
            p.stderr.close()
        if self.debug_dir is not None and self.debug_dir.is_dir():
            _run_to(self.debug_dir / "drm-debug.log",
                    [_journalctl(), "-k", "--since", f"@{self.debug_since - 1:.0f}", "-n", str(DRM_DEBUG_LINES),
                     "-o", "short-monotonic", "-q", "--no-pager"], timeout=30.0)


def simulate(lines, threshold: int = FLOOD_THRESHOLD, window: float = FLOOD_WINDOW,
             cooldown: float = FLOOD_COOLDOWN) -> list[dict[str, Any]]:
    """Replay a `journalctl -k -o short-monotonic` dump (or '<seconds> <message>' lines) through FloodCounter."""
    c = FloodCounter(window, threshold, cooldown)
    fires: list[dict[str, Any]] = []
    matched = c_prev = 0
    for line in lines:
        if not FLOOD_RE.search(line):
            continue
        m = _TS.match(line)
        if not m:
            continue
        matched += 1
        t = float(m.group(1))
        if c.add(1, t):
            if fires:
                fires[-1]["held_lines"] = c_prev
            fires.append({"t": t, "lines_in_window": c.tripped, "action": "snapshot + drm.debug + one cycle",
                          "next_action_not_before": t + cooldown, "held_lines": 0})
        c_prev = c.since_fire
    if fires:
        fires[-1]["held_lines"] = c.since_fire
    return [{"matched": matched}] + fires


def setup_watch(reg) -> None:
    from .state import State
    feat = State().feature(SETTINGS_KEY)
    if not feat.get("enabled", True):
        return
    g = Guard()
    g.sock = _uevent_socket()
    if g.sock is not None:
        reg.reader(g.sock, g.on_uevent)
    reg.schedule("outputguard.poll", UEVENT_DELAY, g.poll)
    if feat.get("err28_flood", True):
        FloodWatch(g).start(reg)


# --------------------------------------------------------------------------
# CLI

def register_cli(sub) -> None:
    p = sub.add_parser("outputguard", help="outputs sway drives but the kernel disabled (amdgpu err 28 on wake)")
    sp = p.add_subparsers(dest="sub", required=True)
    sp.add_parser("status", help="sway vs kernel state per output").set_defaults(func=_cmd_status)
    x = sp.add_parser("repair", help="power-cycle outputs now, one at a time (default: only broken ones)")
    x.add_argument("--all", action="store_true", help="cycle every driven output, broken or not")
    x.set_defaults(func=_cmd_repair)
    s = sp.add_parser("flood-sim", help="replay a kernel log dump through the err-28 flood detector (no side effects)")
    s.add_argument("file", help="`journalctl -k -o short-monotonic` output or '<seconds> <message>' lines; - = stdin")
    s.add_argument("--threshold", type=int, default=FLOOD_THRESHOLD)
    s.add_argument("--window", type=float, default=FLOOD_WINDOW)
    s.add_argument("--cooldown", type=float, default=FLOOD_COOLDOWN)
    s.set_defaults(func=_cmd_flood_sim)


def _cmd_flood_sim(a) -> int:
    import sys
    from . import cli
    f = sys.stdin if a.file == "-" else open(a.file, errors="replace")
    with f:
        res = simulate(f, a.threshold, a.window, a.cooldown)
    fires = res[1:]
    cli._out(a, res, lambda: (print(f"{res[0]['matched']} err-28 lines; {len(fires)} detector firing(s)"), cli._table(
        [[f"{r['t']:.3f}", str(r["lines_in_window"]), r["action"], f"{r['next_action_not_before']:.3f}",
          str(r["held_lines"])] for r in fires],
        ["t (s)", f"lines/{a.window:g}s", "action", "next action >= t", "lines while held"])))
    return 0


def _cmd_status(a) -> int:
    from . import cli, swayipc
    rows = status(swayipc.outputs())
    cli._out(a, rows, lambda: cli._table(
        [[r["output"], f"{r['active']}/{r['power']}", str(r["connector"]), str(r["kernel_enabled"]),
          str(r["kernel_dpms"]), "BROKEN" if r["broken"] else "ok"] for r in rows],
        ["output", "sway active/power", "connector", "kernel", "dpms", "state"]))
    return 1 if any(r["broken"] for r in rows) else 0


def _cmd_repair(a) -> int:
    from . import cli, swayipc
    outs = swayipc.outputs()
    targets = [o for o in outs if _driven(o)] if a.all else broken(outs)
    if not targets:
        cli._out(a, {"repaired": [], "broken": []}, lambda: print("nothing to repair"))
        return 0
    for delay, cmd in plan(targets):
        time.sleep(delay)
        swayipc.command(cmd)
    time.sleep(VERIFY)
    still = [o["name"] for o in broken(swayipc.outputs())]
    cli._out(a, {"repaired": [o["name"] for o in targets], "broken": still},
             lambda: print(f"cycled {', '.join(o['name'] for o in targets)}; still broken: {', '.join(still) or 'none'}"))
    return 1 if still else 0
