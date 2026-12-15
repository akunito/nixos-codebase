"""X11 orphans (SWAY-20): mapped X windows the WM never took, so sway never shows them.

Measured on DESK 2026-11-22 (Bottles soda-9.0-1, GOG Inno Setup installer): Wine's dialogs were centred at
x~1920, where the X space had no output (DP-1 at X 3155,2091). Cause found 2026-11-23: Wine knows the monitors
but assumes the X root origin is the corner of their bounding box; the zero-scaling X space started at layout*S
(empty corner). The sway patch now puts the layout's top-left at X 0,0, so Wine's coordinates are right. The
"Select Setup Language" dialog was IsViewable, override-redirect NO, yet absent from get_tree: Bottles said
"running", nothing on screen. Reproduced synthetically: map a window override-redirect, then clear the flag
while it stays mapped. The xwm took it as override-redirect at MapNotify, so sway keeps it as an unmanaged
surface drawn at its X position, here outside every output. Measured on the synthetic one:
  - it has NO WM_STATE (a window the xwm managed has WM_STATE [1, 0] = Normal; Inno's 1x1 "Setup" also has
    Normal and no sway view: managed, never drawn - NOT an orphan, remapping it cannot help),
  - a MOVE heals it (wlroots re-reads override_redirect on the ConfigureNotify): +1 px was enough; a configure
    to the same position does NOTHING (no notify, measured: still unmanaged),
  - so does unmap + map (a fresh MapRequest).
Normal Wine dialogs at the same position ARE managed (5/5 runs) and sway centres them; this only catches the
ones that slipped through, until something configures them.

Orphan = root child, viewable, InputOutput, not override-redirect, >= MIN_SIZE, no WM_STATE (or Withdrawn),
and not in sway's tree. Detection is event-driven: SubstructureNotify on the X root (alongside the WM's
SubstructureRedirect, allowed); a MapNotify is looked at after CHECK_DELAY and again CONFIRM_DELAY later before
acting, plus LATE_CHECKS for windows that mapped override-redirect (the flag flips later; when is unmeasured).
Rescue 1 = a move: onto the focused output when outside every monitor, else 1 px (sway re-places it once it
manages it); rescue 2 = unmap + map. Still unmanaged after MAX_ATTEMPTS: listed in a runtime JSON that the Hyper+Tab
overview shows as an extra column (Diego 2026-11-22); activating a card there retries.

The display is the one of the sway we talk to, never $DISPLAY (a second sway session or a test sway must not
reach this session's X server, where every window would look foreign). Xwayland is double-forked (ppid 1), but
wlroots keeps the X11 listen sockets open in the sway process for lazy restarts: SO_PEERCRED on the IPC socket
gives sway's pid, its socket inodes matched against /proc/net/unix give ":N" (verified on DESK 2026-11-22: sway
4458 holds /tmp/.X11-unix/X1 and @/tmp/.X11-unix/X1).

Xwayland is lazy (-terminate 10, ~32 MB RSS on DESK) and any X client keeps it alive; connecting while it is
down would START it (wlroots owns the socket). So: connect only while that display's Xwayland runs; drop the
connection when X-Resource shows no other client; afterwards do not reconnect to the same Xwayland pid unless a
socket inode appears that it did not hold when we left (a new client), since a reconnect inside its terminate
delay could keep it alive. The set, not a count: a transient socket or a leave+join at once must not hide a client.
Measured cost of the presence check while disconnected: ~5 ms /proc scan (1176 processes) + ~2 ms sockets.
"""
from __future__ import annotations

import json
import os
import re
import socket
import struct
import time
from pathlib import Path
from typing import Any

from . import log

_log = log.get("xorphans")

SETTINGS_KEY = "xorphans"
SETTINGS_DEFAULTS: dict = {"enabled": True, "auto_rescue": True}  # auto_rescue off: orphans only listed in Hyper+Tab

