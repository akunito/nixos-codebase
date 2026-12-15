"""Resident overview process (`sway-apps overview run`, service sway-apps-overview).

GTK4 + gtk4-layer-shell: one OVERLAY layer surface per output, created hidden,
shown on toggle. libgtk4-layer-shell must be loaded before libwayland-client,
which from Python means LD_PRELOAD (the sway-apps-overview wrapper sets it); it
is dropped from the environment right after start so grim does not inherit it.

Inputs, all on the GLib main loop, no polling:
  sway IPC events  binding (`nop sway-apps overview`), window (focus -> capture
                   after capture_delay_ms, close -> drop the thumbnail), workspace,
                   shutdown

While open, the selected con_id is written to overview.selection_file(); the move
bindings (Hyper+Shift+Q/W/N) go through scripts/overview-selected.sh, which focuses
that window first, so they move IT. Hyper+Q/W/N switch workspace as always and the
panels follow. Navigation
itself never moves sway's focus: measured 2026-10-14, a `focus` command while the
panel holds the keyboard hands it to the view for a moment and fast keys were lost
(test_71 failed 2-8 runs in 10). Every focus/workspace/window event re-syncs the
panels to sway (coalesced on idle; re-rendered only when signature() changes).
Cards drag onto a workspace column.
  control socket   overview.control_socket(): the CLI's toggle/show/hide/state
"""
from __future__ import annotations

import json
import os
import resource
import socket
import time
from pathlib import Path
from typing import Any

os.environ.setdefault("GDK_BACKEND", "wayland")
os.environ.setdefault("GTK_A11Y", "none")  # no AT-SPI bus round trips on a resident overlay
# Measured 2026-10-14 (GPU-backed nested sway, DESK-sized outputs 4K@1.5 + QHD@1.25, after
# one open): vulkan 217 MB VRAM + 195 MB GTT, RSS 171 MB, first open 198 ms; ngl 77 MB VRAM,
# RSS 316 MB, first open 342 ms; cairo 0 VRAM, RSS 132 MB, first open 44 ms, warm paint
# ~8 ms vs ~4 ms. The panels are static cards, so the GPU renderers buy nothing here.
os.environ.setdefault("GSK_RENDERER", "cairo")

import gi  # noqa: E402

gi.require_version("Gtk", "4.0")
gi.require_version("Gdk", "4.0")
gi.require_version("Gsk", "4.0")
gi.require_version("Graphene", "1.0")
gi.require_version("GdkPixbuf", "2.0")
gi.require_version("Gtk4LayerShell", "1.0")
from gi.repository import Gdk, GdkPixbuf, Gio, GLib, Graphene, Gsk, Gtk  # noqa: E402
from gi.repository import Gtk4LayerShell as LS  # noqa: E402

from . import ipc, log, xorphans  # noqa: E402
from . import overview as ov  # noqa: E402
from .gui import theme  # noqa: E402

os.environ.pop("LD_PRELOAD", None)

_log = log.get("overview")

GRIM = os.environ.get("SWAY_APPS_GRIM_BIN", "grim")
DRAG_THRESHOLD = 8   # logical px, GTK's gtk-dnd-drag-threshold default


def _screen_locked() -> bool:
    """swaylock (any wrapper keeps comm "swaylock") holds the session lock."""
    for pid in os.listdir("/proc"):
        if pid.isdigit():
            try:
                with open(f"/proc/{pid}/comm") as fh:
                    if fh.read().startswith("swaylock"):
                        return True
            except OSError:
                continue
    return False
ICON_FALLBACK = "application-x-executable"

CSS = """
window.sa-overview { background-color: alpha(@sa_base00, 0.86); color: @sa_base05; }
.sa-ov-content { padding: 40px 48px; }
.sa-ov-col { padding: 10px; border-radius: 18px; background-color: alpha(@sa_base01, 0.35); }
.sa-ov-col.visible { background-color: alpha(@sa_base0D, 0.10); }
.sa-ov-col.focused { box-shadow: inset 0 0 0 2px alpha(@sa_base0D, 0.75); }
.sa-ov-col.drop { background-color: alpha(@sa_base0B, 0.25); box-shadow: inset 0 0 0 2px @sa_base0B; }
.sa-ov-col.orphans { background-color: alpha(@sa_base08, 0.18); box-shadow: inset 0 0 0 2px alpha(@sa_base08, 0.6); }
.sa-ov-col-empty { opacity: 0.5; padding: 24px 8px; }
.sa-ov-card.dragging { opacity: 0.45; }
.sa-ov-ws { font-weight: 700; font-size: 1.05em; margin: 2px 4px 0 4px; opacity: 0.9; }
.sa-ov-ws .sa-ov-ws-tag { font-weight: 600; font-size: 0.8em; padding: 1px 8px; border-radius: 999px;
  background-color: alpha(@sa_base0D, 0.22); color: @sa_base0D; margin-left: 8px; }
.sa-ov-card { padding: 8px; border-radius: 14px; border: 2px solid transparent;
  background-color: alpha(@sa_base01, 0.92); }
.sa-ov-card:hover { background-color: alpha(@sa_base02, 0.95); }
.sa-ov-card.selected { border-color: @sa_base0D; background-color: mix(@sa_base01, @sa_base0D, 0.22); }
.sa-ov-thumb { border-radius: 9px; background-color: alpha(@sa_base00, 0.7); }
.sa-ov-title { font-size: 0.92em; }
.sa-ov-card.selected .sa-ov-title { font-weight: 600; }
.sa-ov-empty { opacity: 0.55; font-size: 1.2em; }
.sa-ov-strip { margin: 6px 0 22px 0; padding: 6px; border-radius: 14px; background-color: alpha(@sa_base01, 0.55); }
.sa-ov-slot { min-width: 34px; min-height: 26px; padding: 2px 8px; border-radius: 9px; font-weight: 600;
  border: 2px solid transparent; background-color: alpha(@sa_base02, 0.7); }
.sa-ov-slot.empty { opacity: 0.55; font-weight: 400; }
.sa-ov-slot.visible { background-color: alpha(@sa_base0D, 0.22); }
.sa-ov-slot.focused { border-color: alpha(@sa_base0D, 0.75); }
.sa-ov-slot:hover { opacity: 1; background-color: alpha(@sa_base03, 0.8); }
.sa-ov-slot.drop { opacity: 1; background-color: alpha(@sa_base0B, 0.35); border-color: @sa_base0B; }
"""


