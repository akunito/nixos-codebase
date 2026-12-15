#!/usr/bin/env bash
# Tests of system/app/tailscale-lan-toggle.sh against a fake machine (ip, nmcli, tailscale, dig, curl, ping,
# systemctl, resolvconf, timeout, sleep are scripts over files in a temp dir).
#   1. decision table: one --dry-run per routing table, checks WHAT is decided and that dry-run writes nothing
#   2. sequences: several real (not dry) runs over a world the fakes mutate (nmcli moves the metric,
#      `tailscale set` rewrites prefs and resolv.conf), checks the multi-run paths: flip, undock/redock,
#      hand-back, failed nmcli, hold-downs, mute daemon, event repeat. Both audits of the first versions
#      found their bugs there, not in the single-run table.
# Not covered (live matrix in docs/akunito/plans/dns-fail-open-roaming.md): that NetworkManager, tailscaled,
# openresolv and the kernel behave like the fakes (reapply timing, rpfilter, the saved profile keeping -1
# after `device modify`), journald levels, real timeouts.
# Usage: scripts/tests/tailscale-lan-toggle-test.sh   (exit 0 = all pass; BODY=path tests another body)
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
body=${BODY:-$here/system/app/tailscale-lan-toggle.sh}
W=$(mktemp -d)
export W
trap 'rm -rf "$W"' EXIT
mkdir "$W/bin" "$W/state"

fake() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$W/bin/$1"; chmod +x "$W/bin/$1"; }
rd() { cat "$W/$1" 2>/dev/null; }
fake ip 'echo "ip $*" >>"$W/reads"; case "$*" in
  *"route show table main default"*) cat "$W/defs" ;;
  *"route show table main proto kernel scope link"*) cat "$W/onlink" ;;
  *"neigh show"*) cat "$W/neigh" ;;
esac'
fake nmcli 'set_metric() { awk -v m="$1" '"'"'$5 == "wlan0" { for (i = 1; i <= NF; i++) if ($i == "metric") $(i + 1) = m } { print }'"'"' "$W/defs" >"$W/defs.new" && mv "$W/defs.new" "$W/defs"; }
[ -e "$W/event_on_nmcli" ] && { rm "$W/event_on_nmcli"; touch "$W/state/event"; }
case "$*" in
  *"DEVICE,TYPE device"*) cat "$W/nmdev" ;;
  *"GENERAL.CON-UUID device show"*) echo uuid-wlan0 ;;
  *"ipv4.route-metric,ipv6.route-metric connection show"*) cat "$W/profile_metric" "$W/profile_metric" ;;
  *"device modify wlan0 ipv4.route-metric "*) echo "nmcli $*" >>"$W/calls"; [ "$(cat "$W/nmcli")" = ok ] || exit 1
    m=$5; [ "$m" = -1 ] && m=600; set_metric "$m" ;;
esac'
fake tailscale 'mode=$(cat "$W/ts")
case "$*" in
  "debug prefs") case $mode in hang) exit 124 ;; down) exit 1 ;; esac; cat "$W/prefs" ;;
  set*) echo "tailscale $*" >>"$W/calls"; case $mode in hang | slowset) exit 124 ;; esac
    r=$(jq -r .RouteAll "$W/prefs"); d=$(jq -r .CorpDNS "$W/prefs")
    for a in "$@"; do case $a in --accept-routes=*) r=${a#*=} ;; --accept-dns=*) d=${a#*=} ;; esac; done
    printf "{\"RouteAll\":%s,\"CorpDNS\":%s}" "$r" "$d" >"$W/prefs"
    if [ "$d" = true ]; then echo "nameserver 100.100.100.100" >"$W/resolv"
    elif [ "$mode" != sticky ]; then echo "nameserver 10.0.0.1" >"$W/resolv"; fi ;;
esac'
fake dig 'for a in "$@"; do case "$a" in
  @100.100.100.100) [ "$(cat "$W/quad")" = ok ] && echo 93.184.216.34; exit 0 ;;
  @*) [ "$(cat "$W/public")" = ok ] && echo 93.184.216.34; exit 0 ;; esac; done'
