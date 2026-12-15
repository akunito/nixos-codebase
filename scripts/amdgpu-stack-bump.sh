#!/usr/bin/env bash
# amdgpu-stack-bump.sh — move the pinned AMD GPU kernel + linux-firmware (AINF-616) in one edit: the flake input
# nixpkgs-amdgpu (flake.nix) and system/hardware/amdgpu-stack-pins.nix. Mesa is not pinned (system channel, series
# gated by mesaSeries in the pins file, edited by hand). The bump is manual; system/app/amdgpu-pin-check.nix runs the
# --json report weekly on the VPS and opens a Plane ticket when a bump is recommended.
#
# Usage:
#   scripts/amdgpu-stack-bump.sh                          # pinned vs the lock's nixpkgs-stable vs the latest channel, changes nothing
#   scripts/amdgpu-stack-bump.sh --to lock|channel|<URL>  # evaluate that rev: versions, cache.nixos.org hits, no downgrade
#   ... --series 7_4                                      # another kernel series (linuxPackages_7_4) instead of the pinned one
#   ... --write                                           # also edit flake.nix + the pins file and `nix flake lock` (that input only)
#   scripts/amdgpu-stack-bump.sh --json                   # report mode, one JSON object on stdout (text to stderr): system/app/amdgpu-pin-check.nix
#
# The target release is the SYSTEM's: the nixos release of the lock's nixpkgs-stable. After the system moves to a new
# release (nixpkgs-stable url + lock), `--to lock` or `--to channel` moves the pin there and rewrites `release`.
# lock    = the release flake.lock has for nixpkgs-stable (kernel/firmware Hydra built with today's system)
# channel = the newest release of the system's channel (channels.nixos.org). Newer than the lock is allowed: kernel
#           and firmware share no userspace ABI with the system.
# <URL>   = https://releases.nixos.org/... or https://channels.nixos.org/... with ?rev=<40 hex>&lastModified=<epoch>
# After --write: check `git diff flake.lock` adds/changes only nixpkgs-amdgpu, eval DESK + DESK_A, commit
# ("AINF-616: amdgpu stack bump ..."), let the farm build, deploy DESK, reboot, run the smoke list
# (docs/user-modules/gaming.md, "Pinned AMD GPU stack"), soak, then DESK_A. Rollback = previous boot generation now,
# revert the commit for good.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
pins="$repo/system/hardware/amdgpu-stack-pins.nix"
flake="$repo/flake.nix"
lock="$repo/flake.lock"
to="" series="" write=0 json=0
while [ $# -gt 0 ]; do
  case "$1" in
    --to) to=$2; shift 2 ;;
    --series) series=$2; shift 2 ;;
    --write) write=1; shift ;;
    --json) json=1; shift ;;
    -h|--help) sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$series" in ""|[0-9]*_[0-9]*) ;; *) echo "--series takes MAJOR_MINOR, e.g. 7_4" >&2; exit 2 ;; esac
if [ "$json" = 1 ]; then
  [ -z "$to" ] || { echo "--json is report mode only" >&2; exit 2; }
  exec 3>&1 1>&2 # the text report goes to stderr, the JSON to the original stdout
fi

get() { sed -n "s/^  $1 = \"\([^\"]*\)\";.*/\1/p" "$pins"; }
cur_attr=$(get kernelAttr) cur_kernel=$(get kernelVersion) cur_fw=$(get linuxFirmwareVersion) cur_rel=$(get release) mesa_series=$(get mesaSeries)
cur_url=$(sed -n 's/^    nixpkgs-amdgpu\.url = "\([^"]*\)";$/\1/p' "$flake")
[ -n "$cur_attr" ] && [ -n "$cur_kernel" ] && [ -n "$cur_fw" ] && [ -n "$cur_rel" ] && [ -n "$cur_url" ] \
  || { echo "cannot read the pins ($pins) or the nixpkgs-amdgpu url ($flake)" >&2; exit 1; }
