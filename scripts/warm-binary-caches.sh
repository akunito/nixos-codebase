#!/bin/sh
# Probe the private Nix binary caches before a rebuild and print nix.conf
# lines for the result, to be exported as NIX_CONFIG by the caller so that
# EVERY nix process of the run sees them (nixos-rebuild under sudo needs
# `env NIX_CONFIG=...`; home-manager's own `nix build` inherits the export —
# a --option on the outer `nix run` never reached it). Log lines go to stderr
# so stdout stays parseable:
#
#   NIX_CONFIG_PREFLIGHT=$(sh scripts/warm-binary-caches.sh)
#
# Output, any of:
#   substituters = <configured list minus the caches that did not answer>
#   connect-timeout = 30          (only when a private cache did answer)
#
# Callers: install.sh and autoSystemDeploy.sh — the only two paths that
# rebuild a machine.
#
# WHY THIS EXISTS
# DESK serves the fleet's harmonia cache over Tailscale, and for paths that
# exist nowhere else it is the ONLY source: flake inputs are not in nixpkgs,
# and upstream Cachix caches do not carry every pinned rev. Miss DESK and the
# machine compiles the input from source (half an hour for a Qt app).
#
# THE TRAP
# Nix disables a substituter for the WHOLE invocation once its connect-timeout
# expires, with no mid-build recovery. Machines that reach DESK through a
# Tailscale DERP relay (LAPTOP_A has no direct path) need longer than the 5s
# default to set that relay path up COLD, so the very first narinfo query
# loses the race and the entire build silently falls back to cache.nixos.org.
# Warm, the same request takes ~50 ms.
#
# THE OTHER TRAP (measured 2026-09-22, DESK off)
# "Disabled for the whole invocation" is not free either: nix retries the dead
# cache download-attempts (5) × connect-timeout (5s) before giving up, prints
# "disabling binary cache ... for 60 seconds", and re-probes after that — about
# 20s lost per nix invocation, three invocations per deploy, on every node.
# So a cache that did not answer here is REMOVED from `substituters` for the
# run instead of left for nix to time out on. A subset of the daemon's own
# list is accepted from an unprivileged user (verified on LAPTOP_X13, git
# hello built from cache.nixos.org with no "untrusted substituter" warning).

# Overridable so both branches can be exercised against a fixture.
NIX_CONF="${NIX_CONF:-/etc/nix/nix.conf}"
[ -r "$NIX_CONF" ] || exit 0

# Every configured substituter, in nix.conf order (substituters first, then
# extra-substituters), one per line.
ALL=$(grep -E '^(extra-)?substituters[[:space:]]*=' "$NIX_CONF" 2>/dev/null \
      | sed 's/^[^=]*=//' | tr ' ' '\n' | grep -v '^$')
# Only the plain-http ones are ours. The https ones are public CDNs that need
# no warming and must never gate a build.
CACHES=$(echo "$ALL" | grep '^http://')
[ -n "$CACHES" ] || exit 0

LIVE=""
DEAD=""

# Peers the coordination server reports offline are dropped at once (0.2-0.3 s measured on X13/YOGA 2026-11-08, DESK and
# DESK_W11 off; the old loop allowed ~50 s per dead host: tailscale ping 2×5 s + 5 curl tries × 8-12 s). An online peer
# that does not serve (W11 portproxy lost after a Tailscale upgrade) gets a 5 s wall-time budget. The FIRST private
# cache in nix.conf order (the farm 100.64.0.6 on the laptops/NAS/DESK/DESK_A; DESK on VPS_PROD) is never dropped on the
# flag alone — Headscale lives on VPS_PROD and reports peers offline for a while after its own restart, and a laptop's
# netmap is stale right after resume; losing the farm means compiling flake inputs — so it is probed with 5 s when
# flagged offline and keeps the long cold-relay warm-up (40 s) otherwise.
OFFLINE=""
if command -v tailscale >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
    OFFLINE=$(timeout 5 tailscale status --json 2>/dev/null | python3 -I -c '
import json, sys
try: d = json.load(sys.stdin)
except Exception: sys.exit(0)
for p in (d.get("Peer") or {}).values():
    if p.get("Online") is False:
        for ip in p.get("TailscaleIPs") or []: print(ip)' 2>/dev/null)
fi

PRIMARY=$(echo "$CACHES" | head -n 1)
for url in $CACHES; do
    host=$(echo "$url" | sed -E 's#^http://##; s#[:/].*##')

    offline=false
    [ -n "$OFFLINE" ] && echo "$OFFLINE" | grep -qxF "$host" && offline=true
    if [ "$offline" = true ] && [ "$url" != "$PRIMARY" ]; then
        DEAD="$DEAD $url"
        echo "Binary cache skipped: $url — tailscale peer offline, dropped from substituters for this run" >&2
        continue
    fi

    budget=5; ping_to=2s
    [ "$url" = "$PRIMARY" ] && [ "$offline" = false ] && { budget=40; ping_to=5s; }
    t0=$(date +%s)

    # Kick off Tailscale path discovery for CGNAT peers: it sets up the DERP (or direct) path, which is what a 5s
    # connect-timeout used to lose to.
    case "$host" in
        100.*)
            if command -v tailscale >/dev/null 2>&1; then
                timeout "$budget" tailscale ping --c=1 --timeout="$ping_to" "$host" >/dev/null 2>&1 || true
            fi
            ;;
    esac

    # Then poll until the cache answers or the budget is spent.
    warm=false
    while :; do
        left=$((budget - ($(date +%s) - t0)))
        [ "$left" -ge 1 ] || break
        ct=$left; [ "$ct" -gt 8 ] && ct=8
        if curl -sf --connect-timeout "$ct" --max-time "$ct" -o /dev/null "$url/nix-cache-info" 2>/dev/null; then
            warm=true
            break
        fi
        [ $((budget - ($(date +%s) - t0))) -gt 1 ] || break
        sleep 1
    done

    if [ "$warm" = true ]; then
        echo "Binary cache warm: $url" >&2
        LIVE="$LIVE $url"
    else
        DEAD="$DEAD $url"
        echo "WARNING: binary cache unreachable: $url — dropped from substituters for this run" >&2
        echo "WARNING: paths that live only on that cache (flake inputs) will be COMPILED FROM SOURCE." >&2
    fi
done

if [ -n "$DEAD" ]; then
    KEEP=""
    for url in $ALL; do
        case " $DEAD " in
            *" $url "*) ;;
            *) KEEP="$KEEP $url" ;;
        esac
    done
    # Never hand nix an empty list: that is "build everything from source".
    [ -n "$KEEP" ] || KEEP=" https://cache.nixos.org/"
    echo "substituters =$KEEP"
fi

# Lengthen the timeout only when a private cache answered: the ones that did
# not are gone from the list, so nothing is left to burn 30s per query.
if [ -n "$LIVE" ]; then
    echo "connect-timeout = 30"
fi