class Thumb(Gtk.Widget):
    """Fixed-size preview: a texture fitted inside (contain), or the app icon centred.
    Gtk.Picture would ask for the texture's pixel size and stretch the grid."""

    __gtype_name__ = "SaOverviewThumb"

    def __init__(self, w: int, h: int) -> None:
        super().__init__()
        self._w, self._h = w, h
        self.texture: Gdk.Texture | None = None
        self.icon: Gdk.Paintable | None = None
        self.set_overflow(Gtk.Overflow.HIDDEN)
        self.add_css_class("sa-ov-thumb")

    def set_texture(self, tex: Gdk.Texture | None) -> None:
        self.texture = tex
        self.queue_draw()

    def do_measure(self, orientation, _for_size):
        n = self._w if orientation == Gtk.Orientation.HORIZONTAL else self._h
        return n, n, -1, -1

    def do_snapshot(self, snap) -> None:
        w, h = self.get_width(), self.get_height()
        t = self.texture
        if t is not None:
            tw, th = t.get_width(), t.get_height()
            s = min(w / tw, h / th)
            dw, dh = tw * s, th * s
            snap.append_scaled_texture(t, Gsk.ScalingFilter.TRILINEAR,
                                       Graphene.Rect().init((w - dw) / 2, (h - dh) / 2, dw, dh))
        elif self.icon is not None:
            sz = min(64.0, h * 0.5)
            snap.save()
            snap.translate(Graphene.Point().init((w - sz) / 2, (h - sz) / 2))
            self.icon.snapshot(snap, sz, sz)
            snap.restore()


class Panel:
    def __init__(self, app: "Overview", monitor: Gdk.Monitor) -> None:
        self.app = app
        self.monitor = monitor
        self.cards: dict[int, Gtk.Widget] = {}
        self.thumbs: dict[int, Thumb] = {}
        win = Gtk.Window()
        LS.init_for_window(win)
        LS.set_namespace(win, "sway-apps-overview")
        LS.set_layer(win, LS.Layer.OVERLAY)
        LS.set_monitor(win, monitor)
        for edge in (LS.Edge.TOP, LS.Edge.BOTTOM, LS.Edge.LEFT, LS.Edge.RIGHT):
            LS.set_anchor(win, edge, True)
        LS.set_exclusive_zone(win, -1)
        LS.set_keyboard_mode(win, LS.KeyboardMode.NONE)
        win.add_css_class("sa-overview")
        self.scroller = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.AUTOMATIC,
                                           vscrollbar_policy=Gtk.PolicyType.AUTOMATIC, vexpand=True)
        # SWAY-22: the output's whole workspace decade under the columns, outside the scroller so tall columns
        # never push it off screen; empty workspaces are drop targets too.
        self.strip = Gtk.Box(spacing=6, halign=Gtk.Align.CENTER)
        self.strip.add_css_class("sa-ov-strip")
        self.slots: dict[int, Gtk.Widget] = {}
        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
        outer.append(self.scroller)
        outer.append(self.strip)
        win.set_child(outer)
        keys = Gtk.EventControllerKey()
        keys.connect("key-pressed", app.on_key)
        win.add_controller(keys)
        click = Gtk.GestureClick(button=0)
        click.connect("released", self._on_click)
        win.add_controller(click)
        # Our own drag, not GtkDragSource: measured 2026-10-14 in nested sway 1.11, a
        # GtkDragSource on these layer-surface cards never began its Wayland drag once the
        # pointer had rested >= 0.2 s before the press (0.05 s: fine) - and a hand always
        # rests. Motion keeps coming to the pressed panel under sway's implicit grab, also
        # past its edge, so the target is found in layout coordinates on any panel.
        drag = Gtk.GestureDrag(button=Gdk.BUTTON_PRIMARY)
        drag.connect("drag-begin", self._drag_begin)
        drag.connect("drag-update", self._drag_update)
        drag.connect("drag-end", self._drag_end)
        win.add_controller(drag)
        self._press: tuple[int, float, float] | None = None
        self.win = win

    def connector(self) -> str:
        return self.monitor.get_connector() or ""

    def width(self) -> int:
        return self.monitor.get_geometry().width

    def render(self, view: ov.OutputView, cw: int, selected: int | None) -> None:
        app = self.app
        th = cw * 9 // 16
        self.cards.clear()
        self.thumbs.clear()
        box = Gtk.Box(spacing=ov.CARD_GAP, halign=Gtk.Align.CENTER, valign=Gtk.Align.START)
        box.add_css_class("sa-ov-content")
        if not view.groups:
            box.set_valign(Gtk.Align.CENTER)
            box.set_vexpand(True)
            lab = Gtk.Label(label="No windows on this monitor")
            lab.add_css_class("sa-ov-empty")
            box.append(lab)
        scale = self.win.get_scale_factor()
        fscale = self.monitor.get_scale()   # 1.5 on DP-1 (not the integer 2), also before realize (_warm)
        for g in view.groups:
            col = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=ov.CARD_GAP, valign=Gtk.Align.START)
            col.add_css_class("sa-ov-col")
            if g.visible:
                col.add_css_class("visible")
            if g.focused:
                col.add_css_class("focused")
            if g.orphans:
                col.add_css_class("orphans")   # no _sa_ws: never a drop target
            else:
                col._sa_ws = g.workspace
            head = Gtk.Box(spacing=8)
            head.add_css_class("sa-ov-ws")
            head.append(Gtk.Label(label="Off-screen (X11)" if g.orphans else f"Workspace {g.workspace}", xalign=0.0,
                                  ellipsize=3, max_width_chars=4, hexpand=True))
            if g.orphans:
                head.set_tooltip_text("Windows sway could not manage. Click one to bring it here.")
            if g.visible:
                tag = Gtk.Label(label="on screen")
                tag.add_css_class("sa-ov-ws-tag")
                head.append(tag)
            col.append(head)
            if not g.cards:
                empty = Gtk.Label(label="empty", width_request=cw)
                empty.add_css_class("sa-ov-col-empty")
                col.append(empty)
            for c in g.cards:
                card = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
                card.add_css_class("sa-ov-card")
                if c.id == selected:
                    card.add_css_class("selected")
                thumb = Thumb(cw, th)
                tex = app.texture_for(c, (max(1, round(cw * fscale)), max(1, round(th * fscale))))
                if tex is not None:
                    thumb.texture = tex
                else:
                    thumb.icon = app.icon_paintable(c.app_id, 64, scale)
                card.append(thumb)
                row = Gtk.Box(spacing=8)
                row.append(Gtk.Image(gicon=app.gicon(c.app_id), pixel_size=20))
                title = Gtk.Label(label=c.title or c.app_id or f"#{c.id}", xalign=0.0, hexpand=True,
                                  ellipsize=3, max_width_chars=8, single_line_mode=True)
                title.add_css_class("sa-ov-title")
                row.append(title)
                card.append(row)
                card.set_tooltip_text(f"{c.title}\n{c.app_id}")
                card._sa_id = c.id
                col.append(card)
                self.cards[c.id] = card
                self.thumbs[c.id] = thumb
            box.append(col)
        self.scroller.set_child(box)
        self.render_strip(ov.strip(view, ov.first_of_decade(view, app.pins), app.views))

    def render_strip(self, slots: list) -> None:
        while (child := self.strip.get_first_child()) is not None:
            self.strip.remove(child)
        self.slots = {}
        self.strip.set_visible(bool(slots))
        for sl in slots:
            chip = Gtk.Label(label=str(sl.num) if not sl.count else f"{sl.num}  ·{sl.count}")
            chip.add_css_class("sa-ov-slot")
            if not sl.count:
                chip.add_css_class("empty")
            if sl.visible:
                chip.add_css_class("visible")
            if sl.focused:
                chip.add_css_class("focused")
            where = f" (on {sl.output})" if sl.output and sl.output != self.connector() else ""
            chip.set_tooltip_text(f"Workspace {sl.num}{where}: " + (f"{sl.count} window(s)" if sl.count else "empty")
                                  + "\nClick: go there. Drop a card: move the window there.")
            chip._sa_ws = str(sl.num)     # found by _column_at like a column; drop_at routes it to move_to_slot
            chip._sa_slot = sl.num
            chip._sa_out = self.connector()
            self.strip.append(chip)
            self.slots[sl.num] = chip

    def clear(self) -> None:
        self.cards.clear()
        self.thumbs.clear()
        self.scroller.set_child(None)
        self.render_strip([])

    def select(self, old: int | None, new: int | None) -> None:
        if old in self.cards:
            self.cards[old].remove_css_class("selected")
        card = self.cards.get(new)
        if card is None:
            return
        card.add_css_class("selected")
        ok, bounds = card.compute_bounds(self.scroller.get_child())
        if ok:
            for adj, lo, size in ((self.scroller.get_vadjustment(), bounds.get_y(), bounds.get_height()),
                                  (self.scroller.get_hadjustment(), bounds.get_x(), bounds.get_width())):
                top, bottom = lo - 24, lo + size + 24
                if top < adj.get_value():
                    adj.set_value(top)
                elif bottom > adj.get_value() + adj.get_page_size():
                    adj.set_value(bottom - adj.get_page_size())

    def _pick(self, x: float, y: float, attr: str):
        w = self.win.pick(x, y, Gtk.PickFlags.DEFAULT)
        while w is not None and not hasattr(w, attr):
            w = w.get_parent()
        return w

    def _drag_begin(self, _g, x: float, y: float) -> None:
        card = self._pick(x, y, "_sa_id")
        self._press = (card._sa_id, x, y) if card is not None else None

    def _drag_update(self, _g, dx: float, dy: float) -> None:
        if self._press is None:
            return
        cid, x, y = self._press
        if self.app.dragging is None:
            if dx * dx + dy * dy < DRAG_THRESHOLD * DRAG_THRESHOLD:
                return
            self.app.dragging = cid
            if cid in self.cards:
                self.cards[cid].add_css_class("dragging")
        g = self.monitor.get_geometry()
        self.app.drop_hover(g.x + x + dx, g.y + y + dy)

    def _drag_end(self, _g, dx: float, dy: float) -> None:
        press, self._press = self._press, None
        if press is None or self.app.dragging is None:
            return
        g = self.monitor.get_geometry()
        self.app.drop_at(press[0], g.x + press[1] + dx, g.y + press[2] + dy)

    def _on_click(self, gesture, _n, x, y) -> None:
        if self.app.dragging is not None or self.app.drag_ended_at > time.monotonic() - 0.05:
            return   # the release of a drag, not a click
        w = self.win.pick(x, y, Gtk.PickFlags.DEFAULT)
        while w is not None and not hasattr(w, "_sa_id") and not hasattr(w, "_sa_slot"):
            w = w.get_parent()
        if w is None:
            self.app.hide("click-outside")
        elif hasattr(w, "_sa_slot"):
            self.app.goto_workspace(w._sa_slot, w._sa_out)
        else:
            self.app.activate(w._sa_id)


