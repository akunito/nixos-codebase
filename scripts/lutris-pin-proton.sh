#!/usr/bin/env bash
# lutris-pin-proton.sh — point this user's Lutris games at the pinned GE-Proton (AINF-615 D2; NOT run on any
# machine yet: DESK's 48 "Proton - Experimental" games wait for Diego's decision).
#
# Usage:
#   scripts/lutris-pin-proton.sh            # dry run: list every game yml and what would change
#   scripts/lutris-pin-proton.sh --apply    # rewrite, after a backup of the games dir
#
# Rewrites `wine: version:` to GE-Proton-pinned (the runners/wine link that gaming-stack-pinned.nix keeps on the
# current pin) when the yml names another version. Left alone: ymls without a version (the runner default is already
# GE-Proton-pinned), ymls with system.env PROTONPATH (it wins over the version), the registry's *-shared.yml (the
# registry rewrites them) and non-wine ymls. Line-based edit: the rest of the yml stays byte-identical.
# Refuses --apply while Lutris runs (it rewrites ymls from memory). Restore = copy the backup dir back.
set -euo pipefail

apply=0
case "${1:-}" in
  --apply) apply=1 ;;
  "") ;;
  -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "unknown argument: $1" >&2; exit 2 ;;
esac

alias_name=GE-Proton-pinned
cfg="${XDG_CONFIG_HOME:-$HOME/.config}/lutris"
[ -d "$cfg" ] || cfg="${XDG_DATA_HOME:-$HOME/.local/share}/lutris" # Lutris 0.5.22 settings.py rule
games="$cfg/games"
[ -d "$games" ] || { echo "no Lutris games dir at $games" >&2; exit 1; }
[ -e "${XDG_DATA_HOME:-$HOME/.local/share}/lutris/runners/wine/$alias_name/proton" ] \
  || { echo "runners/wine/$alias_name missing: deploy gamingStackPinEnable first" >&2; exit 1; }

if [ "$apply" = 1 ]; then
  if pgrep -u "$(id -u)" -f '/bin/[.]lutris-wrapped' >/dev/null; then echo "Lutris is running: quit it first" >&2; exit 1; fi
  bak="$games.bak-$(date +%Y%m%d-%H%M%S)-ainf615"
  cp -a "$games" "$bak"
  echo "backup: $bak"
fi

python3 -I - "$games" "$alias_name" "$apply" <<'PY'
import os, re, sys
games, alias_name, apply = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
ver_re = re.compile(r"^(  version:\s*)(.*?)\s*$")
changed = kept = 0
for name in sorted(os.listdir(games)):
    if not name.endswith(".yml"):
        continue
    path = os.path.join(games, name)
    with open(path) as f:
        lines = f.read().split("\n")
    if name.endswith("-shared.yml"):
        print(f"skip  {name}: registry-managed"); kept += 1; continue
    if any("PROTONPATH" in l for l in lines):
        print(f"skip  {name}: has PROTONPATH"); kept += 1; continue
    section, hit = None, None
    for i, l in enumerate(lines):
        if l and not l.startswith((" ", "#")):
            section = l.split(":", 1)[0]
        elif section == "wine":
            m = ver_re.match(l)
            if m:
                hit = (i, m)
    if "wine:" not in lines and hit is None:
        print(f"skip  {name}: no wine section (runner default {alias_name} applies if it is a wine game)"); kept += 1; continue
    if hit is None:
        print(f"skip  {name}: no version (runner default {alias_name} applies)"); kept += 1; continue
    i, m = hit
    old = m.group(2).strip("'\"")
    if old == alias_name:
        print(f"ok    {name}"); kept += 1; continue
    print(f"pin   {name}: {old} -> {alias_name}")
    changed += 1
    if apply:
        lines[i] = m.group(1) + alias_name
        tmp = path + ".ainf615.tmp"
        with open(tmp, "w") as f:
            f.write("\n".join(lines))
        os.replace(tmp, path)
print(f"{changed} to pin, {kept} unchanged" + ("" if apply else " (dry run)"))
PY
