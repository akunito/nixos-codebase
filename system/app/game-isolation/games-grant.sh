# games-grant [--check] <slug>... — akunito side: give the games uid read access to the install dirs of the named games
# (all games with no slug). Runs AS akunito, the owner of the ntfs3 volumes (mounted uid=1000), never as root: a root
# walk over a tree akunito can write is a symlink-swap race. -P: never follow symlinks. --check only verifies (the one
# path check; games-session calls it before every launch and grants once when it fails).
# AINF-715: the NTFS roots are 0710 1000:qemu-libvirtd and EA-less dirs 0700 under umask=077, with `acl`: every parent
# needs u:games:x, the game dir r-X recursive + default. ntfs3 gotcha (measured 2026-12-14): a later chmod of a dir
# resets its ACL mask and silently revokes these grants.
# Header (Nix): GAMES_JSON GAMES_USER GAMES_UID ROOTS (space-separated volume roots)
set -euo pipefail
check=0
[ "${1:-}" = --check ] && { check=1; shift; }
slugs=("$@")
[ ${#slugs[@]} -gt 0 ] || mapfile -t slugs < <(jq -r 'keys[]' "$GAMES_JSON")
# effective rwx of the games uid on $1: its ACL entry masked by the ACL mask ("" = no entry)
eff() {
  getfacl -cpn -- "$1" 2>/dev/null | awk -F: -v u="$GAMES_UID" '
    $1 == "user" && $2 == u { p = $3 } $1 == "mask" { m = $3 }
    END { if (p == "") exit; if (m == "") m = "rwx"; o = ""
          for (i = 1; i <= 3; i++) { c = substr(p, i, 1); o = o ((c != "-" && substr(m, i, 1) != "-") ? c : "-") }
          print o }'
}
# prints the first problem on the path root -> dir, returns 1 if there is one
path_ok() {
  local dir=$1 root=$2 p e
  p=$dir
  while [ "$p" != "$root" ]; do
    p=$(dirname "$p"); e=$(eff "$p")
    [[ "$e" == *x* ]] || { echo "games-grant: $GAMES_USER lacks x on $p" >&2; return 1; }
  done
  e=$(eff "$dir")
  [[ "$e" == r?x ]] || { echo "games-grant: $GAMES_USER lacks r-x on $dir (has '${e:-none}')" >&2; return 1; }
}
for slug in "${slugs[@]}"; do
  dir=$(jq -er --arg s "$slug" '.[$s].dir' "$GAMES_JSON") || { echo "games-grant: unknown game $slug" >&2; exit 1; }
  root=""
  # shellcheck disable=SC2086
  for r in $ROOTS; do case "$dir/" in "$r"/*) root=$r ;; esac; done
  [ -n "$root" ] || { echo "games-grant: $dir is not under a configured volume root ($ROOTS)" >&2; exit 1; }
  if [ $check = 1 ]; then path_ok "$dir" "$root" || exit 1; continue; fi
  p=$dir
  while [ "$p" != "$root" ]; do p=$(dirname "$p"); setfacl -P -m "u:$GAMES_USER:x" "$p"; done
  setfacl -P -R -m "u:$GAMES_USER:rX,d:u:$GAMES_USER:rX" "$dir"
  path_ok "$dir" "$root" || { echo "games-grant: grant did not take (volume mounted with acl? owned by you?)" >&2; exit 1; }
  echo "games-grant: $slug ok ($dir)"
done
