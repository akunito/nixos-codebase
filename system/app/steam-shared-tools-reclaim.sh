#!/usr/bin/env bash
# AINF-624 (system/app/shared-steam-library.nix): moves the Steam tools (Proton, Steam Linux Runtime) that the CALLING
# user owns out of the shared library into that user's own library 0, so the guard stops refusing Steam for both users.
# Measured DESK_A 2026-12-01: Steam installs a tool NEXT TO THE GAME in the shared library when that user has no copy of
# it in any library, even with library 0 as default; after the same renames done by hand the guard passed, Steam did NOT
# re-download the tool and the game (UT GOTY, Proton) ran with its prefix in the per-user bind.
# Run as that user by: the Steam wrapper before the guard, a watcher after the wrapper's Steam exits (--after-pid),
# steam-shared-autoupdate-<user> (system timer, every 10 min), or by hand (same command). `--busy` (used by the guard):
# exit 0 while a run holds the lock or something sits in staging.
# Only when no Steam of any user runs, re-checked before EVERY rename (Steam reads every appmanifest of every library);
# only for a tool whose appmanifest and common/<installdir> are both owned by this user. The library has no sticky bit
# and group rwx, so the other member COULD rename the other's items into their own home: only these owner checks stop
# that. A manifest matched by appid must also have a tool installdir (an edited installdir must not move a game), and
# the staged, sanitized manifest is read again before it goes into library 0: exactly one installdir, equal to the dir
# moved with it (plain name, tool regex) and exactly one appid, equal to its file name (the other member could edit it
# between the scan and the move).
# "No Steam running" is per scope: renames that touch the shared library need no Steam of ANY user; staging -> library 0
# or displaced/ only touch this user's private dirs, which the other user's Steam never reads, so only this user's
# Steam stops them (else a staging leftover would block this user for as long as the other one plays).
# Only when fully installed: StateFlags 4, or 6 (= 4 + UpdateRequired: files complete, update pending; aga's
# SteamLinuxRuntime_sniper sits at 6 in steady state, measured 2026-12-01, and leaving it would block Steam for good,
# since Steam must run to update it) and no steamapps/downloading/<appid>. steamapps/temp/<appid> is no signal: an empty
# one stays after installs (aga, 2026-12-01).
# Manifests are read only when regular files (lstat), at most 64 KiB, under `timeout`: a FIFO named appmanifest_*.acf
# would otherwise hang this run and with it the Steam start.
# Sanitize (Diego 2026-12-01, "move + sanitize"): the other gamers member can write every file of a shared tool (files
# rwxrwx--- group gamers, default ACL group::rwx), plant files, symlinks or hardlinks in it, or swap it for a symlink.
# So a tool is first renamed into a private staging dir (~/.local/state/steam-shared-library/staging, 0700), then
# SANITIZED FIRST (chmod -R go-w,g-s, which also narrows the ACL mask, then setfacl -bR), and only then checked: a
# process of the other member whose cwd or dirfd sat inside the tool can create entries until the group write is gone
# (permission is checked on the inode, not the path), and chmod/setfacl skip symlinks, so a check before the sanitize
# would miss what is planted meanwhile. Checks after it: top level a real dir owned by me (a swap to a symlink fails
# here); every inode (symlinks too) owned by me; no group/other write bit and no ACL left; no device/fifo/socket; no
# setuid/setgid file; symlinks only relative and resolving inside the tool; a hardlinked file only when all its links
# are inside the staged item (counted NUL-safe from numbers only). Once these pass, nobody but me can create or rename
# anything in the tree. Measured on aga's library 0, 2026-12-01: Proton - Experimental 1899 symlinks, all relative and
# inside, no hardlinks; SteamLinuxRuntime_4/_sniper: outside var/ only relative, inside symlinks; var/tmp-*/ holds
# pressure-vessel's per-run copy of the runtime (absolute symlinks to /run/host, /etc; 6045/7484 hardlinks into the
# platform files/). var/ is set aside BEFORE the sanitize (displaced, pruned with it), never moved into library 0
# (Proton's run-time files too, see runtime_items): the SLR mtree lists
# "./var type=dir ignore optional" (not part of what Steam verifies), _v2-entry-point `mkdir -p`s it when it logs to a
# file, and pressure-vessel-wrap takes it as --variable-dir. That pressure-vessel recreates a missing var/ on every
# start is NOT measured: hand test (a Proton game after a moved SLR) required.
# A failed check moves the whole staged item to displaced/ (not library 0) with the reason, plus a critical
# notification. Not detectable: content edited in place while the tool sat shared, and writes through any file
# descriptor the other member opened on a file of the tool before the sanitize finished (open fds keep their access
# after chmod); only a Steam "Verify" would catch those (both users have sudo on DESK_A, accepted).
# Renames only (mv --no-copy fails on another filesystem instead of copying), every step checked, never deletes: what
# library 0 already has goes to ~/.local/state/steam-shared-library/displaced/<installdir>-<time>.<rand>/ with
# displaced.txt (pruned after 7 days). An interrupted run (Steam started, crash) leaves its item in staging: the next run
# finishes it through the same sanitize + checks, or sets it aside.
# Config from the nix wrapper: SSL_APPS, SSL_TOOL_RE, SSL_TOOL_IDS, SSL_LIB. Test only (unset by the wrapper): SSL_PROC,
# SSL_TEST_HOOK (eval'd with $phase = prestage | staged-dir | staged | swap ($swapn) | swapdone | swapfinal | aside).
set -u
export LC_ALL=C  # [a-z] and [[:cntrl:]] in the regexes mean ASCII only