CHECK_DELAY = 0.6      # s after MapNotify: sway has normally mapped a managed window by then
CONFIRM_DELAY = 0.4    # second look before acting (a slow first commit must not be touched)
LATE_CHECKS = (2.5, 10.0)  # extra looks for windows that mapped override-redirect (the flag flips later; when is unmeasured)
VERIFY_DELAY = 1.0     # after a rescue step: managed now, or the next step / stranded
MIN_SIZE = 16          # Wine keeps 1x1 helper windows mapped; never touch those
MAX_ATTEMPTS = 2       # 1 = configure onto the focused output, 2 = unmap + map; then only listed in the overview
PRESENCE_POLL = 5.0    # s between Xwayland checks while disconnected
IDLE_CHECK = 30.0      # s between X-Resource client counts while connected


def stranded_file() -> Path:
    base = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    return Path(base) / "sway-apps-xorphans.json"


def read_stranded() -> list[dict[str, Any]]:
    """For the overview: [{xid, title, class}]; empty on any error (the file is advisory)."""
    try:
        data = json.loads(stranded_file().read_text())
    except (OSError, ValueError):
        return []
    return [d for d in data if isinstance(d, dict) and isinstance(d.get("xid"), int)] if isinstance(data, list) else []


def _write_stranded(items: dict[int, dict[str, Any]]) -> None:
    path = stranded_file()
    try:
        if not items:
            path.unlink(missing_ok=True)
            return
        tmp = path.with_suffix(".tmp")
        tmp.write_text(json.dumps(list(items.values())))
        os.replace(tmp, path)
    except OSError as exc:
        _log.warning("stranded list not written: %s", exc)


def managed_xids(tree: dict[str, Any]) -> set[int]:
    """X window ids sway manages (xwayland views carry "window"), scratchpad included."""
    out: set[int] = set()
    stack = [tree]
    while stack:
        n = stack.pop()
        w = n.get("window")
        if isinstance(w, int) and w:
            out.add(w)
        stack.extend(n.get("nodes") or ())
        stack.extend(n.get("floating_nodes") or ())
    return out


# --------------------------------------------------------------------------
# which X server: the IPC sway's own Xwayland

_X11_SOCK = re.compile(r"^@?/tmp/\.X11-unix/X(\d+)$")


