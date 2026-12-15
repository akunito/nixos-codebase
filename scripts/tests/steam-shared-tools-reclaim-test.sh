#!/usr/bin/env bash
# Test of system/app/steam-shared-tools-reclaim.sh (AINF-624) on a fake shared library + fake library 0 in a temp dir.
# Tool regex + appids come from system/app/shared-steam-library-tools.nix (the module's own definitions, nix eval --file).
# REAL vs STUBBED: "another user's" files are REALLY owned by another uid (a subuid, made with
# `unshare --map-auto --map-root-user chown`; needs /etc/subuid for this user, as on DESK). Running Steam is a fake /proc
# (SSL_PROC) except case 10 (real /proc; fails if a real Steam runs here). The other user acting between scan and move, or
# between the rename into staging and the sanitize (a held cwd/dirfd), is SSL_TEST_HOOK ($phase prestage|staged|aside).
# notify-send and logger are stubs (nothing reaches desktop/journal); case 22 also stubs setfacl/chmod (real + exit 1).
# The helper runs with the EXACT PATH of the built wrapper and the nix guard is the built `check` script, both from
# `nix build git+file://<repo>#nixosConfigurations.DESK_A.config.programs.steam.package` (case 32 patches only the
# guard's library path, its root-owner check of compatdata/shadercache and notify-send).
# Usage: bash scripts/tests/steam-shared-tools-reclaim-test.sh [workdir]   (default: mktemp -d; removed on success)
# shellcheck disable=SC2016,SC2034,SC2097,SC2098,SC2329,SC2012,SC1090,SC2154  # assertions are eval'd strings; env passed by assignment
set -u
here=$(cd "$(dirname "$0")/../.." && pwd)
script="$here/system/app/steam-shared-tools-reclaim.sh"
tools="$here/system/app/shared-steam-library-tools.nix"
RE=$(nix eval --raw --file "$tools" toolDirRe) || { echo "nix eval toolDirRe failed"; exit 2; }
IDS=$(nix eval --raw --file "$tools" toolIds --apply 'l: builtins.concatStringsSep " " l') || { echo "nix eval toolIds failed"; exit 2; }
W=${1:-$(mktemp -d)}
mkdir -p "$W"
bashp=$(command -v bash)  # absolute shebangs: the wrapper PATH has no bash/env; with #!/usr/bin/env the comm becomes "bash"
sp_out=$(nix build --no-link --print-out-paths --no-write-lock-file "git+file://$here#nixosConfigurations.DESK_A.config.programs.steam.package" 2>/dev/null | tail -n1)
wbin=$(readlink -f "$sp_out/bin/steam" 2>/dev/null)
GUARD=$(grep -o '/nix/store/[a-z0-9]*-steam-shared-library-check' "$wbin" 2>/dev/null | head -n1)
RECL=$(grep -o '/nix/store/[a-z0-9]*-steam-shared-tools-reclaim/bin/steam-shared-tools-reclaim' "$wbin" 2>/dev/null | head -n1)
WPATH=$(sed -n 's/^export PATH=//p' "$RECL" 2>/dev/null)
[[ -n $GUARD && -n $WPATH ]] || { echo "could not build/extract the Steam wrapper, guard and reclaim PATH"; exit 2; }
echo "wrapper: $wbin"
fails=0; passes=0
ok() { if eval "$2"; then echo "PASS  $1"; passes=$((passes + 1)); else echo "FAIL  $1   [$2]"; fails=$((fails + 1)); fi; }
asroot() { unshare --map-auto --map-root-user "$@"; }  # root in a user namespace: inner uid 1000 = a real foreign subuid
foreign() { asroot chown -h 1000:1000 "$@"; }
FUID=$(f="$W/.probe"; touch "$f"; foreign "$f"; stat -c %u "$f"; rm -f "$f")
[[ -n $FUID && $FUID != "$(id -u)" ]] || { echo "cannot create files of another uid (unshare --map-auto): $FUID"; exit 2; }
echo "foreign uid for the 'other user': $FUID (real)"

stub="$W/stub"; mkdir -p "$stub"
printf '#!%s\nprintf "%%s|" "$@" >>"$STUB_LOG/notify.log"; echo >>"$STUB_LOG/notify.log"\n' "$bashp" >"$stub/notify-send"
printf '#!%s\nprintf "%%s " "$@" >>"$STUB_LOG/logger.log"; echo >>"$STUB_LOG/logger.log"\n' "$bashp" >"$stub/logger"
# the other user acting: plant <kind> <path> as the foreign uid (absolute, the helper's PATH has no newuidmap/sh)
{ printf '#!%s\nexport PATH=%q\n' "$bashp" "$PATH"; cat <<'EOS'
case $1 in
  link) ln -s /etc/passwd "$2" && unshare --map-auto --map-root-user chown -h 1000:1000 "$2" ;;
  file) echo evil >"$2" && unshare --map-auto --map-root-user chown 1000:1000 "$2" ;;
esac
EOS
} >"$stub/plant"
chmod +x "$stub/notify-send" "$stub/logger" "$stub/plant"

