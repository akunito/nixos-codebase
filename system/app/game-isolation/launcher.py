# games-launcher@.service (User=games, socket-activated, Accept=yes): one instance per connection on
# /run/games-launch/socket (SocketUser=<owner>, 0600). Replaces the sudo path (AINF-709 audit: Lutris runs inside a
# buildFHSEnv bwrap, NoNewPrivs=1 is inherited by gamescope and games-run, so a setuid sudo can never elevate there).
# Protocol: 4-byte big-endian length + JSON header in one sendmsg, with SCM_RIGHTS = [pidfd of the caller's gamescope]
# for "run"/"probe". The caller's environment is never used; the header is validated against the Nix-built game map.
# Lifetime: the sandbox dies when the connection closes (games-run died) or the gamescope pidfd fires (gamescope died):
# we SIGKILL bwrap (pid namespace init -> everything in it), exit, and systemd kills what is left in the cgroup.
# Layout under HOME_ROOT (all owned by games; a game sees only what is bound): sandbox-home/<slug> = that game's HOME
# (prefix, preload), saves/<slug> = its ~/GameSaves, runtime/<codename>-<version> = umu runtime seeded HERE (outside any
# sandbox), the read-only lower of a per-game overlay whose upper/work are umu-var/<slug>/<codename>-<version>,
# overlay/<slug> = root-made upper/work + machine-id. Bind SOURCES are never inside a game-writable tree (a game could
# swap one for a symlink to another game's files). DESTINATIONS inside the game's home are checked for symlinks on
# every path component before bwrap (home_dests); bwrap itself only refuses a symlink as the final component.
# Header (Nix, prepended): BWRAP PASTA NETINNER ENTRY PROBE POLKIT_PROBE IMPORT_PY PYTHON GAMES_JSON GAMES_UID
#   GAMES_GID OWNER_UID CLIENTS HOME_ROOT BRIDGE PAD_GROUP EMPTY HOSTS SECCOMP SH TAR XZ_BIN SECCOMP_TEST32 SECCOMP_GLIBC32
import fcntl, json, os, re, select, shutil, signal, socket, stat, struct, subprocess, sys, tempfile

conn = socket.socket(fileno=0)
def say(msg):
    try: conn.sendall((msg + "\n").encode())
    except OSError: pass
def die(msg):
    say("games-launcher: refusing: " + msg); sys.exit(2)

pid, uid, _gid = struct.unpack("3i", conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
if uid != OWNER_UID:
    die(f"peer uid {uid} is not the owner")
try:
    argv = open(f"/proc/{pid}/cmdline", "rb").read().split(b"\0")
except OSError:
    die("peer vanished")
# COSMETIC, not a boundary: any owner process can put these paths in its argv. The boundary is the uid above + the
# game map; this only turns a wrong client into a clear error.
if not any(os.path.realpath(a.decode(errors="replace")) in CLIENTS for a in argv[:3] if a.startswith(b"/")):
    die("peer is not games-launch/games-import")

hdr = b""
fds = []
while len(hdr) < 4:
    data, anc, _flags, _addr = conn.recvmsg(4 - len(hdr), socket.CMSG_SPACE(4 * 4))
    if not data: die("no header")
    hdr += data
    for level, typ, cdata in anc:
        if level == socket.SOL_SOCKET and typ == socket.SCM_RIGHTS:
            fds += list(struct.unpack(f"{len(cdata) // 4}i", cdata[: len(cdata) - len(cdata) % 4]))
n = struct.unpack(">I", hdr)[0]
if n > 4096: die("header too long")
body = b""
while len(body) < n:
    chunk = conn.recv(n - len(body))
    if not chunk: die("short header")
    body += chunk
try: req = json.loads(body)
except ValueError: die("bad json")
if not isinstance(req, dict): die("bad request")
mode = req.get("mode")
games = json.load(open(GAMES_JSON))

def slug_of(r):
    s = r.get("slug")
    if not isinstance(s, str) or not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,63}", s) or s not in games: die("unknown game")
    return s

