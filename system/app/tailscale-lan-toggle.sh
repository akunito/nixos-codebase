# tailscale-lan-toggle body. tailscale.nix prepends: GW SUBNET MAC ROUTED=() WIFI_METRIC PROBE_RESOLVERS=()
# PROBE_NAME PROBE_DOH_QUERY NFS_HOOK RESOLVCONF. `--dry-run` prints the facts and the decision, changes nothing.
#
# Three decisions per run. Home or not is read from the MAIN routing table only (with accept-routes on, table
# 52 carries the home subnets over tailscale0, so "gateway answers ping" is true everywhere — the old ping
# check flapped every 30 s); uplink and dns add direct probes of the network.
#   uplink   home link + a wifi that is not home (hotspot connected by hand, LAN still plugged): the wifi takes
#            the default route only once the home link has failed to reach the internet twice 10 s apart and
#            the wifi does reach it, and gives it back when the home WAN answers again 90 s after its first
#            answer (at once if the hotspot itself is dead).
#            A hotspot left connected when docking at home, or an autoconnected SSID, must not move traffic
#            to mobile data. Needs loose rpfilter (asserted in tailscale.nix).
#   routes   accept-routes off while any subnet home advertises is on-link here (table 52 would blackhole it)
#   dns      accept-dns on only when the uplink is not home AND the public resolvers Headscale pushes answer
#            from here AND quad-100 answers once it is the system resolver; otherwise the network's own
#            resolver (captive portal, filtered DNS, tailscaled broken)
# The dns probes ask the resolvers directly, never through the pref being decided, so a wrong pref is
# corrected on the next run instead of feeding itself. "We moved the default route" is not remembered in a
# file: it is read back from NetworkManager (a wifi route at or under WIFI_METRIC that its saved profile
# does not ask for; `nmcli device modify` is runtime-only), so a lost stamp or a killed run cannot strand
# the uplink on the hotspot, and a failed nmcli is retried on every run. $STATE only holds timers: home-back, quad100-failed, quad100-cold, mute, event.

DRY=false
[ "${1:-}" = --dry-run ] && DRY=true
STATE=${TOGGLE_STATE_DIR:-/run/tailscale-lan-toggle} # TOGGLE_STATE_DIR, RESOLV_CONF: test seams
HOLD=900                                             # s without accept-dns after quad-100 failed while the public resolvers answered
muted=false

say() { if $DRY; then echo "$*"; else echo "<5>$*"; fi; } # <5> = notice: the unit runs with LogLevelMax=notice
ts() { timeout 5 tailscale "$@"; }
age() { echo $(($(date +%s) - $(stat -c %Y "$1" 2>/dev/null || echo 0))); } # s since the stamp was written
stamp() { $DRY || { mkdir -p "$STATE" && touch "$STATE/$1"; }; }
unstamp() { $DRY || rm -f "$STATE/$1"; }
quad_in_resolv() { grep -q '^nameserver 100\.100\.100\.100' "${RESOLV_CONF:-/etc/resolv.conf}"; }
answers() { dig +time=2 +tries="$2" +short @"$1" "$PROBE_NAME" A 2>/dev/null | grep -qE '^[0-9]+(\.[0-9]+){3}$'; }
wan_ok() { # $1 dev: a public resolver answers ping through that link (2 packets each: one lost packet is not an outage)
  local r
  for r in "${PROBE_RESOLVERS[@]}"; do ping -c 2 -i 0.3 -W 2 -I "$1" "$r" >/dev/null 2>&1 && return 0; done
  return 1
}

cidr_overlap() { # a.b.c.d/len a.b.c.d/len: true when one contains the other
  awk -v a="$1" -v b="$2" 'function ip(s, o) { split(s, o, "."); return ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4] }
    BEGIN { split(a, x, "/"); split(b, y, "/"); l = (x[2] < y[2]) ? x[2] : y[2]; d = 2 ^ (32 - l)
            exit !(int(ip(x[1]) / d) == int(ip(y[1]) / d)) }'
}

