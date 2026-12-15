# games-session@.service (owner's user manager, Accept=yes on %t/games-session.sock, 0600): one game session per
# connection from games-run. Runs in the host namespaces, NOT inside Lutris's buildFHSEnv, which mounts a private tmpfs
# on /tmp/.X11-unix (gamescope's X socket would be invisible to the games sandbox) and a user namespace in which the
# games uid cannot be named in an ACL (both measured 2026-12-14 from a real Lutris launch).
# Re-checks the ACLs along the game dir's path (x on every parent from the volume root, r-x on the dir; ntfs3: a later
# chmod resets the mask and silently revokes them, measured 2026-12-14) and re-grants once, starts games-pulse, then
# gamescope <owner's args> -- games-launch <slug>. Lifetime: the connection closing (games-run killed, e.g. Lutris
# "Stop") kills gamescope, whose exit makes games-launcher@ kill the sandbox; gamescope exiting ends the connection.
# Header (Nix, prepended): GAMESCOPE LAUNCH GAMES_JSON GRANT SYSTEMCTL
import json, os, re, select, signal, socket, struct, subprocess, sys

conn = socket.socket(fileno=0)
def say(msg):
    try: conn.sendall((msg + "\n").encode())
    except OSError: pass
def die(msg):
    say("games-session: refusing: " + msg); sys.exit(2)

hdr = b""
while len(hdr) < 4:
    d = conn.recv(4 - len(hdr))
    if not d: die("no header")
    hdr += d
n = struct.unpack(">I", hdr)[0]
if n > 8192: die("header too long")
body = b""
while len(body) < n:
    d = conn.recv(n - len(body))
    if not d: die("short header")
    body += d
try: req = json.loads(body)
except ValueError: die("bad json")
games = json.load(open(GAMES_JSON))
slug = req.get("slug") if isinstance(req, dict) else None
if not isinstance(slug, str) or not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,63}", slug) or slug not in games: die("unknown game")
gs_args = req.get("gamescope", [])
if not isinstance(gs_args, list) or len(gs_args) > 64 or not all(isinstance(a, str) and a != "--" for a in gs_args):
    die("bad gamescope args")

# the ACL path check lives in games-grant (one implementation): check, grant once if it fails (ntfs3 chmods revoke it)
if subprocess.run([GRANT, "--check", slug], stdout=conn.fileno(), stderr=subprocess.DEVNULL).returncode != 0:
    if subprocess.run([GRANT, slug], stdout=conn.fileno(), stderr=conn.fileno()).returncode != 0:
        die("the games user cannot read the game dir (games-grant output above)")
if subprocess.run([SYSTEMCTL, "--user", "start", "games-pulse.service"]).returncode != 0: die("games-pulse did not start")

launch = [LAUNCH, slug] + (["--probe"] + (["--network"] if req.get("network") is True else []) + (["--hold"] if req.get("hold") is True else []) if req.get("probe") is True else [])
child = subprocess.Popen([GAMESCOPE] + gs_args + ["--"] + launch, stdin=subprocess.DEVNULL,
                         stdout=conn.fileno(), stderr=conn.fileno(), start_new_session=True,
                         env=dict(os.environ, GAMESCOPE_NO_HOST_SELECTION="1"))
cfd = os.pidfd_open(child.pid)
poll = select.poll()
poll.register(cfd, select.POLLIN)
poll.register(conn.fileno(), select.POLLIN | select.POLLHUP | select.POLLRDHUP)
while True:
    for fd, ev in poll.poll():
        if fd == cfd:
            rc = child.wait()
            say(f"games-session: exit {rc}"); sys.exit(0)
        if os.read(conn.fileno(), 1): continue
        os.killpg(child.pid, signal.SIGTERM)
        try: child.wait(timeout=5)
        except subprocess.TimeoutExpired: os.killpg(child.pid, signal.SIGKILL); child.wait()
        sys.exit(0)