# /etc is rebuilt entry by entry on a tmpfs (NixOS /etc entries are symlinks into /etc/static, and bwrap cannot bind over
# a symlink): each symlink points straight at its store target, /etc/static itself is left out (it would list the whole
# etc tree, ssh_known_hosts included), hosts without LAN names, a machine-id of this game's own, no ssh dir, resolv.conf
# only for network games. NOT a secrecy boundary: /nix/store is world-readable and listable, so the etc derivation (and
# anything else in the store) stays readable to a game that knows where to look; nothing secret may live in the store.
ETC_SKIP = {"static", "hosts", "machine-id", "ssh", "resolv.conf", "shadow", "gshadow", "sudoers", "sudoers.d", "polkit-1"}
def etc(slug, net):
    a = ["--tmpfs", "/etc"]
    for e in sorted(os.listdir("/etc")):
        if e in ETC_SKIP: continue
        p = "/etc/" + e
        if os.path.islink(p):
            t = os.path.realpath(p)
            if os.path.exists(t): a += ["--symlink", t, p]
        else: a += ["--ro-bind", p, p]
    a += ["--ro-bind", HOSTS, "/etc/hosts", "--ro-bind", f"{HOME_ROOT}/overlay/{slug}/machine-id", "/etc/machine-id",
          "--ro-bind", os.path.realpath("/etc/resolv.conf") if net else EMPTY, "/etc/resolv.conf"]
    return a

def runtime(slug):
    """Seed the pinned umu runtime once per version into HOME_ROOT/runtime (flock: launches can overlap)."""
    rt = games[slug]["runtime"]
    name = f"{rt['codename']}-{rt['version']}"
    base = f"{HOME_ROOT}/runtime"
    dst = f"{base}/{name}"
    if not os.path.isfile(dst + "/.installed.ok"):
        with open(f"{base}/.lock", "w") as lk:
            fcntl.flock(lk, fcntl.LOCK_EX)
            if not os.path.isfile(dst + "/.installed.ok"):
                # leftovers of an interrupted seed (we hold the lock, so none is in progress)
                for e in os.listdir(base):
                    if e.startswith(".seed."): shutil.rmtree(f"{base}/{e}", ignore_errors=True)
                tmp = tempfile.mkdtemp(dir=base, prefix=".seed.")
                try:
                    subprocess.run([TAR, "-C", tmp, "-xJf", rt["tarball"]], check=True, env={"PATH": XZ_BIN})
                    new = f"{tmp}/{rt['topDir']}"
                    vers = dict(l.split("\t")[:2] for l in open(new + "/VERSIONS.txt") if "\t" in l)
                    if vers.get(rt["codename"]) != rt["version"]: raise RuntimeError(f"runtime tarball is not {name}")
                    os.symlink("_v2-entry-point", new + "/umu")
                    open(new + "/.installed.ok", "w").write("ok\n")
                    if os.path.lexists(dst): shutil.rmtree(dst)
                    os.rename(new, dst)
                except (OSError, RuntimeError, subprocess.CalledProcessError) as e:
                    die(f"seeding {name} failed: {e}")
                finally:
                    shutil.rmtree(tmp, ignore_errors=True)
                say(f"games-launcher: seeded {name}")
    # an overlay, not a read-only bind: umu 1.4.4 rewrites .installed.ok in the runtime dir on every offline launch
    # (_check_offline_runtime -> write_install_marker, measured 2026-12-14: EROFS kills the launch) and pressure-vessel
    # writes var/. Each game's writes land in its own upper; the shared lower is never written by any game.
    up = f"{HOME_ROOT}/umu-var/{slug}/{name}"
    for d in (up + "/upper", up + "/work"): os.makedirs(d, mode=0o700, exist_ok=True)
    # this game's uppers of older runtime versions are dead weight (~700 MiB each)
    for e in os.listdir(f"{HOME_ROOT}/umu-var/{slug}"):
        if e != name: shutil.rmtree(f"{HOME_ROOT}/umu-var/{slug}/{e}", ignore_errors=True)
    # umu's dir name for sniper is steamrt3 (umu-launcher 1.x); the others use their codename
    where = "/home/games/.local/share/umu/" + ("steamrt3" if rt["codename"] == "sniper" else rt["codename"])
    return ["--overlay-src", dst, "--overlay", up + "/upper", up + "/work", where, "--setenv", "UMU_RT_DIR", where]