read_routes() {
  # "metric dev gw" per IPv4 default route, best first
  defs=$(ip -4 route show table main default | awk '{ gw = "-"; dev = "-"; m = 0
    for (i = 1; i < NF; i++) { if ($i == "via") gw = $(i + 1); if ($i == "dev") dev = $(i + 1); if ($i == "metric") m = $(i + 1) }
    print m, dev, gw }' | sort -n)
  # "dev prefix" per on-link subnet of a real interface. `ip` prints a host route (PPP, p2p tun) without
  # "/len": left bare it compared as /0 and overlapped every subnet.
  onlink=$(ip -4 route show table main proto kernel scope link | awk '$2 == "dev" && $3 != "tailscale0" { p = $1; if (p !~ /\//) p = p "/32"; print $3, p }')
  read -r best_metric best_dev best_gw <<<"$(head -n1 <<<"$defs")"
}
wait_best() { # nmcli returns before NetworkManager has re-installed the routes (reapply commits on idle)
  local _
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    read_routes
    [ "$best_dev" = "$1" ] && return 0
    sleep 0.3
  done
  say "default route did not move to $1 within 3 s (still $best_dev)"
}

is_home_dev() { # home subnet on-link on $1 and, with MAC set, the gateway there is pfSense (192.168.8.1 is also
  # the default of Huawei LTE and GL.iNet routers)
  grep -qxF "$1 $SUBNET" <<<"$onlink" || return 1
  [ -z "$MAC" ] && return 0
  ping -c 1 -W 1 -I "$1" "$GW" >/dev/null 2>&1
  ip neigh show "$GW" dev "$1" | grep -qi "lladdr $MAC"
}
is_home_default() { [ "$2" = "$GW" ] && is_home_dev "$1"; } # dev gw

public_dns_ok() {
  local r
  for r in "${PROBE_RESOLVERS[@]}"; do answers "$r" 1 && return 0; done
  # UDP/53 filtered but HTTPS open: tailscaled's DoH still gets through
  for r in "${PROBE_RESOLVERS[@]}"; do
    curl -fsS -m 3 -o /dev/null -H 'accept: application/dns-message' "https://$r/dns-query?dns=$PROBE_DOH_QUERY" 2>/dev/null && return 0
  done
  return 1
}

quad_strike() { # A first failure only turns accept-dns off until the next run: quad-100 fails honestly when
  # its DoH connections are cold (just enabled, seconds after a route move, right after resume). A second
  # one within 10 min starts the hold-down. A good probe in between does NOT reset the count: a quad-100
  # that fails one probe in three on a lossy hotspot would otherwise flip accept-dns every few minutes
  # for ever (simulated in the 4th audit).
  if [ -e "$STATE/quad100-cold" ] && [ "$(age "$STATE/quad100-cold")" -lt 600 ]; then stamp quad100-failed; fi
  stamp quad100-cold
}
release_resolv() { # $1 reason. tailscaled's openresolv entry is exclusive (-x): while it exists resolv.conf is quad-100 only.
  # Same command tailscaled runs itself; it puts the entry back only on a DNS config or major link change.
  say "resolv.conf points at quad-100 ($1): removing tailscaled's resolvconf entry"
  $DRY && return 0
  "$RESOLVCONF" -f -d tailscale || true
}
restart_hung_tailscaled() {
  # Only a daemon up for 2 min of wall clock: right after start it legitimately takes seconds to answer.
  # (ActiveEnterTimestampMonotonic against /proc/uptime mixes CLOCK_MONOTONIC with CLOCK_BOOTTIME: every
  # suspend before the start made a fresh daemon look old.)
  local since
  [ "$(systemctl is-active tailscaled.service)" = active ] || return 0
  since=$(systemctl show -P ActiveEnterTimestamp --timestamp=unix tailscaled.service)
  since=${since#@}
  case $since in '' | *[!0-9]*) return 0 ;; esac
  [ $(($(date +%s) - since)) -gt 120 ] || return 0
  say "tailscaled does not answer its CLI: restarting it"
  $DRY && return 0
  rm -f "$STATE/quad100-failed" "$STATE/quad100-cold" "$STATE/mute"
  systemctl restart --no-block tailscaled.service
}

