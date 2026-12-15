#!/usr/bin/env bash
# gaming-stack-bump.sh — move the pinned gaming stack (user/app/games/gaming-pins.nix, AINF-615) in one edit.
#
# Usage:
#   scripts/gaming-stack-bump.sh                                  # pinned vs latest upstream, changes nothing
#   scripts/gaming-stack-bump.sh --proton GE-Proton10-35          # compute the new hash, print it
#   scripts/gaming-stack-bump.sh --steamrt3 latest|3.0.<date>.<n> # same for the umu runtime
#   ... --write                                                   # also edit gaming-pins.nix
#
# --proton downloads the release (~500 MB) into the store, checks it against the release's .sha512sum and reads
# its toolmanifest.vdf: a Proton that requires a runtime other than steamrt3 (sniper) is refused, because only
# steamrt3 is pinned. --steamrt3 takes the hash from Valve's SHA256SUMS (no download).
# After --write: commit ("AINF-615: gaming stack bump ..."), let the farm build, deploy DESK first, run the smoke list
# (docs/user-modules/gaming.md, "Pinned gaming stack"), then DESK_A. Rollback = revert that commit and deploy.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
pins="$repo/user/app/games/gaming-pins.nix"
proton="" rt="" write=0
while [ $# -gt 0 ]; do
  case "$1" in
    --proton) proton=$2; shift 2 ;;
    --steamrt3) rt=$2; shift 2 ;;
    --write) write=1; shift ;;
    -h|--help) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

get() { sed -n "s/^  $1 = \"\(.*\)\";$/\1/p" "$pins"; }
cur_proton=$(get protonVersion) cur_rt=$(get steamrt3Version)
[ -n "$cur_proton" ] && [ -n "$cur_rt" ] || { echo "cannot read the pins from $pins" >&2; exit 1; }
latest_proton=$(curl -fsSL https://api.github.com/repos/GloriousEggroll/proton-ge-custom/releases/latest | sed -n 's/^  "tag_name": "\(.*\)",$/\1/p' || true)
latest_rt=$(curl -fsSL https://repo.steampowered.com/steamrt3/images/latest-public-beta.txt || true)
echo "GE-Proton: pinned $cur_proton, latest ${latest_proton:-?}"
echo "steamrt3:  pinned $cur_rt, latest ${latest_rt:-?}"
if [ "$rt" = latest ]; then [ -n "$latest_rt" ] || { echo "cannot read the latest steamrt3 version" >&2; exit 1; }; rt=$latest_rt; fi
[ -n "$proton$rt" ] || exit 0

new_proton_hash="" new_rt_hash=""
if [ -n "$proton" ]; then
  base="https://github.com/GloriousEggroll/proton-ge-custom/releases/download/$proton"
  want512=$(curl -fsSL "$base/$proton.sha512sum" | awk '{print $1}')
  file=$(nix store prefetch-file --json "$base/$proton.tar.gz" | sed -n 's/.*"storePath":"\([^"]*\)".*/\1/p')
  got512=$(sha512sum "$file" | awk '{print $1}')
  [ -n "$want512" ] && [ "$want512" = "$got512" ] || { echo "sha512 mismatch for $proton.tar.gz ($got512 vs release $want512)" >&2; exit 1; }
  # --unpack hashes the tarball's single top directory, as fetchzip (stripRoot) does
  json=$(nix store prefetch-file --json --unpack "$base/$proton.tar.gz")
  new_proton_hash=$(printf '%s' "$json" | sed -n 's/.*"hash":"\([^"]*\)".*/\1/p')
  dir=$(printf '%s' "$json" | sed -n 's/.*"storePath":"\([^"]*\)".*/\1/p')
  appid=$(sed -n 's/.*"require_tool_appid" *"\([0-9]*\)".*/\1/p' "$dir/toolmanifest.vdf")
  if [ "$appid" != 1628350 ]; then
    echo "$proton requires runtime appid '$appid', not 1628350 (steamrt3 sniper): pin that runtime first" >&2
    exit 1
  fi
  echo "GE-Proton $proton: hash $new_proton_hash (sha512 OK, runtime steamrt3)"
fi
if [ -n "$rt" ]; then
  hex=$(curl -fsSL "https://repo.steampowered.com/steamrt3/images/$rt/SHA256SUMS" | awk '$2 ~ /SteamLinuxRuntime_sniper\.tar\.xz$/ {print $1}' || true)
  [ -n "$hex" ] || { echo "no SteamLinuxRuntime_sniper.tar.xz in steamrt3/images/$rt/SHA256SUMS" >&2; exit 1; }
  new_rt_hash=$(nix hash convert --hash-algo sha256 --to sri "$hex")
  echo "steamrt3 $rt: hash $new_rt_hash"
fi

[ "$write" = 1 ] || { echo "(dry run: add --write to edit $pins)"; exit 0; }
set_pin() { sed -i "s|^  $1 = \".*\";$|  $1 = \"$2\";|" "$pins"; [ "$(get "$1")" = "$2" ] || { echo "failed to set $1" >&2; exit 1; }; }
if [ -n "$proton" ]; then set_pin protonVersion "$proton"; set_pin protonHash "$new_proton_hash"; fi
if [ -n "$rt" ]; then set_pin steamrt3Version "$rt"; set_pin steamrt3Hash "$new_rt_hash"; fi
echo "edited $pins:"; git -C "$repo" diff --stat -- "$pins"
echo "Update the 'tested' notes in gaming-pins.nix once the smoke list passes."
