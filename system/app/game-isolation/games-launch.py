# games-launch <slug> [--probe [--network]] — owner side, the child games-session@ gives its gamescope. Refuses unless
# DISPLAY is the private Xwayland of the gamescope that is our parent (never Sway's Xwayland), grants the games uid
# that X server (host list) and socket (ACL) only, then asks games-launcher@ (User=games) over /run/games-launch/socket
# and passes a pidfd of our gamescope, so the game dies with it.
# Header (Nix, prepended): GS_EXES REAPER_EXES NO_HOST_SELECTION GAMES_JSON SOCKET SS GAMES_USER GAMES_UID XHOST SETFACL
import json, os, re, socket, stat, struct, subprocess, sys

def die(msg):
    print("games-launch: refusing: " + msg, file=sys.stderr); sys.exit(1)

args = sys.argv[1:]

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

def talk(req, fds):
    body = json.dumps(req).encode()
    c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try: c.connect(SOCKET)
    except OSError as e: die(f"cannot reach the games launcher at {SOCKET}: {e}")
    socket.send_fds(c, [struct.pack(">I", len(body)) + body], fds)
    rc = 1
    for t in lines(c):
        mm = re.fullmatch(r"games-launcher: exit (-?[0-9]+)", t)
        if mm: rc = 0 if mm.group(1) == "0" else 1
        else: print(t, file=sys.stderr, flush=True)
    print(f"games-launch: exit {rc}", file=sys.stderr, flush=True)
    sys.exit(rc)

if args == ["--polkit-probe"]:  # gate: the games uid against the system bus, no sandbox, no gamescope
    talk({"mode": "polkit-probe"}, [])
probe, network, hold = "--probe" in args, "--network" in args, "--hold" in args
args = [a for a in args if a not in ("--probe", "--network", "--hold")]
if len(args) != 1 or not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,63}", args[0]): die("usage: games-launch <slug> [--probe [--network]]")
slug = args[0]
games = json.load(open(GAMES_JSON))
if slug not in games: die(f"unknown game '{slug}'")

def ppid(p): return int(open(f"/proc/{p}/stat").read().rsplit(")", 1)[1].split()[1])
def exe(p):
    try: return os.readlink(f"/proc/{p}/exe")
    except OSError: return ""
gs = os.getppid()
# gamescope 3.17 starts its child through gamescopereaper (measured 2026-12-14)
if exe(gs) in REAPER_EXES: gs = ppid(gs)
if exe(gs) not in GS_EXES: die(f"parent {gs} ({exe(gs)}) is not the system gamescope")
if os.stat(f"/proc/{gs}").st_uid != os.getuid(): die("gamescope is not ours")
gs_fd = os.pidfd_open(gs)  # taken before the checks below: a recycled pid cannot slip in later
env = open(f"/proc/{gs}/environ", "rb").read().split(b"\0")
if NO_HOST_SELECTION and b"GAMESCOPE_NO_HOST_SELECTION=1" not in env:
    die("gamescope was started without GAMESCOPE_NO_HOST_SELECTION=1")
if not os.environ.get("GAMESCOPE_WAYLAND_DISPLAY"): die("GAMESCOPE_WAYLAND_DISPLAY unset")
m = re.fullmatch(r":([0-9]{1,4})", os.environ.get("DISPLAY", ""))
if not m: die(f"bad DISPLAY '{os.environ.get('DISPLAY', '')}'")
n = int(m.group(1))
sock = f"/tmp/.X11-unix/X{n}"
st = os.lstat(sock)
if not stat.S_ISSOCK(st.st_mode) or st.st_uid != os.getuid(): die(f"{sock} is not our X socket")
# wlroots double-forks Xwayland (its parent is the user manager), but gamescope keeps the listening fd
out = subprocess.run([SS, "-xlpH", "src", sock], capture_output=True, text=True).stdout
if f"pid={gs}," not in out: die(f"{sock} is not held by gamescope {gs} (Sway's or another X server)")

if subprocess.run([XHOST, f"+SI:localuser:{GAMES_USER}"], env=dict(os.environ, DISPLAY=f":{n}"),
                  stdout=subprocess.DEVNULL).returncode != 0: die("xhost failed")
if subprocess.run([SETFACL, "-P", "-m", f"u:{GAMES_UID}:rw", sock]).returncode != 0: die(f"setfacl on {sock} failed")

req = {"mode": "probe" if probe else "run", "slug": slug, "display": n}
if probe: req.update(network=network, hold=hold)
talk(req, [gs_fd])