manifest() { # file id installdir flags
  printf '"AppState"\n{\n\t"appid"\t\t"%s"\n\t"universe"\t\t"1"\n\t"name"\t\t"%s"\n\t"StateFlags"\t\t"%s"\n\t"installdir"\t\t"%s"\n\t"AutoUpdateBehavior"\t\t"0"\n}\n' "$2" "$3" "$4" "$3" >"$1"
}
# exact shape of aga's real appmanifest_4183110.acf / _228980.acf (DESK_A 2026-12-01, read-only; numbers changed), incl.
# the nested InstallScripts with escaped backslashes
realman() { # file id installdir
  printf '"AppState"\n{\n\t"appid"\t\t"%s"\n\t"universe"\t\t"1"\n\t"name"\t\t"Steam Linux Runtime 4.0"\n\t"StateFlags"\t\t"4"\n\t"installdir"\t\t"%s"\n\t"lastupdated"\t\t"1796059173"\n\t"SizeOnDisk"\t\t"1"\n\t"StagingSize"\t\t"0"\n\t"buildid"\t\t"2"\n\t"AutoUpdateBehavior"\t\t"0"\n\t"InstalledDepots"\n\t{\n\t\t"4183111"\n\t\t{\n\t\t\t"manifest"\t\t"3"\n\t\t\t"size"\t\t"4"\n\t\t}\n\t}\n\t"InstallScripts"\n\t{\n\t\t"228989"\t\t"_CommonRedist\\\\vcredist\\\\2022\\\\installscript.vdf"\n\t}\n\t"UserConfig"\n\t{\n\t}\n\t"MountedConfig"\n\t{\n\t}\n}\n' "$2" "$3" >"$1"
}
# fresh case dir: shared lib (group-shared modes + default ACLs like the real one) with a game, a "Proton Pulse" game,
# Proton Experimental (4, internal relative symlinks), SLR_4 (6, pressure-vessel-like var/); library 0 empty
setup() {
  C="$W/$1"; [[ -e $C ]] && asroot rm -rf "$C"; mkdir -p "$C"
  A="$C/lib/steamapps"; H="$C/home"; L0="$H/.local/share/Steam/steamapps"; P="$C/proc"; ST="$H/.local/state/steam-shared-library"
  mkdir -p "$A/common" "$A/compatdata" "$A/shadercache" "$A/downloading" "$A/temp" "$L0" "$P/1" "$C/outside"
  echo systemd >"$P/1/comm"; echo secret >"$C/outside/target"
  mkdir -p "$A/common/Unreal Tournament/System"; echo game >"$A/common/Unreal Tournament/System/UT.exe"; manifest "$A/appmanifest_13240.acf" 13240 "Unreal Tournament" 4
  mkdir -p "$A/common/Proton Pulse"; manifest "$A/appmanifest_999001.acf" 999001 "Proton Pulse" 4
  local px="$A/common/Proton - Experimental"
  mkdir -p "$px/files/lib/wine" "$px/files/bin"; echo shared >"$px/proton"; echo wine >"$px/files/bin/wine64"
  ln -s ../../bin/wine64 "$px/files/lib/wine/wine64"; ln -s files/bin "$px/bin"
  manifest "$A/appmanifest_1493710.acf" 1493710 "Proton - Experimental" 4
  local sl="$A/common/SteamLinuxRuntime_4"
  mkdir -p "$sl/platform/files/usr" "$sl/var/tmp-ABC123/usr"; echo run >"$sl/run"; echo lib >"$sl/platform/files/usr/libc.so"
  ln "$sl/platform/files/usr/libc.so" "$sl/var/tmp-ABC123/usr/libc.so"; ln -s /run/host/etc "$sl/var/tmp-ABC123/etc"; : >"$sl/var/.ref"
  manifest "$A/appmanifest_4183110.acf" 4183110 "SteamLinuxRuntime_4" 6
  chmod -R g+rwX "$A"; find "$A" -type d -exec chmod g+s {} + -exec setfacl -m d:g::rwX,d:m::rwX,d:o::- {} +; setfacl -R -m m::rwx "$A/common"
}
run() {
  : >"$C/notify.log"; : >"$C/logger.log"
  local extra=(); [[ -n ${HOOK:-} ]] && extra=(SSL_TEST_HOOK="$HOOK")
  env -i HOME="$H" PATH="${EXTRA_STUB:+$EXTRA_STUB:}$stub:$WPATH" STUB_LOG="$C" SSL_APPS="$A" SSL_TOOL_RE="$RE" SSL_TOOL_IDS="$IDS" SSL_LIB="$here/system/app/steam-manifest-lib.sh" SSL_PROC="${PROC_OVERRIDE-$P}" \
    "${extra[@]}" "$bashp" "$script" "$@" 2>"$C/err"
  rcode=$?
  sed 's/^/      | /' "$C/logger.log"
}
games_intact() { [[ -f "$A/common/Unreal Tournament/System/UT.exe" && -f $A/appmanifest_13240.acf && -d "$A/common/Proton Pulse" && -f $A/appmanifest_999001.acf ]]; }
inlib0() { [[ -f $L0/appmanifest_$1.acf && ! -e $A/appmanifest_$1.acf ]]; }
disp_has() { compgen -G "$ST/displaced/$1" >/dev/null; }
none_in_lib0() { [[ -z $(ls -A "$L0") || $(ls -A "$L0") == common && -z $(ls -A "$L0/common") ]]; }

echo "== 1 move ok (StateFlags 4 and 6), sanitized; games and 'Proton Pulse' untouched"
setup 1; run
ok "rc 0" '[[ $rcode == 0 ]]'
ok "Proton Experimental dir + manifest in library 0" 'inlib0 1493710 && [[ -f "$L0/common/Proton - Experimental/proton" && ! -e "$A/common/Proton - Experimental" ]]'
ok "internal relative symlinks kept" '[[ $(cat "$L0/common/Proton - Experimental/files/lib/wine/wine64") == wine && -L "$L0/common/Proton - Experimental/bin" ]]'
ok "SLR_4 (StateFlags 6) moved" 'inlib0 4183110 && [[ -f $L0/common/SteamLinuxRuntime_4/platform/files/usr/libc.so ]]'
ok "SLR var/ set aside, not in library 0" '[[ ! -e $L0/common/SteamLinuxRuntime_4/var ]] && disp_has "SteamLinuxRuntime_4-*/runtime.set-aside/var/tmp-ABC123"'
ok "no ACLs left in library 0 items" '[[ -z $(getfacl -R -P -s --absolute-names "$L0" 2>/dev/null) ]]'
ok "no group/other write, no setgid dir" '[[ -z $(find "$L0/common" "$L0"/appmanifest_* ! -type l \( -perm /022 -o -type d -perm -2000 \) -print) ]]'
ok "staging empty" '[[ -z $(ls -A "$ST/staging") ]]'
ok "games + Proton Pulse untouched" games_intact
ok "notification sent, none critical" 'grep -q "Moved to your own Steam library: Proton - Experimental, SteamLinuxRuntime_4" "$C/notify.log" && ! grep -q critical "$C/notify.log"'
ok "every action logged via logger" 'grep -q "Proton - Experimental: checked and moved" "$C/logger.log" && grep -q "SteamLinuxRuntime_4: checked and moved" "$C/logger.log"'
run
ok "second run: silent no-op" '[[ $rcode == 0 && ! -s $C/logger.log && ! -s $C/notify.log ]]'

echo "== 2 library 0 already has the tool -> shared copy displaced, library 0 untouched"
setup 2
mkdir -p "$L0/common/Proton - Experimental"; echo mine >"$L0/common/Proton - Experimental/proton"; manifest "$L0/appmanifest_1493710.acf" 1493710 "Proton - Experimental" 4
run
ok "shared copy in displaced with reason" 'disp_has "Proton - Experimental-*/Proton - Experimental/proton" && disp_has "Proton - Experimental-*/appmanifest_1493710.acf" && grep -q "already has" "$ST"/displaced/"Proton - Experimental-"*/displaced.txt'
ok "shared copy gone, library 0 copy untouched" '[[ ! -e "$A/common/Proton - Experimental" && ! -e $A/appmanifest_1493710.acf && $(cat "$L0/common/Proton - Experimental/proton") == mine ]]'

echo "== 3 partial: StateFlags 1026 left; StateFlags 4 + downloading/<id> left"
setup 3; manifest "$A/appmanifest_1493710.acf" 1493710 "Proton - Experimental" 1026; mkdir -p "$A/downloading/4183110"; run
ok "both left in place, reasons logged, no notification" '[[ -f $A/appmanifest_1493710.acf && -f $A/appmanifest_4183110.acf ]] && none_in_lib0 && grep -q "StateFlags=1026" "$C/logger.log" && grep -q "downloading/4183110 exists" "$C/logger.log" && [[ ! -s $C/notify.log ]]'

echo "== 4 tool owned by the other user (REAL foreign uid): nothing moved, silent"
setup 4; foreign "$A/appmanifest_1493710.acf" "$A/common/Proton - Experimental"; foreign "$A/appmanifest_4183110.acf"; run
ok "rc 0, nothing moved, silent" '[[ $rcode == 0 && -f $A/appmanifest_1493710.acf && -f $A/appmanifest_4183110.acf && ! -s $C/logger.log ]] && none_in_lib0'

echo "== 5 Steam running / /proc hidden"
setup 5; mkdir -p "$P/999999901"; echo steamwebhelper >"$P/999999901/comm"; run
ok "steamwebhelper -> nothing moved" '[[ -f $A/appmanifest_1493710.acf ]] && none_in_lib0 && grep -q "running (steamwebhelper" "$C/logger.log"'
setup 5b; mkdir -p "$P/999999902"; echo srt-bwrap >"$P/999999902/comm"; run
ok "srt-bwrap -> nothing moved" '[[ -f $A/appmanifest_1493710.acf ]] && none_in_lib0'
setup 5c; rm -rf "$P/1"; run
ok "no /proc/1 (hidepid) -> fail closed" '[[ -f $A/appmanifest_1493710.acf ]] && none_in_lib0 && grep -q "cannot see other users" "$C/logger.log"'
setup 5d; mkdir -p "$P/999999903"; echo bwrap >"$P/999999903/comm"; run
ok "plain bwrap is not Steam -> moved" 'inlib0 1493710'

