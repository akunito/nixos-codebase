"""trace: on/off recorder of every sway event, inside the watch daemon.

`sway-apps trace on` creates paths.TRACE_MARKER (+ app-toggle.sh's debug marker);
while it exists the daemon appends one JSON line per window / workspace / binding /
mode event and per command it issues itself to paths.TRACE_FILE. `off` removes the
markers; nothing is written and nothing is stat'ed more than once a second when off.
Title events are recorded too (the daemon drops them for every other handler): the
2026-10-23 Zen case was `for_window [title="Discover"]` re-matched on a title change,
invisible without them. No restart: the daemon notices the marker within 1 s.

  sway-apps trace on|off|status|clear
  sway-apps trace show [-n N] [--since HH:MM[:SS]] [--app X] [--no-title] [--json]
  sway-apps trace tail [-f]
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import time
from pathlib import Path
from typing import Any

from . import log, paths

_log = log.get("trace")

SETTINGS_KEY = "trace"
SETTINGS_DEFAULTS: dict = {}  # on/off is machine-local state (the marker), never a committed setting

CHECK_EVERY_S = 1.0
EVENTS = ("window", "window:title", "workspace", "binding", "mode")


def _now() -> str:
    t = time.time()
    return time.strftime("%H:%M:%S", time.localtime(t)) + ".%03d" % int((t % 1) * 1000)


def _window(body: dict[str, Any]) -> dict[str, Any]:
    c = body.get("container") or {}
    r = c.get("rect") or {}
    return {"t": _now(), "ev": "window", "change": body.get("change"), "id": c.get("id"), "type": c.get("type"),
            "app": c.get("app_id") or ((c.get("window_properties") or {}).get("class")), "pid": c.get("pid"),
            "title": c.get("name"), "focused": c.get("focused"), "sticky": c.get("sticky"), "pinned": c.get("pinned"),
            "fs": c.get("fullscreen_mode"),
            "rect": [r.get("x"), r.get("y"), r.get("width"), r.get("height")], "marks": c.get("marks") or []}


def line_for(event: str, body: Any) -> dict[str, Any]:
    body = body or {}
    if event in ("window", "window:title"):
        return _window(body)
    if event == "binding":
        b = body.get("binding") or {}
        return {"t": _now(), "ev": "binding", "cmd": b.get("command"), "sym": b.get("symbol"),
                "mods": b.get("event_state_mask"), "input": b.get("input_type")}
    if event == "workspace":
        return {"t": _now(), "ev": "workspace", "change": body.get("change"),
                "ws": (body.get("current") or {}).get("name"), "old": (body.get("old") or {}).get("name")}
    if event == "mode":
        return {"t": _now(), "ev": "mode", "change": body.get("change"), "pango": body.get("pango_markup")}
    return {"t": _now(), "ev": event, "raw": body}


class Recorder:
    """Marker-gated appender. One stat per second while running, none of the
    JSON work when off."""

    def __init__(self, marker: Path | None = None, out: Path | None = None,
                 max_bytes: int = paths.TRACE_MAX_BYTES) -> None:
        self.marker = marker or paths.TRACE_MARKER
        self.out = out or paths.TRACE_FILE
        self.max_bytes = max_bytes
        self.enabled = False
        self._checked = 0.0
        self._fh = None
        self._size = 0

    def active(self) -> bool:
        now = time.monotonic()
        if now - self._checked >= CHECK_EVERY_S:
            self._checked = now
            on = self.marker.exists()
            if on != self.enabled:
                self.enabled = on
                self._close()
                _log.info("trace %s (%s)", "on" if on else "off", self.out)
        return self.enabled

    def __del__(self) -> None:
        self._close()

    def _close(self) -> None:
        if self._fh is not None:
            try:
                self._fh.close()
            except OSError:
                pass
            self._fh = None

    def _open(self) -> None:
        self.out.parent.mkdir(parents=True, exist_ok=True)
        try:
            self._size = self.out.stat().st_size
        except OSError:
            self._size = 0
        if self._size > self.max_bytes:
            os.replace(self.out, self.out.with_name(self.out.name + ".1"))
            self._size = 0
        self._fh = open(self.out, "a", encoding="utf-8")

    def write(self, rec: dict[str, Any]) -> None:
        if self._fh is None:
            self._open()
        text = json.dumps(rec, ensure_ascii=False, separators=(",", ":")) + "\n"
        self._fh.write(text)
        self._fh.flush()  # `trace tail -f` must see the line now, not at the next 8 KiB
        self._size += len(text)
        if self._size > self.max_bytes:
            self._close()

    def record(self, event: str, body: Any) -> None:
        if self.active():
            self.write(line_for(event, body))

    def command(self, cmd: str, res: list[dict[str, Any]]) -> None:
        if self.active():
            errs = [r.get("error") for r in res if not r.get("success", True)]
            self.write({"t": _now(), "ev": "cmd", "cmd": cmd, "ok": not errs, "error": errs[0] if errs else None})


def setup_watch(reg) -> None:
    rec = Recorder()
    for ev in EVENTS:
        reg.on(ev, lambda body, _ctx, _ev=ev: rec.record(_ev, body))
    reg.command_hook = rec.command


# ---- CLI --------------------------------------------------------------------------------
def is_on() -> bool:
    return paths.TRACE_MARKER.exists()


def set_on(on: bool) -> dict[str, Any]:
    for marker in (paths.TRACE_MARKER, paths.APP_TOGGLE_DEBUG_MARKER):
        if on:
            marker.parent.mkdir(parents=True, exist_ok=True)
            marker.touch()
        else:
            try:
                marker.unlink()
            except FileNotFoundError:
                pass
    _log.info("trace set %s", "on" if on else "off")
    return status()


def _daemon_active() -> bool | None:
    try:
        r = subprocess.run(["systemctl", "--user", "is-active", "sway-apps-watch.service"],
                           capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None
    return r.stdout.strip() == "active"


def status() -> dict[str, Any]:
    try:
        size = paths.TRACE_FILE.stat().st_size
    except OSError:
        size = 0
    return {"on": is_on(), "file": str(paths.TRACE_FILE), "bytes": size, "watch_active": _daemon_active(),
            "app_toggle_debug": paths.APP_TOGGLE_DEBUG_MARKER.exists(), "app_toggle_log": str(paths.APP_TOGGLE_LOG)}


def read(path: Path | None = None) -> list[dict[str, Any]]:
    try:
        text = (path or paths.TRACE_FILE).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    out = []
    for ln in text.splitlines():
        try:
            out.append(json.loads(ln))
        except ValueError:
            continue
    return out


def select(recs: list[dict[str, Any]], since: str | None = None, app: str | None = None,
           titles: bool = True, last: int | None = None) -> list[dict[str, Any]]:
    if since:
        if len(since) == 5:
            since += ":00"
        recs = [r for r in recs if str(r.get("t", "")) >= since]
    if app:
        recs = [r for r in recs if r.get("ev") not in ("window",) or (r.get("app") or "") == app
                or app in (r.get("title") or "")]
    if not titles:
        recs = [r for r in recs if r.get("change") != "title"]
    if last:
        recs = recs[-last:]
    return recs


def fmt(r: dict[str, Any]) -> str:
    ev = r.get("ev")
    if ev == "window":
        flags = " ".join(f for f in ("focused", "sticky", "pinned") if r.get(f))
        rect = r.get("rect") or []
        return (f"{r['t']} window {r.get('change', ''):<10} #{r.get('id')} {r.get('type')} {r.get('app')} "
                f"{json.dumps(r.get('title'), ensure_ascii=False)} rect={','.join(str(v) for v in rect)}"
                + (f" {flags}" if flags else "") + (f" marks={r['marks']}" if r.get("marks") else ""))
    if ev == "binding":
        return f"{r['t']} binding    {r.get('sym')} -> {r.get('cmd')}"
    if ev == "workspace":
        return f"{r['t']} workspace {r.get('change', ''):<10} {r.get('ws')} (from {r.get('old')})"
    if ev == "cmd":
        return f"{r['t']} cmd        {'ok ' if r.get('ok') else 'ERR'} {r.get('cmd')}" + (f" -- {r['error']}" if r.get("error") else "")
    return f"{r['t']} {ev} {json.dumps({k: v for k, v in r.items() if k not in ('t', 'ev')}, ensure_ascii=False)}"


def register_cli(sub) -> None:
    p = sub.add_parser("trace", help="record every sway event (debugging; off by default)")
    s = p.add_subparsers(dest="trace_cmd", required=True)
    s.add_parser("on", help="start recording (also app-toggle.sh's debug log)").set_defaults(func=lambda a: _cli_set(a, True))
    s.add_parser("off", help="stop recording").set_defaults(func=lambda a: _cli_set(a, False))
    s.add_parser("status").set_defaults(func=_cli_status)
    s.add_parser("clear", help="delete the recorded events").set_defaults(func=_cli_clear)
    x = s.add_parser("show", help="print recorded events (default: the last 200)")
    x.add_argument("-n", "--lines", type=int, default=200, help="0 = all")
    x.add_argument("--since", metavar="HH:MM[:SS]")
    x.add_argument("--app", help="window events of this app_id (or title substring) only")
    x.add_argument("--no-title", action="store_true", help="hide title changes")
    x.set_defaults(func=_cli_show)
    x = s.add_parser("tail", help="last lines, -f follows")
    x.add_argument("-n", "--lines", type=int, default=20)
    x.add_argument("-f", "--follow", action="store_true")
    x.set_defaults(func=_cli_tail)


def _print_status(d: dict[str, Any]) -> None:
    watch = {True: "running", False: "NOT running (nothing is recorded)", None: "unknown"}[d["watch_active"]]
    print(f"trace {'ON' if d['on'] else 'off'} · {d['file']} ({d['bytes']} bytes) · watch daemon {watch}")
    print(f"app-toggle debug {'on' if d['app_toggle_debug'] else 'off'} · {d['app_toggle_log']}")


def _cli_set(args: argparse.Namespace, on: bool) -> int:
    from .cli import _out
    d = set_on(on)
    _out(args, d, lambda: _print_status(d))
    return 0


def _cli_status(args: argparse.Namespace) -> int:
    from .cli import _out
    d = status()
    _out(args, d, lambda: _print_status(d))
    return 0


def _cli_clear(args: argparse.Namespace) -> int:
    from .cli import _out
    n = 0
    for p in (paths.TRACE_FILE, paths.TRACE_FILE.with_name(paths.TRACE_FILE.name + ".1")):
        try:
            p.unlink()
            n += 1
        except FileNotFoundError:
            pass
    _out(args, {"removed": n}, lambda: print(f"removed {n} file(s)"))
    return 0


def _cli_show(args: argparse.Namespace) -> int:
    from .cli import _out
    recs = select(read(), since=args.since, app=args.app, titles=not args.no_title, last=args.lines or None)
    _out(args, recs, lambda: [print(fmt(r)) for r in recs])
    return 0


def _cli_tail(args: argparse.Namespace) -> int:
    for r in read()[-args.lines:]:
        print(fmt(r))
    if not args.follow:
        return 0
    pos = paths.TRACE_FILE.stat().st_size if paths.TRACE_FILE.exists() else 0
    try:
        while True:
            time.sleep(0.2)
            try:
                size = paths.TRACE_FILE.stat().st_size
            except OSError:
                continue
            if size < pos:
                pos = 0  # rotated or cleared
            if size == pos:
                continue
            with open(paths.TRACE_FILE, "r", encoding="utf-8", errors="replace") as fh:
                fh.seek(pos)
                chunk = fh.read()
                pos = fh.tell()
            for ln in chunk.splitlines():
                try:
                    print(fmt(json.loads(ln)), flush=True)
                except ValueError:
                    pass
    except KeyboardInterrupt:
        pass
    return 0