def sway_pid(sock: socket.socket) -> int:
    return struct.unpack("3i", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[0]


def _socket_inodes(pid: int) -> set[str] | None:
    try:
        fds = os.listdir(f"/proc/{pid}/fd")
    except OSError:
        return None
    out = set()
    for fd in fds:
        try:
            t = os.readlink(f"/proc/{pid}/fd/{fd}")
        except OSError:
            continue
        if t.startswith("socket:["):
            out.add(t[8:-1])
    return out


def sway_display(pid: int) -> str | None:
    """":N" whose X11 listen socket this sway process holds, None without Xwayland support."""
    inodes = _socket_inodes(pid)
    if not inodes:
        return None
    try:
        with open("/proc/net/unix") as f:
            next(f, None)
            for line in f:
                parts = line.split()
                if len(parts) >= 8 and parts[6] in inodes:
                    m = _X11_SOCK.match(parts[7])
                    if m:
                        return ":" + m.group(1)
    except OSError:
        pass
    return None


def xwayland_pid(display: str) -> int | None:
    """The running Xwayland of this user serving `display` (it is lazy: never connect while it is down)."""
    uid = os.getuid()
    want = display.encode()
    try:
        entries = os.scandir("/proc")
    except OSError:
        return None
    with entries:
        for e in entries:
            if not e.name.isdigit():
                continue
            try:
                with open(f"/proc/{e.name}/comm", "rb") as f:
                    if f.read(9) != b"Xwayland\n":
                        continue
                if os.stat(f"/proc/{e.name}").st_uid != uid:
                    continue
                with open(f"/proc/{e.name}/cmdline", "rb") as f:
                    argv = f.read().split(b"\0")
                if len(argv) > 1 and argv[1] == want:
                    return int(e.name)
            except OSError:
                continue
    return None


def socket_set(pid: int) -> frozenset[str]:
    return frozenset(_socket_inodes(pid) or ())


def session_display(conn) -> tuple[str, int] | None:
    """(":N", Xwayland pid) of the sway behind this IPC connection while its Xwayland runs, else None."""
    try:
        d = sway_display(sway_pid(conn.sock))
    except OSError:
        return None
    if not d:
        return None
    pid = xwayland_pid(d)
    return (d, pid) if pid else None


# --------------------------------------------------------------------------
# rules

def is_candidate(viewable: bool, override_redirect: bool, input_only: bool) -> bool:
    """The one-round-trip pre-filter (get_attributes): tooltips and menus stop here."""
    return viewable and not override_redirect and not input_only


def local_orphan(d: dict[str, Any]) -> bool:
    """Everything but sway's tree: decides most windows without a get_tree."""
    return d["wm_state"] in (None, 0) and d["w"] >= MIN_SIZE and d["h"] >= MIN_SIZE and d["parent_is_root"]


def is_orphan(d: dict[str, Any], managed: set[int]) -> bool:
    return local_orphan(d) and d["xid"] not in managed


def outside_all(info: dict[str, Any], monitors: dict[str, tuple[int, int, int, int]]) -> bool:
    x, y, w, h = info["x"], info["y"], info["w"], info["h"]
    for mx, my, mw, mh in monitors.values():
        if x < mx + mw and x + w > mx and y < my + mh and y + h > my:
            return False
    return True


def focused_output(tree: dict[str, Any]) -> str | None:
    """The output on sway's focus path."""
    focus = (tree.get("focus") or [None])[0]
    for o in tree.get("nodes") or ():
        if o.get("id") == focus and o.get("name") != "__i3":
            return o.get("name")
    return None


def place(info: dict[str, Any], monitors: dict[str, tuple[int, int, int, int]], focused: str | None) -> tuple[int, int]:
    """Where rescue 1 moves the window: centred on the focused output when it lies outside every monitor,
    else 1 px right (a configure to the same position raises no ConfigureNotify and heals nothing, measured)."""
    if not outside_all(info, monitors):
        return info["x"] + 1, info["y"]
    tx, ty, tw, th = monitors.get(focused or "") or next(iter(monitors.values()), (0, 0, info["w"], info["h"]))
    return tx + max(0, (tw - info["w"]) // 2), ty + max(0, (th - info["h"]) // 2)


# --------------------------------------------------------------------------
# X side (python-xlib imported lazily: the CLI and unit tests must not need an X server)

class XSide:
    def __init__(self, display_name: str) -> None:
        from Xlib import X, display, error
        self.X = X
        self.error = error
        self.d = display.Display(display_name)
        self.fd = self.d.fileno()   # cached: python-xlib's fileno() raises once the connection closed
        self.root = self.d.screen().root
        self.own_base = self.d.display.info.resource_id_base
        self.WM_STATE = self.d.intern_atom("WM_STATE")
        self.NET_WM_NAME = self.d.intern_atom("_NET_WM_NAME")
        self.UTF8 = self.d.intern_atom("UTF8_STRING")

    def fileno(self) -> int:
        return self.fd

    def close(self) -> None:
        try:
            self.d.close()
        except Exception:
            pass

    def listen(self) -> None:
        self.root.change_attributes(event_mask=self.X.SubstructureNotifyMask)
        self.d.sync()

    def pending(self) -> list[Any]:
        evs = []
        n = self.d.pending_events()
        while n:
            for _ in range(n):
                evs.append(self.d.next_event())
            n = self.d.pending_events()
        return evs

    def window(self, xid: int):
        return self.d.create_resource_object("window", xid)

    def attrs(self, xid: int) -> tuple[bool, bool, bool] | None:
        """(viewable, override_redirect, input_only), None once the window is gone."""
        try:
            a = self.window(xid).get_attributes()
        except self.error.XError:
            return None
        return a.map_state == self.X.IsViewable, bool(a.override_redirect), a.win_class == self.X.InputOnly

    def details(self, xid: int) -> dict[str, Any] | None:
        """WM_STATE and geometry first: a managed window (WM_STATE Normal, set by the xwm on MapRequest) costs
        one round trip and returns early with the remaining fields empty."""
        w = self.window(xid)
        d: dict[str, Any] = {"xid": xid, "x": 0, "y": 0, "w": 0, "h": 0, "title": "", "class": "", "parent_is_root": False}
        try:
            st = w.get_full_property(self.WM_STATE, self.WM_STATE)
            d["wm_state"] = int(st.value[0]) if st is not None and len(st.value) else None
            if d["wm_state"] not in (None, 0):
                return d
            g = w.get_geometry()
            d.update(x=g.x, y=g.y, w=g.width, h=g.height)
            if g.width < MIN_SIZE or g.height < MIN_SIZE:
                return d
            d["parent_is_root"] = w.query_tree().parent == self.root
            name = w.get_full_property(self.NET_WM_NAME, self.UTF8)
            title = name.value if name is not None and len(name.value) else (w.get_wm_name() or "")
            cls = w.get_wm_class() or ("", "")
        except self.error.XError:
            return None
        d["title"] = title.decode("utf-8", "replace") if isinstance(title, bytes) else title
        d["class"] = cls[1] or cls[0]
        return d

    def root_children(self) -> list[int]:
        return [c.id for c in self.root.query_tree().children]

    def monitors(self) -> dict[str, tuple[int, int, int, int]]:
        """RandR monitors in X coordinates by connector name (= sway output names; physical px with zero scaling)."""
        out = {}
        for m in self.root.xrandr_get_monitors().monitors:
            out[self.d.get_atom_name(m.name)] = (m.x, m.y, m.width_in_pixels, m.height_in_pixels)
        return out

    def other_clients(self) -> int:
        """X clients besides the server (base 0), this one, and one more: the xwm, sway's own permanent client."""
        bases = [c.resource_base for c in self.d.res_query_clients().clients]
        return max(0, sum(1 for b in bases if b and b != self.own_base) - 1)

    def configure(self, xid: int, x: int, y: int) -> None:
        self.window(xid).configure(x=x, y=y)
        self.d.sync()

    def remap(self, xid: int) -> None:
        w = self.window(xid)
        w.unmap()
        self.d.sync()
        w.map()
        self.d.sync()

    def orphan(self, xid: int, managed: set[int]) -> dict[str, Any] | None:
        """The full test, cheapest first; the details dict when `xid` is an orphan."""
        a = self.attrs(xid)
        if a is None or not is_candidate(*a):
            return None
        d = self.details(xid)
        return d if d is not None and is_orphan(d, managed) else None


def _tree(ctx) -> dict[str, Any] | None:
    """Sway's tree, or None on an IPC failure (that must not be taken for a lost X connection)."""
    try:
        return ctx.tree()
    except Exception as exc:
        _log.info("sway tree unavailable (%s)", exc)
        return None


def _closed(exc: BaseException) -> bool:
    try:
        from Xlib import error
    except ImportError:
        return False
    return isinstance(exc, (error.ConnectionClosedError, OSError))


# --------------------------------------------------------------------------
# watch daemon

class Watcher:
    def __init__(self, auto_rescue: bool = True) -> None:
        self.auto_rescue = auto_rescue
        self.x: XSide | None = None
        self.xpid: int | None = None
        self.left: tuple[int, frozenset[str]] | None = None   # (Xwayland pid we left idle, its socket inodes then)
        self.stranded: dict[int, dict[str, Any]] = {}
        self.attempts: dict[int, int] = {}
        self.own_unmap: set[int] = set()          # our remap's UnmapNotify must not clear the stranded entry
        self.rescued = 0

    # connection lifecycle -------------------------------------------------
    def presence(self, ctx) -> None:
        try:
            if self.x is None:
                self._maybe_connect(ctx)
            elif self.x.other_clients() == 0:
                _log.info("no X clients left: dropping the connection so Xwayland can terminate")
                self.left = (self.xpid, socket_set(self.xpid)) if self.xpid else None
                self._disconnect(ctx)
        except Exception as exc:
            if not _closed(exc):
                raise
            _log.info("X connection lost (%s)", exc)
            self._disconnect(ctx)
        finally:
            ctx.schedule("xorphans.presence", PRESENCE_POLL if self.x is None else IDLE_CHECK, self.presence)
            self.drain(ctx)

    def _maybe_connect(self, ctx) -> None:
        sd = session_display(ctx.conn)
        if sd is None:
            self.left = None   # that Xwayland exited: the next one is a fresh start
            return
        display, pid = sd
        if self.left is not None and self.left[0] == pid and not (socket_set(pid) - self.left[1]):
            return                     # nobody new: let its terminate delay run out
        self.left = None
        self._connect(ctx, display, pid)

    def _connect(self, ctx, display: str, pid: int) -> None:
        x = None
        try:
            x = XSide(display)
            x.listen()
            children = x.root_children()
        except Exception as exc:
            _log.warning("X connect to %s failed: %s", display, exc)
            if x is not None:
                x.close()   # a leaked client would keep the lazy Xwayland alive
            return
        self.x, self.xpid = x, pid
        ctx.reader(x, self.on_x)
        _log.info("watching X root of %s for orphan windows", display)
        for xid in children:   # one sweep: a window orphaned while we were away
            ctx.schedule(f"xorphans.check.{xid}", CHECK_DELAY, lambda c, i=xid: self.check(c, i, 0))

    def _disconnect(self, ctx) -> None:
        if self.x is not None:
            ctx.drop_reader(self.x)
            self.x.close()
            self.x = None
        self.attempts.clear()
        self.own_unmap.clear()
        if self.stranded:
            self.stranded.clear()
            _write_stranded(self.stranded)

    # events -----------------------------------------------------------------
    def on_x(self, ctx) -> None:
        x = self.x
        if x is None:
            return
        try:
            evs = x.pending()
        except Exception as exc:
            if not _closed(exc):
                raise
            _log.info("X connection closed (%s)", exc)
            self._disconnect(ctx)
            return
        if not evs:
            return
        X = x.X
        for ev in evs:
            if getattr(ev, "event", None) != x.root:
                continue
            xid = ev.window.id
            if ev.type == X.MapNotify:
                ctx.schedule(f"xorphans.check.{xid}", CHECK_DELAY, lambda c, i=xid: self.check(c, i, 0))
                if ev.override:
                    for n, delay in enumerate(LATE_CHECKS):
                        ctx.schedule(f"xorphans.late{n}.{xid}", delay, lambda c, i=xid: self.check(c, i, 0))
            elif ev.type == X.DestroyNotify:
                self.attempts.pop(xid, None)
                self.own_unmap.discard(xid)
                self._unlist(xid)
            elif ev.type == X.UnmapNotify:
                if xid in self.own_unmap:
                    self.own_unmap.discard(xid)
                else:
                    self.attempts.pop(xid, None)   # hidden by its client or remapped by the overview: a new life
                    self._unlist(xid)
            elif ev.type == X.ReparentNotify:
                for k in (f"xorphans.check.{xid}",) + tuple(f"xorphans.late{n}.{xid}" for n in range(len(LATE_CHECKS))):
                    ctx.cancel(k)

    def drain(self, ctx) -> None:
        """python-xlib reads events into its own queue while it waits for replies; select() never sees those."""
        if self.x is not None:
            self.on_x(ctx)

    def _unlist(self, xid: int) -> None:
        if self.stranded.pop(xid, None) is not None:
            _write_stranded(self.stranded)

    def _guard(self, ctx, fn, *args) -> None:
        try:
            fn(ctx, *args)
        except Exception as exc:
            if not _closed(exc):
                raise
            _log.info("X connection lost (%s)", exc)
            self._disconnect(ctx)
        finally:
            self.drain(ctx)

    def check(self, ctx, xid: int, stage: int) -> None:
        self._guard(ctx, self._check, xid, stage)

    def _check(self, ctx, xid: int, stage: int) -> None:
        x = self.x
        if x is None:
            return
        a = x.attrs(xid)
        if a is None or not is_candidate(*a):
            return                                 # tooltips/menus/unmapped: no tree fetch
        d = x.details(xid)
        if d is None:
            return
        tree = _tree(ctx) if local_orphan(d) else None
        if tree is None and local_orphan(d):
            return                                 # sway unreachable: decide nothing
        if not local_orphan(d) or d["xid"] in managed_xids(tree):
            self.attempts.pop(xid, None)
            self._unlist(xid)
            return
        if stage == 0:
            ctx.schedule(f"xorphans.check.{xid}", CONFIRM_DELAY, lambda c: self.check(c, xid, 1))
            return
        if not self.auto_rescue:
            if xid not in self.stranded:
                self.stranded[xid] = {"xid": xid, "title": d["title"], "class": d["class"]}
                _write_stranded(self.stranded)
            return
        if self.attempts.get(xid, 0) >= MAX_ATTEMPTS:
            return
        self.rescue(ctx, d)

    def rescue(self, ctx, d: dict[str, Any]) -> None:
        x = self.x
        if x is None:
            return
        xid = d["xid"]
        n = self.attempts.get(xid, 0) + 1
        self.attempts[xid] = n
        if n == 1:
            px, py = place(d, x.monitors(), focused_output(_tree(ctx) or {}))
            _log.warning("orphan X window 0x%x %r (%s) at %d,%d %dx%d: configure to %d,%d", xid, d["title"], d["class"],
                         d["x"], d["y"], d["w"], d["h"], px, py)
            x.configure(xid, px, py)
        else:
            _log.warning("orphan X window 0x%x %r still unmanaged: unmap + map", xid, d["title"])
            self.own_unmap.add(xid)
            x.remap(xid)
        ctx.schedule(f"xorphans.verify.{xid}", VERIFY_DELAY, lambda c: self.verify(c, d))

    def verify(self, ctx, d: dict[str, Any]) -> None:
        self._guard(ctx, self._verify, d)

    def _verify(self, ctx, d: dict[str, Any]) -> None:
        xid = d["xid"]
        x = self.x
        if x is None:
            return
        tree = _tree(ctx)
        if tree is None:
            return
        now = x.orphan(xid, managed_xids(tree))
        if now is None:
            if x.attrs(xid) is not None:
                self.rescued += 1
                _log.info("orphan 0x%x %r is managed now", xid, d["title"])
            self.attempts.pop(xid, None)   # Wine reuses windows: a later orphaning starts from rescue 1
            self._unlist(xid)
            return
        if self.attempts.get(xid, 0) < MAX_ATTEMPTS:
            self.rescue(ctx, now)
            return
        _log.warning("orphan 0x%x %r still not managed: listed in the overview", xid, d["title"])
        self.stranded[xid] = {"xid": xid, "title": now["title"], "class": now["class"]}
        _write_stranded(self.stranded)


_watcher: Watcher | None = None


def setup_watch(reg) -> None:
    global _watcher
    from .state import State
    feat = State().feature(SETTINGS_KEY)
    if not feat.get("enabled", True):
        return
    _watcher = Watcher(bool(feat.get("auto_rescue", True)))
    _write_stranded({})  # a previous daemon's list names windows of an X server that may be gone
    reg.schedule("xorphans.presence", 0.0, _watcher.presence)
    reg.verb("xorphans", _verb)


def _verb(args: list[str], ctx) -> None:
    """`nop sway-apps xorphans rescue [XID...]` from a binding (the overview calls rescue_from_overview)."""
    w = _watcher
    if w is None or not args or args[0] != "rescue":
        return

    def run(c) -> None:
        if w.x is None:
            sd = session_display(c.conn)
            if sd:
                w.left = None
                w._connect(c, *sd)
        if w.x is None:
            return
        tree = _tree(c)
        if tree is None:
            return
        managed = managed_xids(tree)
        for xid in [int(a, 0) for a in args[1:]] or list(w.stranded):
            d = w.x.orphan(xid, managed)
            if d is not None:
                w.attempts.pop(xid, None)
                w.rescue(c, d)
    w._guard(ctx, run)


# --------------------------------------------------------------------------
# one-shot users: the CLI and the overview's off-screen cards (own connection, only while Xwayland runs)

def scan(x: XSide, tree: dict[str, Any]) -> list[dict[str, Any]]:
    managed = managed_xids(tree)
    return [d for d in (x.orphan(xid, managed) for xid in x.root_children()) if d]


def rescue_now(x: XSide, tree: dict[str, Any], xids: list[int] | None, full: bool = False) -> list[dict[str, Any]]:
    """Rescue the given (default: all) orphans; windows that are no longer orphans are never touched.
    full=False: configure only (rescue 1); True: configure + unmap/map."""
    managed = managed_xids(tree)
    targets = [d for d in (x.orphan(v, managed) for v in xids) if d] if xids else scan(x, tree)
    mons = x.monitors()
    focused = focused_output(tree)
    for d in targets:
        x.configure(d["xid"], *place(d, mons, focused))
        if full:
            x.remap(d["xid"])
    return targets


def rescue_from_overview(xid: int, conn) -> bool:
    sd = session_display(conn)
    if not sd:
        return False
    x = XSide(sd[0])
    try:
        return bool(rescue_now(x, conn.tree(), [xid], full=True))
    finally:
        x.close()


def register_cli(sub) -> None:
    p = sub.add_parser("xorphans", help="mapped X11 windows sway never manages (invisible Wine dialogs)")
    sp = p.add_subparsers(dest="sub", required=True)
    sp.add_parser("list", help="orphans now (viewable, no WM_STATE, not override-redirect, not in sway's tree)").set_defaults(func=_cmd_list)
    x = sp.add_parser("rescue", help="move orphans onto the focused output, then unmap + map (default: every orphan)")
    x.add_argument("xids", nargs="*", help="X window ids (0x... or decimal)")
    x.set_defaults(func=_cmd_rescue)


def _open(a) -> tuple[XSide | None, dict[str, Any], str]:
    from . import ipc
    conn = ipc.Connection()
    tree = conn.tree()
    sd = session_display(conn)
    if not sd:
        return None, tree, "Xwayland not running"
    try:
        return XSide(sd[0]), tree, ""
    except Exception as exc:
        return None, tree, f"X connect to {sd[0]} failed: {exc}"


def _cmd_list(a) -> int:
    from . import cli
    x, tree, why = _open(a)
    rows = scan(x, tree) if x else []
    res = {"xwayland": x is not None, "reason": why, "orphans": rows, "stranded": read_stranded()}
    cli._out(a, res, lambda: print(why if x is None else (
        "\n".join(f"0x{r['xid']:x}  {r['w']}x{r['h']}+{r['x']}+{r['y']}  {r['class']}  {r['title']!r}" for r in rows)
        or "no orphan X windows")))
    if x:
        x.close()
    return 0


def _cmd_rescue(a) -> int:
    from . import cli, ipc
    x, tree, why = _open(a)
    if x is None:
        cli._out(a, {"ok": False, "reason": why}, lambda: print(why))
        return 1
    infos = rescue_now(x, tree, [int(v, 0) for v in a.xids] or None, full=True)
    time.sleep(VERIFY_DELAY)
    managed = managed_xids(ipc.Connection().tree())
    res = [{"xid": i["xid"], "title": i["title"], "managed": i["xid"] in managed} for i in infos]
    x.close()
    cli._out(a, {"ok": all(r["managed"] for r in res), "rescued": res}, lambda: print(
        "\n".join(f"0x{r['xid']:x} {r['title']!r}: {'managed' if r['managed'] else 'STILL NOT MANAGED'}" for r in res)
        or "no orphan X windows"))
    return 0 if all(r["managed"] for r in res) else 1