attr=linuxPackages_${series:-${cur_attr#linuxPackages_}}

# Only URLs of this shape reach a nix expression or flake.nix: no quotes, backslashes or $ can get in.
url_ok() { [[ $1 =~ ^https://(releases|channels)\.nixos\.org/[A-Za-z0-9._/+-]+\?rev=[0-9a-f]{40}\&lastModified=[0-9]+$ ]]; }

# $1 = tarball URL (no query), $2 = kernel attr. Prints: release kernel kernelOut firmware firmwareOut mesa. A series
# removed from nixpkgs (EOL) is NOT missing: nixpkgs keeps linuxPackages_X_Y as an alias that throws ("linux 6.15 was
# removed …"), which `or` does not catch, so it is tested with tryEval; then kernel = GONE and kernelOut = the series
# that still evaluate, comma-separated. Any other failure prints the error and returns 1.
err=$(mktemp); trap 'rm -f "$err"' EXIT
probe() {
  local out a=$2
  if out=$(nix eval --raw --impure --expr "
    let p = import (builtins.fetchTarball \"$1\") { system = \"x86_64-linux\"; config.allowUnfree = true; };
        ok = n: p ? \${n} && (builtins.tryEval p.\${n}.kernel.version).success; # tryEval: removed series are throwing aliases; ?: missing attrs are not catchable
        live = builtins.filter (n: builtins.match \"linuxPackages_[0-9]+_[0-9]+\" n != null && ok n) (builtins.attrNames p);
        kv = if ok \"$a\" then [ p.$a.kernel.version p.$a.kernel.outPath ] else [ \"GONE\" (builtins.concatStringsSep \",\" live) ];
    in builtins.concatStringsSep \" \" ([ p.lib.trivial.release ] ++ kv ++ [ p.linux-firmware.version p.linux-firmware.outPath p.mesa.version ])" 2>"$err"); then
    echo "$out"
  else
    echo "  evaluation of $1 failed:" >&2
    grep -E 'error:' -A3 "$err" | head -8 | sed 's/^/    /' >&2
    return 1
  fi
}
cached() { curl -fsI "https://cache.nixos.org/$(basename "$1" | cut -d- -f1).narinfo" >/dev/null && echo cached || echo NOT-CACHED; }
locked() { python3 -c "import json,sys; n=json.load(open(sys.argv[1]))['nodes'][sys.argv[2]]['locked']; print(n['url']+'?rev='+n['rev']+'&lastModified='+str(n['lastModified']))" "$lock" "$1"; }
# Newest release of nixos-$1: the channel redirect's Link header is the immutable URL with rev AND lastModified in one
# response (two requests could straddle a channel advance). The .tar.xz it names sits next to the .tar.zst the locks use.
channel_url() {
  local l
  l=$(curl -fsSI "https://channels.nixos.org/nixos-$1/nixexprs.tar.xz" | sed -n 's/^[Ll]ink: <\([^>]*\)>; rel="immutable".*/\1/p' | tr -d '\r')
  l=${l/nixexprs.tar.xz\?/nixexprs.tar.zst?}
  url_ok "$l" || { echo "no usable immutable Link header on channels.nixos.org/nixos-$1 (got '$l')" >&2; return 1; }
  curl -fsI "${l%%\?*}" >/dev/null || { echo "${l%%\?*} does not exist" >&2; return 1; }
  echo "$l"
}
x3() { case $1 in *.*.*) echo "$1" ;; *) echo "$1.0" ;; esac; } # kernel "7.4" is 7.4.0
patch_gap() { # pinned vs other kernel version, same major.minor only
  local a b; a=$(x3 "$1") b=$(x3 "$2")
  [ "${a%.*}" = "${b%.*}" ] && echo "$(( ${b##*.} - ${a##*.} )) patch release(s)" || echo "another series"
}
line() { printf '%-9s %-8s kernel %-9s firmware %-9s mesa %-8s %s\n' "$@"; }

stable_url=$(locked nixpkgs-stable)
pin_lock_url=$(locked nixpkgs-amdgpu)
[ "$pin_lock_url" = "$cur_url" ] || echo "WARNING: flake.nix nixpkgs-amdgpu ($cur_url) != flake.lock ($pin_lock_url): run nix flake lock" >&2

# Fetches the locked tarball URLs directly, never getFlake on the repo: a path flake ("path:$repo", and also
# builtins.getFlake "/abs/path") copies .git (git-crypt key included) and untracked files into the world-readable store
# (measured 2026-12-01). `nix flake lock` below runs on "." in the repo = git+file: tracked files only, like every eval.
p_rel="" p_k="" p_fw=""
if read -r rel k p_live fw _ m < <(probe "${pin_lock_url%%\?*}" "$cur_attr"); then
  [ "$k" != GONE ] || echo "  WARNING: $cur_attr does not evaluate in the pinned rev itself (series there: $p_live)" >&2
  p_rel=$rel p_k=$k p_fw=$fw
  line pinned "$rel" "$k" "$fw" "($m)" "$cur_url"
  [ "$k" = "$cur_kernel" ] && [ "$fw" = "$cur_fw" ] && [ "$rel" = "$cur_rel" ] \
    || echo "  WARNING: the input yields $rel kernel $k / firmware $fw, the pins file says $cur_rel $cur_kernel / $cur_fw" >&2
else echo "pinned    evaluation failed (above)"; fi
read -r sys_rel sys_k _ sys_fw _ sys_m < <(probe "${stable_url%%\?*}" "$cur_attr") || { echo "cannot evaluate the lock's nixpkgs-stable" >&2; exit 1; }
[ "$sys_k" != GONE ] || echo "  NOTE: $cur_attr is gone (EOL) from the lock's nixpkgs-stable too"
line lock "$sys_rel" "$sys_k" "$sys_fw" "$sys_m" "$stable_url"
[ "${sys_m%.*}" = "$mesa_series" ] || echo "  NOTE: the system's Mesa is $sys_m, the pins file accepts $mesa_series.x: the flag-on eval fails until mesaSeries is set (by hand, after the smoke list)"
[ "$sys_rel" = "$cur_rel" ] || echo "  NOTE: the system is on nixos $sys_rel, the pin on $cur_rel: the flag-on eval fails until the pin moves (--to lock|channel --write)"
chan="" ck="" cfw="" ch_gone=0 ch_live=""
if chan=$(channel_url "$sys_rel") && read -r _ ck ch_live cfw _ _ < <(probe "${chan%%\?*}" "$cur_attr"); then
  line channel "$sys_rel" "$ck" "$cfw" "" "$chan"
  if [ "$ck" = GONE ]; then
    ch_gone=1 ck=""
    echo "status: $cur_attr is GONE from the channel (EOL in nixpkgs): bump with --series; series there: $ch_live"
  else
    echo "status: pinned kernel $cur_kernel is $(patch_gap "$cur_kernel" "$ck") behind the channel's $ck; firmware $cur_fw vs $cfw"
  fi
else echo "channel   nixos-$sys_rel: not evaluated (above)"; ck="" cfw=""; fi
if [ "$json" = 1 ]; then
  python3 -c 'import json, sys
a = sys.argv[1:]
print(json.dumps({"pinsFile": dict(zip(("release", "kernelAttr", "kernel", "firmware", "mesaSeries"), a[0:5])),
                  "pinned": dict(zip(("url", "release", "kernel", "firmware"), a[5:9])),
                  "lock": dict(zip(("url", "release", "kernel", "firmware", "mesa"), a[9:14])),
                  "channel": dict(zip(("url", "kernel", "firmware"), a[14:17]), seriesGone=a[17] == "1")}))' \
    "$cur_rel" "$cur_attr" "$cur_kernel" "$cur_fw" "$mesa_series" "$cur_url" "$p_rel" "$p_k" "$p_fw" \
    "$stable_url" "$sys_rel" "$sys_k" "$sys_fw" "$sys_m" "$chan" "$ck" "$cfw" "$ch_gone" >&3
  exit 0
fi
[ -n "$to" ] || exit 0

case "$to" in
  lock) url=$stable_url ;;
  channel) [ -n "$chan" ] || { echo "the channel could not be resolved" >&2; exit 1; }; url=$chan ;;
  *) url=$to ;;
esac
url_ok "$url" || { echo "refusing URL '$url': need https://releases.nixos.org/… or https://channels.nixos.org/… with ?rev=<40 hex>&lastModified=<epoch> (take both from the channel's Link header)" >&2; exit 2; }

read -r rel k kout fw fwout m < <(probe "${url%%\?*}" "$attr") || exit 1
[ "$k" != GONE ] || { echo "$attr is gone (EOL) in $url; series there: $kout — pass --series" >&2; exit 1; }
line candidate "$rel" "$k" "$fw" "($m)" "$url"
echo "  kernel   $(cached "$kout")  $kout"
echo "  firmware $(cached "$fwout")  $fwout"
[ "$rel" = "$sys_rel" ] || { echo "candidate release $rel != the system's $sys_rel (lock's nixpkgs-stable): pin a $sys_rel rev" >&2; exit 1; }
if [ "$rel" = "$cur_rel" ] && [ -z "$series" ] && [ "$(printf '%s\n%s\n' "$cur_kernel" "$k" | sort -V | head -1)" != "$cur_kernel" ]; then
  echo "kernel $k is older than the pinned $cur_kernel: refusing (pass --series to change series on purpose)" >&2; exit 1
fi
[ "$(cached "$kout")" = cached ] || echo "  WARNING: the kernel is not on cache.nixos.org yet: the farm would build it from source" >&2
[ "$write" = 1 ] || exit 0

# All checks passed. Both files are rendered and checked before either is replaced; `nix flake lock` failing restores
# flake.nix, the pins file and flake.lock, so nothing is left half-edited.
bak=$(mktemp -d); trap 'rm -f "$err"; rm -rf "$bak"' EXIT
cp "$flake" "$pins" "$lock" "$bak/"
python3 - "$flake" "$pins" "$url" "$attr" "$k" "$fw" "$rel" <<'EOF'
import os, re, sys
flake, pins, url, attr, k, fw, rel = sys.argv[1:]
s, n = re.subn(r'(\n    nixpkgs-amdgpu\.url = ")[^"]*(";)', lambda m: m.group(1) + url + m.group(2), open(flake).read())
assert n == 1, "nixpkgs-amdgpu.url line not found exactly once"
p = open(pins).read()
for key, val in (("release", rel), ("kernelAttr", attr), ("kernelVersion", k), ("linuxFirmwareVersion", fw)):
    p, n = re.subn(r'(\n  %s = ")[^"]*(";)' % key, lambda m: m.group(1) + val + m.group(2), p)
    assert n == 1, key
for path, text in ((flake, s), (pins, p)):
    with open(path + ".amdgpu-bump.tmp", "w") as f: f.write(text)
for path in (flake, pins): os.replace(path + ".amdgpu-bump.tmp", path)
EOF
if ! (cd "$repo" && nix flake lock); then
  cp "$bak/flake.nix" "$flake"; cp "$bak/amdgpu-stack-pins.nix" "$pins"; cp "$bak/flake.lock" "$lock"
  echo "nix flake lock failed: flake.nix, the pins file and flake.lock restored" >&2; exit 1
fi
echo "written: $flake $pins $lock — now: git diff flake.lock (only nixpkgs-amdgpu may change), eval DESK + DESK_A"