mute_seen() { # $1 true|false: quad-100 was the system resolver and did not answer. Called when the CLI timed
  # out. Restart at once in that case, else when it is still mute 60 s to 10 min after the first sighting
  # (an older stamp is from before a suspend: start counting again).
  local a=-1
  [ -e "$STATE/mute" ] && a=$(age "$STATE/mute")
  if [ "$a" -lt 0 ] || [ "$a" -gt 600 ]; then
    stamp mute
    a=0
  fi
  if $1 || [ "$a" -ge 60 ]; then restart_hung_tailscaled; fi # which keeps the stamp when the daemon is too young
}

profile_metrics() { # $1 dev: sets pm4 pm6 = ipv4/ipv6.route-metric SAVED in the profile active on it (-1 = NetworkManager's default)
  local u
  pm4="" pm6=""
  u=$(timeout 5 nmcli -g GENERAL.CON-UUID device show "$1" 2>/dev/null)
  [ -n "$u" ] || return 1
  { read -r pm4 && read -r pm6; } < <(timeout 5 nmcli -g ipv4.route-metric,ipv6.route-metric connection show "$u" 2>/dev/null)
  [ -n "$pm4" ] && [ -n "$pm6" ]
}
ours() { # $1 wifi dev, $2 its default-route metric: true when that metric is our runtime change, not the profile's.
  # Measured on X13 (NM 1.56, 2026-11-12): after `nmcli device modify`, `connection show` still prints the
  # saved -1. We never set more than WIFI_METRIC, so a route above it is NetworkManager's own default.
  [ "$2" -le "$WIFI_METRIC" ] && profile_metrics "$1" && [ "$pm4" != "$2" ]
}
give_back() { # $1 wifi dev (pm4/pm6 set by ours). The saved metrics through `device modify`, not `device
  # reapply`: reapply pushes every pending edit of the profile and fails for good on one wifi cannot
  # re-apply live (powersave, cloned MAC); a diff that is only ipv4/ipv6 route-metric is the same kind of
  # change the flip itself made (550 -> 600 measured on X13).
  timeout 10 nmcli device modify "$1" ipv4.route-metric "$pm4" ipv6.route-metric "$pm6" >/dev/null 2>&1 && return 0
  say "nmcli device modify $1 failed: retried next run"
  return 1
}

