#!/usr/bin/env bash

# redirect-game-saves.sh — Route a wine prefix's save dirs through ~/GameSaves/
#
# Usage:
#   scripts/redirect-game-saves.sh <prefix-path> [--execute] [--displace] [--local NAME]...
#     (dry run unless --execute)
#
# What it does:
#   For AppData/LocalLow, AppData/Roaming, Documents and Saved Games in the given prefix,
#   merge existing content into ~/GameSaves/{LocalLow,Roaming,Documents,SavedGames} and
#   replace the original directory with a symlink to that shared location.
#   AppData/Local is NOT linked as a whole (caches, launcher state): only per-game folders
#   AppData/Local/<NAME> -> ~/GameSaves/Local/<NAME>, for every <NAME> already in
#   ~/GameSaves/Local plus each --local NAME (moved in from this prefix if GameSaves lacks it).
#   Unreal games keep their saves there (Hk_project = Stray, Sandfall = Clair Obscur, ItTakesTwo).
#
#   Works on Lutris/umu prefixes and on Bottles bottles (both use drive_c/users/steamuser),
#   so a game run from either launcher sees the same saves (AINF-579, 2026-11-30).
#
# Merge rules for an item present in both the prefix and GameSaves:
#   - prefix copy is a subset of the GameSaves copy (every file present there, byte-identical)
#     or an empty tree -> deleted, GameSaves copy kept
#   - otherwise CONFLICT: left in place and the dir is not linked; with --displace it is moved to
#     ~/.local/share/gamesaves-displaced/<timestamp>/<prefix path>/... and GameSaves wins.
#     Measured 2026-11-30: the only conflicts in the DESK bottle were older copies (GameSaves newer)
#     and a per-prefix settings file regenerated with a random account id; no save folder on DESK
#     is named after either id.

set -euo pipefail

SCRIPT_NAME="$(basename "$0")"
DRY_RUN=1
DISPLACE=0
PREFIX=""
LOCAL_ARGS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --execute) DRY_RUN=0 ;;
    --displace) DISPLACE=1 ;;
    --local)
      [ $# -ge 2 ] && [ -n "$2" ] || { echo "--local needs a folder name" >&2; exit 2; }
      case "$2" in */*|.|..) echo "--local takes a folder name, not a path: $2" >&2; exit 2 ;; esac
      LOCAL_ARGS+=("$2"); shift ;;
    --help|-h)
      sed -n '3,29p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    -*)
      echo "Unknown flag: $1" >&2
      exit 2 ;;
    *)
      if [ -z "$PREFIX" ]; then PREFIX="$1"; else echo "Too many args" >&2; exit 2; fi ;;
  esac
  shift
done

if [ -z "$PREFIX" ]; then
  echo "Usage: $SCRIPT_NAME <prefix-path> [--execute] [--displace] [--local NAME]..." >&2
  exit 2
fi

if [ ! -d "$PREFIX" ]; then
  echo "[ERROR] Prefix not found: $PREFIX" >&2
  exit 1
fi
PREFIX="$(cd "$PREFIX" && pwd -P)"

USERS_DIR="$PREFIX/drive_c/users"
if [ ! -d "$USERS_DIR" ]; then
  echo "[ERROR] Not a wine prefix (no drive_c/users): $PREFIX" >&2
  exit 1
fi

WIN_USER=""
for candidate in steamuser "$USER"; do
  if [ -d "$USERS_DIR/$candidate" ]; then
    WIN_USER="$candidate"
    break
  fi
done
if [ -z "$WIN_USER" ]; then
  WIN_USER="$(ls -1 "$USERS_DIR" 2>/dev/null | grep -v '^Public$' | head -1 || true)"
fi
if [ -z "$WIN_USER" ] || [ ! -d "$USERS_DIR/$WIN_USER" ]; then
  echo "[ERROR] Could not find a windows user dir under $USERS_DIR" >&2
  exit 1
fi

USER_HOME="$USERS_DIR/$WIN_USER"
GAMESAVES="$HOME/GameSaves"
DISPLACE_DIR="$HOME/.local/share/gamesaves-displaced/$(date +%Y%m%d-%H%M%S)$PREFIX/drive_c/users/$WIN_USER"

info()  { echo "[INFO] $*"; }
warn()  { echo "[WARN] $*" >&2; }

# Run a command. In dry-run mode, just print it. Any failure aborts the run: the callers sit inside
# `if`, where set -e is off (Opus audit 2026-11-30: a failed mv was reported as "linked").
do_run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '       '
    printf '%q ' "$@"
    printf '\n'
  elif ! "$@"; then
    echo "[ERROR] failed: $*" >&2
    echo "[ERROR] stopping here; earlier steps stay applied. Fix the cause and re-run (idempotent)." >&2
    exit 1
  fi
}

# True if $1 is a real directory holding nothing but directories
is_empty_tree() {
  local d="$1" out
  [ -d "$d" ] && [ ! -L "$d" ] || return 1
  out="$(find "$d" -mindepth 1 ! -type d -print -quit)" || return 1
  [ -z "$out" ]
}

# True if every regular file under $1 exists byte-identical at the same path under $2 and $1 holds
# nothing but dirs and regular files. Works for files too. A pair that is the SAME file through a
# symlink (-ef) is not a subset: GameSaves may alias back into the prefix, and rm would then delete
# the only copy (Opus audit 2026-11-30). An unreadable dir (find/cd failing) is not a subset either.
is_subset_of() {
  local a="$1" b="$2" rel other list
  if [ -f "$a" ] && [ ! -L "$a" ]; then
    [ -f "$b" ] && [ ! -L "$b" ] && [ ! "$a" -ef "$b" ] && cmp -s -- "$a" "$b"
    return
  fi
  [ -d "$a" ] && [ ! -L "$a" ] && [ -d "$b" ] || return 1
  other="$(cd -- "$a" && find . -mindepth 1 ! -type f ! -type d -print -quit)" || return 1
  [ -z "$other" ] || return 1
  list="$(mktemp)" || return 1
  if ! (cd -- "$a" && find . -type f -print0) > "$list"; then rm -f -- "$list"; return 1; fi
  while IFS= read -r -d '' rel; do
    if [ ! -f "$b/$rel" ] || [ -L "$b/$rel" ] || [ "$a/$rel" -ef "$b/$rel" ] || ! cmp -s -- "$a/$rel" "$b/$rel"; then
      rm -f -- "$list"
      return 1
    fi
  done < "$list"
  rm -f -- "$list"
  return 0
}

# True if $1 is a symlink resolving to the same place as $2
links_to() {
  [ -L "$1" ] && [ "$(readlink -f "$1" 2>/dev/null || true)" = "$(readlink -f "$2" 2>/dev/null || echo "$2")" ]
}

# Canonical location of $1 itself (parents resolved, a final symlink NOT followed)
canon_loc() { printf '%s/%s' "$(readlink -m -- "$(dirname -- "$1")")" "${1##*/}"; }