HOME_DESTS = ("run/pulse", "GameSaves", ".local/share/umu")
def home(slug):
    # mount points inside the game's own (game-writable) home: no symlink on any component, created if missing
    h = f"{HOME_ROOT}/sandbox-home/{slug}"
    for rel in HOME_DESTS:
        p = h
        for part in rel.split("/"):
            p += "/" + part
            if os.path.islink(p): die(f"symlink in the game's home at {p[len(h):]}: refusing to mount over it")
            if not os.path.exists(p): os.mkdir(p, 0o700)
    return ["--bind", f"{HOME_ROOT}/sandbox-home/{slug}", "/home/games",
            "--bind", f"{HOME_ROOT}/saves/{slug}", "/home/games/GameSaves"]

def common(slug, net=False):
    # fd 9 = the seccomp filter, opened right before bwrap (pasta does not pass extra fds through)
    return [SH, "-c", 'exec 9<"$0" && exec "$@"', SECCOMP, BWRAP, "--unshare-user", "--uid", str(GAMES_UID), "--gid", str(GAMES_GID),
        "--unshare-pid", "--unshare-ipc", "--unshare-uts", "--unshare-cgroup-try",
        "--die-with-parent", "--new-session", "--cap-drop", "ALL", "--seccomp", "9",
        "--ro-bind", "/nix", "/nix", "--ro-bind", "/sys", "/sys",
        "--ro-bind-try", "/bin", "/bin", "--ro-bind-try", "/usr", "/usr", "--ro-bind-try", "/lib64", "/lib64",
        "--ro-bind-try", "/lib", "/lib", "--proc", "/proc", "--dev", "/dev",
        "--tmpfs", "/run", "--ro-bind", "/run/current-system", "/run/current-system",
        "--ro-bind-try", "/run/opengl-driver", "/run/opengl-driver", "--ro-bind-try", "/run/opengl-driver-32", "/run/opengl-driver-32",
        "--tmpfs", "/tmp", "--tmpfs", "/var"] + etc(slug, net) + [
        "--clearenv", "--setenv", "HOME", "/home/games", "--setenv", "USER", "games", "--setenv", "LOGNAME", "games",
        "--setenv", "PATH", "/run/current-system/sw/bin", "--setenv", "XDG_RUNTIME_DIR", "/home/games/run",
        "--setenv", "GAME_SLUG", slug, "--setenv", "GAMES_JSON", GAMES_JSON, "--chdir", "/home/games"]