echo "== 6 library 0 missing: nothing"
setup 6; rm -rf "$H/.local/share/Steam"; run
ok "nothing moved, no state dir" '[[ $rcode == 0 && -f $A/appmanifest_1493710.acf && ! -e $H/.local/share/Steam && ! -e $H/.local/state ]] && grep -q "never ran Steam" "$C/logger.log"'

echo "== 7 symlinks and odd names left"
setup 7
rm -rf "$A/common/SteamLinuxRuntime_4"; ln -s "$C/outside" "$A/common/SteamLinuxRuntime_4"
mv "$A/appmanifest_1493710.acf" "$C/real.acf"; ln -s "$C/real.acf" "$A/appmanifest_1493710.acf"
manifest "$A/appmanifest_2180100.acf" 2180100 "SteamLinuxRuntime/../../evil" 4; manifest "$A/appmanifest_2805730.acf" 2805730 "Some Game" 4
run
ok "symlinked tool dir left" '[[ -L $A/common/SteamLinuxRuntime_4 && -f $A/appmanifest_4183110.acf ]]'
ok "symlinked manifest left" '[[ -L $A/appmanifest_1493710.acf && -d "$A/common/Proton - Experimental" ]]'
ok "odd installdir left (tool regex matches, not a plain name)" '[[ -f $A/appmanifest_2180100.acf ]] && grep -q "not a plain folder name" "$C/logger.log"'
ok "tool appid with a non-tool installdir left" '[[ -f $A/appmanifest_2805730.acf ]] && grep -q "2805730.acf: appid 2805730 is a Steam tool but installdir" "$C/logger.log"'
ok "nothing written outside, nothing in library 0" '[[ $(ls -A "$C/outside") == target ]] && none_in_lib0'

echo "== 8 half-done: manifest-only (dir already in library 0); orphan dirs"
setup 8
mkdir -p "$L0/common"; mv -T "$A/common/Proton - Experimental" "$L0/common/Proton - Experimental"
manifest "$L0/appmanifest_1628350.acf" 1628350 "SteamLinuxRuntime_sniper" 4
mkdir -p "$A/common/SteamLinuxRuntime_sniper" "$A/common/Proton 8.0"
run
ok "3a: manifest completes library 0 (the dir there is the one it describes)" 'inlib0 1493710 && [[ -f "$L0/common/Proton - Experimental/proton" ]]'
ok "orphan dir named by a library-0 manifest moved (checked)" '[[ -d $L0/common/SteamLinuxRuntime_sniper && ! -e $A/common/SteamLinuxRuntime_sniper ]]'
ok "orphan dir without manifest displaced" '[[ ! -e "$A/common/Proton 8.0" ]] && disp_has "Proton 8.0-*/Proton 8.0"'

echo "== 9 prune displaced entries older than 7 days (newline name, symlink entry)"
setup 9; rm -f "$A"/appmanifest_1493710.acf "$A"/appmanifest_4183110.acf; rm -rf "$A/common/Proton - Experimental" "$A/common/SteamLinuxRuntime_4"
D="$ST/displaced"; nl=$'old\nline'; mkdir -p "$D/$nl/x" "$D/new-1/x"; ln -s "$C/outside" "$D/old-link"
touch -d '8 days ago' "$D/$nl"; touch -h -d '8 days ago' "$D/old-link"; touch -d '6 days ago' "$D/new-1"
run
ok "old (newline name) pruned, recent kept" '[[ ! -e $D/$nl && -d $D/new-1 ]]'
ok "old symlink entry pruned, its target intact" '[[ ! -L $D/old-link && -f $C/outside/target ]]'

echo "== 10 real /proc: the calling wrapper's bash (comm 'steam') is skipped, another 'steam' process counts"
if pgrep -x steam >/dev/null || pgrep -x steamwebhelper >/dev/null; then echo "SKIP  a real Steam runs here"; else
  setup 10; mkdir -p "$C/bin"
  printf '#!%s\nenv -i HOME="$H" PATH="$stub:$WPATH" STUB_LOG="$C" SSL_APPS="$A" SSL_TOOL_RE="$RE" SSL_TOOL_IDS="$IDS" SSL_LIB="$here/system/app/steam-manifest-lib.sh" %s "$script" 2>"$C/err"\ncat /proc/$$/comm >"$C/wrapper-comm"\n' "$bashp" "$bashp" >"$C/bin/steam-wrapper.sh"
  ln -s steam-wrapper.sh "$C/bin/steam"; chmod +x "$C/bin/steam-wrapper.sh"
  H="$H" C="$C" A="$A" RE="$RE" IDS="$IDS" stub="$stub" script="$script" WPATH="$WPATH" here="$here" "$C/bin/steam"
  ok "own wrapper (comm steam) not counted -> moved" 'inlib0 1493710'
  ok "the wrapper really had comm steam" '[[ $(cat "$C/wrapper-comm") == steam ]]'
  setup 10b; mkdir -p "$C/bin"; printf '#!%s\nsleep 20\n' "$bashp" >"$C/bin/steam"; chmod +x "$C/bin/steam"
  "$C/bin/steam" & sp=$!; sleep 0.5
  ok "fake other 'steam' has comm steam" '[[ $(cat /proc/$sp/comm) == steam ]]'
  PROC_OVERRIDE=/proc run
  kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null
  ok "another 'steam' process -> nothing moved" '[[ -f $A/appmanifest_1493710.acf ]] && none_in_lib0 && grep -q "running (steam (pid $sp" "$C/logger.log"'
fi

echo "== 11 --after-pid waits for the PID; a waiting watcher holds no lock"
setup 11; sleep 2 & sp=$!; t0=$(date +%s); run --after-pid "$sp"; t1=$(date +%s)
ok "waited >= 1 s and moved" '[[ $((t1 - t0)) -ge 1 ]] && inlib0 1493710'
setup 11b; sleep 60 & sp=$!
( env -i HOME="$H" PATH="$stub:$WPATH" STUB_LOG="$C/w" SSL_APPS="$A" SSL_TOOL_RE="$RE" SSL_TOOL_IDS="$IDS" SSL_LIB="$here/system/app/steam-manifest-lib.sh" SSL_PROC="$P" "$bashp" "$script" --after-pid "$sp" 2>/dev/null & )
sleep 1; t0=$(date +%s); run; t1=$(date +%s); kill "$sp" 2>/dev/null
ok "a waiting watcher does not hold the lock" '[[ $((t1 - t0)) -lt 10 ]] && inlib0 1493710'
run --after-pid x
ok "bad pid -> usage rc 2" '[[ $rcode == 2 ]]'

echo "== 12 planted file of the other user (REAL foreign uid) inside my tool -> displaced, not library 0"
setup 12; echo evil >"$A/common/Proton - Experimental/files/bin/planted"; foreign "$A/common/Proton - Experimental/files/bin/planted"; run
ok "not in library 0, displaced with reason, critical notification" '[[ ! -e "$L0/common/Proton - Experimental" && ! -e $L0/appmanifest_1493710.acf ]] && disp_has "Proton - Experimental-*/Proton - Experimental/files/bin/planted" && grep -q "owned by another user" "$ST"/displaced/"Proton - Experimental-"*/displaced.txt && grep -q "critical" "$C/notify.log"'
ok "the clean SLR_4 still moved" 'inlib0 4183110'

