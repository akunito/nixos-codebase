#!/usr/bin/env bash
# AINF-624: move Steam games from THIS user's own library (~/.local/share/Steam) into the shared Steam library
# (/home/games/SteamLibrary, system/app/shared-steam-library.nix). Dry run by default; --execute moves.
# Run as the user who owns the games, with that user's Steam CLOSED, from a path that user can read (her own clone:
# /home/akunito is 0700, so aga cannot run akunito's copy):
#   sudo -u aga -H bash /home/aga/.dotfiles/scripts/steam-shared-library-migrate.sh            # list games
#   sudo -u aga -H bash /home/aga/.dotfiles/scripts/steam-shared-library-migrate.sh 1086940    # plan for BG3
#   sudo -u aga -H bash /home/aga/.dotfiles/scripts/steam-shared-library-migrate.sh --execute 1086940
# Renames only: every item and its target dir must be on one filesystem (checked), and mv --no-copy fails instead of
# copying; nothing is deleted. Per app: common/<installdir>, appmanifest, workshop manifest + content -> shared library
# (then group gamers, g+rwX, setgid dirs, default ACLs); compatdata/<appid> (Proton prefix; its ~/GameSaves links are
# absolute and stay valid) + shadercache/<appid> -> ~/.local/share/steam-shared-library/ (what Steam sees as the shared
# library's compatdata/shadercache, bind-mounted per user). Steam tools (Proton, Steam Linux Runtime, Steamworks Shared,
# Steam Controller Configs) are refused: they stay in each user's own library. Never use Steam's "Move install folder".
# Undo: BEFORE the first move, ~/.local/state/steam-shared-library/undo-<appid>-<time>.sh is written (reverse renames,
# each only if it was done) next to a getfacl dump of the items going to the shared library (owner group, modes with
# setgid, ACLs), which the undo restores with setfacl --restore. Not reverted: ctimes, and the empty dirs the script
# created (~/.local/share/steam-shared-library/{compatdata,shadercache}, <lib>/steamapps/workshop/content).
set -euo pipefail

LIB="${STEAM_SHARED_LIBRARY:-/home/games/SteamLibrary}"
SRC="$HOME/.local/share/Steam/steamapps"
DST="$LIB/steamapps"
PRIV="$HOME/.local/share/steam-shared-library"
STATE="$HOME/.local/state/steam-shared-library"
EXEC=0
ids=()
for a in "$@"; do
  case "$a" in
    --execute) EXEC=1 ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *[!0-9]*|"") echo "not an appid: $a" >&2; exit 2 ;;
    *) ids+=("$a") ;;
  esac
done

# value of a top-level AppState key (exactly one tab of indentation, as Steam writes it; first hit); Steam escapes " and \
# in values as \" and \\
field() { sed -n 's/^\t"'"$2"'"[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' "$1" | head -n1 | sed 's/\\"/"/g; s/\\\\/\\/g'; }
q() { printf '%q' "$1"; }