uplink() {
  local wifi_devs m d g new pm4 pm6 home_dev="" home_metric="" fw_dev="" fw_gw="" fw_metric=""
  wifi_devs=$(timeout 10 nmcli -t -f DEVICE,TYPE device 2>/dev/null | awk -F: '$2 == "wifi" { print $1 }')
  while read -r m d g; do # best home default, best wifi default that is not home
    [ -n "$d" ] || continue
    if is_home_default "$d" "$g"; then
      [ -n "$home_dev" ] || { home_dev=$d home_metric=$m; }
    elif grep -qxF "$d" <<<"$wifi_devs"; then
      [ -n "$fw_dev" ] || { fw_dev=$d fw_gw=$g fw_metric=$m; }
    fi
  done <<<"$defs"
  if [ -z "$home_dev" ] || [ -z "$fw_dev" ]; then
    unstamp home-back
    # No home link (undocked after a flip): our metric must not outrank whatever else this place offers,
    # e.g. an office dock with the phone hotspot still associated. Alone, the wifi is left as it is.
    if [ -n "$fw_dev" ] && [ "$(grep -c . <<<"$defs")" -gt 1 ] && ours "$fw_dev" "$fw_metric"; then
      say "wifi $fw_dev still carries our route metric $fw_metric away from home: back to its profile's"
      $DRY || { give_back "$fw_dev" && read_routes; }
    fi
    return 0
  fi

  if [ "$fw_metric" -lt "$home_metric" ]; then
    # The wifi holds the default route. Left alone when its profile asks for that metric (the owner's
    # choice), when the metric is above WIFI_METRIC (never ours) or when the profile cannot be read.
    # Otherwise it is ours, whatever happened to the run that set it.
    if ! ours "$fw_dev" "$fw_metric" || ! wan_ok "$home_dev"; then
      unstamp home-back
      return 0
    fi
    if wan_ok "$fw_dev"; then # both work: the home WAN must answer again 90 s after its first answer (a returning WAN often flaps)
      if [ ! -e "$STATE/home-back" ]; then
        stamp home-back
        return 0
      fi
      [ "$(age "$STATE/home-back")" -ge 90 ] || return 0
    fi
    say "home WAN answers again through $home_dev: wifi $fw_dev back to its profile's route metric"
    if $DRY; then
      best_dev=$home_dev best_gw=$GW best_metric=$home_metric
    elif give_back "$fw_dev"; then
      unstamp home-back
      wait_best "$home_dev"
    fi
    return 0
  fi

  unstamp home-back
  wan_ok "$home_dev" && return 0 # home works: the hotspot stays a spare
  # one bad sample is a pfSense reload or a PPPoE renegotiation, not an outage
  $DRY || sleep 10
  wan_ok "$home_dev" && return 0
  wan_ok "$fw_dev" || return 0 # a hotspot without data (or a portal) would only move the outage
  new=$WIFI_METRIC
  [ "$home_metric" -le "$new" ] && new=$((home_metric - 1))
  [ "$new" -ge 1 ] || return 0
  say "home uplink $home_dev (metric $home_metric) has no internet: wifi $fw_dev (gw $fw_gw, metric $fw_metric) takes the default route, route metric -> $new"
  if $DRY; then
    best_dev=$fw_dev best_gw=$fw_gw best_metric=$new
  elif timeout 10 nmcli device modify "$fw_dev" ipv4.route-metric "$new" ipv6.route-metric "$new" >/dev/null 2>&1; then
    wait_best "$fw_dev"
  else
    say "nmcli device modify $fw_dev failed: retried next run"
  fi
}

