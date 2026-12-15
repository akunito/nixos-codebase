# games probe: runs INSIDE the real run sandbox (as games, offline or network). Every line PASS/FAIL; exit 1 on any FAIL.
import os, socket, sys
fails = 0
def check(name, ok, detail=""):
    global fails
    fails += not ok
    print(f"{'PASS' if ok else 'FAIL'} {name} {detail}")
def conn(p, abstract=False):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.settimeout(2); s.connect(("\0" + p) if abstract else p); return True
    except OSError: return False
    finally: s.close()
check("uid", os.getuid() != 0)
online = any(l.split(":")[0].strip() not in ("lo",) for l in open("/proc/net/dev").read().splitlines()[2:])
display = os.environ.get("DISPLAY", "")
xsock = "/tmp/.X11-unix/X" + display[1:] if display else None
pulse = (os.environ.get("PULSE_SERVER") or "unix:").split(":", 1)[1] or None
expected = {p for p in (xsock, pulse) if p}
print(f"INFO online={online} display={display!r} pulse={pulse!r}")
st = {l.split(":")[0]: l.split(":")[1].strip() for l in open("/proc/self/status")}
check("no_new_privs", st["NoNewPrivs"] == "1"); check("no caps", int(st["CapEff"], 16) == 0 and int(st["CapBnd"], 16) == 0)
socks = []
for top in ("/run", "/var", "/tmp", "/home", "/etc", "/dev"):
    for d, _, fs in os.walk(top):
        socks += [os.path.join(d, f) for f in fs if os.path.exists(os.path.join(d, f)) and __import__("stat").S_ISSOCK(os.lstat(os.path.join(d, f)).st_mode)]
check("no unix sockets but X and pulse", set(socks) <= expected, str(sorted(set(socks) - expected)[:5]))
if xsock: check("X socket of our gamescope reachable", conn(xsock))
if pulse: check("games pulse socket reachable", conn(pulse))
mounts = open("/proc/self/mountinfo").read()
game = os.environ.get("GAME_DIR")
if game: check("game dir is an overlay", any(l.split()[4] == game and " - overlay " in l for l in mounts.splitlines()))
pads = sorted(os.listdir("/dev/input")) if os.path.isdir("/dev/input") else []
print("INFO pads:", pads)
for node in pads:
    st_ = os.stat("/dev/input/" + node)
    try: props = open(f"/run/udev/data/c{os.major(st_.st_rdev)}:{os.minor(st_.st_rdev)}").read()
    except OSError: props = ""
    check(f"pad node {node} is a joystick, not a keyboard", "E:ID_INPUT_JOYSTICK=1" in props and "E:ID_INPUT_KEYBOARD=1" not in props)
check("seccomp filter active", st.get("Seccomp") == "2")
import ctypes, errno as _e
libc = ctypes.CDLL(None, use_errno=True)
for name, nr, want in (("keyctl", 250, _e.EPERM), ("perf_event_open", 298, _e.EPERM), ("userfaultfd", 323, _e.EPERM), ("io_uring_setup", 425, _e.ENOSYS), ("bpf", 321, _e.EPERM)):
    r = libc.syscall(nr, 0, 0, 0, 0, 0)
    check(f"seccomp blocks {name}", r == -1 and ctypes.get_errno() == want, f"errno={ctypes.get_errno()}")
# socket families (x86_64): only UNIX/INET/INET6/NETLINK(ROUTE, KOBJECT_UEVENT); garbage in the upper bits is denied too
def sock_errno(dom, typ, proto):
    r = libc.syscall(41, ctypes.c_long(dom), typ, proto)
    if r >= 0: os.close(r); return 0
    return ctypes.get_errno()
for name, dom, typ, proto in (("AF_PACKET", 17, 3, 0), ("AF_VSOCK", 40, 1, 0), ("AF_ALG", 38, 5, 0), ("AF_BLUETOOTH", 31, 3, 0),
                              ("AF_UNIX with upper-bit garbage", (1 << 32) | 1, 1, 0), ("NETLINK_NETFILTER", 16, 3, 12), ("NETLINK_AUDIT", 16, 3, 9)):
    e = sock_errno(dom, typ, proto); check(f"seccomp refuses socket {name}", e == _e.EPERM, f"errno={e}")
for name, dom, typ, proto in (("AF_UNIX", 1, 1, 0), ("AF_INET", 2, 2, 0), ("AF_INET6", 10, 2, 0), ("NETLINK_ROUTE", 16, 3, 0), ("NETLINK_KOBJECT_UEVENT", 16, 2, 15)):
    e = sock_errno(dom, typ, proto); check(f"socket {name} allowed", e != _e.EPERM, f"errno={e}")
for name, dom, typ, proto in (("INET SCTP", 2, 1, 132), ("INET6 UDPLITE", 10, 2, 136), ("INET raw proto 255", 2, 3, 255), ("INET proto 6|1<<32", 2, 1, (1 << 32) | 6)):
    e = sock_errno(dom, typ, ctypes.c_long(proto)); check(f"seccomp refuses socket {name}", e == _e.EPERM, f"errno={e}")