echo "== 13 hardlink to a file outside the tool -> displaced"
setup 13; ln "$C/outside/target" "$A/common/Proton - Experimental/files/hl"; run
ok "hardlinked from outside -> displaced" '[[ ! -e "$L0/common/Proton - Experimental" ]] && grep -q "hardlinked from outside" "$ST"/displaced/"Proton - Experimental-"*/displaced.txt'
setup 13b; ln "$A/appmanifest_1493710.acf" "$C/outside/manifest-link"; run
ok "manifest with an outside hardlink -> displaced" '[[ ! -e $L0/appmanifest_1493710.acf && ! -e "$L0/common/Proton - Experimental" ]] && grep -q "other hardlinks" "$ST"/displaced/"Proton - Experimental-"*/displaced.txt'

echo "== 14 symlinks escaping the tool -> displaced"
setup 14; ln -s ../../../../../outside/target "$A/common/Proton - Experimental/files/esc"; run
ok "relative escaping symlink -> displaced" '[[ ! -e "$L0/common/Proton - Experimental" ]] && grep -q "resolving outside" "$ST"/displaced/"Proton - Experimental-"*/displaced.txt'
setup 14b; ln -s /etc/passwd "$A/common/Proton - Experimental/files/abs"; run
ok "absolute symlink -> displaced" '[[ ! -e "$L0/common/Proton - Experimental" ]] && grep -q "absolute symlink" "$ST"/displaced/"Proton - Experimental-"*/displaced.txt'
setup 14c; mkfifo "$A/common/Proton - Experimental/fifo"; chmod u+s "$A/common/SteamLinuxRuntime_4/run"; run
ok "fifo -> displaced; setuid file -> displaced" 'grep -q "fifo" "$ST"/displaced/"Proton - Experimental-"*/displaced.txt && grep -q "setuid" "$ST"/displaced/SteamLinuxRuntime_4-*/displaced.txt && none_in_lib0'

echo "== 15 top level swapped for a symlink between scan and move (the other user racing) -> fail safe"
setup 15; HOOK='[[ $dir == "Proton - Experimental" ]] && rm -rf "$apps/common/$dir" && ln -s "'"$C"'/outside" "$apps/common/$dir"' run
ok "nothing from outside/ moved, nothing in library 0" '[[ $(ls -A "$C/outside") == target && ! -e "$L0/common/Proton - Experimental" && ! -e $L0/appmanifest_1493710.acf ]]'
ok "the symlink itself set aside, critical" 'disp_has "Proton - Experimental-*/Proton - Experimental" && [[ -L $(compgen -G "$ST/displaced/Proton - Experimental-*/Proton - Experimental") ]] && grep -q critical "$C/notify.log"'

echo "== 16 3a/3b: library 0 has only the dir / only the manifest, shared pair complete"
setup 16; mkdir -p "$L0/common/Proton - Experimental"; echo stale >"$L0/common/Proton - Experimental/old"; run
ok "3a: stale library-0 dir set aside, shared pair installed" 'inlib0 1493710 && [[ -f "$L0/common/Proton - Experimental/proton" && ! -e "$L0/common/Proton - Experimental/old" ]] && disp_has "Proton - Experimental-*/Proton - Experimental/old"'
setup 16b; manifest "$L0/appmanifest_1493710.acf" 1493710 "Proton - Experimental" 4; echo '// lib0' >>"$L0/appmanifest_1493710.acf"; run
ok "3b: files-less library-0 manifest set aside, shared pair installed" 'inlib0 1493710 && [[ -f "$L0/common/Proton - Experimental/proton" ]] && ! grep -q "lib0" "$L0/appmanifest_1493710.acf" && disp_has "Proton - Experimental-*/appmanifest_1493710.acf"'

echo "== 17 foreign symlink planted into STAGING between rename and sanitize (held dirfd, REAL foreign uid) -> displaced"
setup 17; HOOK='[[ $phase == staged && $dir == "Proton - Experimental" ]] && "'"$stub"'/plant" link "$sd/pl"' run
ok "symlink owned by another uid -> not in library 0, displaced, critical" '[[ ! -e "$L0/common/Proton - Experimental" ]] && grep -q "owned by another user" "$ST"/displaced/"Proton - Experimental-"*/displaced.txt && grep -q critical "$C/notify.log"'
ok "planted link really foreign-owned" '[[ $(stat -c %u "$(compgen -G "$ST/displaced/Proton - Experimental-*/Proton - Experimental/pl")") == "$FUID" ]]'
setup 18; HOOK='[[ $phase == staged && $dir == "Proton - Experimental" ]] && "'"$stub"'/plant" file "$sd/files/pf"' run
ok "file owned by another uid planted in staging -> displaced" '[[ ! -e "$L0/common/Proton - Experimental" ]] && grep -q "owned by another user" "$ST"/displaced/"Proton - Experimental-"*/displaced.txt'

echo "== 19 FIFO named like a manifest must not hang the run"
setup 19; rm -f "$A/appmanifest_1493710.acf"; mkfifo "$A/appmanifest_1493710.acf"
t0=$(date +%s); timeout 30 bash -c "$(declare -f run); $(declare -p C H A RE IDS P stub script WPATH bashp here 2>/dev/null); EXTRA_STUB= PROC_OVERRIDE=$P run" >/dev/null; frc=$?; t1=$(date +%s)
ok "finished (no hang), SLR moved, Proton dir left (orphans skipped this run)" '[[ $frc != 124 && $((t1 - t0)) -lt 25 ]] && inlib0 4183110 && [[ -d "$A/common/Proton - Experimental" && -p $A/appmanifest_1493710.acf ]] && grep -q "strict grammar" "$C/logger.log"'

echo "== 20 appid of a tool with a game's installdir -> left, logged"
setup 20; rm -f "$A/appmanifest_1493710.acf"; manifest "$A/appmanifest_1493710.acf" 1493710 "Unreal Tournament" 4; run
ok "game untouched, manifest left, logged" 'games_intact && [[ -f $A/appmanifest_1493710.acf && ! -e "$L0/common/Unreal Tournament" ]] && grep -q "is not a tool folder" "$C/logger.log"'

echo "== 21 newline forgery in a filename does not hide an outside hardlink"
setup 21; px="$A/common/Proton - Experimental"; ln "$C/outside/target" "$px/files/x"; key=$(stat -c %d:%i "$px/files/x")
fx="$px/files/f"$'\n'"$key 2 forged"; echo f >"$fx"; ln "$fx" "$px/files/f2"; run
ok "outside hardlink still detected -> displaced" '[[ ! -e "$L0/common/Proton - Experimental" ]] && grep -q "hardlinked from outside the tool: .*/files/x" "$ST"/displaced/"Proton - Experimental-"*/displaced.txt'

echo "== 22 sanitize failure (setfacl stub: real setfacl, then exit 1) -> displaced, not library 0"
setup 22; mkdir -p "$C/stub2"; printf '#!%s\n%s "$@"; exit 1\n' "$(command -v bash)" "$(command -v setfacl)" >"$C/stub2/setfacl"; chmod +x "$C/stub2/setfacl"
EXTRA_STUB="$C/stub2" run
ok "sanitize failed -> displaced, critical, library 0 empty" 'none_in_lib0 && grep -q "sanitize failed" "$ST"/displaced/"Proton - Experimental-"*/displaced.txt && grep -q critical "$C/notify.log"'