fake curl '[ "$(cat "$W/doh")" = ok ]'
# ping -I DEV TARGET: the gateway always answers (MAC check); a public target = is that link's WAN alive.
# "flaky N" fails N more pings, then answers.
fake ping 'dev=; while [ $# -gt 1 ]; do [ "$1" = -I ] && dev=$2; shift; done
[ "$1" = 192.168.8.1 ] && exit 0
f=$W/wan-$dev; v=$(cat "$f" 2>/dev/null || echo ok)
case $v in ok) exit 0 ;; flaky\ *) n=${v#flaky }; if [ "$n" -gt 1 ]; then echo "flaky $((n - 1))" >"$f"; else echo ok >"$f"; fi; exit 1 ;; *) exit 1 ;; esac'
fake systemctl 'case "$*" in
  *is-active*) echo active ;;
  *ActiveEnterTimestamp*) cat "$W/svc_since" ;;
  *) echo "systemctl $*" >>"$W/calls" ;; esac'
fake resolvconf 'echo "resolvconf $*" >>"$W/calls"; echo "nameserver 10.0.0.1" >"$W/resolv"'
fake timeout 'shift; exec "$@"'
fake sleep ':'

pass=0 fail=0
ok() { pass=$((pass + 1)); }
ko() { fail=$((fail + 1)) && printf 'FAIL %s\n' "$*"; }
world() { # reset the fake machine to: docked at home, tailscaled healthy, everything answering
  rm -rf "$W/state" && mkdir "$W/state"
  : >"$W/calls"
  : >"$W/neigh"
  rm -f "$W"/wan-* "$W/event_on_nmcli"
  printf 'eth0:ethernet\nwlan0:wifi\nlo:loopback\n' >"$W/nmdev"
  for f in nmcli quad public doh; do echo ok >"$W/$f"; done
  echo ok >"$W/ts"
  echo -1 >"$W/profile_metric"
  echo "@1577930645" >"$W/svc_since" # `systemctl show --timestamp=unix`: 2020, an old daemon
  echo "nameserver 192.168.8.1" >"$W/resolv"
  prefs false false
}
prefs() { printf '{"RouteAll":%s,"CorpDNS":%s}' "$1" "$2" >"$W/prefs"; }
toggle() { # [--dry-run] -> $out (one line), $W/calls = commands that change something in this run
  : >"$W/calls"
  : >"$W/reads"
  out=$(
    export PATH="$W/bin:$PATH" RESOLV_CONF="$W/resolv" TOGGLE_STATE_DIR="$W/state"
    GW=192.168.8.1 SUBNET=192.168.8.0/24 MAC=${T_MAC:-} WIFI_METRIC=${T_WIFI_METRIC:-50} NFS_HOOK=0 RESOLVCONF=resolvconf
    ROUTED=(192.168.8.0/24 192.168.20.0/24) PROBE_RESOLVERS=(1.1.1.1 9.9.9.9) PROBE_NAME=www.example.com PROBE_DOH_QUERY=x
    set -- "$@"
    # shellcheck source=/dev/null
    source "$body" 2>&1
  )
  out=$(tr '\n' ' ' <<<"$out")
}
elapse() { local f; for f in "$W/state"/*; do [ -e "$f" ] && touch -d "@$(($(stat -c %Y "$f") - $1))" "$f"; done; }
has() { grep -qE "$2" <<<"$1"; }

HOME_ETH='default via 192.168.8.1 dev eth0 proto dhcp src 192.168.8.92 metric 100'
HOME_WIFI='default via 192.168.8.1 dev wlan0 proto dhcp src 192.168.8.91 metric 600'
SPOT='default via 10.161.238.1 dev wlan0 proto dhcp src 10.161.238.119 metric'
ON_ETH='192.168.8.0/24 dev eth0 proto kernel scope link src 192.168.8.92 metric 100'
ON_HOME_WIFI='192.168.8.0/24 dev wlan0 proto kernel scope link src 192.168.8.91 metric 600'
ON_SPOT='10.161.238.0/24 dev wlan0 proto kernel scope link src 10.161.238.119 metric 600'
routes() { printf '%s\n' "$@" | grep . >"$W/defs"; }
onlink() { printf '%s\n' "$@" | grep . >"$W/onlink"; }

# ---------------------------------------------------------------- 1. decision table (--dry-run)
# dry NAME EXPECT [REJECT]: the world is set up by the caller
dry() {
  local before
  before=$(cd "$W" && find state -type f -printf '%p %T@\n' | sort; cat prefs resolv defs)
  toggle --dry-run
  if ! has "$out" "$2"; then
    ko "$1"$'\n'"  want /$2/"$'\n'"  got  $out"
  elif [ -n "${3:-}" ] && has "$out" "$3"; then
    ko "$1"$'\n'"  must not match /$3/"$'\n'"  got  $out"
  elif [ -s "$W/calls" ] || [ "$before" != "$(cd "$W" && find state -type f -printf '%p %T@\n' | sort; cat prefs resolv defs)" ]; then
    ko "$1: dry-run changed something: $(cat "$W/calls")"
  else ok; fi
}

world; : >"$W/defs"; onlink '172.17.0.0/16 dev docker0 proto kernel scope link src 172.17.0.1 linkdown'
dry "offline keeps prefs" '^offline'
world; routes "$HOME_ETH" "$HOME_WIFI"; onlink "$ON_ETH" "$ON_HOME_WIFI" '172.17.0.0/16 dev docker0 proto kernel scope link src 172.17.0.1 linkdown'
dry "docked at home: nothing to do" '^uplink=eth0 .*home_uplink=true .*now: false false, wanted: false false'
prefs true true
dry "back home with away prefs: both off" 'accept-routes/accept-dns true true -> false false'
world; routes "$HOME_ETH" "$HOME_WIFI"; onlink "$ON_ETH" "$ON_HOME_WIFI"; echo dead >"$W/wan-eth0"
dry "home WAN dead but the wifi is home too: no metric change" '^uplink=eth0 ' 'route metric'
world; routes "$SPOT 600"; onlink "$ON_SPOT"
dry "hotspot only: both on" 'accept-routes/accept-dns false false -> true true'
echo no >"$W/public"; echo no >"$W/doh"
dry "hotspot, public resolvers dead (portal): dns stays off" 'false false -> true false \(public resolvers do not answer'
prefs true true; echo "nameserver 100.100.100.100" >"$W/resolv"
dry "portal while accept-dns is on: dns off and resolv.conf released" 'true true -> true false.*removing tailscaled'
world; routes "$SPOT 600"; onlink "$ON_SPOT"; echo no >"$W/public"
dry "UDP/53 filtered, DoH open: dns on" 'false false -> true true'
world; routes "$SPOT 600"; onlink "$ON_SPOT"; prefs true true; echo no >"$W/quad"; echo "nameserver 100.100.100.100" >"$W/resolv"
dry "quad-100 dead, public fine: released at once, dns off" 'removing tailscaled.*true true -> true false \(quad-100 does not answer'
echo "nameserver 10.161.238.1" >"$W/resolv"
dry "quad-100 not in resolv.conf: not probed" 'now: true true, wanted: true true'
world; routes "$SPOT 600"; onlink "$ON_SPOT"; prefs true false; echo junk >"$W/state/quad100-failed"
dry "hold-down stamp fresh: dns stays off" 'now: true false, wanted: true false \(quad-100 failed less than'
elapse 1000
dry "hold-down stamp old: dns on again" 'true false -> true true'
world; routes "$HOME_ETH" "$SPOT 600"; onlink "$ON_ETH" "$ON_SPOT"
dry "LAN + hotspot, home WAN fine: hotspot stays a spare" '^uplink=eth0 .*wanted: false false' 'route metric'
echo dead >"$W/wan-eth0"
dry "LAN + hotspot, home WAN dead: wifi takes the default route, dns on, routes off" 'home uplink eth0 .*has no internet: wifi wlan0 .*route metric -> 50.*false false -> false true .*overlap: 192.168.8.0/24 on eth0'
T_WIFI_METRIC=0 dry "metric flag off: LAN stays the uplink" 'uplink=eth0 .*wanted: false false' 'route metric'
routes 'default via 192.168.8.1 dev eth0 metric 20' "$SPOT 600"
dry "home metric below the flag: go one under it" 'route metric -> 19'
world; routes "$SPOT 50" "$HOME_ETH"; onlink "$ON_ETH" "$ON_SPOT"; prefs false true; echo dead >"$W/wan-eth0"
dry "flipped, home WAN still dead: hotspot keeps the uplink" '^uplink=wlan0 .*now: false true, wanted: false true' 'back to its profile'
echo ok >"$W/wan-eth0"
dry "flipped, home WAN answers for the first time: not yet" '^uplink=wlan0 ' 'back to its profile'
touch "$W/state/home-back"; elapse 30
dry "flipped, home WAN back for 30 s: not yet" '^uplink=wlan0 ' 'back to its profile'
elapse 70
dry "flipped, home WAN back for 100 s: given back, dns off" 'wifi wlan0 back to its profile.s route metric.*false true -> false false'
rm -f "$W/state/home-back"; echo dead >"$W/wan-wlan0"
dry "flipped, hotspot dead, home WAN fine: given back at once" 'wifi wlan0 back to its profile'
world; routes "$SPOT 50" "$HOME_ETH"; onlink "$ON_ETH" "$ON_SPOT"; prefs false true; echo 50 >"$W/profile_metric"; touch "$W/state/home-back"; elapse 500
dry "wifi preferred by its own profile (saved metric 50): left alone" '^uplink=wlan0 ' 'back to its profile'
world; routes 'default via 192.168.20.1 dev wlan0 metric 600'; onlink '192.168.20.0/24 dev wlan0 proto kernel scope link src 192.168.20.50'
dry "venue on 192.168.20.0/24: dns on, routes off" 'false false -> false true'
routes 'default via 192.168.0.1 dev wlan0 metric 600'; onlink '192.168.0.0/16 dev wlan0 proto kernel scope link src 192.168.3.50'
dry "venue /16 containing the home subnets: routes off" 'false false -> false true'
world; routes "$SPOT 600"; onlink "$ON_SPOT" '10.8.0.5 dev tun0 proto kernel scope link src 10.8.0.6'
dry "host route without /len (p2p tun) overlaps nothing" 'overlap=none .*wanted: true true'
world; routes "$HOME_WIFI"; onlink "$ON_HOME_WIFI"; prefs true true
dry "foreign 192.168.8.0/24 without MAC check counts as home (fails open)" 'true true -> false false'
prefs false false; echo "192.168.8.1 lladdr 11:22:33:44:55:66 REACHABLE" >"$W/neigh"
T_MAC=aa:bb:cc:dd:ee:ff dry "foreign 192.168.8.0/24 with MAC check: dns on, routes off" 'false false -> false true'
echo "192.168.8.1 lladdr AA:BB:CC:DD:EE:FF REACHABLE" >"$W/neigh"
T_MAC=aa:bb:cc:dd:ee:ff dry "home with MAC check" 'home_uplink=true .*wanted: false false'
world; routes "$SPOT 600"; onlink "$ON_SPOT"; echo hang >"$W/ts"; echo "nameserver 100.100.100.100" >"$W/resolv"; echo no >"$W/quad"
dry "tailscaled hung, quad-100 dead in resolv.conf: release + restart" 'removing tailscaled.*restarting it'
echo ok >"$W/quad"
dry "CLI hung but quad-100 answers: nothing released, no restart yet" '^tailscaled not answering \(rc 124\) $'
echo down >"$W/ts"; echo no >"$W/quad"
dry "tailscaled stopped with a stale quad-100 entry: release, no restart" 'removing tailscaled' 'restarting'
echo "nameserver 10.161.238.1" >"$W/resolv"
dry "tailscaled stopped, resolv.conf clean: leave it" '^tailscaled not answering \(rc 1\) $'
world; routes "$HOME_ETH"; onlink "$ON_ETH"; echo "nameserver 100.100.100.100" >"$W/resolv"
dry "home, pref already off but resolv.conf still quad-100: released" 'removing tailscaled'
# DESK (`ip route` there, 2026-11-12): static bond default at 300, a second NIC on the home subnet with no
# default route and a lower on-link metric (listed first), the storage VLAN on-link, wifi normally down.
desk() {
  world
  printf 'bond0:bond\neno1:ethernet\nbond0.100:vlan\nenp11s0f0:ethernet\nwlan0:wifi\ntailscale0:tun\n' >"$W/nmdev"
  routes "$DESK_BOND" "$@"
  onlink "$ON_DESK" '192.168.8.0/24 dev bond0 proto kernel scope link src 192.168.8.97 metric 300' '192.168.20.0/24 dev bond0.100 proto kernel scope link src 192.168.20.96 metric 400' '192.168.122.0/24 dev virbr0 proto kernel scope link src 192.168.122.1 linkdown' "$ON_SPOT"
}
DESK_BOND='default via 192.168.8.1 dev bond0 proto static metric 300'
ON_DESK='192.168.8.0/24 dev eno1 proto kernel scope link src 192.168.8.99 metric 102'
desk; onlink "$ON_DESK" '192.168.8.0/24 dev bond0 proto kernel scope link src 192.168.8.97 metric 300' '192.168.20.0/24 dev bond0.100 proto kernel scope link src 192.168.20.96 metric 400'
dry "DESK at home, wifi down: nothing to do" '^uplink=bond0 .*home_uplink=true overlap=192.168.8.0/24 on eno1 .*now: false false, wanted: false false' 'route metric'
desk "$SPOT 600"
dry "DESK + hotspot, home WAN fine: bond keeps the default route" '^uplink=bond0 .*wanted: false false' 'route metric'
echo dead >"$W/wan-bond0"
dry "DESK + hotspot, home WAN dead: wifi takes the default route, dns on, routes off" 'home uplink bond0 \(metric 300\) has no internet: wifi wlan0 .*route metric -> 50.*false false -> false true .*overlap: 192.168.8.0/24 on eno1'
echo dead >"$W/wan-eno1"; echo ok >"$W/wan-bond0"
dry "DESK + hotspot, only the NIC without a default route is dead: not an outage" '^uplink=bond0 .*wanted: false false' 'route metric'
# NetworkManager keeps a static bond's routes without carrier; the kernel only tags them (ignore_routes_with_linkdown=0 on DESK)
desk "$SPOT 600"; routes "$DESK_BOND linkdown" "$SPOT 600"; echo dead >"$W/wan-bond0"
onlink "$ON_DESK" '192.168.8.0/24 dev bond0 proto kernel scope link src 192.168.8.97 metric 300 linkdown' '192.168.20.0/24 dev bond0.100 proto kernel scope link src 192.168.20.96 metric 400 linkdown' "$ON_SPOT"
dry "DESK, bond without carrier (routes tagged linkdown): still the home link, wifi takes over" 'home uplink bond0 \(metric 300\) has no internet: wifi wlan0 .*route metric -> 50.*false false -> false true .*overlap: 192.168.8.0/24 on eno1'

# ---------------------------------------------------------------- 2. sequences (real runs)
# step NAME: runs the toggle; then `want`/`wantnot` check $W/calls, `wantout` $out, `metric` the wifi route
step() { sname=$1; toggle; has "$out" 'unbound variable|syntax error|command not found' && ko "$sname: shell error: $out"; }
want() { if grep -qE -- "$1" "$W/calls"; then ok; else ko "$sname: expected call /$1/, got: $(tr '\n' ';' <"$W/calls")"; fi; }
wantnot() { if grep -qE -- "$1" "$W/calls"; then ko "$sname: unexpected call /$1/: $(tr '\n' ';' <"$W/calls")"; else ok; fi; }
wantout() { if has "$out" "$1"; then ok; else ko "$sname: expected output /$1/, got: $out"; fi; }
metric() { if grep -q "dev wlan0 .*metric $1\$" "$W/defs"; then ok; else ko "$sname: wifi metric not $1: $(grep wlan0 "$W/defs")"; fi; }
prefs_are() { if [ "$(jq -r '"\(.RouteAll) \(.CorpDNS)"' "$W/prefs")" = "$1" ]; then ok; else ko "$sname: prefs $(cat "$W/prefs"), wanted $1"; fi; }

# A. the 2026-11-10 case end to end, with an undock in the middle (the first rewrite lost the hotspot here)
world; routes "$HOME_ETH" "$SPOT 600"; onlink "$ON_ETH" "$ON_SPOT"; echo dead >"$W/wan-eth0"
step "A1 docked + hotspot, home WAN dead"; want 'device modify wlan0 ipv4.route-metric 50'; metric 50; prefs_are "false true"
routes "$SPOT 50"; onlink "$ON_SPOT"
step "A2 undocked, wifi keeps the runtime metric"; wantnot 'nmcli'; prefs_are "true true"
routes "$SPOT 50" "$HOME_ETH"; onlink "$ON_ETH" "$ON_SPOT"; echo ok >"$W/wan-eth0"
step "A3 re-docked, home WAN back: first sighting"; wantnot 'nmcli'; metric 50; prefs_are "false true"
elapse 30
step "A4 30 s later: still waiting"; wantnot 'nmcli'
elapse 70
step "A5 100 s later: handed back"; want 'device modify wlan0 ipv4.route-metric -1 ipv6.route-metric -1'; metric 600; prefs_are "false false"
step "A6 next run: quiet"; wantnot '.'

# A'. the same on DESK's layout: the bond's static route never goes away, so the hand-back is the only way home
desk "$SPOT 600"; echo dead >"$W/wan-bond0"
step "A'1 DESK + hotspot, home WAN dead"; want 'device modify wlan0 ipv4.route-metric 50 ipv6.route-metric 50'; metric 50; prefs_are "false true"
step "A'2 still dead: nothing moves"; wantnot 'nmcli|tailscale set'; metric 50
echo ok >"$W/wan-bond0"
step "A'3 home WAN back: first sighting"; wantnot 'nmcli'; metric 50; prefs_are "false true"
elapse 100
step "A'4 100 s later: handed back"; want 'device modify wlan0 ipv4.route-metric -1 ipv6.route-metric -1'; metric 600; prefs_are "false false"
step "A'5 next run: quiet"; wantnot '.'

# B. failed nmcli: flip and hand-back both retry
world; routes "$HOME_ETH" "$SPOT 600"; onlink "$ON_ETH" "$ON_SPOT"; echo dead >"$W/wan-eth0"; echo fail >"$W/nmcli"
step "B1 flip, nmcli fails"; want 'device modify'; metric 600; wantout 'failed: retried next run'; prefs_are "false false"
echo ok >"$W/nmcli"
step "B2 flip retried"; want 'device modify'; metric 50
echo ok >"$W/wan-eth0"; step "B3 home back, first sighting"; elapse 100; echo fail >"$W/nmcli"
step "B4 hand-back, nmcli fails"; want 'route-metric -1'; metric 50; wantout 'failed: retried next run'
echo ok >"$W/nmcli"
step "B5 hand-back retried"; want 'route-metric -1'; metric 600

# C. one bad sample is not an outage; a WAN that dies again while we wait restarts the 90 s
world; routes "$HOME_ETH" "$SPOT 600"; onlink "$ON_ETH" "$ON_SPOT"; echo "flaky 2" >"$W/wan-eth0"
step "C1 two lost pings, then fine"; wantnot 'nmcli'; metric 600
routes "$SPOT 50" "$HOME_ETH"; prefs false true
step "C2 flipped, home answers"; elapse 60; echo dead >"$W/wan-eth0"
step "C3 home dies again"; echo ok >"$W/wan-eth0"
step "C4 home answers again"; elapse 60
step "C5 only 60 s since it came back"; wantnot 'nmcli'
elapse 40; step "C6 100 s"; want 'route-metric -1'

# D. quad-100 dead right after accept-dns goes on: off for this run, hold-down on the second strike
world; routes "$SPOT 600"; onlink "$ON_SPOT"; echo no >"$W/quad"
step "D1 away, quad-100 dead on enable"; want 'set --accept-routes=true --accept-dns=true'; want 'set --accept-dns=false'; want 'resolvconf -f -d tailscale'; prefs_are "true false"
[ -e "$W/state/quad100-failed" ] && ko "D1: hold-down after a single cold failure" || ok
step "D2 next run: second strike"; want 'set --accept-routes=true --accept-dns=true'; want 'set --accept-dns=false'
[ -e "$W/state/quad100-failed" ] && ok || ko "D2: no hold-down after two cold failures"
echo ok >"$W/quad"
step "D3 held down"; wantnot 'tailscale set'; prefs_are "true false"
elapse 1000
step "D4 hold-down over, quad-100 fine"; want 'accept-dns=true'; prefs_are "true true"; wantnot 'accept-dns=false'

# D'. quad-100 that fails now and then (lossy hotspot): a good probe in between must not reset the strikes
world; routes "$SPOT 600"; onlink "$ON_SPOT"; prefs true true; echo "nameserver 100.100.100.100" >"$W/resolv"; echo no >"$W/quad"
step "D5 intermittent: fails"; prefs_are "true false"; echo ok >"$W/quad"
step "D6 answers: on again"; prefs_are "true true"; elapse 120
step "D7 still answering"; wantnot 'tailscale set'; elapse 120; echo no >"$W/quad"
step "D8 fails again 4 min after the first failure: hold-down"; prefs_are "true false"
[ -e "$W/state/quad100-failed" ] && ok || ko "D8: intermittent quad-100 never reaches the hold-down"

# E. steady state: quad-100 dies while it is the system resolver (after resume its DoH is cold: same two strikes)
world; routes "$SPOT 600"; onlink "$ON_SPOT"; prefs true true; echo "nameserver 100.100.100.100" >"$W/resolv"; echo no >"$W/quad"
step "E1 quad-100 dies"; want 'resolvconf -f -d tailscale'; want 'set --accept-routes=true --accept-dns=false'; prefs_are "true false"
[ -e "$W/state/quad100-failed" ] && ko "E1: hold-down after one failure" || ok
step "E2 next run: enabled again, still dead"; want 'accept-dns=true'; want 'set --accept-dns=false'
[ -e "$W/state/quad100-failed" ] && ok || ko "E2: no hold-down after the second failure"
world; routes "$SPOT 600"; onlink "$ON_SPOT"; prefs true true; echo "nameserver 100.100.100.100" >"$W/resolv"; echo no >"$W/quad"
step "E3 quad-100 misses one probe (cold DoH after resume)"; echo ok >"$W/quad"
step "E4 next run: fine again"; want 'accept-dns=true'; prefs_are "true true"; wantnot 'accept-dns=false'
[ -e "$W/state/quad100-failed" ] && ko "E4: hold-down after a single miss" || ok

# F. tailscaled hung: release at once, restart; a young daemon is not restarted until it is mute twice
world; routes "$SPOT 600"; onlink "$ON_SPOT"; prefs true true; echo "nameserver 100.100.100.100" >"$W/resolv"; echo hang >"$W/ts"; echo no >"$W/quad"
step "F1 hung, old daemon"; want 'resolvconf -f -d tailscale'; want 'systemctl restart --no-block tailscaled'
world; routes "$SPOT 600"; onlink "$ON_SPOT"; prefs true true; echo "nameserver 100.100.100.100" >"$W/resolv"; echo hang >"$W/ts"; echo no >"$W/quad"; echo "@$(($(date +%s) - 30))" >"$W/svc_since"
step "F2 hung, daemon 30 s old"; want 'resolvconf -f -d tailscale'; wantnot 'restart'
echo "@$(($(date +%s) - 200))" >"$W/svc_since"; elapse 30
step "F3 still mute 30 s later"; wantnot 'restart'
elapse 40
step "F4 still mute 70 s after the first time"; want 'systemctl restart --no-block tailscaled'
world; routes "$HOME_ETH"; onlink "$ON_ETH"; echo down >"$W/ts"
step "F5 tailscaled stopped at home"; wantnot '.'; elapse 100; step "F6 still stopped"; wantnot '.'

world; routes "$SPOT 600"; onlink "$ON_SPOT"; prefs true true; echo "nameserver 100.100.100.100" >"$W/resolv"; echo hang >"$W/ts"
step "F6b CLI mute but quad-100 answers: no restart on the first sighting"; wantnot 'restart'; wantnot 'resolvconf'; elapse 70
step "F6c still mute 70 s later: restart"; want 'systemctl restart --no-block tailscaled'
world; routes "$SPOT 600"; onlink "$ON_SPOT"; echo slowset >"$W/ts"
step "F7 set times out but the daemon answers"; want 'tailscale set'; wantnot 'restart'; elapse 100
step "F8 again 100 s later: still no restart"; wantnot 'restart'

# G. invariant: tailscaled takes the pref but leaves its resolvconf entry
world; routes "$HOME_ETH"; onlink "$ON_ETH"; prefs true true; echo "nameserver 100.100.100.100" >"$W/resolv"; echo sticky >"$W/ts"
step "G1 home, set succeeds, entry stays"; want 'set --accept-routes=false --accept-dns=false'; want 'resolvconf -f -d tailscale'; wantnot 'restart'

# H. event during a run repeats it; junk in every stamp is harmless
world; routes "$HOME_ETH" "$SPOT 600"; onlink "$ON_ETH" "$ON_SPOT"; touch "$W/event_on_nmcli"
step "H1 event arrives mid-run"
[ "$(grep -c 'route show table main default' "$W/reads")" -ge 2 ] && ok || ko "H1: run was not repeated"
[ -e "$W/state/event" ] && ko "H1: event file left behind" || ok
world; routes "$SPOT 50" "$HOME_ETH"; onlink "$ON_ETH" "$ON_SPOT"; prefs false true
for f in home-back quad100-failed quad100-cold mute; do printf 'abc 1 2\n$(x)\n' >"$W/state/$f"; done
step "H2 junk in every stamp"; wantout '^$|accept-|wifi '

# I. our metric must not survive away from home next to another uplink, nor move traffic to a dead hotspot
world; routes "$SPOT 50" 'default via 10.20.0.1 dev eth0 proto dhcp metric 100'; onlink "$ON_SPOT" '10.20.0.0/24 dev eth0 proto kernel scope link src 10.20.0.7'
step "I1 docked at another network with our metric on the hotspot"; want 'device modify wlan0 ipv4.route-metric -1'; metric 600
step "I2 next run: quiet"; wantnot 'nmcli'
world; routes "$SPOT 50" 'default via 10.20.0.1 dev eth0 proto dhcp metric 100'; onlink "$ON_SPOT" '10.20.0.0/24 dev eth0 proto kernel scope link src 10.20.0.7'; echo 50 >"$W/profile_metric"
step "I3 same, but the profile itself says 50: left alone"; wantnot 'nmcli'; metric 50
world; routes "$HOME_ETH" "$SPOT 600"; onlink "$ON_ETH" "$ON_SPOT"; echo dead >"$W/wan-eth0"; echo dead >"$W/wan-wlan0"
step "I4 home WAN dead and the hotspot has no data: no flip"; wantnot 'nmcli'; metric 600; prefs_are "false false"

echo "tailscale-lan-toggle: $pass passed, $fail failed"
[ "$fail" = 0 ]