main() {
  local d p r cur out rc overlap uplink_home want_routes want_dns why quad_dead=false
  read_routes
  # No default route (NM put the links to sleep) is neither home nor away: keep the prefs. Flipping at every
  # suspend cost two resolvconf/nscd restarts and ~2.6 s after resume with the home subnet routed into
  # tailscale0 (X13 2026-10-27).
  if [ -z "$defs" ]; then
    $DRY && echo "offline (no IPv4 default route in main): prefs kept"
    return 0
  fi

  if [ "$WIFI_METRIC" -gt 0 ] && command -v nmcli >/dev/null; then uplink; fi

  # --- routes / dns wanted
  uplink_home=false
  is_home_default "$best_dev" "$best_gw" && uplink_home=true
  overlap=""
  while read -r d p; do
    [ -n "$p" ] || continue
    for r in "${ROUTED[@]}"; do
      [ -z "$overlap" ] && cidr_overlap "$p" "$r" && overlap="$p on $d"
    done
  done <<<"$onlink"
  want_routes=true
  [ -n "$overlap" ] && want_routes=false

  want_dns=true
  why="uplink $best_dev via $best_gw is not home"
  if $uplink_home; then
    want_dns=false why="home uplink $best_dev"
  elif ! public_dns_ok; then
    want_dns=false why="public resolvers do not answer through $best_dev (portal or filtered DNS)"
  elif [ -e "$STATE/quad100-failed" ] && [ "$(age "$STATE/quad100-failed")" -lt "$HOLD" ]; then
    want_dns=false why="quad-100 failed less than $HOLD s ago"
  elif quad_in_resolv && ! answers 100.100.100.100 2; then
    # The public resolvers just answered directly, so the fault is tailscaled's forwarder, not the network.
    # Released at once: with a hung tailscaled the prefs read below takes 40 s.
    want_dns=false why="quad-100 does not answer while the public resolvers do" quad_dead=true
    quad_strike
    release_resolv "$why"
  fi

  # --- current prefs. tailscaled may still be starting (wantedBy tailscaled): retry briefly.
  cur="" rc=0
  for _ in 1 2 3 4 5 6; do
    out=$(ts debug prefs 2>/dev/null)
    rc=$?
    cur=$(jq -r '"\(.RouteAll) \(.CorpDNS)"' <<<"$out" 2>/dev/null)
    [ "$rc" = 0 ] && [ -n "$cur" ] && break
    cur=""
    $DRY && break
    sleep 2
  done
  if [ -z "$cur" ]; then
    muted=true
    $DRY && echo "tailscaled not answering (rc $rc)"
    # A stopped or crashed tailscaled removes its entry itself (ExecStopPost --cleanup); a hung one cannot.
    # Not released while quad-100 still answers and is wanted: DNS works, only the CLI is stuck.
    if ! $want_dns && quad_in_resolv; then release_resolv "tailscaled not answering"; fi
    # Hung = the CLI timed out (124), not an error it returned at once. Restart at once only when quad-100
    # was the system resolver AND failed its probe above (the daemon is dead to DNS too); a mute CLI behind
    # a working forwarder waits for a second sighting 60 s later: a restart drops every tailnet session.
    [ "$rc" = 124 ] && mute_seen "$quad_dead"
    return 0
  fi
  unstamp mute

  $DRY && echo "uplink=$best_dev gw=$best_gw metric=$best_metric home_uplink=$uplink_home overlap=${overlap:-none} | routes/dns now: $cur, wanted: $want_routes $want_dns ($why)"
  rc=0
  if [ "$cur" != "$want_routes $want_dns" ]; then
    say "accept-routes/accept-dns $cur -> $want_routes $want_dns ($why; overlap: ${overlap:-none})"
    if ! $DRY; then
      ts set --accept-routes="$want_routes" --accept-dns="$want_dns" || rc=$?
      [ "$rc" = 0 ] || say "tailscale set failed, rc $rc"
      # accept-routes flipped: LAN-addressed NFS servers just became reachable or not — re-check now, not at
      # the 2-min timer.
      if [ "$NFS_HOOK" = 1 ] && [ "${cur% *}" != "$want_routes" ]; then
        systemctl start --no-block nfs-unmount-unreachable.service
      fi
      # accept-dns just went on: do not wait for the next run to learn that quad-100 is dead.
      if $want_dns && [ "$rc" = 0 ] && [ "${cur#* }" = false ]; then
        sleep 2
        if quad_in_resolv && ! answers 100.100.100.100 3; then
          want_dns=false
          quad_strike
          release_resolv "quad-100 does not answer right after accept-dns went on"
          ts set --accept-dns=false || rc=$?
        fi
      fi
    fi
  fi
  # Invariant: accept-dns unwanted => resolv.conf is not quad-100. tailscaled drops its entry inside
  # `tailscale set`; this catches the daemon that accepted the pref (or timed out) without doing it.
  if ! $want_dns && quad_in_resolv; then
    $DRY || sleep 1
    quad_in_resolv && release_resolv "accept-dns is off, tailscale set rc $rc"
  fi
  # A `set` that timed out while `debug prefs` answers is logged above and nothing more: the invariant has
  # already given resolv.conf back, and a restart drops every tailnet session.
  return 0
}

# An NM event that arrives while a run is in progress merges into the running start job (oneshot): the
# dispatcher leaves $STATE/event and the run repeats instead of waiting for the timer. Bounded: 3 passes,
# none started after 30 s or after a pass that waited on a mute tailscaled (a pass during an outage with a
# slow daemon takes up to ~100 s; TimeoutStartSec is 180).
pass=0
while :; do
  $DRY || { mkdir -p "$STATE" && rm -f "$STATE/event"; }
  main
  pass=$((pass + 1))
  if $DRY || $muted || [ ! -e "$STATE/event" ] || [ "$pass" -ge 3 ] || [ "$SECONDS" -ge 30 ]; then break; fi
done
exit 0