echo "== 23 staging leftovers: finished through the checks, or set aside"
setup 23; mkdir -p "$ST/staging"; chmod 700 "$ST" "$ST/staging"
b1="$ST/staging/Proton - Experimental-x.AAAAAA"; mkdir "$b1"; mv -T "$A/common/Proton - Experimental" "$b1/Proton - Experimental"; mv "$A/appmanifest_1493710.acf" "$b1/"
mkdir -p "$L0/common/SteamLinuxRuntime_4"; manifest "$L0/appmanifest_4183110.acf" 4183110 SteamLinuxRuntime_4 4
b2="$ST/staging/SteamLinuxRuntime_4-x.BBBBBB"; mkdir "$b2"; mv -T "$A/common/SteamLinuxRuntime_4" "$b2/SteamLinuxRuntime_4"; mv "$A/appmanifest_4183110.acf" "$b2/"
run
ok "leftover finished into library 0 (sanitized)" 'inlib0 1493710 && [[ -z $(getfacl -R -P -s -p "$L0/common/Proton - Experimental" 2>/dev/null) ]]'
ok "leftover that library 0 already has -> displaced" 'disp_has "SteamLinuxRuntime_4-x.BBBBBB/SteamLinuxRuntime_4" && [[ -z $(ls -A "$ST/staging") ]]'

echo "== 24 lock held (30 s wait, then exit 0 with nothing moved) -> --busy makes the guard refuse"
setup 24; mkdir -p "$ST"; flock "$ST/reclaim.lock" sleep 45 & lp=$!; sleep 0.5
t0=$(date +%s); run; t1=$(date +%s)
ok "gave up after ~30 s, nothing moved" '[[ $rcode == 0 && $((t1 - t0)) -ge 29 ]] && none_in_lib0 && grep -q "holds" "$C/logger.log"'
run --busy; ok "--busy while the lock is held -> 0" '[[ $rcode == 0 ]]'
pkill -P "$lp"; kill "$lp" 2>/dev/null; wait "$lp" 2>/dev/null  # flock's child sleep holds the lock fd
run --busy; ok "--busy, lock free, staging empty -> 1" '[[ $rcode == 1 ]]'
mkdir -p "$ST/staging/x-1.CCCCCC"; run --busy; ok "--busy with a staging leftover -> 0" '[[ $rcode == 0 ]]'

echo "== 25 prune of an entry it cannot delete: logged once, not at every run"
setup 25; rm -f "$A"/appmanifest_1493710.acf "$A"/appmanifest_4183110.acf; rm -rf "$A/common/Proton - Experimental" "$A/common/SteamLinuxRuntime_4"
D="$ST/displaced"; mkdir -p "$D/old-2/sub"; echo x >"$D/old-2/sub/f"; asroot sh -c 'chown -R 1000:1000 "$1" && chmod 700 "$1"' _ "$D/old-2/sub"; touch -d '8 days ago' "$D/old-2"
run; ok "first run logs the failure" 'grep -q "FAILED to prune" "$C/logger.log"'
touch -d '8 days ago' "$D/old-2"; run; ok "second run silent" '[[ ! -s $C/logger.log && -d $D/old-2 ]]'

echo "== 26 3b with library-0 downloading/<id> -> left"
setup 26; manifest "$L0/appmanifest_1493710.acf" 1493710 "Proton - Experimental" 4; mkdir -p "$L0/downloading/1493710"; run
ok "left, logged" '[[ -f $A/appmanifest_1493710.acf && -d "$A/common/Proton - Experimental" ]] && grep -q "library 0 has its manifest and .*downloading/1493710" "$C/logger.log"'

echo "== 27 Steam starting mid-run: stops before the next rename; the next run finishes from staging"
setup 27; HOOK='[[ $phase == staged && $dir == "Proton - Experimental" ]] && mkdir -p "$proc/999999904" && echo steam >"$proc/999999904/comm"' run
ok "stopped: nothing of Proton in library 0, item in staging" '[[ ! -e "$L0/common/Proton - Experimental" ]] && compgen -G "$ST/staging/Proton - Experimental-*/Proton - Experimental" >/dev/null && grep -q "this user started (" "$C/logger.log"'
rm -rf "$P/999999904"; run
ok "next run finished it from staging" 'inlib0 1493710 && inlib0 4183110 && [[ -z $(ls -A "$ST/staging") ]]'

echo "== 22b chmod -R fails (stub: real chmod, then exit 1 for -R) -> displaced, not library 0"
setup 22b; mkdir -p "$C/stub3"; printf '#!%s\n%s "$@"; rc=$?; [[ $1 == -R ]] && exit 1; exit $rc\n' "$bashp" "$(command -v chmod)" >"$C/stub3/chmod"; chmod +x "$C/stub3/chmod"
EXTRA_STUB="$C/stub3" run
ok "chmod failure -> sanitize failed, displaced, library 0 empty" 'none_in_lib0 && grep -q "sanitize failed" "$ST"/displaced/"Proton - Experimental-"*/displaced.txt'

echo "== 28 run interrupted after SLR var/ was set aside -> next run installs it (var/ partners count inside)"
setup 28; HOOK='[[ $phase == aside && $dir == SteamLinuxRuntime_4 ]] && mkdir -p "$proc/999999905" && echo steam >"$proc/999999905/comm"' run
ok "stopped with SLR + runtime.set-aside in staging" '[[ ! -e $L0/appmanifest_4183110.acf ]] && compgen -G "$ST/staging/SteamLinuxRuntime_4-*/runtime.set-aside/var" >/dev/null'
rm -rf "$P/999999905"; run
ok "next run: SLR in library 0, no critical" 'inlib0 4183110 && [[ -f $L0/common/SteamLinuxRuntime_4/platform/files/usr/libc.so ]] && ! grep -q critical "$C/notify.log" && [[ -z $(ls -A "$ST/staging") ]]'

echo "== 29 staging leftover while ONLY the other user's Steam runs (REAL foreign-owned fake /proc entry) -> leftover finished"
setup 29; mkdir -p "$ST/staging"; chmod 700 "$ST" "$ST/staging"
b1="$ST/staging/Proton - Experimental-x.DDDDDD"; mkdir "$b1"; mv -T "$A/common/Proton - Experimental" "$b1/Proton - Experimental"; mv "$A/appmanifest_1493710.acf" "$b1/"
mkdir -p "$P/999999906"; echo steamwebhelper >"$P/999999906/comm"; foreign "$P/999999906"; run
ok "leftover in library 0, shared SLR left, log names the other uid" 'inlib0 1493710 && [[ -f $A/appmanifest_4183110.acf ]] && grep -q "Steam is running (steamwebhelper (pid 999999906, uid $FUID)): 1 shared tool item(s) left" "$C/logger.log"'

echo "== 30 manifest edited by the other member between scan and move -> displaced, never library 0"
setup 30; HOOK='[[ $phase == prestage && $dir == SteamLinuxRuntime_4 ]] && printf "\"AppState\"\n{\n\t\"appid\"\t\t\"4183110\"\n\t\"StateFlags\"\t\t\"4\"\n\t\"installdir\"\t\t\"SteamLinuxRuntime_4/../../../../../.ssh\"\n}\n" >"$m"' run
ok "forged installdir -> displaced" '[[ ! -e $L0/appmanifest_4183110.acf && ! -e $L0/common/SteamLinuxRuntime_4 ]] && grep -q "rejected once moved: installdir .* is not a plain folder name" "$ST"/displaced/SteamLinuxRuntime_4-*/displaced.txt && inlib0 1493710'
setup 30b; HOOK='[[ $phase == prestage && $dir == SteamLinuxRuntime_4 ]] && { c=$(head -n -1 "$m"); { printf "%s\n" "$c"; printf "\t\"installdir\"\t\t\"evil\"\n}\n"; } >"$m"; }' run
ok "second installdir key -> displaced" '[[ ! -e $L0/appmanifest_4183110.acf ]] && grep -q "not exactly once" "$ST"/displaced/SteamLinuxRuntime_4-*/displaced.txt'
setup 30c; HOOK='[[ $phase == prestage && $dir == SteamLinuxRuntime_4 ]] && printf "\"AppState\"\n{\n\t\"appid\"\t\t\"13240\"\n\t\"StateFlags\"\t\t\"4\"\n\t\"installdir\"\t\t\"SteamLinuxRuntime_4\"\n}\n" >"$m"' run
ok "appid not matching the file name -> displaced" '[[ ! -e $L0/appmanifest_4183110.acf ]] && grep -q "does not match its file name" "$ST"/displaced/SteamLinuxRuntime_4-*/displaced.txt'

