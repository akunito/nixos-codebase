# games-import <slug> <old-prefix> — akunito side of the AINF-709 migration. Streams ONLY the user data dirs
# (drive_c/users/<user>/{AppData,Documents,Saved Games}) of an old Lutris prefix into the games user's fresh prefix.
# Symlinks are dereferenced here, on akunito's side, and only when they resolve inside the old prefix or
# ~/GameSaves/<slug> (the AINF-579 save links of THIS game); any other link is skipped and reported (a game-written
# link to ~/.ssh must not be copied). Only regular files with one link (a hard link could alias a file outside) and
# directories; setuid/setgid/sticky dropped; no owners. Sent to games-launcher@ (User=games) over its socket; the games
# side re-checks every member.
# Header (Nix): SOCKET, MAX_BYTES.
import json, os, re, socket, stat, struct, sys, tarfile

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


ROOTS = ("AppData", "Documents", "Saved Games")
if len(sys.argv) != 3:
    sys.exit("usage: games-import <slug> <old-prefix>")
slug, src = sys.argv[1], os.path.realpath(sys.argv[2])
home = os.path.expanduser("~")
allowed = (src + os.sep, os.path.realpath(os.path.join(home, "GameSaves", slug)) + os.sep)
users = None
for cand in (os.path.join(src, "drive_c", "users"), os.path.join(src, "pfx", "drive_c", "users")):
    if os.path.isdir(cand):
        users = cand
        break
if users is None:
    sys.exit(f"games-import: no drive_c/users under {src}")
user_dir = os.path.join(users, "steamuser")
if not os.path.isdir(user_dir):
    cands = [d for d in os.listdir(users) if d not in ("Public",) and os.path.isdir(os.path.join(users, d))]
    if len(cands) != 1:
        sys.exit(f"games-import: cannot pick the Wine user dir in {users}: {cands}")
    user_dir = os.path.join(users, cands[0])

files, skipped, total = [], [], 0
def ok_target(p):
    r = os.path.realpath(p)
    return any((r + os.sep).startswith(a) for a in allowed), r

def walk(path, arc, depth=0):
    global total
    if depth > 64:
        skipped.append((arc, "too deep")); return
    st = os.lstat(path)
    if stat.S_ISLNK(st.st_mode):
        good, real = ok_target(path)
        if not good:
            skipped.append((arc, f"link to {real}")); return
        try:
            st = os.stat(real)
        except OSError as e:
            skipped.append((arc, f"dangling link ({e.strerror})")); return
        path = real
    if stat.S_ISDIR(st.st_mode):
        files.append((arc, None, st))
        for e in sorted(os.listdir(path)):
            walk(os.path.join(path, e), arc + "/" + e, depth + 1)
    elif stat.S_ISREG(st.st_mode):
        if st.st_nlink > 1:
            skipped.append((arc, f"hard link (nlink {st.st_nlink})")); return
        files.append((arc, path, st)); total += st.st_size
    else:
        skipped.append((arc, "not a regular file or directory"))

for r in ROOTS:
    p = os.path.join(user_dir, r)
    if os.path.lexists(p):
        walk(p, r)
for arc, why in skipped:
    print(f"games-import: skipped {arc}: {why}", file=sys.stderr)
if total > MAX_BYTES:
    sys.exit(f"games-import: {total} bytes exceed the per-import cap {MAX_BYTES}")
print(f"games-import: {len(files)} entries, {total} bytes from {user_dir}", file=sys.stderr)

c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
c.connect(SOCKET)
body = json.dumps({"mode": "import", "slug": slug}).encode()
c.sendall(struct.pack(">I", len(body)) + body)
w = c.makefile("wb")
with tarfile.open(fileobj=w, mode="w|", format=tarfile.PAX_FORMAT) as tf:
    for arc, path, st in files:
        ti = tarfile.TarInfo(arc)
        ti.mtime = int(st.st_mtime)
        if path is None:
            ti.type, ti.mode = tarfile.DIRTYPE, 0o755
            tf.addfile(ti)
        else:
            ti.size, ti.mode = st.st_size, 0o644
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
            with os.fdopen(fd, "rb") as f:
                tf.addfile(ti, f)
w.close()
c.shutdown(socket.SHUT_WR)
rc = 1
for line in lines(c):
    if line.startswith("games-launcher: exit "):
        rc = 0 if line.endswith(" 0") else 1
    else:
        print(line, file=sys.stderr)
sys.exit(rc)
