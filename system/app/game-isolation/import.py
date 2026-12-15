# games import, games side (inside the sandbox, no network): reads a tar stream on stdin and writes ONLY into
# ~/prefixes/<slug>/drive_c/users/steamuser/{AppData,Documents,Saved Games}. Every member must be a regular file or a
# directory under one of those roots: links, devices, fifos, absolute names and ".." are refused (tarfile "data" filter
# plus an explicit type check), modes are reduced to 0644/0755 (no setuid/setgid), owners are ignored.
import os, sys, tarfile

ROOTS = ("AppData", "Documents", "Saved Games")
slug = sys.argv[1]
base = os.path.join(os.environ["HOME"], "prefixes", slug, "drive_c", "users", "steamuser")
os.makedirs(base, mode=0o700, exist_ok=True)
n = 0
with tarfile.open(fileobj=sys.stdin.buffer, mode="r|") as tf:
    for m in tf:
        raw = m.name
        name = raw[2:] if raw.startswith("./") else raw
        parts = name.split("/")
        if raw.startswith("/") or ".." in raw.split("/") or not name or parts[0] not in ROOTS or "" in parts[:-1]:
            sys.exit(f"games-import: refused member outside {ROOTS}: {m.name!r}")
        if not (m.isreg() or m.isdir()):
            sys.exit(f"games-import: refused non-regular member {m.name!r}")
        m.name = name  # what was validated is what gets extracted
        m.mode = 0o755 if m.isdir() else 0o644
        m.uid = m.gid = 0
        m.uname = m.gname = ""
        tf.extract(m, base, filter="data")
        n += 1
print(f"games-import: {n} members into {base}")