echo "== 31 run-time files of the other user (REAL foreign uid) in var/, __pycache__, dist.lock -> set aside, tools installed"
setup 31; sl="$A/common/SteamLinuxRuntime_4"; px="$A/common/Proton - Experimental"
mkdir -p "$sl/var/tmp-OTHER"; echo x >"$sl/var/tmp-OTHER/f"; mkdir -p "$px/__pycache__"; echo pyc >"$px/__pycache__/filelock.cpython-313.pyc"; : >"$px/dist.lock"
asroot chown -R 1000:1000 "$sl/var/tmp-OTHER" "$px/__pycache__" "$px/dist.lock"; run
ok "both installed, no critical" 'inlib0 1493710 && inlib0 4183110 && ! grep -q critical "$C/notify.log"'
ok "run-time files not in library 0, kept aside" '[[ ! -e "$L0/common/Proton - Experimental/__pycache__" && ! -e "$L0/common/Proton - Experimental/dist.lock" && ! -e $L0/common/SteamLinuxRuntime_4/var ]] && disp_has "Proton - Experimental-*/runtime.set-aside/dist.lock" && disp_has "SteamLinuxRuntime_4-*/runtime.set-aside/var/tmp-OTHER"'

echo "== 32 the built nix guard (check script from the Steam wrapper)"
setup 32; G="$C/guard.sh"; mkdir -p "$H/.local/state"
sed -e "s|^apps=.*|apps=$A|" -e 's|!= 0 ]]; then bad=|!= 0 \&\& 0 == 1 ]]; then bad=|' -e 's|notify-send|true|' "$GUARD" >"$G"
ok "patch applied (library path + root-owner check)" 'grep -q "^apps=$A" "$G" && grep -q "0 == 1" "$G"'
guard() { HOME="$H" timeout 20 bash "$G" >"$C/guard.out" 2>&1; grc=$?; }
guard; ok "tools in the shared library -> refused, text names the automatic move and the command" '[[ $grc == 1 ]] && grep -q "moved back automatically" "$C/guard.out" && grep -q "run steam-shared-tools-reclaim" "$C/guard.out" && grep -q "displaced/manual" "$C/guard.out"'
rm -rf "$A/common/Proton - Experimental" "$A/common/SteamLinuxRuntime_4" "$A"/appmanifest_1493710.acf "$A"/appmanifest_4183110.acf
guard; ok "clean library -> allowed" '[[ $grc == 0 ]]'
mkfifo "$A/appmanifest_1.acf"; guard
ok "FIFO manifest -> refused without hanging" '[[ $grc == 1 ]] && grep -q "appmanifest_1.acf: not a regular file" "$C/guard.out"'
rm -f "$A/appmanifest_1.acf"; mkdir -p "$H/.local/state/steam-shared-library/staging/x-1.EEEEEE"; guard
ok "staging leftover -> refused through the built reclaim --busy" '[[ $grc == 1 ]] && grep -q "move of this user is running or was interrupted" "$C/guard.out"'

echo "== 33 manifest outside the strict grammar (edited between scan and move, or from the start) -> rejected"
declare -A bads=(
  [comment]='\t// "installdir"\t\t"SteamLinuxRuntime_4"\n'
  [unquoted]='\tinstalldir ../../../../.ssh\n'
  [case]='\t"INSTALLDIR"\t\t"../../x"\n'
  [include]='#include "other.vdf"\n'
  [base]='#base "other.vdf"\n'
  [brace]='\t"x" {\n'
  [cond]='\t"installdir"\t\t"SteamLinuxRuntime_4" [$WIN32]\n'
)
for k in comment unquoted case include base brace cond; do
  setup "33$k"; printf '%b' "${bads[$k]}" >"$C/bad.txt"
  # inside the AppState block, before its closing brace
  HOOK='[[ $phase == prestage && $dir == SteamLinuxRuntime_4 ]] && { c=$(head -n -1 "$m"); { printf "%s\n" "$c"; cat "'"$C"'/bad.txt"; printf "}\n"; } >"$m"; }' run
  ok "$k: the planted line sits inside the block, the reason is the right one" '[[ $(tail -n2 "$(compgen -G "$ST/displaced/SteamLinuxRuntime_4-*/appmanifest_4183110.acf")" | head -n1) == "$(tail -n1 "$C/bad.txt")" ]] && grep -q "$( [[ $k == case ]] && echo "not exactly once" || echo "line not allowed" )" "$ST"/displaced/SteamLinuxRuntime_4-*/displaced.txt'
  ok "$k line -> displaced, not library 0" '[[ ! -e $L0/appmanifest_4183110.acf && ! -e $L0/common/SteamLinuxRuntime_4 ]] && grep -q "rejected once moved" "$ST"/displaced/SteamLinuxRuntime_4-*/displaced.txt && inlib0 1493710'
done
setup 33scan; printf '// x\n' >>"$A/appmanifest_4183110.acf"; run
ok "rejected at scan: left, orphans skipped, logged" '[[ -f $A/appmanifest_4183110.acf && ! -e $L0/appmanifest_4183110.acf ]] && grep -q "strict grammar" "$C/logger.log"'

echo "== 34 real manifest shape (nested blocks, escaped backslashes) accepted"
setup 34; realman "$A/appmanifest_4183110.acf" 4183110 SteamLinuxRuntime_4; printf '\r' >/dev/null; run
ok "full-shape manifest moved" 'inlib0 4183110 && grep -q "InstallScripts" $L0/appmanifest_4183110.acf'
setup 34crlf; realman "$A/appmanifest_4183110.acf" 4183110 SteamLinuxRuntime_4; sed -i 's/$/\r/' "$A/appmanifest_4183110.acf"; run
ok "same with CRLF line ends moved" 'inlib0 4183110'