apps=${SSL_APPS:?}; re=${SSL_TOOL_RE:?}; ids=" ${SSL_TOOL_IDS:?} "
proc=${SSL_PROC:-/proc}
uid=$(id -u)
lib0="$HOME/.local/share/Steam/steamapps"
st="$HOME/.local/state/steam-shared-library"
disp="$st/displaced"
stage="$st/staging"
lock="$st/reclaim.lock"
after=""
case "${1:-}" in
  --after-pid) after=${2:-}; [[ $after =~ ^[0-9]+$ ]] || { echo "usage: $0 [--after-pid PID | --busy]" >&2; exit 2; } ;;
  --busy)
    [[ -e $lock ]] && ! flock -n "$lock" true && exit 0
    for b in "$stage"/*; do [[ -e $b || -L $b ]] && exit 0; done
    exit 1 ;;
  "") ;;
  *) echo "usage: $0 [--after-pid PID | --busy]" >&2; exit 2 ;;
esac

# Always the journal through logger (the wrapper's stderr is the launcher's, e.g. a KDE app scope, where
# `journalctl -t steam-shared-tools-reclaim` would not find it); stderr too when run by hand on a terminal.
log() {
  logger -t steam-shared-tools-reclaim -- "$*" 2>/dev/null || true
  if [[ -t 2 ]]; then printf 'steam-shared-tools-reclaim: %s\n' "$*" >&2; fi
}
crit=(); notes=()
bad() { log "$1"; crit+=("$1"); }
gone() { [[ ! -e $1 && ! -L $1 ]]; }
there() { [[ -e $1 || -L $1 ]]; }

# readman/parse_man: system/app/steam-manifest-lib.sh, shared with the guard (strict grammar, size, NUL, swap checks)
# shellcheck source=system/app/steam-manifest-lib.sh
source "${SSL_LIB:?}" || exit 1

# Steam processes of any uid (real names on DESK_A 2026-12-01: steam, steamwebhelper, srt-bwrap, srt-logger,
# srt-client-cont; the outer wrapper is "bwrap", too generic: Claude's sandboxes use it). The NixOS wrapper is a bash
# script reached through bin/steam, so its comm is "steam": my own bash ancestors are skipped (the wrapper calls this
# before the guard), any other process with such a name counts, including the other user's wrapper.
declare -A anc=()
ancdone=""
running=""
steam_running() {  # $1 = mine: only this user's processes
  local q c pid p pp k v e o
  running=""
  if [[ -z $ancdone ]]; then
    ancdone=1; p=$$
    while [[ $p =~ ^[0-9]+$ && $p -gt 1 ]]; do
      e=$(readlink "/proc/$p/exe" 2>/dev/null) || e=""
      [[ $e == */bash ]] && anc[$p]=1
      pp=""
      while read -r k v; do [[ $k == PPid: ]] && { pp=$v; break; }; done 2>/dev/null <"/proc/$p/status"
      p=$pp
    done
  fi
  # hidepid / ProtectProc hide the other uid's processes: fail closed (pid 1 is always root's)
  if [[ ${1:-} != mine ]] && ! read -r c 2>/dev/null <"$proc/1/comm"; then running="cannot see other users' processes in $proc (hidepid?)"; return 0; fi
  for q in "$proc"/[0-9]*; do
    pid=${q##*/}
    [[ -n ${anc[$pid]:-} ]] && continue
    read -r c 2>/dev/null <"$q/comm" || continue
    case $c in
      steam|steam.sh|steamwebhelper|steamcmd|steamcmd.sh|steam_monitor|reaper|srt-bwrap|srt-logger|srt-client-cont|pressure-vessel*)
        o=$(stat -c %u -- "$q" 2>/dev/null)
        [[ ${1:-} == mine && $o != "$uid" ]] && continue
        running="$c (pid $pid, uid $o)"; return 0 ;;
    esac
  done
  return 1
}
# Wait BEFORE scanning and locking: the watcher lives as long as the Steam session and must not hold the lock.
if [[ -n $after ]]; then
  tail --pid="$after" -f /dev/null
  # Steam's helpers can outlive the wrapper's process for a few seconds (no pid namespace in the NixOS Steam bwrap)
  for _ in $(seq 20); do steam_running || break; sleep 3; done