# True if the location of prefix item $1 and the data behind GameSaves item $2 are the same path or
# nested ($2 itself resolves back into the prefix). Links DEEPER inside GameSaves are caught by the
# whole-run guard below (no_links_into_prefix), not here.
aliases() {
  local x y
  x="$(canon_loc "$1")"; y="$(readlink -m -- "$2")"
  [ "$x" = "$y" ] || [[ "$x/" == "$y/"* ]] || [[ "$y/" == "$x/"* ]]
}

# merge_item <prefix-item> <gamesaves-item>: resolve one item that exists in the prefix.
# Returns 0 when the prefix item is gone (or will be, in dry run), 1 when it stays.
merge_item() {
  local child="$1" target="$2"
  if links_to "$child" "$target"; then
    do_run rm -- "$child"
    return 0
  fi
  if [ -L "$target" ] && [ ! -e "$target" ]; then
    warn "CONFLICT: $target is a dangling symlink; leaving $child in place."
    return 1
  fi
  if aliases "$child" "$target"; then
    warn "REFUSED: $child and $target resolve to the same data (a symlink loops back); leaving it in place."
    return 1
  fi
  if [ -L "$child" ]; then
    # moving a symlink into GameSaves would make GameSaves point at another prefix (Opus re-audit R2)
    warn "CONFLICT: $child is a symlink to $(readlink -- "$child"); leaving it in place."
    return 1
  fi
  if [ ! -e "$target" ]; then
    do_run mv -- "$child" "$target"
    return 0
  fi
  if is_empty_tree "$child" || is_subset_of "$child" "$target"; then
    do_run rm -rf -- "$child"
    return 0
  fi
  if [ "$DISPLACE" -eq 1 ]; then
    local rel="${child#"$USER_HOME"/}"
    warn "CONFLICT: $rel differs from $target; displacing the prefix copy, GameSaves wins."
    do_run mkdir -p "$(dirname "$DISPLACE_DIR/$rel")"
    do_run mv -- "$child" "$DISPLACE_DIR/$rel"
    return 0
  fi
  warn "CONFLICT: $target already exists with other content; leaving $child in place (--displace moves it aside)."
  return 1
}

info "Prefix:       $PREFIX"
info "Windows user: $WIN_USER"
info "GameSaves:    $GAMESAVES"
if [ "$DRY_RUN" -eq 1 ]; then
  info "Mode: DRY RUN (no changes). Pass --execute to apply."
else
  info "Mode: EXECUTE"
fi
echo

