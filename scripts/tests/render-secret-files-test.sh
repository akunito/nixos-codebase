#!/usr/bin/env bash
# Tests of scripts/render-secret-files.py's path safety (AINF-717): flat names only, nothing written or chmod'ed through
# a symlink, a FIFO never blocks, a directory is skipped, a symlinked root is refused, refused names make it exit 1.
# Runs as the calling user against SECRETS_ROOT in a scratch dir (owner = that user, so chown works without root).
# Not covered: the real /etc/secrets and /etc/.clean (only touched when ROOT is /etc/secrets).
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
PY=$here/scripts/render-secret-files.py
T=$(mktemp -d "${TMPDIR:-/tmp}/rsf-test.XXXXXX")
trap 'python3 -I -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$T"' EXIT
pass=0 fail=0
ok() { if [ "$2" = "$3" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL $1: got '$2' want '$3'"; fi; }
mkdir -p "$T/root" "$T/outside"
echo ORIG > "$T/outside/target"
ln -s "$T/outside/target" "$T/root/linked"
mkfifo "$T/root/fifo"
mkdir "$T/root/adir"
python3 -I - "$T" <<'EOF'
import grp, json, os, pwd, sys
T = sys.argv[1]
u, g = pwd.getpwuid(os.getuid()).pw_name, grp.getgrgid(os.getgid()).gr_name
e = lambda t: {"text": t, "mode": "0600", "user": u, "group": g}
json.dump({"good": e("A\n"), "linked": e("B\n"), "fifo": e("C\n"), "adir": e("D\n"), "../escape": e("X\n"),
           "/abs": e("X\n"), "sub/x": e("X\n"), "nl\n": e("X\n"), ".hidden": e("X\n"),
           "gen": {"generate": 8, "mode": "0600", "user": u, "group": g}}, open(T + "/spec.json", "w"))
json.dump({"good": e("A\n")}, open(T + "/spec2.json", "w"))
EOF
out=$(SECRETS_ROOT="$T/root" timeout 20 python3 -I "$PY" < "$T/spec.json" 2>&1); rc=$?
ok "exit 1 with refused names" "$rc" 1
ok "summary" "$(grep -c '4 written, 0 unchanged, 0 fixed, 6 refused, 10 declared' <<< "$out")" 1
ok "symlink target untouched" "$(cat "$T/outside/target")" ORIG
ok "symlink replaced by a regular file" "$( [ -f "$T/root/linked" ] && [ ! -L "$T/root/linked" ] && cat "$T/root/linked")" B
ok "FIFO replaced" "$( [ -f "$T/root/fifo" ] && cat "$T/root/fifo")" C
ok "directory left alone" "$( [ -d "$T/root/adir" ] && echo dir)" dir
ok "nothing outside root" "$(LC_ALL=C ls "$T" | tr '\n' ' ')" "outside root spec.json spec2.json "
ok "mode 0600" "$(stat -c %a "$T/root/good")" 600
ok "generated secret 8 chars" "$(tr -d '\n' < "$T/root/gen" | wc -c)" 8
gen1=$(cat "$T/root/gen")
out=$(SECRETS_ROOT="$T/root" timeout 20 python3 -I "$PY" < "$T/spec.json" 2>&1)
ok "rerun: nothing rewritten" "$(grep -c '0 written, 4 unchanged, 0 fixed, 6 refused' <<< "$out")" 1
ok "generated secret kept" "$(cat "$T/root/gen")" "$gen1"
chmod 644 "$T/root/good"
out=$(SECRETS_ROOT="$T/root" timeout 20 python3 -I "$PY" < "$T/spec2.json" 2>&1)
ok "mode fixed" "$(stat -c %a "$T/root/good")" 600
ok "fixed counted" "$(grep -c '0 written, 0 unchanged, 1 fixed, 0 refused' <<< "$out")" 1
ln -s "$T/outside" "$T/root2"
SECRETS_ROOT="$T/root2" timeout 20 python3 -I "$PY" < "$T/spec2.json" >/dev/null 2>&1; rc=$?
ok "symlinked root refused" "$rc $(ls "$T/outside" | tr '\n' ' ')" "2 target "
echo "pass=$pass fail=$fail"
[ "$fail" = 0 ]