fi

# Prune displaced entries older than 7 days (also when nothing else is to do). Entries came through my staging, so
# they are my trees; u+rwx first (find -P: never through a symlink, a symlink entry loses only the link). An entry that
# still cannot be removed is logged once (its inode in prune-failed), not at every run.
if [[ -d $disp && ! -L $disp ]]; then
  pf="$st/prune-failed"
  while IFS= read -r -d '' d; do
    find -P "$d" ! -type l -exec chmod u+rwx {} + 2>/dev/null
    if rm -rf -- "$d" 2>/dev/null; then log "pruned displaced entry older than 7 days: $d"
    else
      ino=$(stat -c %i -- "$d" 2>/dev/null)
      if ! grep -qxF -- "$ino" "$pf" 2>/dev/null; then
        log "FAILED to prune $d (not logged again; remove it by hand)"; printf '%s\n' "$ino" >>"$pf"
      fi
    fi
  done < <(find -P "$disp" -mindepth 1 -maxdepth 1 -mmin +10080 -print0 2>/dev/null)
fi

[[ -d $apps/common && ! -L $apps && ! -L $apps/common ]] || exit 0

# Candidates owned by me. kind: m = manifest (+ dir), o = orphan dir (no manifest in the shared library).
kinds=(); cids=(); cdirs=(); cmans=()
declare -A seen=()
unread=""
for m in "$apps"/appmanifest_*.acf; do
  there "$m" || continue
  # never read a non-regular "manifest" (the guard refuses Steam for it)
  readman "$m" || { unread="$m ($why)"; continue; }
  id=${m##*/appmanifest_}; id=${id%.acf}
  dir=$mf_installdir
  [[ $ids == *" $id "* || ( -n $dir && $dir =~ $re ) ]] || continue
  [[ -n $dir ]] && seen[$dir]=1
  [[ $(stat -c %u -- "$m") == "$uid" ]] || continue
  if [[ ! ( -n $dir && $dir =~ $re ) ]]; then log "$m: appid $id is a Steam tool but installdir '$dir' is not a tool folder: left (check by hand)"; continue; fi
  kinds+=(m); cids+=("$id"); cdirs+=("$dir"); cmans+=("$m")
done
# orphan dirs only when every manifest could be read (one we could not read may name the dir)
[[ -n $unread ]] && log "$unread: not a readable manifest of the strict grammar: orphan tool dirs left this run"
for c in "$apps"/common/*; do
  [[ -z $unread ]] || break
  n=${c##*/}
  there "$c" && [[ -z ${seen[$n]:-} && $n =~ $re && $(stat -c %u -- "$c") == "$uid" ]] || continue
  kinds+=(o); cids+=(""); cdirs+=("$n"); cmans+=("")