# Whole-run guard: a symlink anywhere in GameSaves that resolves into this prefix makes a "copy" in
# GameSaves be the prefix data itself, so a merge would delete it (Opus re-audit 2026-11-30, R1:
# GameSaves/Roaming/Foo/{x,y} -> prefix Foo/{y,x} with equal content lost both). DESK had 0 links.
no_links_into_prefix() {
  local l t
  [ -d "$GAMESAVES" ] || return 0
  while IFS= read -r -d '' l; do
    t="$(readlink -m -- "$l")"
    if [ "$t" = "$PREFIX" ] || [[ "$t/" == "$PREFIX/"* ]]; then
      echo "[ERROR] $l resolves into the prefix ($t); refusing to merge. Replace that link with real data first." >&2
      return 1
    fi
  done < <(find "$GAMESAVES" -type l -print0)
}
no_links_into_prefix || exit 1

do_run mkdir -p "$GAMESAVES/LocalLow" "$GAMESAVES/Roaming" "$GAMESAVES/Documents" "$GAMESAVES/SavedGames" "$GAMESAVES/Local"

# process_path <prefix-relative-src-dir> <gamesaves-subdir-name>
process_path() {
  local rel="$1"
  local bucket="$2"
  local src="$USER_HOME/$rel"
  local dst="$GAMESAVES/$bucket"

  echo "--- $rel -> GameSaves/$bucket ---"

  if [ -L "$src" ]; then
    if links_to "$src" "$dst"; then
      info "Already linked correctly; skipping."
    else
      warn "Existing symlink points elsewhere: $src -> $(readlink -f "$src" 2>/dev/null || true)"
      warn "Refusing to touch it. Remove it manually and re-run."
    fi
    return 0
  fi

  if [ ! -d "$src" ]; then
    info "Source dir absent; creating symlink directly."
    do_run mkdir -p "$(dirname "$src")"
    do_run ln -s "$dst" "$src"
    return 0
  fi

  if aliases "$src" "$dst"; then
    warn "REFUSED: $dst resolves into $src (a symlink loops back); not touching this bucket."
    return 0
  fi
  do_run mkdir -p "$dst"

  local handled=0 left=0
  shopt -s nullglob dotglob
  local children=( "$src"/* )
  shopt -u nullglob dotglob

  local child
  for child in "${children[@]}"; do
    if merge_item "$child" "$dst/${child##*/}"; then
      handled=$((handled+1))
    else
      left=$((left+1))
    fi
  done

  info "Resolved $handled | conflicts left $left"

  if [ "$left" -eq 0 ]; then
    do_run rmdir -- "$src"
    do_run ln -s "$dst" "$src"
    info "Linked: $src -> $dst"
  else
    warn "Not symlinking $src — $left item(s) remain. Resolve manually (or --displace) and re-run."
  fi
}

# Per-game AppData/Local/<NAME> -> GameSaves/Local/<NAME>
process_local() {
  local name="$1"
  local src="$USER_HOME/AppData/Local/$name"
  local dst="$GAMESAVES/Local/$name"

  if links_to "$src" "$dst"; then
    info "Local/$name: already linked"
    return 0
  fi
  if [ -L "$src" ]; then
    warn "Local/$name: symlink points elsewhere ($(readlink "$src")); refusing to touch it."
    return 0
  fi
  if [ -e "$src" ]; then
    if ! merge_item "$src" "$dst"; then
      warn "Local/$name: not linked."
      return 0
    fi
  elif [ ! -d "$dst" ]; then
    info "Local/$name: in neither the prefix nor GameSaves; nothing to do."
    return 0
  fi
  if [ "$DRY_RUN" -eq 0 ] && { [ -e "$src" ] || [ -L "$src" ]; }; then
    warn "Local/$name: $src still exists after the merge; not linked."
    return 0
  fi
  do_run mkdir -p "$USER_HOME/AppData/Local"
  do_run ln -s "$dst" "$src"
  info "Local/$name: linked -> $dst"
}

process_path "AppData/LocalLow"  "LocalLow"
echo
process_path "AppData/Roaming"   "Roaming"
echo
process_path "Documents"         "Documents"
echo
# Proton creates "Saved Games" as a real dir; Pillars of Eternity saves there (verified 2026-11-22).
process_path "Saved Games"       "SavedGames"
echo

echo "--- AppData/Local/<game> -> GameSaves/Local/<game> ---"
declare -A SEEN=()
LOCAL_NAMES=()
shopt -s nullglob dotglob
for d in "$GAMESAVES/Local"/*/; do d="${d%/}"; LOCAL_NAMES+=("${d##*/}"); done
shopt -u nullglob dotglob
LOCAL_NAMES+=("${LOCAL_ARGS[@]}")
for name in "${LOCAL_NAMES[@]}"; do
  [ -n "${SEEN[$name]:-}" ] && continue
  SEEN[$name]=1
  process_local "$name"
done

echo
if [ "$DRY_RUN" -eq 1 ]; then
  info "Dry run complete. Re-run with --execute to apply."
else
  info "Done."
fi
