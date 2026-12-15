"""Live check of the mouse mic button (keyd-devices.json device "mouse", SWAY-25): a fake Zowie FK1-DW
(uinput 04a5:800a) presses its front side button, BTN_EXTRA = keyd mouse2; a fake DeathAdder V3
(uinput 1532:00b2, the spare) sends what its side button's firmware sends, Hyper+M
(leftctrl+leftalt+leftmeta+m). The fake Zowie is pointer-only like the real one (BTN_LEFT..BTN_EXTRA +
REL_X/Y/WHEEL, no key below 256: keyd's CAP_MOUSE path, never the "*" keyboard match); the fake
DeathAdder is a keyboard (its firmware's Hyper+M comes from its keyboard interface). keyd must turn each into
Hyper+Shift+F12 (live profile ctrl_alt_mic), sway runs mic-toggle:
the default source mutes (a real capture is all zeros), a "Micro MUTED" notification goes out,
and Mission Center (the keyboard's Hyper+M) does not open. Pressed twice, so the mic ends as it
started. A floating sink window (handtest.micbtn) holds focus in case keyd lets a key through.

  python3 mic_button.py [zowie|deathadder]   -> one JSON line (default: both), exit 1 on a failed check"""
import array, fcntl, json, math, os, struct, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from sway_features import OUT, Snapshot, c, spawn, until  # noqa: E402
from sway_apps.input import uinput as ui  # noqa: E402
from sway_apps.input.uinput import UInputKeyboard  # noqa: E402

CHORD = (29, 56, 125, 50)       # KEY_LEFTCTRL, KEY_LEFTALT, KEY_LEFTMETA, KEY_M
BTN_EXTRA = 276
EV_REL, UI_SET_RELBIT = 2, 0x40045566      # _IOW('U', 102, int)


class FakeMouse(UInputKeyboard):
    """Pointer-only uinput device (UInputKeyboard always declares KEY_ESC..KEY_D, which makes keyd
    see a keyboard); grabbed_by_other/key/destroy are inherited."""

    def __init__(self, ids: tuple[int, int], name: bytes) -> None:
        self.fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK | os.O_CLOEXEC)
        self.held: set[int] = set()
        try:
            fcntl.ioctl(self.fd, ui.UI_SET_EVBIT, ui.EV_KEY)
            for k in range(272, 277):                 # BTN_LEFT..BTN_EXTRA, the Zowie's five
                fcntl.ioctl(self.fd, ui.UI_SET_KEYBIT, k)
            fcntl.ioctl(self.fd, ui.UI_SET_EVBIT, EV_REL)
            for r in (0, 1, 8):                       # REL_X, REL_Y, REL_WHEEL
                fcntl.ioctl(self.fd, UI_SET_RELBIT, r)
            fcntl.ioctl(self.fd, ui.UI_DEV_SETUP, struct.pack("=HHHH80sI", ui.BUS_USB, ids[0], ids[1], 1, name, 0))
            fcntl.ioctl(self.fd, ui.UI_DEV_CREATE)
        except OSError:
            os.close(self.fd)
            raise
        self.created = time.monotonic()


FAKES = {"zowie": ((0x04A5, 0x800A), b"sway-apps-fake-zowie", (BTN_EXTRA,), FakeMouse),
         "deathadder": ((0x1532, 0x00B2), b"sway-apps-fake-deathadder", CHORD, None)}
SRC = "@DEFAULT_AUDIO_SOURCE@"


def muted() -> bool:
    return "MUTED" in subprocess.run(["wpctl", "get-volume", SRC], capture_output=True, text=True).stdout


def peak() -> int:
    r = subprocess.run(["timeout", "1.2", "pw-record", "--target", SRC, "--format", "s16", "--rate", "48000",
                        "--channels", "1", "-"], capture_output=True)
    d = r.stdout[len(r.stdout) // 4:]          # skip the stream's start
    a = array.array("h", d[:len(d) // 2 * 2])
    return max(map(abs, a)) if a else -1


def missioncenter() -> list[int]:
    out = []
    stack = [c.tree()]
    while stack:
        n = stack.pop()
        if n.get("app_id") == "io.missioncenter.MissionCenter":
            out.append(n["id"])
        stack += (n.get("nodes") or []) + (n.get("floating_nodes") or [])
    return out


def press(kb: UInputKeyboard, chord: tuple[int, ...]) -> None:
    for k in chord:
        kb.key(k, True); time.sleep(0.01)
    time.sleep(0.03)
    for k in reversed(chord):
        kb.key(k, False); time.sleep(0.01)


def main() -> int:
    res: dict = {}
    start = muted()
    res["muted_before"] = start
    mc0 = missioncenter()
    snap = Snapshot()
    nlog = os.path.join(OUT, "mic_button.notify.log")
    mon = subprocess.Popen(["dbus-monitor", "--session", "interface='org.freedesktop.Notifications',member='Notify'"],
                           stdout=open(nlog, "w"), stderr=subprocess.DEVNULL)
    p, sid = spawn("handtest.micbtn", "360x200")
    kb = None
    which = sys.argv[1:] or list(FAKES)
    try:
        res["devices"] = {}
        for name in which:
            ids, uname, chord, cls = FAKES[name]
            kb = cls(ids, uname) if cls else UInputKeyboard(keys=set(chord), ids=ids, name=uname)
            d = res["devices"][name] = {"grabbed_by_keyd": bool(until(lambda: kb.grabbed_by_other(), 3))}
            time.sleep(0.3)
            steps = []
            for i in range(2):
                c.command(f"[con_id={sid}] focus")
                want = not muted()
                t0 = time.monotonic()
                press(kb, chord)
                ok = bool(until(lambda: muted() == want, 2))
                step = {"want_muted": want, "ok": ok, "ms": round((time.monotonic() - t0) * 1000)}
                if ok and want:
                    step["capture_peak"] = peak()
                    step["silent"] = step["capture_peak"] == 0
                steps.append(step)
            d["steps"] = steps
            d["ok"] = d["grabbed_by_keyd"] and all(s["ok"] and s.get("silent", True) for s in steps)
            kb.destroy()
            kb = None
        time.sleep(0.5)
        notes = [l.split('"')[1] for l in open(nlog).read().splitlines() if l.strip().startswith('string "Micro')]
        res["notifications"] = notes
        res["missioncenter_opened"] = [x for x in missioncenter() if x not in mc0]
        res["all_ok"] = (all(d["ok"] for d in res["devices"].values())
                         and notes.count("Micro MUTED") == len(which) and notes.count("Micro ON") == len(which)
                         and not res["missioncenter_opened"])
    finally:
        if kb is not None:
            kb.destroy()
        mon.terminate()
        if muted() != start:
            subprocess.run(["wpctl", "set-mute", SRC, "1" if start else "0"])
        res["muted_after"] = muted()
        for cid in res.get("missioncenter_opened", []):
            c.command(f"[con_id={cid}] kill")
        p.terminate()
        time.sleep(0.4)
        subprocess.run(["sway-apps", "placement", "journal", "forget", "handtest.micbtn"], capture_output=True)
        res["restored"] = snap.restore()
    print(json.dumps(res))
    return 0 if res.get("all_ok") and res["muted_after"] == start else 1


if __name__ == "__main__":
    sys.exit(main())