done
leftover=0
for b in "$stage"/*; do there "$b" && leftover=1; done
((${#kinds[@]} + leftover)) || exit 0

if [[ ! -d $lib0 ]]; then
  log "no $lib0 (this user never ran Steam): ${#kinds[@]} tool item(s) left in $apps"; exit 0
fi
if ! { mkdir -p "$stage" "$disp" && chmod 700 "$st" "$stage" "$disp"; }; then log "cannot create $stage / $disp: nothing moved"; exit 1; fi
exec 9>>"$lock"
flock -w 30 9 || { log "another reclaim run holds $lock: nothing moved (the guard refuses Steam meanwhile)"; exit 0; }
abort_all=""; abort_shared=""
if steam_running mine; then log "Steam of this user is running ($running): nothing moved now"; exit 0; fi
if steam_running; then
  abort_shared=1
  ((${#kinds[@]})) && log "Steam is running ($running): ${#kinds[@]} shared tool item(s) left in $apps for now"
  ((leftover)) || exit 0
fi

ts=$(date +%Y%m%d-%H%M%S)
rc=0
# mv one item; 0 only when src is gone and dst is there. Steam re-checked before every rename, scope by path (see top):
# once it runs, the affected renames stop for this run (what is in staging is finished by the next run).
mv1() {
  local sh=""
  [[ $1 == "$apps"/* || $2 == "$apps"/* ]] && sh=1
  if [[ -n $abort_all || ( -n $sh && -n $abort_shared ) ]]; then rc=1; return 1; fi
  if steam_running mine; then
    log "Steam of this user started ($running): stopping, the rest is done by the next run"; abort_all=1; abort_shared=1; rc=1; return 1
  fi
  if [[ -n $sh ]] && steam_running; then
    log "Steam started ($running): no more renames in the shared library this run"; abort_shared=1; rc=1; return 1
  fi
  if mv -T --no-copy --update=none-fail -- "$1" "$2" 2>/dev/null && gone "$1" && there "$2"; then return 0; fi
  log "FAILED: mv $1 -> $2"; rc=1; return 1
}
newbox() { mktemp -d "$stage/$1-$ts.XXXXXX"; }  # private container, same filesystem as displaced/
# container -> displaced/, with the reason
todisp() {
  local d="$disp/${1##*/}"
  if mv1 "$1" "$d"; then
    printf 'from: %s\nreason: %s\nmoved: %s\n' "$apps" "$2" "$(date -Is)" >"$d/displaced.txt" 2>/dev/null
    return 0
  fi
  log "$1 stays in staging (the next run finishes or sets it aside; the guard refuses Steam meanwhile)"; return 1
}
lib0manifest_for() { # installdir -> 0 if some library-0 manifest names it
  local f
  for f in "$lib0"/appmanifest_*.acf; do
    readman "$f" && [[ $mf_installdir == "$1" ]] && return 0
  done
  return 1
}
# checks on a SANITIZED staged tool tree ($1) with its set-aside var/ ($2, may be absent); sets why
check_tree() {
  local t=$1 q=$2 x r tr key
  why=""
  if [[ -L $t || ! -d $t ]]; then why="not a real directory once moved (swapped for a symlink?)"; return 1; fi
  if [[ $(stat -c %u -- "$t") != "$uid" ]]; then why="top level not owned by me once moved"; return 1; fi
  x=$(find -P "$t" ! -uid "$uid" -print -quit 2>&1); [[ -z $x ]] || { why="owned by another user: $x"; return 1; }
  x=$(find -P "$t" ! -type l -perm /022 -print -quit 2>&1); [[ -z $x ]] || { why="group/other write left: $x"; return 1; }
  x=$(getfacl -R -P -s -p -- "$t" 2>&1 | head -c 300); [[ -z $x ]] || { why="ACL left: $x"; return 1; }
  x=$(find -P "$t" \( -type b -o -type c -o -type p -o -type s \) -print -quit 2>&1); [[ -z $x ]] || { why="device/fifo/socket: $x"; return 1; }
  x=$(find -P "$t" -type f -perm /6000 -print -quit 2>&1); [[ -z $x ]] || { why="setuid/setgid file: $x"; return 1; }
  x=$(find -P "$t" -type l -lname '/*' -print -quit 2>&1); [[ -z $x ]] || { why="absolute symlink: $x"; return 1; }
  tr=$(realpath -e -- "$t") || { why="cannot resolve $t"; return 1; }
  while IFS= read -r -d '' r; do
    [[ $r == "$tr" || $r == "$tr"/* ]] || { why="symlink resolving outside the tool: -> $r"; return 1; }
  done < <(find -P "$t" -type l -print0 | xargs -0 -r realpath -m -z --)
  # every link of a hardlinked file inside the staged item (tree + its var/); records hold numbers only, NUL-ended
  key=$(find -P "$t" ${q:+"$q"} -type f -links +1 -printf '%D:%i %n\0' | awk 'BEGIN {RS="\0"} NF == 2 {c[$1]++; n[$1]=$2} END {for (k in c) if (c[k] != n[k]) {print k; exit}}')
  if [[ -n $key ]]; then
    x=$(find -P "$t" -inum "${key#*:}" -print -quit 2>/dev/null)
    why="hardlinked from outside the tool: $x"; return 1
  fi
  return 0
}
check_manifest() {
  why=""
  if [[ -L $1 || ! -f $1 ]]; then why="manifest not a regular file once moved"; return 1; fi
  if [[ $(stat -c %u -- "$1") != "$uid" ]]; then why="manifest not owned by me once moved"; return 1; fi
  if [[ $(stat -c %h -- "$1") != 1 ]]; then why="manifest has other hardlinks"; return 1; fi
  if [[ -n $(find -P "$1" -perm /022 -print) || -n $(getfacl -P -s -p -- "$1" 2>&1) ]]; then why="manifest still writable by others"; return 1; fi
  return 0
}
# the staged, sanitized manifest $1 must describe tool dir $2 and carry appid $3 (its file name)
verify_manifest() {
  local d a
  why=""
  readman "$1" || { why="manifest rejected once moved: $why"; return 1; }
  d=$mf_installdir; a=$mf_appid
  [[ $d == "$2" && $d != */* && $d != . && $d != .. && $d =~ $re ]] || { why="manifest installdir '$d' is not the tool dir '$2'"; return 1; }
  [[ $a == "$3" ]] || { why="manifest appid '$a' does not match its file name ($3)"; return 1; }
}
# Created at run time inside a tool, set aside BEFORE the sanitize (another user's files there would make chmod fail and
# discard a good tool) and never moved into library 0. Measured on aga's trees 2026-12-01: SLR var/ (see top);
# Proton - Experimental: dist.lock (proton's FileLock, filelock.py opens it O_CREAT) and __pycache__/ (bytecode of
# filelock/steampipe_fixups; Python rewrites it, and a .pyc edited by the other member would run as this user).
# Not "set aside only when not mine": aga's real var/ is hers (pressure-vessel creates it as the user running the game, measured
# 2026-12-01), it holds absolute symlinks, and kept in the tree it would fail the checks and discard every used SLR.
runtime_items=(var __pycache__ dist.lock)
is_rt() { local x; for x in "${runtime_items[@]}"; do [[ $1 == "$x" ]] && return 0; done; return 1; }
# shellcheck disable=SC2034  # phase/swapn are read by the eval'd test hook
hook() { phase=$1; if [[ -n ${SSL_TEST_HOOK:-} ]]; then eval "$SSL_TEST_HOOK"; fi; }
# Move the tool's own entries of staged dir $2 into a fresh dir of mine ($1/.tool-new); the old top level, left with
# the run-time items, becomes $1/runtime.set-aside; then .tool-new takes the tool's name. A run-time dir of the other
# user cannot be renamed to another parent by me when I cannot write it (its ".." changes; measured in the test with a
# foreign-owned dir: EACCES), my own top-level entries can. Idempotent: an interrupted swap (.tool-new present, the old
# top level present or already set aside) is resumed from where it stopped.
swap_runtime() {
  local b=$1 sd=$2 nd="$1/.tool-new" q="$1/runtime.set-aside" dq e r has="" i=0
  # lstat the staged top level before looking at anything below it
  if there "$sd" && [[ -L $sd || ! -d $sd || $(stat -c %u -- "$sd") != "$uid" ]]; then return 1; fi
  if there "$nd"; then
    [[ -L $nd || ! -d $nd || $(stat -c %u -- "$nd") != "$uid" ]] && return 1
  else
    for r in "${runtime_items[@]}"; do there "$sd/$r" && has=1; done
    [[ -n $has ]] || return 0
    mkdir "$nd" || return 1
  fi
  if there "$sd"; then
    for e in "$sd"/* "$sd"/.[!.]* "$sd"/..?*; do
      there "$e" || continue
      r=${e##*/}; is_rt "$r" && continue
      # shellcheck disable=SC2034
      swapn=$i; hook swap
      mv1 "$e" "$nd/$r" || return 1
      i=$((i + 1))
    done
    hook swapdone
    dq=$q; there "$q" && dq="$q/again.$(date +%s%N)"
    { mkdir -p "${dq%/*}" && mv1 "$sd" "$dq"; } || return 1
    hook swapfinal
  fi
  mv1 "$nd" "$sd"
}
# staged container $1 -> library 0: $2 label, $3 staged dir or "", $4 staged manifest or "", $5 dir dst, $6 manifest dst,
# $7 the tool dir name the manifest must describe
finish() {
  local b=$1 label=$2 sd=$3 sm=$4 q="$1/runtime.set-aside" sane=1 mid
  hook staged
  if [[ -n $sd ]]; then
    # lstat checks before enumerating anything below it live in swap_runtime; again after it (a swap must not be followed)
    if ! swap_runtime "$b" "$sd"; then
      if [[ -n $abort_all ]]; then log "$label: stopped while setting run-time files aside; the next run resumes it"; return 1; fi
      bad "$label: NOT moved into library 0, setting its run-time files aside failed (swapped?); set aside in $disp/${b##*/}"
      todisp "$b" "could not set run-time files aside"; return 1
    fi
    if [[ -L $sd || ! -d $sd || $(stat -c %u -- "$sd") != "$uid" ]]; then
      bad "$label: NOT moved into library 0, the shared copy was not my real directory once moved (swapped?); set aside in $disp/${b##*/}"
      todisp "$b" "failed check: top level not my real directory"; return 1
    fi
  fi
  [[ -d $q ]] || q=""  # also set when an interrupted run already set them aside (their hardlink partners count inside)
  hook aside
  # sanitize first: go-w (also narrows the ACL mask) closes the write window of held cwds/dirfds, then the ACLs go
  if [[ -n $sd ]]; then chmod -R go-w,g-s -- "$sd" 2>/dev/null || sane=0; setfacl -R -P -b -- "$sd" 2>/dev/null || sane=0; fi
  if [[ -n $sm ]]; then chmod go-w -- "$sm" 2>/dev/null || sane=0; setfacl -b -- "$sm" 2>/dev/null || sane=0; fi
  if [[ -n $sd ]] && ! check_tree "$sd" "$q"; then
    bad "$label: NOT moved into library 0, the shared copy failed a check ($why); set aside in $disp/${b##*/}"
    todisp "$b" "failed check: $why"; return 1
  fi
  if [[ -n $sm ]]; then
    mid=${sm##*/appmanifest_}; mid=${mid%.acf}
    if ! check_manifest "$sm" || ! verify_manifest "$sm" "$7" "$mid"; then
      bad "$label: NOT moved into library 0 ($why); set aside in $disp/${b##*/}"
      todisp "$b" "failed check: $why"; return 1
    fi
  fi
  if [[ $sane == 0 ]]; then
    bad "$label: NOT moved into library 0, removing ACLs/group write failed; set aside in $disp/${b##*/}"
    todisp "$b" "sanitize failed"; return 1
  fi
  mkdir -p "$lib0/common" || { log "cannot create $lib0/common"; todisp "$b" "library 0 not writable"; rc=1; return 1; }
  if [[ -n $sd ]]; then mv1 "$sd" "$5" || { todisp "$b" "rename into library 0 failed"; return 1; }; fi
  if [[ -n $sm ]]; then mv1 "$sm" "$6" || { todisp "$b" "rename into library 0 failed (its dir is already in library 0)"; return 1; }; fi
  if [[ -n $q ]]; then todisp "$b" "run-time files of $label (var/, __pycache__/, dist.lock), not moved into library 0"
  else rmdir -- "$b" 2>/dev/null || todisp "$b" "leftovers"; fi
  notes+=("$label"); log "$label: checked and moved into $lib0"
}
stopped_or_disp() {
  if [[ -n $abort_shared || -n $abort_all ]]; then
    rmdir -- "$1" 2>/dev/null || log "${1##*/}: left in staging, the next run finishes it"
  else todisp "$1" "move into staging failed"; fi
}
# shared items -> staging -> library 0: $1 label, $2 dir src or "", $3 manifest src or "", $4 dir dst, $5 manifest dst
install() {
  local b sd="" sm=""
  b=$(newbox "$dir") || { log "$1: cannot create a staging dir, left"; rc=1; return 1; }
  # stopped by a starting Steam: the box stays in staging (the leftover path finishes a dir-only box; the manifest
  # still shared then completes library 0 at a later run); any other failure sets it aside
  if [[ -n $2 ]]; then sd="$b/$dir"; mv1 "$2" "$sd" || { stopped_or_disp "$b"; return 1; }; fi
  hook staged-dir
  if [[ -n $3 ]]; then sm="$b/${3##*/}"; mv1 "$3" "$sm" || { stopped_or_disp "$b"; return 1; }; fi
  finish "$b" "$1" "$sd" "$sm" "$4" "$5" "$dir"
}
# set items aside: $1 reason, then "src name" pairs
aside() {
  local why=$1 b; shift
  b=$(newbox "$dir") || { log "$dir: cannot create a staging dir, left"; rc=1; return 1; }
  while (($#)); do mv1 "$1" "$b/$2" || { todisp "$b" "$why (incomplete)"; return 1; }; shift 2; done
  todisp "$b" "$why" && log "$dir: $why: set aside in $disp/${b##*/}"
}

# Leftovers of an interrupted run: finished through the same swap + sanitize + checks when library 0 has room, else set
# aside with a critical notification. The box name is "<installdir>-<YYYYmmdd-HHMMSS>.<6 chars>" (newbox).
leftaside() { bad "staging leftover ${1##*/} NOT moved into library 0 ($2); set aside in $disp"; todisp "$1" "staging leftover: $2"; }
for b in "$stage"/*; do
  there "$b" || continue
  [[ -n $abort_all ]] && break
  if [[ -L $b || ! -d $b ]]; then leftaside "$b" "unexpected staging entry"; continue; fi
  bdir=""; [[ ${b##*/} =~ ^(.+)-[0-9]{8}-[0-9]{6}\.[A-Za-z0-9]{6}$ ]] && bdir=${BASH_REMATCH[1]}
  sd=""; sm=""; other=""; hasnd=""
  for e in "$b"/* "$b"/.[!.]* "$b"/..?*; do
    there "$e" || continue
    case ${e##*/} in
      appmanifest_*.acf) if [[ -z $sm ]]; then sm=$e; else other=1; fi ;;
      runtime.set-aside) ;;
      .tool-new) hasnd=1 ;;
      *) if [[ -z $sd && ( -z $bdir || ${e##*/} == "$bdir" ) ]]; then sd=$e; else other=1; fi ;;
    esac
  done
  # interrupted between the two final renames of swap_runtime: the old top level is set aside, the tool is .tool-new
  if [[ -n $hasnd && -z $sd ]]; then if [[ -n $bdir ]]; then sd="$b/$bdir"; else other=1; fi; fi
  dir=${sd##*/}; id=${sm##*/appmanifest_}; id=${id%.acf}
  LD="$lib0/common/$dir"; LM="$lib0/appmanifest_$id.acf"
  if [[ -n $other || ( -z $sd && -z $sm ) || ( -n $sd && ! $dir =~ $re ) ]]; then leftaside "$b" "not a single tool"; continue; fi
  if [[ -n $sm ]]; then
    readman "$sm" && sdir=$mf_installdir || sdir=""
    if [[ -z $sd ]]; then dir=$sdir; LD="$lib0/common/$dir"; fi
    if ! [[ $sdir == "$dir" && $sdir =~ $re ]]; then leftaside "$b" "its manifest does not describe the tool dir $dir"; continue; fi
  fi
  if { [[ -n $sd ]] && there "$LD"; } || { [[ -n $sm ]] && there "$LM"; } || { [[ -z $sd ]] && gone "$LD"; }; then
    leftaside "$b" "library 0 already has it (or its dir is missing)"; continue
  fi
  log "finishing the staging leftover ${b##*/}"
  finish "$b" "${dir:-appid $id}" "$sd" "$sm" "${sd:+$LD}" "${sm:+$LM}" "$dir"
done

for i in "${!kinds[@]}"; do
  [[ -n $abort_shared ]] && break
  k=${kinds[$i]}; id=${cids[$i]}; dir=${cdirs[$i]}; m=${cmans[$i]}
  label="${dir:-appid $id}"
  if [[ -z $dir ]]; then log "$m: no installdir, left (check by hand)"; continue; fi
  if [[ $dir == */* || $dir == . || $dir == .. ]]; then log "$m: installdir '$dir' is not a plain folder name, left"; continue; fi
  S="$apps/common/$dir"; LD="$lib0/common/$dir"; LM=""
  if [[ -L $S ]]; then log "$S is a symlink, left"; continue; fi
  if there "$S" && [[ ! -d $S ]]; then log "$S is not a directory, left"; continue; fi
  if there "$S" && [[ $(stat -c %u -- "$S") != "$uid" ]]; then log "$label: $S is owned by uid $(stat -c %u -- "$S"), not me: left for its owner"; continue; fi
  if [[ $k == m ]]; then
    LM="$lib0/appmanifest_$id.acf"
    if ! readman "$m"; then log "$m: $why, left"; continue; fi
    flags=$mf_flags
    if [[ $flags != 4 && $flags != 6 ]]; then log "$label: StateFlags=$flags (not fully installed), left: the guard keeps refusing Steam; set it aside by hand (see the refusal)"; continue; fi
    if there "$apps/downloading/$id"; then log "$label: $apps/downloading/$id exists (download in progress), left"; continue; fi
    hook prestage
    if there "$S"; then
      if gone "$LD" && gone "$LM"; then install "$label" "$S" "$m" "$LD" "$LM"
      elif there "$LD" && there "$LM"; then aside "library 0 already has $label: shared copy" "$S" "$dir" "$m" "${m##*/}"
      elif there "$LD"; then
        # library 0 has the dir but no manifest: Steam does not use it (it reinstalls next to the game); the shared
        # pair is the complete, described copy
        aside "library 0 had $dir without a manifest (unused by Steam), replaced by the shared copy" "$LD" "$dir" && install "$label" "$S" "$m" "$LD" "$LM"
      elif there "$lib0/downloading/$id"; then
        log "$label: library 0 has its manifest and $lib0/downloading/$id (a download there), left"
      else
        # library 0 has the manifest but not the files: complete it with the shared pair, whose manifest matches them
        aside "library 0 had appmanifest_$id.acf without its files, replaced by the shared copy" "$LM" "${LM##*/}" && install "$label" "$S" "$m" "$LD" "$LM"
      fi
    elif there "$LD" && gone "$LM"; then
      # half-done earlier run (dir already in library 0, manifest still shared): the manifest completes library 0
      install "$label" "" "$m" "" "$LM"
    else
      aside "shared appmanifest_$id.acf without files (library 0 has its own manifest or no files at all)" "$m" "${m##*/}"
    fi
  else
    if gone "$LD" && lib0manifest_for "$dir"; then install "$label" "$S" "" "$LD" ""
    else aside "shared $dir without a manifest (library 0 has that dir, or no manifest names it)" "$S" "$dir"; fi
  fi
done

# the timer's system service (User=) has no session env; the user's own bus is reachable under ProtectSystem=strict
if [[ -z ${DBUS_SESSION_BUS_ADDRESS:-} && -S /run/user/$uid/bus ]]; then export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus"; fi
if ((${#crit[@]})); then
  printf -v j '%s\n' "${crit[@]}"
  notify-send -u critical -a Steam "Shared Steam library: Steam tool NOT moved" "${j%$'\n'} (journalctl -t steam-shared-tools-reclaim)" 2>/dev/null || true
fi
if ((${#notes[@]})); then
  printf -v j '%s, ' "${notes[@]}"
  notify-send -a Steam "Shared Steam library: Steam tools moved back" "Moved to your own Steam library: ${j%, }." 2>/dev/null || true
fi
exit $rc
