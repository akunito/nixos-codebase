# games-run <slug> [--probe [--network]] [-- <gamescope args>] — what Lutris runs for an isolated game (linux runner,
# Lutris's own gamescope OFF: games-session@ starts gamescope outside Lutris's FHS). Needs no privilege (Lutris's bwrap
# sets NoNewPrivs), only the owner's user socket. Exits with the game; killing it stops the game.
# Header (Nix, prepended): SESSION_SOCKET
import json, os, re, socket, struct, sys

# game output reaches akunito's terminal/Lutris log: drop C0/C1 controls (escape sequences: title/clipboard OSC,
# cursor tricks) and cap a line at 64 KiB (a game that never sends a newline cannot grow this buffer without bound)
_CTRL = re.compile(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]")
def clean(b): return _CTRL.sub("", b.decode(errors="replace"))
def lines(sock):
    buf = b""
    while True:
        data = sock.recv(65536)
        if not data: break
        buf += data
        while b"\n" in buf or len(buf) > 65536:
            i = buf.find(b"\n")
            line, buf = (buf[:i], buf[i + 1:]) if 0 <= i <= 65536 else (buf[:65536], buf[65536:])
            yield clean(line)
    if buf: yield clean(buf)


args = sys.argv[1:]
gs = []
if "--" in args:
    i = args.index("--"); args, gs = args[:i], args[i + 1:]
probe, network, hold = "--probe" in args, "--network" in args, "--hold" in args
args = [a for a in args if a not in ("--probe", "--network", "--hold")]
if len(args) != 1 or not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,63}", args[0]):
    sys.exit("usage: games-run <slug> [--probe [--network] [--hold]] [-- <gamescope args>]")
body = json.dumps({"slug": args[0], "probe": probe, "network": network, "hold": hold, "gamescope": gs}).encode()
sock = SESSION_SOCKET.replace("%t", os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}"))
c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
try: c.connect(sock)
except OSError as e: sys.exit(f"games-run: cannot reach games-session at {sock}: {e}")
c.sendall(struct.pack(">I", len(body)) + body)
# the game's verdict is games-launch's line (gamescope's own exit status does not carry it)
rc = None
for t in lines(c):
    m = re.fullmatch(r"games-launch: exit (-?[0-9]+)", t)
    if m: rc = int(m.group(1))
    elif not re.fullmatch(r"games-session: exit -?[0-9]+", t): print(t, file=sys.stderr, flush=True)
sys.exit(1 if rc is None else rc)