[ -d "$SRC" ] || { echo "no $SRC: nothing to migrate"; exit 0; }
if [ ${#ids[@]} -eq 0 ]; then
  echo "Games in $SRC (pass appids to plan a move):"
  for m in "$SRC"/appmanifest_*.acf; do
    [ -e "$m" ] || continue
    printf '  %-9s %-45s StateFlags=%s  %s\n' "$(field "$m" appid)" "$(field "$m" name)" "$(field "$m" StateFlags)" \
      "$(du -sh "$SRC/common/$(field "$m" installdir)" 2>/dev/null | cut -f1)"
  done
  exit 0
fi

UNDO=""
die() { echo "REFUSED: $*" >&2; [ -n "$UNDO" ] && echo "Undo script (reverts what was done so far): bash $UNDO" >&2; exit 1; }
trap 'echo "FAILED at line $LINENO${UNDO:+; undo script: bash $UNDO}" >&2' ERR
for p in /proc/[0-9]*; do
  [ "$(stat -c %u "$p" 2>/dev/null)" = "$(id -u)" ] || continue
  case "$(cat "$p/comm" 2>/dev/null)" in steam|steamwebhelper) die "Steam is running for $(id -un): close it first" ;; esac
done
[ ! -L "$DST" ] && [ ! -L "$DST/common" ] && [ -w "$DST" ] && [ -d "$DST/common" ] || die "$DST/common missing, a symlink or not writable (deploy AINF-624 first; user in gamers?)"
command -v setfacl >/dev/null && command -v getfacl >/dev/null || die "setfacl/getfacl not found (acl package)"
mv --help | grep -q -- '--no-copy' || die "this mv has no --no-copy (coreutils >= 9.5 needed)"
FS="$(stat -c %d "$DST")"
# device of a path, or of its nearest existing parent (targets do not exist yet)
devof() { local p="$1"; while [ ! -e "$p" ] && [ ! -L "$p" ]; do p="$(dirname "$p")"; done; stat -c %d "$p"; }

for id in "${ids[@]}"; do
  m="$SRC/appmanifest_$id.acf"
  [ -f "$m" ] && [ ! -L "$m" ] || die "$id: $m missing or a symlink"
  dir="$(field "$m" installdir)"; name="$(field "$m" name)"; flags="$(field "$m" StateFlags)"
  [ -n "$dir" ] || die "$id: no installdir in $m"
  case "$dir" in */*|.|..) die "$id: installdir '$dir' is not a plain directory name" ;; esac
  case "$dir" in "Proton"*|SteamLinuxRuntime*|"Steamworks Shared"|"Steam Controller Configs") die "$id ($dir) is a Steam tool: stays per user" ;; esac
  [ "$flags" = 4 ] || die "$id ($name): StateFlags=$flags, not 4 (fully installed); let Steam finish its update first"
  [ -d "$SRC/common/$dir" ] && [ ! -L "$SRC/common/$dir" ] || die "$id: $SRC/common/$dir missing or a symlink"

  # plan: src -> dst pairs; "shared" marks the items that get group permissions
  srcs=(); dsts=(); shared=()
  add() { [ ! -L "$1" ] || die "$id: $1 is a symlink"; srcs+=("$1"); dsts+=("$2"); [ "${3:-}" = shared ] && shared+=("$2"); return 0; }
  add "$SRC/common/$dir" "$DST/common/$dir" shared
  add "$m" "$DST/appmanifest_$id.acf" shared
  if [ -e "$SRC/compatdata/$id" ] || [ -L "$SRC/compatdata/$id" ]; then add "$SRC/compatdata/$id" "$PRIV/compatdata/$id"; fi
  if [ -e "$SRC/shadercache/$id" ] || [ -L "$SRC/shadercache/$id" ]; then add "$SRC/shadercache/$id" "$PRIV/shadercache/$id"; fi
  if [ -e "$SRC/workshop/appworkshop_$id.acf" ] || [ -L "$SRC/workshop/appworkshop_$id.acf" ]; then add "$SRC/workshop/appworkshop_$id.acf" "$DST/workshop/appworkshop_$id.acf" shared; fi
  if [ -e "$SRC/workshop/content/$id" ] || [ -L "$SRC/workshop/content/$id" ]; then add "$SRC/workshop/content/$id" "$DST/workshop/content/$id" shared; fi
  for i in "${!srcs[@]}"; do
    [ ! -e "${dsts[$i]}" ] && [ ! -L "${dsts[$i]}" ] || die "$id: target exists: ${dsts[$i]}"
    [ "$(stat -c %d "${srcs[$i]}")" = "$FS" ] && [ "$(devof "${dsts[$i]}")" = "$FS" ] || die "$id: ${srcs[$i]} -> ${dsts[$i]} leaves the library's filesystem (this script never copies)"
  done

  echo "== $id $name ($dir, $(du -sh "$SRC/common/$dir" | cut -f1))"
  for i in "${!srcs[@]}"; do echo "  move: ${srcs[$i]} -> ${dsts[$i]}"; done
  echo "  then on the shared items: chgrp -R gamers, chmod -R g+rwX, dirs g+s + default ACL d:g::rwX,d:m::rwX,d:o::-"
  if [ $EXEC -eq 0 ]; then echo "  (dry run; --execute writes the undo script to $STATE first, then moves)"; continue; fi

  ts="$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$STATE"
  acl="$STATE/acl-$id-$ts.txt"
  # dump BEFORE the move, at the source paths (the undo renames back first, then restores)
  shared_src=()
  for i in "${!srcs[@]}"; do for s in "${shared[@]}"; do [ "$s" = "${dsts[$i]}" ] && shared_src+=("${srcs[$i]}"); done; done
  getfacl -R -P --absolute-names -- "${shared_src[@]}" > "$acl"
  UNDO="$STATE/undo-$id-$ts.sh"
  {
    echo "#!/usr/bin/env bash"
    echo "# undo AINF-624 migration of $id ($name), written $ts before the first move. Run as $(id -un) with Steam closed."
    echo "set -u"
    for ((i=${#srcs[@]}-1; i>=0; i--)); do
      echo "if [ -e $(q "${dsts[$i]}") ] && [ ! -e $(q "${srcs[$i]}") ]; then mv -T --no-copy $(q "${dsts[$i]}") $(q "${srcs[$i]}") && echo back: $(q "${srcs[$i]}"); fi"
    done
    echo "setfacl -P --restore=$(q "$acl") && echo 'owner group, modes, setgid and ACLs restored'"
  } > "$UNDO"
  chmod 700 "$UNDO"
  echo "  undo script: bash $UNDO"

  mkdir -p "$PRIV/compatdata" "$PRIV/shadercache"
  for d in "${dsts[@]}"; do case "$d" in "$DST/workshop/"*) mkdir -p "$DST/workshop/content" ;; esac; done
  for i in "${!srcs[@]}"; do
    mv -T --no-copy --update=none-fail -- "${srcs[$i]}" "${dsts[$i]}"
    { [ ! -e "${srcs[$i]}" ] && [ ! -L "${srcs[$i]}" ] && { [ -e "${dsts[$i]}" ] || [ -L "${dsts[$i]}" ]; }; } || die "move did not happen: ${srcs[$i]} -> ${dsts[$i]}"
  done
  # a rename keeps the old group/modes (aga:users 755): give the group what the default ACLs give files Steam creates
  # there (measured with steamcmd 2026-12-01: dirs 2770, files 770, group rwx)
  chgrp -R gamers -- "${shared[@]}"
  chmod -R g+rwX -- "${shared[@]}"
  find "${shared[@]}" -type d -exec chmod g+s {} + -exec setfacl -m d:g::rwX,d:m::rwX,d:o::- {} +
  UNDO=""
  echo "  done"
done
[ $EXEC -eq 1 ] && echo "Done. Start Steam: the game shows under the shared library (Settings > Storage). Verify it launches and the saves are there." || echo "Dry run. Add --execute to move."