def run_sandbox(slug, display, entry, net, gs_fd, extra=()):
    sock = f"/tmp/.X11-unix/X{display}"
    st = os.lstat(sock)
    if not stat.S_ISSOCK(st.st_mode) or st.st_uid != OWNER_UID: die(f"{sock} is not the owner's X socket")
    # the socket must be the one the passed gamescope listens on: SO_PEERCRED of a connection = the process that called
    # listen(), which for gamescope 3.17 is gamescope itself, not Xwayland (measured 2026-12-14). Compared against the
    # pidfd (fdinfo Pid, -1 once it exited), so a recycled pid cannot pass.
    c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        c.settimeout(2); c.connect(sock)
        lpid, luid, _ = struct.unpack("3i", c.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    except OSError as e: die(f"cannot connect to {sock}: {e}")
    finally: c.close()
    fdpid = next((int(l.split()[1]) for l in open(f"/proc/self/fdinfo/{gs_fd}") if l.startswith("Pid:")), -1)
    if luid != OWNER_UID or fdpid <= 0 or lpid != fdpid: die(f"{sock} is not served by the passed gamescope ({lpid} vs {fdpid})")
    if not os.path.exists(f"{BRIDGE}/native"): die("games pulse socket missing")
    g = games[slug]
    d = g["dir"]
    a = common(slug, net) + home(slug) + runtime(slug) + list(extra) + [
        "--ro-bind", BRIDGE, "/home/games/run/pulse", "--setenv", "PULSE_SERVER", "unix:/home/games/run/pulse/native",
        "--overlay-src", d, "--overlay", f"{HOME_ROOT}/overlay/{slug}/upper", f"{HOME_ROOT}/overlay/{slug}/work", d,
        "--bind", sock, sock, "--setenv", "DISPLAY", f":{display}", "--setenv", "GAME_DIR", d, "--dev-bind", "/dev/dri", "/dev/dri",
        "--tmpfs", "/run/udev"]
    # pads: the nodes udev gave to the pad group, and only their udev property files
    for node in sorted(os.listdir("/dev/input")) if os.path.isdir("/dev/input") else []:
        p = "/dev/input/" + node
        try: s = os.stat(p)
        except OSError: continue
        if stat.S_ISCHR(s.st_mode) and s.st_gid == PAD_GID:
            a += ["--dev-bind", p, p]
            u = f"/run/udev/data/c{os.major(s.st_rdev)}:{os.minor(s.st_rdev)}"
            if os.path.exists(u): a += ["--ro-bind", u, u]
    if net:
        a += ["--", entry]
        return [PASTA, "--config-net", "--no-map-gw", "-4", "-t", "none", "-u", "none", "-T", "none", "-U", "none",
                "--quiet", "--", NETINNER] + a
    return a + ["--unshare-net", "--", entry]

import grp
PAD_GID = grp.getgrnam(PAD_GROUP).gr_gid

def supervise(cmd, watch_fd, stdin=None):
    child = subprocess.Popen(cmd, stdin=stdin if stdin is not None else subprocess.DEVNULL,
                             stdout=conn.fileno(), stderr=conn.fileno(), start_new_session=True)
    cfd = os.pidfd_open(child.pid)
    poll = select.poll()
    poll.register(cfd, select.POLLIN)
    if watch_fd is not None: poll.register(watch_fd, select.POLLIN)
    if stdin is None: poll.register(conn.fileno(), select.POLLIN | select.POLLHUP | select.POLLRDHUP)
    while True:
        for fd, ev in poll.poll():
            if fd == cfd:
                rc = child.wait()
                say(f"games-launcher: exit {rc}"); sys.exit(0 if rc == 0 else 1)
            # caller gone (EOF/HUP on the connection) or gamescope exited (pidfd readable)
            if fd == conn.fileno():
                if os.read(conn.fileno(), 1): continue
            os.killpg(child.pid, signal.SIGKILL)
            child.wait()
            sys.exit(3)

say("games-launcher: cgroup " + open("/proc/self/cgroup").read().strip())
if mode in ("run", "probe"):
    slug = slug_of(req)
    display = req.get("display")
    if not isinstance(display, int) or not 0 <= display <= 9999: die("bad display")
    if len(fds) != 1: die("need exactly one pidfd (the caller's gamescope)")
    net = games[slug]["network"] if mode == "run" else bool(req.get("network", False))
    # probe "hold": the probe sleeps after its checks, so the gate can kill games-run/gamescope under a live sandbox
    extra = []
    if mode == "probe":
        extra = ["--setenv", "SECCOMP_TEST32", SECCOMP_TEST32, "--setenv", "SECCOMP_GLIBC32", SECCOMP_GLIBC32] + (["--setenv", "PROBE_HOLD", "120"] if req.get("hold") is True else [])
    cmd = run_sandbox(slug, display, ENTRY if mode == "run" else PROBE, net, fds[0], extra)
    supervise(cmd, fds[0])
elif mode == "import":
    slug = slug_of(req)
    cmd = common(slug) + home(slug) + ["--unshare-net", "--", PYTHON, "-I", IMPORT_PY, slug]
    supervise(cmd, None, stdin=conn.fileno())
elif mode == "polkit-probe":
    rc = subprocess.run([POLKIT_PROBE], stdout=conn.fileno(), stderr=conn.fileno()).returncode
    say(f"games-launcher: exit {rc}"); sys.exit(0 if rc == 0 else 1)
else:
    die("unknown mode")