echo "== 35 interrupted while setting the run-time files aside (every point) -> the next run resumes into library 0"
for pt in 'swap:0' 'swap:1' 'swapfinal:'; do
  setup "35${pt%%:*}${pt#*:}"; ph=${pt%%:*}; n=${pt#*:}
  HOOK='[[ $phase == '"$ph"' && $dir == SteamLinuxRuntime_4 && ( -z "'"$n"'" || ${swapn:-x} == "'"$n"'" ) ]] && mkdir -p "$proc/999999907" && echo steam >"$proc/999999907/comm"' run
  ok "$pt: stopped, SLR in staging" '[[ ! -e $L0/appmanifest_4183110.acf ]] && compgen -G "$ST/staging/SteamLinuxRuntime_4-*" >/dev/null && grep -q "resumes it\|this user started" "$C/logger.log"'
  rm -rf "$P/999999907"; run
  ok "$pt: resumed into library 0, no critical, staging empty" 'inlib0 4183110 && [[ -f $L0/common/SteamLinuxRuntime_4/run && -f $L0/common/SteamLinuxRuntime_4/platform/files/usr/libc.so && ! -e $L0/common/SteamLinuxRuntime_4/var ]] && ! grep -q critical "$C/notify.log" && [[ -z $(ls -A "$ST/staging") ]]'
done

echo "== 36 entries planted during the swap loop (REAL foreign uid)"
setup 36; HOOK='[[ $phase == swap && $dir == SteamLinuxRuntime_4 && $swapn == 1 ]] && "'"$stub"'/plant" file "$sd/zz-planted"' run
ok "planted in the old top level: set aside with it, tool installed" 'inlib0 4183110 && [[ ! -e $L0/common/SteamLinuxRuntime_4/zz-planted ]] && disp_has "SteamLinuxRuntime_4-*/runtime.set-aside/zz-planted"'
setup 36b; HOOK='[[ $phase == swap && $dir == SteamLinuxRuntime_4 && $swapn == 1 ]] && "'"$stub"'/plant" file "$nd/platform/evil"' run
ok "planted into an entry already moved: displaced, critical" '[[ ! -e $L0/appmanifest_4183110.acf ]] && grep -q "owned by another user" "$ST"/displaced/SteamLinuxRuntime_4-*/displaced.txt && grep -q critical "$C/notify.log"'

echo "== 37 a staging leftover that cannot be finished is set aside WITH a critical notification"
setup 37; mkdir -p "$ST/staging/junk-20261201-120000.ABCDEF/a" "$ST/staging/junk-20261201-120000.ABCDEF/b"; chmod 700 "$ST" "$ST/staging"; run
ok "set aside + critical" 'disp_has "junk-20261201-120000.ABCDEF" && grep -q "staging leftover junk" "$C/notify.log"'

lib="$here/system/app/steam-manifest-lib.sh"
mkman() { # file appid installdir: a valid manifest, then optional raw extra text before the closing brace ($4, %b)
  printf '"AppState"\n{\n\t"appid"\t\t"%s"\n\t"StateFlags"\t\t"4"\n\t"installdir"\t\t"%s"\n%b}\n' "$2" "$3" "${4:-}" >"$1"
}
echo "== 38 backslash / non-numeric appid / unanchored name / >64 KiB / NUL"
setup 38; HOOK='[[ $phase == prestage && $dir == SteamLinuxRuntime_4 ]] && printf "\"AppState\"\n{\n\t\"appid\"\t\t\"4183110\"\n\t\"StateFlags\"\t\t\"4\"\n\t\"installdir\"\t\t\"SteamLinuxRuntime\\\\\\\\..\\\\\\\\..\\\\\\\\x\"\n}\n" >"$m"' run
ok "backslash installdir edited in -> displaced" '[[ ! -e $L0/appmanifest_4183110.acf ]] && grep -q "not a plain folder name" "$ST"/displaced/SteamLinuxRuntime_4-*/displaced.txt && grep -q "\\\\" "$(compgen -G "$ST/displaced/SteamLinuxRuntime_4-*/appmanifest_4183110.acf")"'
setup 38b; mkman "$A/appmanifest_4183110.acf" 4183110x SteamLinuxRuntime_4; run
ok "non-numeric appid -> rejected at scan, left" '[[ -f $A/appmanifest_4183110.acf && ! -e $L0/appmanifest_4183110.acf ]] && grep -q "is not a number" "$C/logger.log"'
setup 38c; mkdir -p "$A/common/SteamLinuxRuntimeEvil"; mkman "$A/appmanifest_999123.acf" 999123 SteamLinuxRuntimeEvil; run
ok "unanchored SLR-like name is not a tool: untouched" '[[ -d $A/common/SteamLinuxRuntimeEvil && -f $A/appmanifest_999123.acf && ! -e $L0/common/SteamLinuxRuntimeEvil ]] && inlib0 4183110'
setup 38d; pad=""; for ((i = 0; i < 3000; i++)); do pad+="\t\"k$i\"\t\t\"vvvvvvvvvvvv\"\n"; done; mkman "$A/appmanifest_4183110.acf" 4183110 SteamLinuxRuntime_4 "$pad"; run
ok "manifest over 64 KiB ($(stat -c %s "$A/appmanifest_4183110.acf") bytes) -> rejected, left" '[[ -f $A/appmanifest_4183110.acf && ! -e $L0/appmanifest_4183110.acf ]] && grep -q "larger than 64 KiB" "$C/logger.log"'
setup 38e; printf '"AppState"\n{\n\t"appid"\t\t"4183110"\n\t"StateFlags"\t\t"4"\n\t"installdir"\t\t"SteamLinux\0Runtime_4"\n}\n' >"$A/appmanifest_4183110.acf"; run
ok "NUL byte -> rejected, left" '[[ -f $A/appmanifest_4183110.acf && ! -e $L0/appmanifest_4183110.acf ]] && grep -q "strict grammar" "$C/logger.log"'

echo "== 39 readman: symlink, FIFO, a swap between the test and the open (stub \$BASH swaps the file first)"
( source "$lib"; f="$W/rm-sym"; ln -sf /etc/passwd "$f"; readman "$f"; echo "sym=$? $why"
  mkfifo "$W/rm-fifo"; readman "$W/rm-fifo"; echo "fifo=$? $why"
  f="$W/rm-swap.acf"; mkman "$f" 1 x; printf '#!%s\nmv -f "%s" "%s.orig"; ln -s "%s.orig" "%s"; exec %s "$@"\n' "$bashp" "$f" "$f" "$f" "$f" "$bashp" >"$W/swapbash"; chmod +x "$W/swapbash"
  BASH="$W/swapbash" readman "$f"; echo "swap=$? $why"
  f="$W/rm-ok.acf"; mkman "$f" 1 x; readman "$f"; echo "ok=$? $mf_installdir $mf_appid" ) >"$W/readman.out" 2>&1
ok "symlink rejected" 'grep -q "^sym=1 not a regular file" "$W/readman.out"'
ok "FIFO rejected without hanging" 'grep -q "^fifo=1 not a regular file" "$W/readman.out"'
ok "swap to a symlink between test and open rejected" 'grep -q "^swap=1 changed or swapped" "$W/readman.out"'
ok "a valid manifest accepted" 'grep -q "^ok=0 x 1" "$W/readman.out"'

echo "== 40 the other user's Steam starts between staging the dir and the manifest -> dir finished from staging, manifest later"
setup 40; HOOK='[[ $phase == staged-dir && $dir == SteamLinuxRuntime_4 ]] && mkdir -p "$proc/999999908" && echo steamwebhelper >"$proc/999999908/comm" && "'"$stub"'/chownproc" "$proc/999999908"'
printf '#!%s\nexport PATH=%q\nunshare --map-auto --map-root-user chown 1000:1000 "$1"\n' "$bashp" "$PATH" >"$stub/chownproc"; chmod +x "$stub/chownproc"
run
ok "box kept in staging with the dir only (not displaced)" '[[ -f $A/appmanifest_4183110.acf ]] && compgen -G "$ST/staging/SteamLinuxRuntime_4-*/SteamLinuxRuntime_4" >/dev/null && ! compgen -G "$ST/displaced/SteamLinuxRuntime_4-*" >/dev/null'
HOOK="" run
ok "next run (other Steam still on): dir finished into library 0, manifest still shared" '[[ -d $L0/common/SteamLinuxRuntime_4 && ! -e $L0/appmanifest_4183110.acf && -f $A/appmanifest_4183110.acf && -z $(ls -A "$ST/staging") ]]'
asroot rm -rf "$P/999999908"; HOOK="" run
ok "after it quits: the manifest completes library 0, no critical" 'inlib0 4183110 && ! grep -q critical "$C/notify.log"'

echo "== 41 interrupted after the last entry moved, before the old top level is set aside -> resumed"
setup 41; HOOK='[[ $phase == swapdone && $dir == SteamLinuxRuntime_4 ]] && mkdir -p "$proc/999999909" && echo steam >"$proc/999999909/comm"' run
ok "stopped with SLR in staging" '[[ ! -e $L0/appmanifest_4183110.acf ]] && compgen -G "$ST/staging/SteamLinuxRuntime_4-*/.tool-new" >/dev/null'
rm -rf "$P/999999909"; HOOK="" run
ok "resumed into library 0, var/ not in it, no critical" 'inlib0 4183110 && [[ -f $L0/common/SteamLinuxRuntime_4/run && ! -e $L0/common/SteamLinuxRuntime_4/var ]] && ! grep -q critical "$C/notify.log"'

echo "== 42 guard and helper agree on a crafted manifest (built guard + same lib)"
setup 42; G="$C/guard.sh"; mkdir -p "$H/.local/state"
sed -e "s|^apps=.*|apps=$A|" -e 's|!= 0 ]]; then bad=|!= 0 \&\& 0 == 1 ]]; then bad=|' -e 's|notify-send|true|' "$GUARD" >"$G"
rm -rf "$A/common/Proton - Experimental" "$A/common/SteamLinuxRuntime_4" "$A"/appmanifest_1493710.acf "$A"/appmanifest_4183110.acf
mkman "$A/appmanifest_555.acf" 555 'Game\\..\\x'
HOME="$H" timeout 20 bash "$G" >"$C/guard.out" 2>&1; grc=$?; run
ok "guard refuses with the reason and set-aside/rm text" '[[ $grc == 1 ]] && grep -q "fails the strict manifest rules" "$C/guard.out" && grep -q "not a plain folder name" "$C/guard.out" && grep -q "displaced/manual" "$C/guard.out"'
ok "helper rejects the same manifest" 'grep -q "appmanifest_555.acf (installdir .* is not a plain folder name)" "$C/logger.log"'
rm -f "$A/appmanifest_555.acf"; HOME="$H" timeout 20 bash "$G" >"$C/guard.out" 2>&1; grc=$?
ok "guard allows the clean library (game manifests accepted by the same lib)" '[[ $grc == 0 ]]'

echo "== 43 escaped quote: in a game's name accepted by guard and helper; in installdir rejected by both"
setup 43; G="$C/guard.sh"; mkdir -p "$H/.local/state"
sed -e "s|^apps=.*|apps=$A|" -e 's|!= 0 ]]; then bad=|!= 0 \&\& 0 == 1 ]]; then bad=|' -e 's|notify-send|true|' "$GUARD" >"$G"
rm -rf "$A/common/Proton - Experimental" "$A/common/SteamLinuxRuntime_4" "$A"/appmanifest_1493710.acf "$A"/appmanifest_4183110.acf
printf '"AppState"\n{\n\t"appid"\t\t"13240"\n\t"universe"\t\t"1"\n\t"name"\t\t"Unreal \\"GOTY\\" Tournament"\n\t"StateFlags"\t\t"4"\n\t"installdir"\t\t"Unreal Tournament"\n\t"InstalledDepots"\n\t{\n\t\t"13241"\n\t\t{\n\t\t\t"manifest"\t\t"3"\n\t\t}\n\t}\n}\n' >"$A/appmanifest_13240.acf"
HOME="$H" timeout 20 bash "$G" >"$C/guard.out" 2>&1; grc=$?; run
ok "name with \\\" accepted: guard allows, helper silent" '[[ $grc == 0 && ! -s $C/logger.log ]] && grep -q "\\\\\"GOTY" "$A/appmanifest_13240.acf"'
mkdir -p "$A/common/SteamLinuxRuntime_4"; mkman "$A/appmanifest_4183110.acf" 4183110 'SteamLinuxRuntime_4\"x'
HOME="$H" timeout 20 bash "$G" >"$C/guard.out" 2>&1; grc=$?; run
ok "\\\" inside installdir: guard refuses, helper rejects" '[[ $grc == 1 ]] && grep -q "not a plain folder name" "$C/guard.out" && grep -q "appmanifest_4183110.acf (installdir .* is not a plain folder name)" "$C/logger.log"'

echo "== 44 the built update-on-launch Python: no symlink/FIFO followed after lstat, size cap"
unit=$(nix build --no-link --print-out-paths --no-write-lock-file "git+file://$here#nixosConfigurations.DESK_A.config.systemd.units.\"steam-shared-autoupdate-aga.service\".unit" 2>/dev/null | tail -n1)
py=$(grep -o '/nix/store/[a-z0-9]*-steam-shared-autoupdate.py' "$unit/steam-shared-autoupdate-aga.service" | head -n1)
ok "found the built script" '[[ -f $py ]]'
D="$W/au"; rm -rf "$D"; mkdir -p "$D"
mkman "$D/appmanifest_1.acf" 1 a; mkman "$D/appmanifest_2.acf" 2 b; mkman "$D/appmanifest_4.acf" 4 d
mkfifo "$D/appmanifest_3.acf"; ln -s "$D/appmanifest_4.acf" "$D/appmanifest_5.acf"
pad=$(head -c 70000 /dev/zero | tr '\0' 'x'); printf '"AppState"\n{\n\t"StateFlags"\t\t"4"\n\t"p"\t\t"%s"\n}\n' "$pad" >"$D/appmanifest_6.acf"
# lstat is made to report the FIFO and the symlink as the user's regular files: the swap between lstat and open
timeout 20 python3 -I -c '
import os, stat, sys, runpy
real = os.lstat
def fake(p, *a, **k):
    if p.endswith(("appmanifest_3.acf", "appmanifest_5.acf")):
        r = real(p); return os.stat_result((stat.S_IFREG | 0o644, r.st_ino, r.st_dev, 1, os.getuid(), os.getgid(), 10, 0, 0, 0))
    return real(p, *a, **k)
os.lstat = fake
sys.argv = [sys.argv[1], sys.argv[2]]
runpy.run_path(sys.argv[0], run_name="__main__")
' "$py" "$D" >"$W/au.out" 2>&1; arc=$?
sed 's/^/      | /' "$W/au.out"
ok "finished (FIFO did not hang)" '[[ $arc != 124 ]]'
ok "regular manifests updated" 'grep -q "\"AutoUpdateBehavior\"[[:space:]]*\"1\"" "$D/appmanifest_1.acf" && grep -q "\"AutoUpdateBehavior\"[[:space:]]*\"1\"" "$D/appmanifest_2.acf"'
ok "FIFO skipped (not regular once opened), symlink not followed" 'grep -q "appmanifest_3.acf: swapped while opened" "$W/au.out" && grep -q "appmanifest_5.acf: .*ELOOP\|appmanifest_5.acf: OSError\|appmanifest_5.acf: .*Errno 40" "$W/au.out" && [[ -L $D/appmanifest_5.acf ]]'
ok "file over 64 KiB left unchanged" 'grep -q "appmanifest_6.acf: swapped while opened or larger than 64 KiB" "$W/au.out" && ! grep -q AutoUpdateBehavior "$D/appmanifest_6.acf"'

echo
echo "$passes passed, $fails failed"
if [[ $fails == 0 ]]; then echo "ALL PASSED"; [[ -z ${1:-} ]] && asroot rm -rf "$W"; exit 0; fi
echo "work dir kept: $W"; exit 1