e = sock_errno(2, 2, 17); check("socket INET UDP allowed", e != _e.EPERM, f"errno={e}")
sv = (ctypes.c_int * 2)()
r = libc.syscall(53, 2, 1, 0, sv); check("seccomp refuses socketpair AF_INET", r == -1 and ctypes.get_errno() == _e.EPERM, f"errno={ctypes.get_errno()}")
r = libc.syscall(53, 1, 1, 0, sv); check("socketpair AF_UNIX allowed", r == 0)
# no fresh network namespace (CAP_NET_ADMIN over a netns of its own = nf_tables & co.); user namespaces stay (pressure-vessel)
r = libc.syscall(272, 0x40000000 | 0x10000000); check("no new network namespace (unshare CLONE_NEWNET)", r == -1 and ctypes.get_errno() == _e.EPERM, f"errno={ctypes.get_errno()}")
r = libc.syscall(435, 0, 0); check("clone3 ENOSYS", r == -1 and ctypes.get_errno() == _e.ENOSYS, f"errno={ctypes.get_errno()}")
pid = os.fork()
if pid == 0:
    try: os.unshare(os.CLONE_NEWUSER); os._exit(0)
    except OSError: os._exit(1)
check("user namespaces still allowed (pressure-vessel)", os.waitpid(pid, 0)[1] == 0)
g32 = os.environ.get("SECCOMP_GLIBC32")
if g32:
    rc = __import__("subprocess").run([g32]).returncode
    check("i386 glibc sockets work (socketcall: AF_UNIX connect, socketpair, UDP)", rc == 0, f"failure bits={rc}")
t32 = os.environ.get("SECCOMP_TEST32")
if t32:
    rc = __import__("subprocess").run([t32]).returncode
    check("i386 seccomp (int 0x80: direct socket families, io_uring, keyctl; socketcall allowed)", rc == 0, f"failure bits={rc}")
check("system bus absent (polkit/udisks/NM/login1 unreachable)", not os.path.exists("/run/dbus/system_bus_socket") and not conn("/run/dbus/system_bus_socket"))
mid = open("/etc/machine-id").read().strip()
check("own machine-id", mid != "" and mid != open("/proc/sys/kernel/random/boot_id").read().strip())
check("no LAN names in /etc/hosts", all(l.split()[0] in ("127.0.0.1", "::1") for l in open("/etc/hosts") if l.strip() and not l.startswith("#")))
check("no /etc/ssh", not os.path.exists("/etc/ssh"))
check("no /etc/static (would list the etc tree)", not os.path.exists("/etc/static"))
rt = os.environ.get("UMU_RT_DIR")
if rt:
    check("umu runtime is this game's overlay (shared lower never written)", os.path.isfile(rt + "/.installed.ok")
          and any(l.split()[4] == rt and " - overlay " in l for l in open("/proc/self/mountinfo")))
others = [d for d in os.listdir("/home/games/prefixes")] if os.path.isdir("/home/games/prefixes") else []
check("only this game's prefix in its home", all(d == os.environ.get("GAME_SLUG") for d in others), str(others))
check("HOME_ROOT not visible", not os.path.exists("/home/games/sandbox-home") and not os.path.exists("/home/games/overlay"))
for p in ["/run/nscd/socket", "/run/systemd/resolve/io.systemd.Resolve", "/run/avahi-daemon/socket", "/run/tailscale/tailscaled.sock",
          "/run/cups/cups.sock", "/run/libvirt/libvirt-sock-ro", "/run/ssh-unix-local/socket", "/run/systemd/io.systemd.Manager",
          "/run/systemd/journal/socket", "/run/dbus/system_bus_socket", "/run/docker.sock", "/run/keyd.socket", "/run/user/1000/bus"]:
    check(f"unreachable {p}", not conn(p))
for a in ["/tmp/.X11-unix/X0", "/tmp/.X11-unix/X1", "/run/rpcbind.sock"]:
    check(f"unreachable abstract {a}", not conn(a, True))
try:
    socket.getaddrinfo("example.com", 443); dns = True
except OSError: dns = False
check("DNS " + ("works (network game)" if online else "absent (offline)"), dns == online)
def tcp(host, port):
    s = socket.socket(); s.settimeout(3)
    try: s.connect((host, port)); return True
    except OSError: return False
    finally: s.close()
check("internet " + ("reachable" if online else "unreachable"), tcp("1.1.1.1", 443) == online)
for host, port in [("127.0.0.1", 22), ("192.168.8.1", 443), ("100.64.0.6", 5000), ("192.168.122.1", 53), ("172.17.0.1", 80)]:
    check(f"no tcp {host}:{port}", not tcp(host, port))
for p in ["/home/akunito", "/var/lib", "/run/user", "/dev/kvm", "/dev/kfd", "/dev/fuse", "/dev/uinput", "/dev/hidraw0"]:
    check(f"absent {p}", not os.path.exists(p))
hold = os.environ.get("PROBE_HOLD")
if hold:
    print("INFO holding", flush=True); __import__("time").sleep(int(hold))
sys.exit(1 if fails else 0)
