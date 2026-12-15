#!/usr/bin/env bash
# AINF-709 gate, run as the owner on DESK after a deploy with gameIsolationEnable: PASS/FAIL lines, exit 1 on any FAIL.
# Every gamescope it starts is headless (nothing appears on screen). Exercises the REAL chain (games-run -> user
# games-session@ -> gamescope -> games-launch -> system games-launcher@ as games -> bwrap) offline and with network.
# The game itself (frame pacing, pad input, audio by ear) is the hand-off list in the plan, section 7.
set -uo pipefail
fails=0
ok() { echo "PASS $*"; }
bad() { echo "FAIL $*"; fails=$((fails + 1)); }
command -v games-run >/dev/null && command -v games-launch >/dev/null || { echo "FAIL games-run/games-launch not installed"; exit 1; }
json=$(grep -o '/nix/store/[a-z0-9]*-games-isolated.json' "$(readlink -f "$(command -v games-launch)")" | head -1)
slug=$(jq -r 'keys[0]' "$json")
hl=(--backend headless -W 320 -H 200)

first=$(ls -1 /etc/polkit-1/rules.d /run/current-system/sw/share/polkit-1/rules.d 2>/dev/null | grep '\.rules$' | sort | head -1)
[ "$first" = 00-games-deny.rules ] && ok "polkit: 00-games-deny.rules sorts first" || bad "polkit: first rules file is $first"
groups=$(id -nG games 2>/dev/null)
[[ -n "$groups" && " $groups " != *" users "* && " $groups " != *" wheel "* && " $groups " != *" input "* ]] && ok "games groups: $groups" || bad "games groups: '$groups'"
gu=$(id -u games)
[ "$gu" -lt 61184 ] && ! awk -F: -v u="$gu" '$2 <= u && u < $2 + $3' /etc/subuid | grep -q . && ok "games uid $gu outside subuid ranges" || bad "games uid $gu"
opts=$(findmnt -no FSTYPE,OPTIONS /home/games)
[[ "$opts" == ext4* && "$opts" == *nodev* && "$opts" == *nosuid* ]] && ok "/home/games: $opts" || bad "/home/games mount: '$opts'"
[ "$(stat -c '%U %a' /home/games)" = "games 700" ] && ok "/home/games games 0700" || bad "/home/games $(stat -c '%U %a' /home/games)"
[ "$(stat -c '%U %a' /var/lib/games)" = "root 700" ] && ok "/var/lib/games root 0700" || bad "/var/lib/games $(stat -c '%U %a' /var/lib/games 2>&1)"
# home.img itself is root 0600 (chmod at creation); from the owner it must not even be reachable
stat /var/lib/games/home.img >/dev/null 2>&1 && bad "the owner can reach /var/lib/games/home.img" || ok "home.img unreachable for the owner"
loop=$(findmnt -no SOURCE /home/games); [ "$(cat "/sys/block/${loop#/dev/}/loop/backing_file" 2>/dev/null)" = /var/lib/games/home.img ] && ok "/home/games is the loop of home.img" || bad "/home/games source $loop"
[ "$(stat -c '%U %a' /run/games-launch/socket)" = "$(id -un) 600" ] && ok "launcher socket owner-only" || bad "launcher socket $(stat -c '%U %a' /run/games-launch/socket 2>&1)"
s="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/games-session.sock"
[ "$(stat -c '%a' "$s" 2>/dev/null)" = 600 ] && ok "session socket owner-only" || bad "session socket $(stat -c '%a' "$s" 2>&1)"

out=$(python3 -I - <<'PY'
import json, socket, struct
c = socket.socket(socket.AF_UNIX); c.connect("/run/games-launch/socket")
b = json.dumps({"mode": "polkit-probe"}).encode(); c.sendall(struct.pack(">I", len(b)) + b)
print(c.makefile("r").read(), end="")
PY
)
# cosmetic: the argv check only turns a wrong client into a clear error (any owner process can fake it); the boundary is
# the owner-only socket + SO_PEERCRED uid + the Nix game map
grep -q 'peer is not games-launch' <<<"$out" && ok "launcher names a non-client peer (cosmetic check)" || bad "launcher accepted a raw peer: $out"
out=$(games-launch --polkit-probe 2>&1); rc=$?; echo "$out" | sed 's/^/  /'
[ $rc = 0 ] && ok "system bus: AccessDenied for the games uid" || bad "system bus answered the games uid"
grep -q 'system-games.slice' <<<"$out" && ok "launcher runs in system-games.slice" || bad "launcher cgroup: $(grep cgroup <<<"$out")"

for net in "" --network; do
  out=$(timeout 180 games-run "$slug" --probe $net -- "${hl[@]}" 2>&1); echo "$out" | grep -E '^(PASS|FAIL|INFO)' | sed 's/^/  /'
  if grep -q '^FAIL' <<<"$out" || [ "$(grep -c '^PASS' <<<"$out")" -lt 60 ]; then bad "run-sandbox probe ${net:-offline}"; else ok "run-sandbox probe ${net:-offline}"; fi
  for need in "i386 seccomp" "i386 glibc sockets work" "no /etc/static" "umu runtime is this game.s overlay" "only this game's prefix" \
              "no new network namespace" "clone3 ENOSYS" "seccomp refuses socket AF_VSOCK" "seccomp refuses socket INET SCTP" "seccomp refuses socketpair AF_INET"; do
    grep -q "^PASS $need" <<<"$out" || bad "probe ${net:-offline} lacks PASS '$need'"
  done
done

# lifetime with the REAL units: a held probe sandbox must vanish when games-run dies, and when gamescope dies.
# Counts only games processes inside games-launcher@ instances (games-saves-sync also runs as games).
sandboxed() { local n=0 p; for p in $(pgrep -u games); do grep -q 'games-launcher@' "/proc/$p/cgroup" 2>/dev/null && n=$((n + 1)); done; echo $n; }
lifetime() {
  local log; log=$(mktemp)
  games-run "$slug" --probe --hold -- "${hl[@]}" > "$log" 2>&1 & local rp=$!
  for _ in $(seq 120); do grep -q 'INFO holding' "$log" && break; sleep 1; done
  local before; before=$(sandboxed)
  if [ "$1" = games-run ]; then kill "$rp"
  else kill -KILL "$(pgrep -u "$(id -u)" -f -- "--backend headless -W 320 -H 200 -- .*games-launch $slug --probe" | head -1)"; fi
  for _ in $(seq 40); do [ "$(sandboxed)" = 0 ] && break; sleep 0.25; done
  local left; left=$(sandboxed)
  [ "$before" -gt 0 ] && [ "$left" = 0 ] && ok "kill $1: sandbox gone ($before games processes -> 0)" || bad "kill $1: $before games processes before, $left after"
  wait "$rp" 2>/dev/null; rm -f "$log"
}
[ "$(sandboxed)" = 0 ] || echo "INFO a game is already running: lifetime checks count it too"
lifetime games-run
lifetime gamescope
out=$(timeout 60 gamescope "${hl[@]}" -- games-launch "$slug" --probe 2>&1)
grep -q 'GAMESCOPE_NO_HOST_SELECTION' <<<"$out" && ok "games-launch refuses a gamescope without the selection gate" || bad "no-selection-gate gamescope accepted"
out=$(DISPLAY=:1 GAMESCOPE_WAYLAND_DISPLAY=x games-launch "$slug" --probe 2>&1)
grep -q 'refusing' <<<"$out" && ok "games-launch refuses outside gamescope" || bad "games-launch ran outside gamescope"

systemctl --user is-active -q games-pulse.service && pa=$(pgrep -P "$(systemctl --user show -p MainPID --value games-pulse.service)" | head -1) \
  && [ -n "$pa" ] && [ "$(readlink "/proc/$pa/ns/net")" != "$(readlink /proc/self/ns/net)" ] && ok "games-pulse has no network" || bad "games-pulse network namespace"
up="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/games-upstream/native"
if command -v pactl >/dev/null; then
  r=$(PULSE_SERVER="unix:$up" pactl load-module module-null-sink 2>&1); grep -qi 'access denied' <<<"$r" && ok "upstream refuses load-module" || bad "upstream load-module: $r"
  n=$(timeout 3 parec --server="unix:$up" 2>/dev/null | wc -c); [ "$n" = 0 ] && ok "upstream refuses recording" || bad "upstream recorded $n bytes"
else echo "INFO pactl/parec not on PATH: upstream checks skipped"; fi
echo "fails=$fails"
exit $((fails > 0))
