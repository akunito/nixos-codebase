#!/usr/bin/env python3
# Renders /etc/secrets/<name> from the JSON of `config.homelab.secretFiles` on stdin
# (see system/security/secret-files.nix). Runs as root from install.sh before
# nixos-rebuild. Prints names and actions only — never a value.
import grp
import json
import os
import pwd
import re
import secrets
import stat
import sys
import tempfile

ROOT = os.environ.get("SECRETS_ROOT", "/etc/secrets")  # override only for tests
# AINF-717: root renders what the (user-writable) checkout declares. Flat names only (every name declared is flat), and no
# path ever followed through a symlink: a name or a planted link must not reach outside ROOT. \Z: $ allows a trailing \n.
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}\Z", re.ASCII)
NOFOLLOW = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC  # NONBLOCK: a FIFO must not hang the open


def lstat_reg(path):
    """None if absent, False if present but not a regular file (link, FIFO, dir...), else its lstat."""
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return None
    return st if stat.S_ISREG(st.st_mode) else False


def open_reg(path):
    """fd of the regular file at path, never through a symlink."""
    fd = os.open(path, NOFOLLOW)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise OSError(f"{path}: not a regular file")
    return fd


def ids(user, group):
    try:
        uid = pwd.getpwnam(user).pw_uid
    except KeyError:
        print(f"render-secret-files: user {user} missing, using root", file=sys.stderr)
        uid = 0
    try:
        gid = grp.getgrnam(group).gr_gid
    except KeyError:
        print(f"render-secret-files: group {group} missing, using root", file=sys.stderr)
        gid = 0
    return uid, gid


def main():
    spec = json.load(sys.stdin)
    if os.geteuid() != 0 and "SECRETS_ROOT" not in os.environ:
        print("render-secret-files: must run as root", file=sys.stderr)
        return 2
    os.makedirs(ROOT, mode=0o711, exist_ok=True)
    rst = os.lstat(ROOT)
    if not stat.S_ISDIR(rst.st_mode):
        print(f"render-secret-files: {ROOT} is not a directory (a symlink?), refusing", file=sys.stderr)
        return 2
    os.chmod(ROOT, 0o711)
    written = kept = fixed = bad = 0
    for name, f in sorted(spec.items()):
        if not NAME.match(name):
            print(f"render-secret-files: refused name {name!r} (flat [A-Za-z0-9._-] only)", file=sys.stderr)
            bad += 1
            continue
        path = os.path.join(ROOT, name)
        d = ROOT
        st = lstat_reg(path)
        if st is False and stat.S_ISDIR(os.lstat(path).st_mode):
            print(f"render-secret-files: {name} is a directory, skipped", file=sys.stderr)
            bad += 1
            continue
        mode = int(f.get("mode", "0400"), 8)
        uid, gid = ids(f.get("user", "root"), f.get("group", "root"))
        gen = int(f.get("generate", 0))
        if gen > 0:
            if st and st.st_size > 0:
                content = None  # host-generated secret: never overwrite
            else:
                content = secrets.token_urlsafe(gen)[:gen] + "\n"
        else:
            content = f.get("text", "")
            if content == "":
                print(f"render-secret-files: {name} has empty text, skipped", file=sys.stderr)
                continue
        if content is not None:
            cur = None
            if st:
                try:
                    with os.fdopen(open_reg(path)) as fh:
                        cur = fh.read()
                except OSError:
                    pass
            if cur != content:
                fd, tmp = tempfile.mkstemp(dir=d, prefix=".render-")
                with os.fdopen(fd, "w") as fh:
                    fh.write(content)
                os.chmod(tmp, mode)
                os.chown(tmp, uid, gid)
                os.replace(tmp, path)
                written += 1
                print(f"render-secret-files: wrote {name}")
                continue
        fd = open_reg(path)
        try:
            st = os.fstat(fd)
            if stat.S_IMODE(st.st_mode) != mode or st.st_uid != uid or st.st_gid != gid:
                os.fchmod(fd, mode)
                os.fchown(fd, uid, gid)
                fixed += 1
                print(f"render-secret-files: fixed owner/mode of {name}")
        finally:
            os.close(fd)
        kept += 1
    print(f"render-secret-files: {written} written, {kept - fixed} unchanged, {fixed} fixed, {bad} refused, {len(spec)} declared")
    # Measured gotcha (setup-etc.pl, 2026-10-23): NixOS records every copied environment.etc
    # file in /etc/.clean and, on the next activation, UNLINKS each recorded path that the new
    # generation no longer declares — it would delete the files rendered above during the very
    # switch that stops declaring them. Forget them before the rebuild.
    clean = os.path.join(os.path.dirname(ROOT), ".clean")
    if ROOT == "/etc/secrets" and os.path.exists(clean):
        with open(clean) as fh:
            lines = fh.read().splitlines()
        keep = [l for l in lines if not l.startswith("secrets/")]
        if len(keep) != len(lines):
            with open(clean, "w") as fh:
                fh.write("\n".join(keep) + ("\n" if keep else ""))
            print(f"render-secret-files: dropped {len(lines) - len(keep)} secrets/ entries from /etc/.clean")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