class Overview:
    def __init__(self) -> None:
        self.conn = ipc.Connection()
        self.events = ipc.Connection(self.conn.path)
        self.events.subscribe(["window", "workspace", "binding", "shutdown"])
        self.session = ov.session_key(self.conn.path)
        self.root = ov.cache_root()
        (self.root / self.session).mkdir(parents=True, exist_ok=True, mode=0o700)
        os.chmod(self.root, 0o700)
        self.display = Gdk.Display.get_default()
        self.icon_theme = Gtk.IconTheme.get_for_display(self.display)
        self.panels: dict[str, Panel] = {}
        self.views: list[ov.OutputView] = []
        self.cols: dict[str, dict[str, int]] = {}
        self.selected: int | None = None
        self.is_open = False
        self.painted = False
        self._gen = 0
        self._pending: set[str] = set()
        self._present_timer = 0
        self._focus_timer = 0
        self._focus_since: tuple[int, float] | None = None
        self._sync_id = 0
        self._sig: tuple = ()
        self._keyed: str | None = None
        self.dragging: int | None = None   # con_id of the card being dragged (state, e2e)
        self.drag_ended_at = 0.0
        self._drop_col: Gtk.Widget | None = None
        fmts = {f.get_name() for f in GdkPixbuf.Pixbuf.get_formats()}
        self.cap_fmt = "ppm" if "pnm" in fmts else "png"
        self.pins: dict[str, int] = {}
        self._pins_key: tuple | None = None
        self._claimed: set[int] = set()   # numbers given a runtime `workspace N output` rule by _claim_output
        self._deferred = False   # the non-focused panels are still empty (open -> first paint)
        self._first: str | None = None
        self._textures: dict[int, tuple[tuple, Gdk.Texture]] = {}   # con_id -> ((mtime, box), texture)
        self._live: dict[int, Gdk.Texture] = {}
        self._gicons: dict[str, Gio.Icon] = {}
        self.thumb_src: dict[int, str] = {}
        self.timing: dict[str, float] = {}
        self.settings: dict[str, Any] = {}
        self._settings_key: tuple = ()
        self.load_settings()
        self.loop = GLib.MainLoop()
        self.exit_code = 0
        GLib.io_add_watch(self.events.fileno(), GLib.PRIORITY_HIGH,
                          GLib.IOCondition.IN | GLib.IOCondition.HUP | GLib.IOCondition.ERR, self._on_ipc)
        self._listen()
        self._style()
        monitors = self.display.get_monitors()
        # A different monitor on the same connector (X13 dock swap over a suspend) keeps the connector set: re-read.
        monitors.connect("items-changed", lambda *_: (setattr(self, "_pins_key", None), self._sync_panels()))
        self._sync_panels()
        self.views = ov.build(self.conn.tree(), xorphans.read_stranded())
        self._load_pins(self.views)
        live_ids = {c.id for v in self.views for c in v.cards()}
        removed = ov.prune(self.root, self.session, live_ids)
        self._warm()
        self._write_sel()   # a crashed run may have left a selection behind
        _log.info("overview ready: session %s, %d panels, pruned %d thumbnails", self.session, len(self.panels), len(removed))

    # ---- setup -------------------------------------------------------------------------
    def load_settings(self) -> None:
        from . import paths
        key = []
        for p in (paths.common_file(), paths.profile_file()):
            try:
                key.append(p.stat().st_mtime_ns)
            except OSError:
                key.append(0)
        if tuple(key) == self._settings_key:
            return
        self._settings_key = tuple(key)
        from .state import State
        try:
            self.settings = State().feature(ov.SETTINGS_KEY)
        except Exception as exc:  # a broken JSON must not take the overview down
            _log.warning("settings unreadable, defaults used: %s", exc)
            self.settings = dict(ov.SETTINGS_DEFAULTS)
        self.card_width = max(120, min(640, int(self.settings.get("card_width") or 260)))
        self.excluded = ov.exclusion_matcher(self.settings)

    def _style(self) -> None:
        tokens, _src = theme.load_tokens()
        css = theme.adwaita_css(tokens) + CSS + theme.user_theme_css()
        prov = Gtk.CssProvider()
        prov.load_from_string(css)
        Gtk.StyleContext.add_provider_for_display(self.display, prov, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 10)
        Gtk.Settings.get_default().set_property("gtk-application-prefer-dark-theme", theme.is_dark(tokens))

    def _warm(self) -> None:
        """Pay the first-show costs at startup, not on the first Hyper+Tab: realize the
        hidden panels (renderer) and lay out real cards (fonts, icon theme, CSS).
        Measured 2026-10-14, nested headless sway, packaged build: first open 430 ms
        without this (~390 ms between present and first paint), 48 ms with it."""
        t = time.monotonic()
        self._render()
        for p in self.panels.values():
            p.win.realize()
            child = p.win.get_child()
            if child is not None:
                child.measure(Gtk.Orientation.HORIZONTAL, -1)
                child.measure(Gtk.Orientation.VERTICAL, p.width())
        _log.debug("warm-up %.1f ms", 1000 * (time.monotonic() - t))

    def _listen(self) -> None:
        path = ov.control_socket()
        try:
            os.unlink(path)
        except OSError:
            pass
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.bind(path)
        os.chmod(path, 0o600)
        s.listen(8)
        s.setblocking(False)
        self.ctl = s
        GLib.io_add_watch(s.fileno(), GLib.PRIORITY_HIGH, GLib.IOCondition.IN, self._on_ctl)

    def _sync_panels(self) -> None:
        mons = self.display.get_monitors()
        live = {}
        for i in range(mons.get_n_items()):
            m = mons.get_item(i)
            live[m] = m.get_connector() or ""
        for name, p in list(self.panels.items()):
            if p.monitor not in live or live[p.monitor] != name:
                p.win.destroy()
                del self.panels[name]
        for m, name in live.items():
            if name and name not in self.panels:
                self.panels[name] = Panel(self, m)

    # ---- sway events ------------------------------------------------------------------
    def _on_ipc(self, _fd, cond) -> bool:
        if cond & (GLib.IOCondition.HUP | GLib.IOCondition.ERR):
            return self._quit("sway IPC closed", 1)
        try:
            event, body = self.events.next_event()
        except (ipc.IpcError, OSError) as exc:
            return self._quit(f"sway IPC: {exc}", 1)
        if event == "binding":
            cmd = ((body or {}).get("binding") or {}).get("command", "")
            if cmd.startswith(ov.NOP):
                action, _force = ov.parse_request(cmd[len(ov.NOP):])
                self.handle(action, False, time.monotonic())
        elif event == "window":
            self._on_window(body or {})
        elif event == "workspace" and self.is_open:
            self._schedule_sync()
        elif event == "shutdown":
            return self._quit("sway shutdown", 0)
        return True

    def _on_window(self, ev: dict[str, Any]) -> None:
        change = ev.get("change")
        cid = (ev.get("container") or {}).get("id")
        if change == "focus" and cid is not None:
            delay = int(self.settings.get("capture_delay_ms") or 1000)
            now = time.monotonic()
            prev, self._focus_since = self._focus_since, (cid, now)
            # The window that loses focus after holding it past the debounce is refreshed
            # now, while still on screen: its 1 s-after-focus snapshot is the stalest one.
            if prev is not None and prev[0] != cid and now - prev[1] >= delay / 1000:
                GLib.idle_add(self._capture, prev[0], False)
            if self._focus_timer:
                GLib.source_remove(self._focus_timer)
            self._focus_timer = GLib.timeout_add(delay, self._capture, cid, True)
        elif change == "close" and cid is not None:
            ov.remove_thumb(self.root, self.session, cid)
            self._textures.pop(cid, None)
            self._live.pop(cid, None)
            self.thumb_src.pop(cid, None)
        if self.is_open and change in ("focus", "close", "new", "move", "floating", "fullscreen_mode"):
            self._schedule_sync()

    def _quit(self, why: str, code: int) -> bool:
        _log.info("overview exiting: %s", why)
        self.exit_code = code
        self.loop.quit()
        return False

    # ---- control socket ---------------------------------------------------------------
    def _on_ctl(self, _fd, _cond) -> bool:
        try:
            c, _ = self.ctl.accept()
        except OSError:
            return True
        try:
            c.settimeout(1.0)
            buf = b""
            while b"\n" not in buf:
                chunk = c.recv(256)
                if not chunk:
                    break
                buf += chunk
            action, force = ov.parse_request(buf.decode(errors="replace"))
            res = self.handle(action, force, time.monotonic())
            c.sendall(json.dumps(res).encode())
        except OSError as exc:
            _log.warning("control socket: %s", exc)
        finally:
            c.close()
        return True

    def handle(self, action: str, force: bool, t0: float) -> dict[str, Any]:
        if action == "state":
            return self.state()
        if action == "hide" or (action == "toggle" and self.is_open):
            self.hide(action)
            return {"ok": True, "open": False}
        if self.is_open:
            return {"ok": True, "open": True}
        return self.open(force, t0)

    # ---- open / close -----------------------------------------------------------------
    def open(self, force: bool, t0: float) -> dict[str, Any]:
        self.load_settings()
        if not self.settings.get("enabled", True):
            return {"ok": False, "open": False, "reason": "disabled"}
        self.timing = {"t0": t0}
        tree = self.conn.tree()
        views = ov.build(tree, xorphans.read_stranded())
        self.timing["tree"] = time.monotonic()
        if ov.blocked(views, force):
            _log.info("overview not opened: focused window is fullscreen")
            return {"ok": False, "open": False, "reason": "fullscreen"}
        self._sync_panels()
        self._gen += 1
        self.is_open = True
        self.painted = False
        self.views = views
        self._load_pins(views)
        self._live.clear()
        self.selected = ov.initial_selection(views)
        self._write_sel()
        self._start_live(views)
        # Measured DESK 2026-11-22 (cairo): both panels paint on this one thread and the focused one waited for
        # the other's paint, 14.8 -> 6.x ms to the first frame when the others start empty. The map ORDER stays
        # (others first, keyed last, see _present): mapping the keyed panel first broke the cross-output drag
        # and the keyboard after a click in the nested e2e (motion clamped to the panel edge).
        focused = next((v.name for v in views if v.focused), None)
        self._first = focused if focused in self.panels and len(self.panels) > 1 else None
        self._render(self._first)
        if self._first is not None:   # the focused panel never paints (unplugged, no frame callback): fill anyway
            GLib.timeout_add(150, self._fill_rest, self._gen)
        self.timing["rendered"] = time.monotonic()
        if self._pending:
            self._present_timer = GLib.timeout_add(int(self.settings.get("live_capture_ms") or 0), self._present, self._gen)
        else:
            self._present(self._gen)
        return {"ok": True, "open": True, "selected": self.selected}

    def _fill_rest(self, gen: int) -> bool:
        if gen == self._gen and self.is_open:
            if self._deferred:
                self._render_rest(self._first, gen)
            elif "painted" in self.timing:
                self._all_painted(gen)   # a _sync() re-render filled every panel in between
        return False

    def _render_rest(self, keyed: str, gen: int) -> None:
        """Fill the panels open() left empty; `painted` (what state()/e2e wait for) once each drew its cards."""
        self._deferred = False
        by_name = {v.name: v for v in self.views}
        waiting = set()
        for name, p in self.panels.items():
            if name == keyed:
                continue
            view = by_name.get(name) or ov.OutputView(name, 0, 0, p.width(), 0, 1.0, False)
            cw = ov.fit_card_width(p.width(), self.card_width, len(view.groups))
            self.cols[name] = {"workspaces": len(view.groups), "card_width": cw}
            p.render(view, cw, self.selected)
            clock = p.win.get_frame_clock()
            if clock is None:
                continue
            waiting.add(name)
            h = [0]

            def done(clk, n=name, h=h) -> None:
                clk.disconnect(h[0])
                waiting.discard(n)
                if not waiting:
                    if "painted" in self.timing:
                        self._all_painted(gen)
                    else:   # the focused panel's frame sets it; if it never paints (unplugged mid-open), this does
                        GLib.timeout_add(500, lambda g=gen: (self._all_painted(g), False)[1])
            h[0] = clock.connect("after-paint", done)
            p.win.queue_draw()
        if not waiting and "painted" in self.timing:
            self._all_painted(gen)

    def _all_painted(self, gen: int) -> None:
        if gen != self._gen or not self.is_open or self.painted:
            return
        self.painted = True
        GLib.idle_add(self._rebase_pointer, gen)   # after this frame's commit is flushed (see _present)

    def _rebase_pointer(self, gen: int) -> bool:
        """SWAY-23: a pointer resting where a panel maps got no wl_pointer.enter until it moved, so a click
        without motion was lost (nested e2e 2026-11-23: 0/10 and 0/6; with this rebase 6/6 and 8/8). sway 1.12
        rebases in the layer surface's map handler, apparently before the surface is hit-testable. `cursor move 0 0`
        runs wlr_cursor_move (no device motion) + cursor_rebase (commands/seat/cursor.c), which sends the surface
        under the pointer its enter + motion."""
        if gen == self._gen and self.is_open:
            try:
                self.conn.command("seat - cursor move 0 0")
            except ipc.IpcError as exc:
                _log.debug("pointer rebase failed: %s", exc)
        return False

    def _render(self, only: str | None = None) -> None:
        """`only`: draw that panel's cards and leave the others empty until its first frame (see open)."""
        self.cols = {}
        self._deferred = only is not None
        by_name = {v.name: v for v in self.views}
        for name, p in self.panels.items():
            if only is not None and name != only:
                p.clear()
                continue
            view = by_name.get(name) or ov.OutputView(name, 0, 0, p.width(), 0, 1.0, False)
            cw = ov.fit_card_width(p.width(), self.card_width, len(view.groups))
            self.cols[name] = {"workspaces": len(view.groups), "card_width": cw}
            p.render(view, cw, self.selected)
        self._sig = ov.signature(self.views)

    def _schedule_sync(self) -> None:
        if not self._sync_id:
            self._sync_id = GLib.idle_add(self._sync)

    def _sync(self) -> bool:
        """Panels follow sway: the selection is sway's focused window (None on an empty
        workspace, whose column still shows as focused)."""
        self._sync_id = 0
        if not self.is_open:
            return False
        try:
            views = ov.build(self.conn.tree(), xorphans.read_stranded())
        except (ipc.IpcError, OSError):
            return False
        f = ov.focused_card(views)
        new = f.id if f else None
        self.views = views
        self._load_pins(views)
        self._rekey(next((v.name for v in views if v.focused), None))
        if ov.signature(views) != self._sig:
            self.selected = new
            self._render()
        elif new != self.selected:
            for p in self.panels.values():
                p.select(self.selected, new)
            self.selected = new
        self._write_sel()
        return False

    def _rekey(self, output: str | None) -> None:
        """Hand the keyboard to the panel of the output sway's focus moved to (a binding run
        from the overview can focus a window on the other output). The new panel goes
        EXCLUSIVE first; the old one drops to NONE after the new one's next paint, as each
        panel commits on its own frame clock."""
        if not self.is_open or output is None or output == self._keyed or output not in self.panels:
            return
        old, self._keyed = self._keyed, output
        win = self.panels[output].win
        LS.set_keyboard_mode(win, LS.KeyboardMode.EXCLUSIVE)

        def release():
            if old in self.panels and old != self._keyed:
                LS.set_keyboard_mode(self.panels[old].win, LS.KeyboardMode.NONE)
        clock = win.get_frame_clock()
        if clock is None:
            release()
            return
        h = [0]

        def after(clk):
            clk.disconnect(h[0])
            release()
        h[0] = clock.connect("after-paint", after)
        win.queue_draw()

    def _write_sel(self) -> None:
        path = ov.selection_file()
        try:
            if self.is_open and self.selected is not None:
                tmp = path + ".tmp"
                with open(tmp, "w") as f:
                    f.write(f"{self.selected}\n")
                os.replace(tmp, path)
            else:
                os.unlink(path)
        except OSError:
            pass

    def _focus(self, con_id: int) -> None:
        self._focus_now(con_id)

    def _focus_now(self, con_id: int) -> None:
        try:
            self.conn.command(f"[con_id={con_id}] focus")
        except ipc.IpcError as exc:
            _log.warning("focus %s failed: %s", con_id, exc)

    def _column_at(self, gx: float, gy: float):
        """The workspace column under a layout point, on whichever panel holds it."""
        for p in self.panels.values():
            g = p.monitor.get_geometry()
            if g.x <= gx < g.x + g.width and g.y <= gy < g.y + g.height:
                return p._pick(gx - g.x, gy - g.y, "_sa_ws")
        return None

    def drop_hover(self, gx: float, gy: float) -> None:
        col = self._column_at(gx, gy)
        if col is not self._drop_col:
            if self._drop_col is not None:
                self._drop_col.remove_css_class("drop")
            if col is not None:
                col.add_css_class("drop")
            self._drop_col = col

    def drop_at(self, cid: int, gx: float, gy: float) -> None:
        col = self._column_at(gx, gy)
        if self._drop_col is not None:
            self._drop_col.remove_css_class("drop")
        self._drop_col = None
        for p in self.panels.values():
            if cid in p.cards:
                p.cards[cid].remove_css_class("dragging")
        self.dragging = None
        self.drag_ended_at = time.monotonic()
        if ov.orphan_xid(cid) is not None:
            self.activate(cid)   # an off-screen card has no container to move: dropping it anywhere rescues it
        elif col is not None and hasattr(col, "_sa_slot"):
            self.move_to_slot(cid, col._sa_slot, col._sa_out)
        elif col is not None:
            self.move_to(str(cid), col._sa_ws)

    def _claim_output(self, num: int, connector: str) -> None:
        """A missing workspace is created on the first PRESENT output of its `workspace N output` rule, else on
        the FOCUSED output (sway 1.12 tree/workspace.c workspace_get_initial_output). Pinned decades have their
        rule (sway-apps.conf); for a fallback decade add one at runtime. A runtime rule only appends (first entry
        wins, so it cannot override an existing one) and lives until the next sway reload: claim each number once."""
        if (connector in self.pins or num in self._claimed or ov.pinned(num, self.pins)
                or any(g.num == num for v in self.views for g in v.groups)):
            return
        try:
            self.conn.command(f'workspace {int(num)} output "{connector}"')
            self._claimed.add(num)
        except ipc.IpcError as exc:
            _log.warning("workspace %s output %s failed: %s", num, connector, exc)

    def move_to_slot(self, cid: int, num: int, connector: str) -> bool:
        """Drop on a strip chip: by NUMBER, so a named "15:web" receives it like `workspace number 15` does."""
        if any(g.num == num and any(c.id == cid for c in g.cards) for v in self.views for g in v.groups):
            return False
        self._claim_output(num, connector)
        try:
            # --no-auto-back-and-forth: with a stale view, a drop on the card's own workspace would bounce it
            self.conn.command(f"[con_id={int(cid)}] move --no-auto-back-and-forth container to workspace number {int(num)}")
        except ipc.IpcError as exc:
            _log.warning("move %s to workspace %s failed: %s", cid, num, exc)
            return False
        return True

    def move_to(self, value: str, workspace: str) -> bool:
        """Drop of a card on a workspace column."""
        try:
            cid = int(value)
        except (TypeError, ValueError):
            return False
        if any(c.id == cid and c.workspace == workspace for v in self.views for c in v.cards()):
            return False
        name = workspace.replace("\\", "\\\\").replace('"', '\\"')
        try:
            self.conn.command(f'[con_id={cid}] move container to workspace "{name}"')
        except ipc.IpcError as exc:
            _log.warning("move %s to %s failed: %s", cid, workspace, exc)
            return False
        return True

    def _present(self, gen: int) -> bool:
        self._present_timer = 0
        if gen != self._gen or not self.is_open:
            return False
        self.timing["present"] = time.monotonic()
        focused = next((v.name for v in self.views if v.focused), None)
        keyed = focused if focused in self.panels else next(iter(self.panels), None)
        # Only the keyed panel takes the keyboard, and it maps LAST. Measured on sway 1.11
        # (2026-10-14): an ON_DEMAND layer surface mapping after the EXCLUSIVE one on another
        # output takes the focus, then arrange_layers drops it (no exclusive on that output),
        # so the keyboard went to no panel at all and arrows/Enter/Esc never arrived.
        self._keyed = keyed
        for name, p in sorted(self.panels.items(), key=lambda kv: kv[0] == keyed):
            LS.set_keyboard_mode(p.win, LS.KeyboardMode.EXCLUSIVE if name == keyed else LS.KeyboardMode.NONE)
            p.win.set_visible(True)
            clock = p.win.get_frame_clock()
            if clock is not None and name == focused or (clock is not None and focused is None):
                handler = [0]

                def painted(clk, h=handler, g=gen, name=name):
                    clk.disconnect(h[0])
                    if g == self._gen and not self.painted and "painted" not in self.timing:
                        self.timing["painted"] = time.monotonic()
                        _log.info("overview open in %.1f ms (tree %.1f, render %.1f, present %.1f)",
                                  *(1000 * (self.timing[k] - self.timing["t0"]) for k in ("painted", "tree", "rendered", "present")))
                        if self._deferred:
                            # Next loop iteration, not here: GDK commits in its own after-paint handler but only
                            # flushes the Wayland socket in its event source's prepare (gdkeventsource.c,
                            # GTK 4.22.5), so building the other panels here would hold this frame back.
                            GLib.idle_add(self._fill_rest, g)
                        else:
                            self._all_painted(g)
                handler[0] = clock.connect("after-paint", painted)
        return False

    def hide(self, why: str = "") -> None:
        if not self.is_open:
            return
        self.is_open = False
        self._gen += 1
        if self._present_timer:
            GLib.source_remove(self._present_timer)
            self._present_timer = 0
        if self._sync_id:
            GLib.source_remove(self._sync_id)
            self._sync_id = 0
        self._write_sel()
        for p in self.panels.values():
            p.win.set_visible(False)
        _log.debug("overview hidden (%s)", why)

    def goto_workspace(self, num: int, connector: str) -> None:
        self.hide("slot")
        self._claim_output(num, connector)
        try:
            # DESK runs workspace_auto_back_and_forth: the focused workspace's chip would jump BACK.
            self.conn.command(f"workspace --no-auto-back-and-forth number {int(num)}")
        except ipc.IpcError as exc:
            _log.warning("workspace %s failed: %s", num, exc)

    def _load_pins(self, views: list) -> None:
        """connector -> first workspace of its pinned decade, re-read only when the monitors (load_settings'
        state-file key) or the set of outputs changed: `sway-apps monitors` edits and auto-adopt land here
        without a hotplug of ours."""
        key = (self._settings_key, tuple(sorted(v.name for v in views)))
        if key == self._pins_key:
            return
        self._pins_key = key
        try:
            from . import monitors as mon
            from .state import State
            mons = [(m.criteria, m.group, m.enabled) for m in State().monitors()]
            self.pins = ov.pins_by_output(mons, self.conn.outputs(), mon.hw_id)
        except Exception as exc:  # broken JSON must not take the overview down: decades derive from the workspaces
            _log.warning("workspace pins unavailable: %s", exc)
            self.pins = {}

    def activate(self, con_id: int | None) -> None:
        self.hide("activate")
        if con_id is None:
            return
        xid = ov.orphan_xid(con_id)
        if xid is None:
            self._focus(con_id)
            return
        try:
            ok = xorphans.rescue_from_overview(xid, self.conn)
        except Exception as exc:  # X gone, window gone: the card was stale
            _log.warning("rescue of X window 0x%x failed: %s", xid, exc)
            ok = False
        _log.info("off-screen card 0x%x: %s", xid, "remapped" if ok else "not rescued")

    # ---- keyboard ---------------------------------------------------------------------
    def on_key(self, _ctrl, keyval, _code, state) -> bool:
        if not self.is_open:
            return False
        k = Gdk.keyval_name(keyval) or ""
        direction = None
        if k == "Escape":
            self.hide("escape")
            return True
        if k in ("Return", "KP_Enter", "space"):
            self.activate(self.selected)
            return True
        if k in ("Left", "Right", "Up", "Down"):
            direction = k.lower()
        elif k == "ISO_Left_Tab" or (k == "Tab" and state & Gdk.ModifierType.SHIFT_MASK):
            direction = "prev"
        elif k == "Tab":
            direction = "next"
        if direction is None:
            return False
        new = ov.move(self.views, self.selected, direction)
        if new != self.selected:
            for p in self.panels.values():
                p.select(self.selected, new)
            self.selected = new
            self._write_sel()
        return True

    # ---- thumbnails -------------------------------------------------------------------
    def texture_for(self, c: ov.Card, box: tuple[int, int]) -> Gdk.Texture | None:
        """The card's cached thumbnail, decoded straight to `box` device px (contain-fit), so the cairo
        renderer draws it at ~1:1 (exactly 1:1 only when cw/th x scale are integers; at 1.25 a residual
        sub-pixel scale remains) instead of shrinking a 0.25x JPEG on every paint. Measured DESK 2026-11-22:
        that shrink cost ~5 of the ~17 ms to the first frame; prescaled 17.2 -> 14.8 ms. A cache miss costs
        ~0.7 ms per thumbnail instead of ~0.26 (offscreen benchmark), paid in open()."""
        live = self._live.get(c.id)
        if live is not None:
            self.thumb_src[c.id] = "live"
            return live
        path = ov.thumb_path(self.root, self.session, c.id)
        try:
            mtime = path.stat().st_mtime_ns
        except OSError:
            self._textures.pop(c.id, None)
            self.thumb_src[c.id] = "icon"
            return None
        key = (mtime, box)
        cached = self._textures.get(c.id)
        if cached and cached[0] == key:
            self.thumb_src[c.id] = "cache"
            return cached[1]
        try:
            tex = Gdk.Texture.new_for_pixbuf(GdkPixbuf.Pixbuf.new_from_file_at_scale(str(path), box[0], box[1], True))
        except GLib.Error as exc:
            _log.debug("thumbnail %s unreadable: %s", path, exc)
            self.thumb_src[c.id] = "icon"
            return None
        self._textures[c.id] = (key, tex)
        self.thumb_src[c.id] = "cache"
        return tex

    def gicon(self, app_id: str) -> Gio.Icon:
        g = self._gicons.get(app_id)
        if g is not None:
            return g
        cands = []
        if app_id:
            cands = [app_id, app_id.lower(), app_id.rsplit(".", 1)[-1].lower()]
        for name in cands:
            try:
                info = Gio.DesktopAppInfo.new(name + ".desktop")
            except TypeError:
                info = None
            if info is not None and info.get_icon() is not None:
                g = info.get_icon()
                break
        if g is None:
            name = next((n for n in cands if self.icon_theme.has_icon(n)), ICON_FALLBACK)
            g = Gio.ThemedIcon.new(name)
        self._gicons[app_id] = g
        return g

    def icon_paintable(self, app_id: str, size: int, scale: int) -> Gdk.Paintable:
        return self.icon_theme.lookup_by_gicon(self.gicon(app_id), size, scale, Gtk.TextDirection.NONE, 0)

    def _thumbs_on(self) -> bool:
        return bool(self.settings.get("thumbnails", True)) and float(self.settings.get("thumb_scale") or 0) > 0

    def _spawn(self, argv: list[str], done, *data) -> bool:
        try:
            pid, _i, _o, _e = GLib.spawn_async(argv, flags=GLib.SpawnFlags.DO_NOT_REAP_CHILD
                                               | GLib.SpawnFlags.STDOUT_TO_DEV_NULL | GLib.SpawnFlags.STDERR_TO_DEV_NULL)
        except GLib.Error as exc:
            _log.warning("spawn %s failed: %s", argv[0], exc)
            return False
        GLib.child_watch_add(GLib.PRIORITY_DEFAULT, pid, lambda p, status, _d: (GLib.spawn_close_pid(p), done(status == 0, *data)), None)
        return True

    def _capture(self, cid: int, focused: bool) -> bool:
        if focused:
            self._focus_timer = 0
        if self.is_open or not self._thumbs_on():
            return False
        try:
            views = ov.build(self.conn.tree())
        except (ipc.IpcError, OSError):
            return False
        if ov.blocked(views):
            return False  # nothing is captured while a fullscreen window has focus
        hit = next(((c, v) for v in views for c in v.cards() if c.id == cid), None)
        if hit is None or (focused and not hit[0].focused) or not ov.capturable(hit[0], self.excluded):
            return False
        if _screen_locked():
            return False  # a lock within 1 s of a focus change would be saved as the window's thumbnail
        c, v = hit
        path = ov.thumb_path(self.root, self.session, cid)
        raw = path.with_name(f"{cid}.cap.{self.cap_fmt}")
        self._spawn(ov.grim_window_argv(GRIM, c, v.scale, self.cap_fmt, str(raw)), self._capture_done, cid, raw, path, v.scale)
        return False

    def _capture_done(self, ok: bool, cid: int, raw: Path, path: Path, out_scale: float) -> None:
        try:
            if not ok:
                return
            pix = GdkPixbuf.Pixbuf.new_from_file(str(raw))
            ts = float(self.settings["thumb_scale"]) / out_scale
            small = pix.scale_simple(*ov.thumb_size(pix.get_width(), pix.get_height(), ts), GdkPixbuf.InterpType.BILINEAR)
            tmp = path.with_suffix(".tmp")
            small.savev(str(tmp), "jpeg", ["quality"], [str(int(self.settings.get("jpeg_quality") or 75))])
            os.replace(tmp, path)
            _log.debug("thumbnail %s captured", cid)
        except (GLib.Error, OSError) as exc:
            _log.debug("thumbnail %s not captured: %s", cid, exc)
        finally:
            try:
                raw.unlink()
            except OSError:
                pass

    def _start_live(self, views: list[ov.OutputView]) -> None:
        self._pending = set()
        if not self._thumbs_on() or int(self.settings.get("live_capture_ms") or 0) <= 0:
            return
        for v in views:
            cards = [c for g in v.groups if g.visible for c in g.cards if ov.capturable(c, self.excluded)]
            if not cards:
                continue
            out = str(self.root / self.session / f"live-{v.name}.{self.cap_fmt}")
            if self._spawn(ov.grim_output_argv(GRIM, v, self.cap_fmt, out), self._live_done, self._gen, v, cards, out):
                self._pending.add(v.name)

    def _live_done(self, ok: bool, gen: int, view: ov.OutputView, cards: list[ov.Card], out: str) -> None:
        self._pending.discard(view.name)
        # Only a capture that finished before the panels were presented is clean:
        # a later one may contain the overlay itself.
        clean = ok and gen == self._gen and self.is_open and "present" not in self.timing
        if clean:
            try:
                pix = GdkPixbuf.Pixbuf.new_from_file(out)
            except GLib.Error as exc:
                _log.debug("live capture %s unreadable: %s", out, exc)
                pix = None
            if pix is not None:
                q = str(int(self.settings.get("jpeg_quality") or 75))
                ts = float(self.settings["thumb_scale"]) / view.scale
                for c in cards:
                    box = ov.crop_box(c, view, view.scale, pix.get_width(), pix.get_height())
                    if box is None:
                        continue
                    sub = pix.new_subpixbuf(*box).scale_simple(*ov.thumb_size(box[2], box[3], ts),
                                                               GdkPixbuf.InterpType.BILINEAR)
                    tex = Gdk.Texture.new_for_pixbuf(sub)
                    self._live[c.id] = tex
                    for p in self.panels.values():
                        t = p.thumbs.get(c.id)
                        if t is not None:
                            t.set_texture(tex)
                    self.thumb_src[c.id] = "live"
                    GLib.idle_add(self._save_jpeg, sub, c.id, q, tex, priority=GLib.PRIORITY_LOW)
        try:
            os.unlink(out)
        except OSError:
            pass
        if gen == self._gen and self.is_open and not self._pending and self._present_timer:
            GLib.source_remove(self._present_timer)
            self._present(gen)

    def _save_jpeg(self, pix, cid: int, quality: str, tex) -> bool:
        path = ov.thumb_path(self.root, self.session, cid)
        tmp = path.with_suffix(".tmp")
        try:
            pix.savev(str(tmp), "jpeg", ["quality"], [quality])
            os.replace(tmp, path)
            self._textures.pop(cid, None)   # the next render decodes it at the card's device size
        except (GLib.Error, OSError) as exc:
            _log.debug("thumbnail %s not saved: %s", cid, exc)
        return False

    # ---- introspection (CLI `overview state`, e2e) -------------------------------------
    def state(self) -> dict[str, Any]:
        t = self.timing
        lat = {k: round(1000 * (t[k] - t["t0"]), 1) for k in ("tree", "rendered", "present", "painted") if k in t and "t0" in t}
        thumbs = sorted(int(p.stem) for p in (self.root / self.session).glob("*.jpg") if p.stem.isdigit())
        return {
            "ok": True, "open": self.is_open, "painted": self.painted, "selected": self.selected, "dragging": self.dragging,
            "outputs": {v.name: {"focused": v.focused, "columns": self.cols.get(v.name),
                                 "groups": [{"workspace": g.workspace, "visible": g.visible, "focused": g.focused, "orphans": g.orphans,
                                             "cards": [{**c.to_dict(), "thumb": self.thumb_src.get(c.id, "icon")} for c in g.cards]}
                                            for g in v.groups]} for v in self.views},
            "panels": sorted(self.panels), "bounds": self._bounds() if self.is_open else {},
            "slots": self._slot_bounds() if self.is_open else {}, "pins": self.pins, "latency_ms": lat, "t0": t.get("t0"), "painted_at": t.get("painted"),
            "thumb_dir": str(self.root / self.session), "thumbs": thumbs,
            "pid": os.getpid(), "maxrss_kb": resource.getrusage(resource.RUSAGE_SELF).ru_maxrss,
            "rss_kb": _rss_kb(),
        }

    def _slot_bounds(self) -> dict[str, list]:
        """Workspace strip chips in panel coordinates: {"<num>": [connector, x, y, w, h]}."""
        out: dict[str, list] = {}
        for p in self.panels.values():
            for num, chip in p.slots.items():
                ok, b = chip.compute_bounds(p.win)
                if ok and chip.get_mapped():
                    out[str(num)] = [p.connector(), round(b.get_x()), round(b.get_y()), round(b.get_width()), round(b.get_height())]
        return out

    def _bounds(self) -> dict[str, list[int]]:
        """Card rectangles in panel (= output-logical) coordinates, keyed by con_id."""
        out: dict[str, list[int]] = {}
        for p in self.panels.values():
            for cid, card in p.cards.items():
                ok, b = card.compute_bounds(p.win)
                if ok and card.get_mapped():
                    out[str(cid)] = [p.connector(), round(b.get_x()), round(b.get_y()), round(b.get_width()), round(b.get_height())]
        return out

    def run(self) -> int:
        self.loop.run()
        try:
            os.unlink(ov.control_socket())
        except OSError:
            pass
        return self.exit_code


def _rss_kb() -> int:
    try:
        with open("/proc/self/statm") as fh:
            return int(fh.read().split()[1]) * (os.sysconf("SC_PAGE_SIZE") // 1024)
    except (OSError, ValueError):
        return 0


def main() -> int:
    log.setup(stderr=False)
    if not Gtk.init_check():
        _log.error("no display: GTK could not initialise")
        return 1
    if not LS.is_supported():
        _log.error("layer shell unavailable (compositor lacks it, or libgtk4-layer-shell not preloaded)")
        return 1
    try:
        app = Overview()
    except (ipc.IpcError, OSError) as exc:
        _log.error("overview cannot start: %s", exc)
        return 1
    return app.run()
